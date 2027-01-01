import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:sqlite3/sqlite3.dart';

/// A media server behind the source manager, as the player uses it.
class _Server {
  _Server(this.manager);
  final SourceManager manager;
  late SourceConfig config;
  final calls = <(String, String, Map<String, String>, Object?)>[];

  /// Answers by path; a number is an error status.
  final answers = <String, Object?>{};

  static Future<_Server> start(SourceKind kind) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final configuration = SourceConfigurationService(sqlite3.openInMemory());
    final manager = SourceManager(configuration: configuration);
    final server = _Server(manager);
    http.listen((r) async {
      final body = await utf8.decoder.bind(r).join();
      final json = body.isEmpty ? null : jsonDecode(body) as Object?;
      final known = server.answers[r.uri.path];
      if (known is List<int>) {
        final range = RegExp(r'bytes=(\d+)-(\d*)')
            .firstMatch(r.headers.value('range') ?? '');
        final start = int.parse(range?.group(1) ?? '0');
        final end = (int.tryParse(range?.group(2) ?? '') ?? known.length - 1)
            .clamp(0, known.length - 1);
        r.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes $start-$end/${known.length}')
          ..headers.set('etag', '"v1"')
          ..add(known.sublist(start, end + 1));
      } else {
        server.calls.add((r.method, r.uri.path, r.uri.queryParameters, json));
        if (known is int) r.response.statusCode = known;
        r.response.headers.contentType = ContentType.json;
        r.response.write(
          known is String ? known : jsonEncode(known is Map ? known : const {}),
        );
      }
      await r.response.close();
    });
    addTearDown(() async {
      await manager.dispose();
      configuration.close();
      await http.close(force: true);
    });
    server.config = SourceConfig(
      id: 'server',
      kind: kind,
      name: 'Test',
      address: 'http://127.0.0.1:${http.port}',
      userId: 'user',
    );
    await manager.save(server.config, 'secret');
    server.calls.clear();
    return server;
  }

  Future<PlayableStream> open(String id) =>
      manager.resolve(ResourceRef('server', id));

  List<String> get paths => [for (final call in calls) call.$2];
}

Map<String, Object?> _plexItem({
  required List<Map<String, Object?>> parts,
  Map<String, Object?> also = const {},
}) => {
  'MediaContainer': {
    'Metadata': [
      {
        'ratingKey': '7',
        'type': 'movie',
        'duration': 100000,
        'Media': [
          {'Part': parts},
        ],
        ...also,
      },
    ],
  },
};

const _minute = Duration(minutes: 1), _hour = Duration(hours: 1);
Matcher _fails(String code, {String? message, bool? retryable}) => throwsA(
  isA<PluginException>()
      .having((e) => e.code, 'code', code)
      .having((e) => e.message, 'message', message ?? anything)
      .having((e) => e.retryable, 'retryable', retryable ?? anything),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  for (final kind in [SourceKind.jellyfin, SourceKind.emby]) {
    group(kind.name, () {
      late _Server server;
      setUp(() async {
        server = await _Server.start(kind);
        server.answers['/Users/user/Items/m'] = {
          'Id': 'm',
          'Type': 'Movie',
          'MediaType': 'Video',
          'RunTimeTicks': 36000000000,
          'UserData': {
            'PlaybackPositionTicks': 6000000000,
            'Played': false,
            'LastPlayedDate': '2026-12-01T10:00:00.0000000Z',
          },
          'MediaSources': [
            {'Id': 'm', 'Container': 'mkv'},
          ],
        };
        server.answers['/Items/m/PlaybackInfo'] = {
          'PlaySessionId': 'ps',
          'MediaSources': [
            {'Id': 'm', 'Container': 'mkv', 'SupportsDirectPlay': true},
          ],
        };
      });

      test('the server learns the position and tells its own', () async {
        final stream = await server.open('m');
        expect(stream.watchState?.position, _minute * 10);
        expect(stream.watchState?.duration, _hour);
        expect(stream.watchState?.played, isFalse);
        expect(stream.watchState?.at, DateTime.utc(2026, 12, 1, 10));
        await stream.report(_minute * 11, _hour);
        await stream.release();
        final reports = server.calls.where((c) => c.$2.contains('Playing'));
        expect(reports.map((c) => c.$2.split('/').last), [
          'Playing',
          'Progress',
          'Stopped',
        ]);
        expect(reports.map((c) => (c.$4! as Map)['PositionTicks']).toSet(), {
          6600000000,
        });
      });

      test('a scan learns when the viewer watched', () async {
        // Emby leaves the date out of a list that does not ask for it.
        final item = server.answers['/Users/user/Items/m']! as Map;
        server.answers['/Users/user/Items'] = {
          'Items': [item],
        };
        Future<List<String>> asked({required bool scan}) async {
          server.calls.clear();
          await server.manager.browse(
            'server',
            BrowseRequest(
              node: const ResourceRef('server', 'folder'),
              forLibraryScan: scan,
            ),
          );
          return server.calls
              .singleWhere((c) => c.$3['ParentId'] == 'folder')
              .$3['Fields']!
              .split(',');
        }

        const date = 'UserDataLastPlayedDate';
        expect(
          await asked(scan: true),
          kind == SourceKind.emby ? contains(date) : isNot(contains(date)),
        );
        expect(await asked(scan: false), isNot(contains(date)));
      });

      test('a look without a report changes nothing on the server', () async {
        await (await server.open('m')).release();
        expect(server.paths.where((p) => p.contains('Playing')), isEmpty);
      });

      test('marking reaches every item once', () async {
        await server.manager.setWatched(const [
          ResourceRef('server', 'version:m:a'),
          ResourceRef('server', 'version:m:b'),
          ResourceRef('server', 'n'),
          ResourceRef('gone', 'x'),
        ], true);
        await server.manager.setWatched(const [
          ResourceRef('server', 'm'),
        ], false);
        expect(server.calls.map((c) => (c.$1, c.$2)), [
          ('POST', '/Users/user/PlayedItems/m'),
          ('POST', '/Users/user/PlayedItems/n'),
          ('DELETE', '/Users/user/PlayedItems/m'),
        ]);
        server.answers['/Users/user/PlayedItems/m'] = 500;
        await server.manager.setWatched(const [
          ResourceRef('server', 'm'),
        ], true);
      });

      test('errors carry the common codes', () async {
        server.answers['/Users/user/Items/m'] = 404;
        await expectLater(
          server.open('m'),
          _fails('notFound', message: appStrings.errFileNotFound),
        );
        for (final status in [429, 503]) {
          server.answers['/Users/user/Items/m'] = status;
          await expectLater(
            server.open('m'),
            _fails('rateLimited', retryable: true),
          );
        }
        server.answers['/Users/user/Items/m'] = 500;
        await expectLater(server.open('m'), _fails('networkUnavailable'));
      });
    });
  }

  group('plex', () {
    late _Server server;
    const item = '/library/metadata/7';
    setUp(() async => server = await _Server.start(SourceKind.plex));

    test('the server learns the position and tells its own', () async {
      server.answers[item] = _plexItem(
        parts: [
          {'key': '/library/parts/1/1/a.mkv'},
        ],
        also: {'viewOffset': 30000, 'viewCount': 1, 'lastViewedAt': 1700000000},
      );
      final stream = await server.open(item);
      expect(stream.watchState?.position, const Duration(seconds: 30));
      expect(stream.watchState?.played, isTrue);
      expect(stream.watchState?.completed, isFalse);
      expect(
        stream.watchState?.at,
        DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      await stream.report(
        const Duration(seconds: 40),
        const Duration(seconds: 100),
      );
      await stream.release();
      final timeline = server.calls.where((c) => c.$2 == '/:/timeline');
      expect(timeline.map((c) => (c.$3['state'], c.$3['time'])), [
        ('playing', '40000'),
        ('stopped', '40000'),
      ]);
    });

    test('marking reaches every item once', () async {
      const refs = [
        ResourceRef('server', 'part:7:0:0:/library/parts/1/1/a.mkv'),
        ResourceRef('server', 'part:7:1:0:/library/parts/2/1/b.mkv'),
        ResourceRef('server', '/library/metadata/8'),
      ];
      await server.manager.setWatched(refs, true);
      await server.manager.setWatched([refs.last], false);
      expect(server.calls.map((c) => (c.$2, c.$3['key'])), [
        ('/:/scrobble', '7'),
        ('/:/scrobble', '8'),
        ('/:/unscrobble', '8'),
      ]);
    });

    test('a version knows its size and its place in the movie', () async {
      final bytes = List.generate(4096, (i) => i % 251);
      server.answers['/library/parts/2/1/b.mkv'] = bytes;
      server.answers[item] = _plexItem(
        parts: [
          {'id': 1, 'key': '/library/parts/1/1/a.mkv', 'duration': 60000},
          {
            'id': 2,
            'key': '/library/parts/2/1/b.mkv',
            'duration': 40000,
            'size': bytes.length,
          },
        ],
        also: {'viewOffset': 70000},
      );
      // Listed at another place since.
      final stream = await server.open('part:7:3:0:/library/parts/2/1/b.mkv');
      final client = HttpClient();
      final response = await (await client.getUrl(stream.uri)).close();
      expect(response.contentLength, bytes.length);
      expect(await response.expand((b) => b).toList(), bytes);
      client.close(force: true);

      // Plex counts through both files of the movie.
      expect(stream.watchState?.position, const Duration(seconds: 10));
      await stream.report(
        const Duration(seconds: 20),
        const Duration(seconds: 40),
      );
      expect(server.calls.last.$3['time'], '80000');
      expect(server.calls.last.$3['duration'], '100000');
      await stream.release();

      final first = await server.open('part:7:0:0:/library/parts/1/1/a.mkv');
      expect(first.watchState, isNull);
      await first.report(_minute, _minute, completed: true);
      expect(server.paths, isNot(contains('/:/scrobble')));
      await first.release();
    });

    test('a version is cached and read ahead like a single file', () async {
      server.answers[item] = _plexItem(
        parts: [
          {'id': 1, 'key': '/library/parts/1/1/a.mkv', 'size': 4096},
        ],
      );
      final folder = await Directory.systemTemp.createTemp('opx-plex-cache-');
      final pool = VideoCachePool(directory: () async => folder);
      final plugin = PlexPlugin(
        server.config,
        SourceHttp(server.config, 'secret', cachePool: pool),
      );
      addTearDown(() async {
        await plugin.dispose();
        await pool.close();
        if (await folder.exists()) await folder.delete(recursive: true);
      });
      for (final id in ['part:7:0:0:/library/parts/1/1/a.mkv', item]) {
        final stream = await plugin.resolve(
          ResolveRequest(ResourceRef('server', id)),
          CallContext.forInstance('server'),
        );
        expect(stream.playhead, isNotNull, reason: id);
        await stream.release();
      }
    });

    test('a file that is gone is reported as such', () async {
      final gone = _fails('notFound', message: appStrings.errFileNotFound);
      server.answers[item] = _plexItem(
        parts: [
          {'key': '/library/parts/1/2/a.mkv', 'exists': false},
        ],
      );
      await expectLater(
        server.open('part:7:0:0:/library/parts/1/1/a.mkv'),
        gone,
      );
      await expectLater(
        server.open('part:7:0:0:/library/parts/1/2/a.mkv'),
        gone,
      );
      await expectLater(server.open(item), gone);
    });

    test('a stream that took over is not stopped with the one before', () async {
      server.answers[item] = _plexItem(
        parts: [
          {'key': '/library/parts/1/1/a.mkv'},
        ],
      );
      server.answers['/video/:/transcode/universal/start.m3u8'] =
          '#EXTM3U\n#EXTINF:2.0,\n0.ts\n';
      List<(String?, String?)> told() => [
        for (final call in server.calls)
          if (call.$2 == '/:/timeline') (call.$3['state'], call.$3['time']),
      ];
      final direct = await server.open(item);
      await direct.report(const Duration(seconds: 10), _minute);
      final smaller = await direct.lighter!(720);
      // Plex would end the conversion of the other one as well.
      await direct.release();
      expect(told(), [('playing', '10000')]);
      await smaller.release();
      expect(told(), [('playing', '10000'), ('stopped', '10000')]);

      final again = await server.open(item);
      await again.release();
      expect(told(), hasLength(2), reason: 'nothing was watched');
    });

    test('chapters survive a conversion', () async {
      server.answers[item] = _plexItem(
        parts: [
          {'key': '/library/parts/1/1/a.mkv'},
        ],
        also: {
          'Chapter': [
            {'startTimeOffset': 0, 'tag': 'Opening'},
            {'startTimeOffset': 50000},
          ],
        },
      );
      server.answers['/video/:/transcode/universal/start.m3u8'] =
          '#EXTM3U\n#EXTINF:2.0,\n0.ts\n';
      final direct = await server.open(item);
      expect(server.calls.first.$3['includeChapters'], '1');
      final converted = await direct.lighter!(720);
      for (final stream in [direct, converted]) {
        expect(
          [for (final c in stream.chapters) (c.start.inSeconds, c.name)],
          [(0, 'Opening'), (50, null)],
        );
        await stream.release();
      }
    });
  });
}
