import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/models/media_score.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'Jellyfin/Emby lookup maps ratings, runtime, airDate, countries, cast, and directors',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'Id': 'jf-101',
            'Name': 'Inception',
            'OriginalTitle': 'Inception',
            'Type': 'Movie',
            'Overview': 'Dream heist.',
            'ProductionYear': 2010,
            'PremiereDate': '2010-07-16T00:00:00.0000000Z',
            'RunTimeTicks': 88800000000, // 148 min
            'OfficialRating': 'PG-13',
            'CommunityRating': 8.4,
            'Genres': ['Sci-Fi', 'Thriller'],
            'ProductionLocations': ['US', 'GB'],
            'ProviderIds': {'Tmdb': '27205', 'Imdb': 'tt1375666'},
            'ImageTags': {'Primary': 'tag1', 'Logo': 'logo1'},
            'BackdropImageTags': ['bg1'],
            'People': [
              {
                'Id': 'p-dir-1',
                'Name': 'Christopher Nolan',
                'Type': 'Director',
                'PrimaryImageTag': 'img-dir-1',
              },
              {
                'Id': 'p-act-1',
                'Name': 'Leonardo DiCaprio',
                'Type': 'Actor',
                'Role': 'Dom Cobb',
                'PrimaryImageTag': 'img-act-1',
              },
              {
                'Name': 'Joseph Gordon-Levitt',
                'Type': 'Actor',
                'Role': 'Arthur',
              },
            ],
          }),
        );
        await req.response.close();
      });

      final config = SourceConfig(
        id: 'jf-meta',
        kind: SourceKind.jellyfin,
        name: 'JF Meta',
        address: 'http://127.0.0.1:${server.port}',
        userId: 'u1',
      );
      final plugin = JellyfinPlugin(config, SourceHttp(config, 'tok'));
      addTearDown(plugin.dispose);

      final res = await plugin.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('server:jf-meta', MediaKind.movie, 'jf-101'),
        ),
        CallContext.forInstance('jf-meta'),
      );
      final record = res.records.single;
      expect(record.fields['title'], 'Inception');
      expect(record.fields['overview'], 'Dream heist.');
      expect(record.fields['airDate'], '2010-07-16');
      expect(record.fields['runtime'], 148);
      expect(record.fields['countries'], ['US', 'GB']);
      expect(record.fields['directors'], ['Christopher Nolan']);
      expect(record.fields['directorProfiles'], {
        'Christopher Nolan': 'source-artwork:jf-meta:artwork:poster:p-dir-1',
      });
      expect(record.fields['cast'], [
        {
          'name': 'Leonardo DiCaprio',
          'role': 'Dom Cobb',
          'profile': 'source-artwork:jf-meta:artwork:poster:p-act-1',
        },
        {'name': 'Joseph Gordon-Levitt', 'role': 'Arthur'},
      ]);
      expect(MediaScore.of(record.fields['ratings']), 8.4);
      expect(
        record.externalIds.any((e) => e.provider == 'tmdb' && e.id == '27205'),
        isTrue,
      );
      expect(record.artwork.map((a) => a.type), contains('logo'));
    },
  );

  test(
    'Plex lookup maps genres, ratings, runtime, airDate, countries, cast, directors, and collection',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'MediaContainer': {
              'Metadata': [
                {
                  'ratingKey': '55',
                  'type': 'movie',
                  'title': 'Dune',
                  'originalTitle': 'Dune: Part One',
                  'summary': 'Desert planet.',
                  'year': 2021,
                  'originallyAvailableAt': '2021-10-22',
                  'duration': 9300000, // 155 min
                  'contentRating': 'PG-13',
                  'audienceRating': 8.1,
                  'thumb': '/library/metadata/55/thumb',
                  'art': '/library/metadata/55/art',
                  'Genre': [
                    {'tag': 'Sci-Fi'},
                    {'tag': 'Adventure'},
                  ],
                  'Country': [
                    {'tag': 'US'},
                  ],
                  'Director': [
                    {'tag': 'Denis Villeneuve'},
                  ],
                  'Role': [
                    {'tag': 'Timothée Chalamet', 'role': 'Paul Atreides'},
                  ],
                  'Collection': [
                    {'id': 7, 'tag': 'Dune Collection'},
                  ],
                  'Guid': [
                    {'id': 'tmdb://438631'},
                    {'id': 'imdb://tt1160419'},
                  ],
                },
              ],
            },
          }),
        );
        await req.response.close();
      });

      final config = SourceConfig(
        id: 'plex-meta',
        kind: SourceKind.plex,
        name: 'Plex Meta',
        address: 'http://127.0.0.1:${server.port}',
      );
      final plugin = PlexPlugin(config, SourceHttp(config, 'tok'));
      addTearDown(plugin.dispose);

      final res = await plugin.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('server:plex-meta', MediaKind.movie, '55'),
        ),
        CallContext.forInstance('plex-meta'),
      );
      final record = res.records.single;
      expect(record.fields['title'], 'Dune');
      expect(record.fields['genres'], ['Sci-Fi', 'Adventure']);
      expect(record.fields['airDate'], '2021-10-22');
      expect(record.fields['runtime'], 155);
      expect(record.fields['countries'], ['US']);
      expect(record.fields['directors'], ['Denis Villeneuve']);
      expect(record.fields['cast'], [
        {'name': 'Timothée Chalamet', 'role': 'Paul Atreides'},
      ]);
      expect(record.fields['collection'], {
        'id': '7',
        'name': 'Dune Collection',
      });
      expect(MediaScore.of(record.fields['ratings']), 8.1);
      expect(
        record.externalIds.any((e) => e.provider == 'tmdb' && e.id == '438631'),
        isTrue,
      );
    },
  );

  test(
    'TMDB enrichment tagged with server ref merges missing cast and ratings without overwriting server title/overview',
    () {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final repo = library.metadata;
      final mediaId = library.register(
        const SourceEntry(
          ResourceRef('jf1', 'item-1'),
          '极速车王',
          isFolder: false,
        ),
      );

      const serverRef = MetadataRef('server:jf1', MediaKind.movie, 'item-1');
      final serverRecord = MetadataRecord(
        ref: serverRef,
        fields: const {
          'title': '极速车王',
          'overview': '服务端中文简介',
          'genres': ['剧情', '历史'],
        },
        externalIds: const [MetadataRef('tmdb', MediaKind.movie, '359724')],
      );
      repo.apply(
        mediaId,
        serverRecord,
        sourceKey: 'server:jf1',
        authority: 300,
        expectedRevision: repo.revision(mediaId),
        operationId: 'op-server',
        select: true,
      );

      final tmdbEnrichment = MetadataRecord(
        ref: const MetadataRef('tmdb', MediaKind.movie, '359724'),
        fields: const {
          'title': 'Ford v Ferrari',
          'overview': 'TMDB overview',
          'directors': ['James Mangold'],
          'cast': [
            {'name': 'Matt Damon', 'role': 'Carroll Shelby'},
            {'name': 'Christian Bale', 'role': 'Ken Miles'},
          ],
          'ratings': {
            'tmdb': {'value': 8.0, 'max': 10},
          },
        },
        externalIds: const [serverRef],
      );
      repo.apply(
        mediaId,
        tmdbEnrichment,
        sourceKey: 'tmdb',
        authority: 100,
        expectedRevision: repo.revision(mediaId),
        operationId: 'op-tmdb',
        select: false,
      );

      final projected = repo.fields(mediaId);
      // Server authority (300) wins for existing fields.
      expect(projected['title'], '极速车王');
      expect(projected['overview'], '服务端中文简介');
      // TMDB enrichment (100) fills missing cast, directors, and ratings.
      expect(projected['directors'], ['James Mangold']);
      expect((projected['cast'] as List).length, 2);
      expect(MediaScore.of(projected['ratings']), 8.0);
    },
  );
}
