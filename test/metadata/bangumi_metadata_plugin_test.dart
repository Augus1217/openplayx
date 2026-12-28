import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/metadata/metadata_queue_runner.dart';
import 'package:openplayx/capabilities/metadata/metadata_service.dart';
import 'package:openplayx/capabilities/metadata/providers/bangumi_metadata_plugin.dart';
import 'package:openplayx/capabilities/metadata/providers/tmdb_metadata_plugin.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/models/media_score.dart';
import 'package:sqlite3/sqlite3.dart';

class _OfflineSources extends SourceManager {
  @override
  Future<void> load() async {}
  @override
  Future<void> reload() async {}
}

class _StubArtwork extends ArtworkService {
  _StubArtwork(super.sources);
  @override
  Future<File> load(ArtworkDescriptor artwork) async => File('/dev/null');
  @override
  Future<ArtworkDescriptor?> resolveLogo(
    List<ArtworkDescriptor> ordered,
  ) async => ordered.firstOrNull;
}

void main() {
  group('BangumiTransport', () {
    test('sends compliant User-Agent, JSON POST body, and handles 404/429', () async {
      final seenRequests = <({String method, String path, String? ua, String body})>[];
      var rateLimitHits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        seenRequests.add((
          method: req.method,
          path: req.uri.toString(),
          ua: req.headers.value('user-agent'),
          body: body,
        ));
        if (req.uri.path == '/v0/search/subjects') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'total': 1, 'data': <Object>[]}));
        } else if (req.uri.path == '/v0/subjects/404') {
          req.response
            ..statusCode = 404
            ..write('not found');
        } else if (req.uri.path == '/v0/subjects/429') {
          rateLimitHits++;
          if (rateLimitHits == 1) {
            req.response
              ..statusCode = 429
              ..headers.set('retry-after', '1')
              ..write('slow down');
          } else {
            req.response
              ..statusCode = 200
              ..headers.contentType = ContentType.json
              ..write(jsonEncode({'id': 429, 'name': 'Recovered'}));
          }
        }
        await req.response.close();
      });

      final transport = BangumiTransport(
        baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      );
      addTearDown(transport.close);

      final search = await transport.request(
        'POST',
        '/v0/search/subjects',
        query: {'limit': '20', 'offset': '0'},
        body: {'keyword': '葬送的芙莉莲'},
      );
      expect((search as Map)['total'], 1);
      expect(seenRequests.first.method, 'POST');
      expect(seenRequests.first.ua, BangumiTransport.defaultUserAgent);
      expect(jsonDecode(seenRequests.first.body)['keyword'], '葬送的芙莉莲');

      await expectLater(
        transport.request('GET', '/v0/subjects/404'),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'notFound'),
        ),
      );

      final recovered = await transport.request('GET', '/v0/subjects/429');
      expect((recovered as Map)['name'], 'Recovered');
      expect(rateLimitHits, 2);
    });
  });

  group('BangumiMetadataPlugin', () {
    test('cleans leading and trailing staff credits from episode descriptions', () {
      expect(
        BangumiMetadataPlugin.cleanEpisodeDescription(
          '脚本：鈴木智尋\r\n分镜：斎藤圭一郎\r\n演出：辻彩夏\r\n\r\n魔王を倒し王都へ凱旋した。\r\n\r\n作監：長澤礼子',
        ),
        '魔王を倒し王都へ凱旋した。',
      );
      expect(
        BangumiMetadataPlugin.cleanEpisodeDescription(
          '剧情简介正文。\n\n脚本：鈴木智尋　コンテ：斎藤圭一郎　演出：辻彩夏',
        ),
        '剧情简介正文。',
      );
      expect(
        BangumiMetadataPlugin.cleanEpisodeDescription('脚本：张三\n演出：李四'),
        isNull,
      );
    });

    test('extracts aliases including romaji and English names from infobox', () {
      final aliases = BangumiMetadataPlugin.extractAliases({
        'name': '葬送のフリーレン',
        'name_cn': '葬送的芙莉莲',
        'infobox': [
          {'key': '中文名', 'value': '葬送的芙莉莲'},
          {
            'key': '别名',
            'value': [
              {'v': "Frieren: Beyond Journey's End"},
              {'v': 'Sousou no Frieren'},
              {'v': '葬送的芙莉蓮'},
            ],
          },
        ],
      });
      expect(
        aliases,
        containsAll([
          '葬送のフリーレン',
          '葬送的芙莉莲',
          "Frieren: Beyond Journey's End",
          'Sousou no Frieren',
          '葬送的芙莉蓮',
        ]),
      );
    });

    test('resolves multi-season sequel chain, episodes with absolute sort, and credits', () async {
      final plugin = BangumiMetadataPlugin((method, path, {query = const {}, body}) async {
        if (method == 'POST' && path == '/v0/search/subjects') {
          return {
            'total': 1,
            'data': [
              {
                'id': 55770,
                'type': 2,
                'name': '進撃の巨人',
                'name_cn': '进击的巨人',
                'date': '2013-04-06',
                'summary': '高墙内的人类与巨人的战斗。',
                'rating': {'score': 8.2, 'total': 20000},
                'images': {
                  'large': 'https://lain.bgm.tv/pic/cover/l/55770.jpg',
                },
                'meta_tags': ['TV', '漫改', '奇幻'],
              },
            ],
          };
        }
        if (path == '/v0/subjects/55770') {
          return {
            'id': 55770,
            'type': 2,
            'name': '進撃の巨人',
            'name_cn': '进击的巨人',
            'date': '2013-04-06',
            'summary': '高墙内的人类与巨人的战斗。',
            'rating': {'score': 8.2, 'total': 20000},
            'images': {'large': 'https://lain.bgm.tv/pic/cover/l/55770.jpg'},
            'infobox': [
              {
                'key': '别名',
                'value': [
                  {'v': 'Attack on Titan'},
                  {'v': 'Shingeki no Kyojin'},
                ],
              },
            ],
          };
        }
        if (path == '/v0/subjects/55770/subjects') {
          return [
            {
              'id': 80993,
              'type': 2,
              'name': '進撃の巨人 OAD',
              'name_cn': '进击的巨人 OAD',
              'relation': '番外篇',
            },
            {
              'id': 99999,
              'type': 2,
              'name': '進撃の巨人 劇場版',
              'name_cn': '进击的巨人 剧场版',
              'relation': '续集',
            },
            {
              'id': 118335,
              'type': 2,
              'name': '進撃の巨人 Season 2',
              'name_cn': '进击的巨人 第二季',
              'relation': '续集',
            },
          ];
        }
        if (path == '/v0/subjects/118335/subjects') {
          return <dynamic>[];
        }
        if (path == '/v0/subjects/118335') {
          return {
            'id': 118335,
            'type': 2,
            'name': '進撃の巨人 Season 2',
            'name_cn': '进击的巨人 第二季',
            'date': '2017-04-01',
            'summary': '第二季简介。',
            'images': {'large': 'https://lain.bgm.tv/pic/cover/l/118335.jpg'},
          };
        }
        if (path == '/v0/subjects/55770/persons') {
          return [
            {'id': 1, 'name': '荒木哲郎', 'relation': '导演'},
            {'id': 2, 'name': '泽野弘之', 'relation': '音乐'},
          ];
        }
        if (path == '/v0/subjects/55770/characters') {
          return [
            {
              'id': 10,
              'name': '艾伦·耶格尔',
              'actors': [
                {
                  'name': '梶裕贵',
                  'images': {
                    'medium':
                        'https://lain.bgm.tv/r/400/pic/crt/l/1.jpg?r=1671262190',
                  },
                },
              ],
            },
          ];
        }
        if (path == '/v0/episodes' && query['subject_id'] == '118335') {
          return {
            'total': 1,
            'data': [
              {
                'id': 709766,
                'subject_id': 118335,
                'ep': 1,
                'sort': 26,
                'name': '獣の巨人',
                'name_cn': '兽之巨人',
                'airdate': '2017-04-01',
                'duration_seconds': 1440,
                'desc': '脚本：小林靖子\n演出：田中洋之\n\n兽之巨人现身墙壁之内。',
              },
            ],
          };
        }
        if (path == '/v0/episodes/709766') {
          return {
            'id': 709766,
            'subject_id': 118335,
            'ep': 1,
            'sort': 26,
            'name': '獣の巨人',
            'name_cn': '兽之巨人',
            'airdate': '2017-04-01',
            'duration_seconds': 1440,
            'desc': '脚本：小林靖子\n\n兽之巨人现身墙壁之内。',
          };
        }
        throw PluginException('notFound', 'unexpected $method $path $query');
      });

      final ctx = CallContext.forInstance('bangumi');
      final search = await plugin.lookup(
        MetadataRequest(
          action: MetadataAction.search,
          kind: MediaKind.series,
          query: '进击的巨人',
          language: 'zh-CN',
        ),
        ctx,
      );
      expect(search.records, hasLength(1));
      final series = search.records.single;
      expect(series.title, '进击的巨人');
      expect(series.fields['originalTitle'], '進撃の巨人');
      expect(MediaScore.of(series.fields['ratings']), 8.2);
      expect(series.artwork.single.remote.toString(), 'https://lain.bgm.tv/pic/cover/l/55770.jpg');

      final details = await plugin.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.series,
          ref: series.ref,
          language: 'zh-CN',
        ),
        ctx,
      );
      final show = details.records.single;
      expect(show.fields['directors'], ['荒木哲郎']);
      expect((show.fields['cast'] as List).single['name'], '梶裕贵');
      // Cache-busting ?r=... query string stripped for strict ArtworkService rules.
      expect(
        (show.fields['cast'] as List).single['profile'],
        'https://lain.bgm.tv/r/400/pic/crt/l/1.jpg',
      );
      expect(show.children, hasLength(2));
      expect(show.children[0].ref.season, 1);
      expect(show.children[0].ref.id, '55770');
      expect(show.children[1].ref.season, 2);
      expect(show.children[1].ref.id, '118335');

      final episodes = await plugin.lookup(
        MetadataRequest(
          action: MetadataAction.children,
          kind: MediaKind.season,
          ref: show.children[1].ref,
          language: 'zh-CN',
        ),
        ctx,
      );
      final ep = episodes.records.single;
      expect(ep.ref.episode, 1);
      expect(ep.fields['absoluteEpisode'], 26);
      expect(ep.title, '兽之巨人');
      expect(ep.fields['overview'], '兽之巨人现身墙壁之内。');
      expect(ep.fields['runtime'], 24);
    });
  });

  group('MetadataQueueRunner Bangumi integration', () {
    late LibraryService library;
    late _OfflineSources sources;

    setUp(() {
      library = LibraryService(
        sqlite3.openInMemory(),
        watchExternalChanges: false,
      );
      sources = _OfflineSources();
    });

    tearDown(() {
      library.close();
    });

    BangumiMetadataPlugin fakeBangumi() => BangumiMetadataPlugin((
      method,
      path, {
      query = const {},
      body,
    }) async {
      if (method == 'POST' && path == '/v0/search/subjects') {
        final kw = (body as Map)['keyword'] as String;
        if (kw.contains('重名番')) {
          return {
            'total': 2,
            'data': [
              {'id': 101, 'type': 2, 'name': '重名番', 'name_cn': '重名番', 'date': '2024-01-01', 'rating': {'score': 7.5, 'total': 100}},
              {'id': 102, 'type': 2, 'name': '重名番', 'name_cn': '重名番', 'date': '2024-04-01', 'rating': {'score': 7.4, 'total': 95}},
            ],
          };
        }
        return {
          'total': 1,
          'data': [
            {
              'id': 55770,
              'type': 2,
              'name': '進撃の巨人',
              'name_cn': '进击的巨人',
              'date': '2013-04-06',
              'summary': '高墙内的人类。',
              'rating': {'score': 8.2, 'total': 20000},
            },
          ],
        };
      }
      if (path == '/v0/subjects/55770') {
        return {
          'id': 55770,
          'type': 2,
          'name': '進撃の巨人',
          'name_cn': '进击的巨人',
          'date': '2013-04-06',
          'summary': '高墙内的人类。',
          'infobox': [
            {
              'key': '别名',
              'value': [
                {'v': 'Attack on Titan'},
                {'v': 'Shingeki no Kyojin'},
              ],
            },
          ],
        };
      }
      if (path == '/v0/subjects/55770/subjects') {
        return [
          {
            'id': 118335,
            'type': 2,
            'name': '進撃の巨人 Season 2',
            'name_cn': '进击的巨人 第二季',
            'relation': '续集',
          },
        ];
      }
      if (path == '/v0/subjects/118335') {
        return {
          'id': 118335,
          'type': 2,
          'name': '進撃の巨人 Season 2',
          'name_cn': '进击的巨人 第二季',
          'date': '2017-04-01',
        };
      }
      if (path == '/v0/subjects/118335/subjects' ||
          path.endsWith('/persons') ||
          path.endsWith('/characters')) {
        return <dynamic>[];
      }
      if (path == '/v0/episodes' && query['subject_id'] == '118335') {
        return {
          'total': 1,
          'data': [
            {
              'id': 709766,
              'subject_id': 118335,
              'ep': 1,
              'sort': 26,
              'name': '獣の巨人',
              'name_cn': '兽之巨人',
              'airdate': '2017-04-01',
              'desc': '脚本：小林靖子\n\n兽之巨人登场。',
            },
          ],
        };
      }
      if (path == '/v0/episodes/709766') {
        return {
          'id': 709766,
          'subject_id': 118335,
          'ep': 1,
          'sort': 26,
          'name': '獣の巨人',
          'name_cn': '兽之巨人',
          'airdate': '2017-04-01',
          'desc': '脚本：小林靖子\n\n兽之巨人登场。',
        };
      }
      throw PluginException('notFound', 'not found: $path');
    });

    test('falls back to Bangumi when TMDB has no match and matches season + absolute episode while preserving locked fields', () async {
      final media = library.register(
        const SourceEntry(
          ResourceRef('@local', '/anime/进击的巨人.S02E26.mkv'),
          '进击的巨人.S02E26.mkv',
          isFolder: false,
        ),
      );
      library.db.execute('INSERT OR IGNORE INTO memberships VALUES (?,0)', [media]);
      // Lock title manually before scraping.
      library.metadata.overrideField(
        media,
        'title',
        '手动锁定标题',
        expectedRevision: library.metadata.revision(media),
      );

      final tmdb = TmdbMetadataPlugin((path, query) async {
        if (path == '/configuration') {
          return {'images': {'secure_base_url': 'https://image.tmdb.org/t/p/', 'poster_sizes': ['w500']}};
        }
        return {'results': <dynamic>[], 'total_pages': 1};
      });
      final registry = MetadataRegistry()
        ..register('tmdb', tmdb)
        ..register('bangumi', fakeBangumi());

      final worker = MetadataQueueRunner(
        library,
        sources,
        registry: registry,
        artwork: _StubArtwork(sources),
      );
      addTearDown(worker.dispose);

      await worker.reconcile();
      await worker.runBatch();

      expect(worker.queue.item(media)!['state'], 'completed');
      final ref = library.metadata.association(media)!;
      expect(ref.provider, 'bangumi');
      expect(ref.kind, MediaKind.episode);
      expect(ref.id, '709766');
      expect(ref.season, 2);
      expect(ref.episode, 1);
      expect(ref.seriesId, '55770');

      // Locked title is preserved; unlocked fields come from Bangumi.
      final fields = library.metadata.fields(media);
      expect(fields['title'], '手动锁定标题');
      expect(fields['overview'], '兽之巨人登场。');

      // Refresh also keeps locked fields intact.
      final refreshRegistry = MetadataRegistry()
        ..register('bangumi', fakeBangumi());
      final service = MetadataService(
        library,
        sources,
        registry: refreshRegistry,
      );
      addTearDown(service.dispose);
      await service.refresh(media);
      expect(library.metadata.fields(media)['title'], '手动锁定标题');
    });

    test('keeps TMDB match when TMDB succeeds (no regression)', () async {
      final media = library.register(
        const SourceEntry(
          ResourceRef('@local', '/anime/进击的巨人.2013.mkv'),
          '进击的巨人.2013.mkv',
          isFolder: false,
        ),
      );
      library.db.execute('INSERT OR IGNORE INTO memberships VALUES (?,0)', [media]);

      var bangumiCalled = false;
      final tmdb = TmdbMetadataPlugin((path, query) async {
        if (path == '/configuration') {
          return {'images': {'secure_base_url': 'https://image.tmdb.org/t/p/', 'poster_sizes': ['w500']}};
        }
        if (path == '/search/movie') {
          return {
            'total_pages': 1,
            'results': [
              {
                'id': 9001,
                'title': '进击的巨人',
                'original_title': '進撃の巨人',
                'release_date': '2013-04-06',
              },
            ],
          };
        }
        if (path == '/movie/9001') {
          return {
            'id': 9001,
            'title': '进击的巨人',
            'original_title': '進撃の巨人',
            'release_date': '2013-04-06',
            'overview': 'TMDB 简介',
          };
        }
        throw PluginException('notFound', path);
      });
      final bangumi = BangumiMetadataPlugin((method, path, {query = const {}, body}) async {
        bangumiCalled = true;
        return {'total': 0, 'data': <dynamic>[]};
      });
      final registry = MetadataRegistry()
        ..register('tmdb', tmdb)
        ..register('bangumi', bangumi);

      final worker = MetadataQueueRunner(
        library,
        sources,
        registry: registry,
        artwork: _StubArtwork(sources),
      );
      addTearDown(worker.dispose);

      await worker.reconcile();
      await worker.runBatch();

      expect(worker.queue.item(media)!['state'], 'completed');
      expect(library.metadata.association(media)!.provider, 'tmdb');
      expect(bangumiCalled, isFalse);
    });

    test('matches Bangumi anime by romaji/English alias without year', () async {
      final media = library.register(
        const SourceEntry(
          ResourceRef('@local', '/anime/Shingeki.no.Kyojin.S02E01.mkv'),
          'Shingeki.no.Kyojin.S02E01.mkv',
          isFolder: false,
        ),
      );
      library.db.execute('INSERT OR IGNORE INTO memberships VALUES (?,0)', [media]);

      final registry = MetadataRegistry()..register('bangumi', fakeBangumi());
      final worker = MetadataQueueRunner(
        library,
        sources,
        registry: registry,
        artwork: _StubArtwork(sources),
      );
      addTearDown(worker.dispose);

      await worker.reconcile();
      await worker.runBatch();

      expect(registry.contains('tmdb'), isFalse);
      expect(worker.queue.item(media)!['state'], 'completed');
      final ref = library.metadata.association(media)!;
      expect(ref.provider, 'bangumi');
      expect(ref.id, '709766');
      expect(ref.season, 2);
      expect(ref.episode, 1);
    });

    test('leaves ambiguous Bangumi match in awaitingSelection for user confirmation', () async {
      final media = library.register(
        const SourceEntry(
          ResourceRef('@local', '/anime/重名番.2024.mkv'),
          '重名番.2024.mkv',
          isFolder: false,
        ),
      );
      library.db.execute('INSERT OR IGNORE INTO memberships VALUES (?,0)', [media]);

      final registry = MetadataRegistry()..register('bangumi', fakeBangumi());
      final worker = MetadataQueueRunner(
        library,
        sources,
        registry: registry,
        artwork: _StubArtwork(sources),
      );
      addTearDown(worker.dispose);

      await worker.reconcile();
      await worker.runBatch();

      expect(worker.queue.item(media)!['state'], 'awaitingSelection');
      expect(library.metadata.association(media), isNull);
    });
  });
}
