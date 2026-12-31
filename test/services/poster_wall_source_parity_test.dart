import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/metadata/metadata_service.dart';
import 'package:openplayx/capabilities/metadata/providers/tmdb_metadata_plugin.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/file_sources.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/core/models/country_names.dart';
import 'package:openplayx/presentation/library/controllers/media_detail_controller.dart';
import 'package:openplayx/presentation/library/media_tiles.dart';
import 'package:openplayx/presentation/library/state/detail_summary.dart';
import 'package:smb_connect/smb_connect.dart';
import 'package:sqlite3/sqlite3.dart';

const _smb = SourceConfig(
  id: 'smb-parity',
  kind: SourceKind.smb,
  name: 'SMB',
  address: 'smb://fixture.test/torrents',
);
const _jellyfin = SourceConfig(
  id: 'jf-parity',
  kind: SourceKind.jellyfin,
  name: 'Jellyfin',
  address: 'http://fixture.test',
  userId: 'fixture-user',
);
const _fileName = 'Harbor Lights (2024).1080p.mkv';
const _movieFolder = 'Harbor Lights (2024)';
const _movieFolderPath = '/torrents/$_movieFolder';
const _extraFolder = 'Featurettes';
const _extraFileName = 'Harbor Lights (2024) - Making Of.mkv';
const _extraSize = 55500000;
const _smbDirectoryAttribute = 0x10;
const _fileSize = 123456789;
const _tmdbRef = MetadataRef('tmdb', MediaKind.movie, '101');

SmbFile _smbFile(String path, {int size = 0, bool directory = false}) =>
    SmbFile(
      path,
      path,
      'torrents',
      0,
      0,
      0,
      directory ? _smbDirectoryAttribute : 0,
      size,
      true,
    );

class _SmbFiles implements SmbConnect {
  @override
  Future<SmbFile> file(String path) async {
    expect(
      path,
      anyOf('/torrents', _movieFolderPath, '$_movieFolderPath/$_extraFolder'),
    );
    return _smbFile(path, directory: path != '$_movieFolderPath/$_fileName');
  }

  @override
  Future<List<SmbFile>> listFiles(
    SmbFile folder, [
    String wildcard = '*',
  ]) async {
    switch (folder.path) {
      case '/torrents':
        return [_smbFile(_movieFolderPath, directory: true)];
      case _movieFolderPath:
        return [
          _smbFile('$_movieFolderPath/$_fileName', size: _fileSize),
          _smbFile('$_movieFolderPath/$_extraFolder', directory: true),
        ];
      case '$_movieFolderPath/$_extraFolder':
        return [
          _smbFile(
            '$_movieFolderPath/$_extraFolder/$_extraFileName',
            size: _extraSize,
          ),
        ];
      default:
        throw StateError('Unexpected SMB folder: ${folder.path}');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SmbAccess extends SmbAccess {
  _SmbAccess() : super(_smb, '');

  @override
  Future<T> run<T>(
    Future<T> Function(SmbConnect connection) action, {
    bool quick = false,
  }) => action(_SmbFiles());
}

class _JellyfinCatalog extends SourceHttp {
  _JellyfinCatalog() : super(_jellyfin, 'fixture-token');

  bool hasExtra = true;
  bool failExtras = false;
  int extraRequests = 0;

  @override
  Future<Map<String, dynamic>> json(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    expect(path, 'Users/fixture-user/Items');
    // The live server only returns media sources (file name and size) when
    // the browse query asks for them, so the plugin must request them too.
    expect(query['Fields'], contains('MediaSources'));
    return {
      'Items': [
        {
          'Id': 'movie-fixture',
          'Name': 'Harbor Lights',
          'OriginalTitle': 'Les lumières du port',
          'Type': 'Movie',
          'MediaType': 'Video',
          if (query['Fields']!.contains('SpecialFeatureCount'))
            'SpecialFeatureCount': hasExtra ? 1 : 0,
          'Overview': 'A sailor returns home.',
          'ProductionYear': 2024,
          'PremiereDate': '2024-02-17T00:00:00Z',
          'RunTimeTicks': 61200000000,
          'Genres': ['Drama', 'Adventure'],
          'ProductionLocations': ['United States of America'],
          'OfficialRating': 'PG-13',
          'CommunityRating': 8.2,
          'ProviderIds': {'Tmdb': '101', 'Imdb': 'tt0101010'},
          'ImageTags': {'Primary': 'poster-tag', 'Logo': 'logo-tag'},
          'BackdropImageTags': ['backdrop-tag'],
          'People': [
            {
              'Id': 'actor',
              'Name': 'Avery Lane',
              'Type': 'Actor',
              'Role': 'Sailor',
              'PrimaryImageTag': 'actor-tag',
            },
            {
              'Id': 'director',
              'Name': 'Robin Shore',
              'Type': 'Director',
              'PrimaryImageTag': 'director-tag',
            },
          ],
          'MediaSourceCount': 1,
          'MediaSources': [
            {
              'Id': 'movie-fixture',
              'Path': '/media/torrents/$_fileName',
              'Size': _fileSize,
            },
          ],
        },
      ],
    };
  }

  @override
  Future<List<dynamic>> jsonList(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    expect(path, 'Users/fixture-user/Items/movie-fixture/SpecialFeatures');
    extraRequests++;
    if (failExtras) throw const PluginException('offline', 'offline');
    return [
      {'Id': 'extra-fixture', 'Name': _extraFileName, 'MediaType': 'Video'},
      {'Id': 'folder', 'IsFolder': true, 'MediaType': 'Video'},
      {'Id': 'movie-fixture', 'Type': 'Movie', 'MediaType': 'Video'},
    ];
  }
}

Future<Map<String, dynamic>> _tmdbCatalog(
  String path,
  Map<String, String> query,
) async {
  switch (path) {
    case '/configuration':
      return {
        'images': {
          'secure_base_url': 'https://image.tmdb.org/t/p/',
          for (final type in ['poster', 'backdrop', 'logo', 'profile'])
            '${type}_sizes': ['original'],
        },
      };
    case '/movie/101':
      return {
        'id': 101,
        'title': 'Harbor Lights',
        'original_title': 'Les lumières du port',
        'overview': 'A sailor returns home.',
        'release_date': '2024-02-17',
        'runtime': 102,
        'genres': [
          {'name': 'Drama'},
          {'name': 'Adventure'},
        ],
        'production_countries': [
          {'iso_3166_1': 'US'},
        ],
        'vote_average': 8.2,
        'vote_count': 42,
        'popularity': 16.5,
        'external_ids': {'imdb_id': 'tt0101010'},
        'poster_path': '/poster.jpg',
        'backdrop_path': '/backdrop.jpg',
        'images': {
          'logos': [
            {'file_path': '/logo.png'},
          ],
        },
        'release_dates': {
          'results': [
            {
              'iso_3166_1': 'US',
              'release_dates': [
                {'certification': 'PG-13'},
              ],
            },
          ],
        },
        'credits': {
          'cast': [
            {
              'name': 'Avery Lane',
              'character': 'Sailor',
              'profile_path': '/actor.jpg',
            },
          ],
          'crew': [
            {
              'name': 'Robin Shore',
              'job': 'Director',
              'profile_path': '/director.jpg',
            },
          ],
        },
      };
    default:
      throw StateError('Unexpected TMDB request: $path');
  }
}

class _Sources extends SourceManager {
  _Sources(this.config, this.provider);
  final SourceConfig config;
  final SourceCapability provider;

  @override
  List<SourceConfig> get configs => [config];

  @override
  Future<void> load() async {}

  @override
  Future<void> reload() async {}

  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) =>
      provider.browse(request, CallContext.forInstance(id));
}

Future<Map<String, Object?>> _scan(
  SourceConfig config,
  SourceCapability provider, {
  bool scrape = false,
}) async {
  final library = LibraryService(sqlite3.openInMemory(), startSync: false);
  final sources = _Sources(config, provider);
  addTearDown(library.close);
  addTearDown(sources.dispose);
  final scope = library.addFileSource(config.id);
  await library.scan(scope, sources);

  final id = (await library.queryAsync(topLevel: true)).single['id'] as String;
  if (scrape) {
    final metadata = MetadataService(
      library,
      sources,
      registry: MetadataRegistry()
        ..register('tmdb', TmdbMetadataPlugin(_tmdbCatalog)),
    );
    addTearDown(metadata.dispose);
    final job = await metadata.search(
      id,
      query: 'Harbor Lights',
      providerId: _tmdbRef.id,
    );
    await metadata.confirm(job, _tmdbRef, userConfirmed: false);
  }

  final wall = await library.queryAsync(topLevel: true);
  final row = wall.single;
  final fields =
      jsonDecode(row['metadata_fields'] as String) as Map<String, dynamic>;
  final ref = library.metadata.association(id)!;
  final identities = <String, String>{
    if (ref.provider == 'tmdb') 'tmdb': ref.id,
    for (final record in library.metadata.observations(id))
      for (final external in record.externalIds) external.provider: external.id,
  };
  final cast = (fields['cast'] as List).cast<Map<String, dynamic>>();
  final artwork = <String, Object?>{};
  for (final type in ['poster', 'backdrop', 'logo']) {
    final image = type == 'logo'
        ? ArtworkService.orderedLogos(
            library.metadata.artworkCandidates(id),
            'en',
          ).firstOrNull
        : library.metadata.selectedArtwork(
            id,
            type: type,
            snapshot: row['${type}_artwork'] as String?,
            fromSnapshot: true,
          );
    artwork['artwork.$type.available'] = image != null;
    artwork['artwork.$type.ref'] =
        image?.remote?.toString() ?? image?.source?.id;
  }
  final resources = library.resources(id);
  final detail = MediaDetailController(service: library, media: row);
  addTearDown(detail.dispose);
  return {
    'file.extras': detail.extras.map((item) => item.title).toList(),
    for (final field in fields.entries)
      if (field.key != 'cast') 'metadata.${field.key}': field.value,
    'metadata.cast': [
      for (final person in cast)
        {'name': person['name'], 'role': person['role']},
    ],
    'metadata.castProfiles': [for (final person in cast) person['profile']],
    'identity.external': identities,
    'identity.selectedProvider': ref.provider,
    'wall.cards': wall.length,
    'wall.movieFilter': (await library.queryAsync(
      topLevel: true,
      contentType: 'movie',
    )).length,
    'wall.title': row['title'],
    'wall.ratingBadge': MediaTileInfo.rating(fields),
    ...artwork,
    'file.versions': resources.length,
    'file.sizeBytes': resources.single['size'],
    'file.displayName': resources.single['name'],
    'detail.versionQuality': DetailSummary.qualityOf(
      resources.single['name'] as String,
    ),
    'detail.countries.zh-Hans': [
      for (final country in (fields['countries'] as List).cast<String>())
        countryName(country, 'zh-Hans'),
    ],
  };
}

void main() {
  group('poster wall parity for a single movie after metadata is ready', () {
    test('compare every projected field for the same SMB and Jellyfin file', () async {
      final smb = SmbPlugin.withAccess(_smb, _SmbAccess());
      final jellyfin = JellyfinPlugin(_jellyfin, _JellyfinCatalog());
      addTearDown(smb.dispose);
      addTearDown(jellyfin.dispose);
      final file = await _scan(_smb, smb, scrape: true);
      final server = await _scan(_jellyfin, jellyfin);

      final allKeys = {...file.keys, ...server.keys}.toList()..sort();
      final differences = <String, List<Object?>>{};
      for (final field in allKeys) {
        final left = file.containsKey(field) ? file[field] : '<absent>';
        final right = server.containsKey(field) ? server[field] : '<absent>';
        if (!equals(left).matches(right, {})) {
          differences[field] = [left, right];
        }
        debugPrintSynchronously(
          jsonEncode({'field': field, 'smb': left, 'jellyfin': right}),
        );
      }

      final expectedShared = {
        'artwork.backdrop.available': true,
        'artwork.logo.available': true,
        'artwork.poster.available': true,
        'detail.countries.zh-Hans': ['美国'],
        'detail.versionQuality': '1080p',
        'file.extras': [_extraFileName],
        'file.versions': 1,
        'file.sizeBytes': _fileSize,
        'file.displayName': _fileName,
        'identity.external': {'tmdb': '101', 'imdb': 'tt0101010'},
        'metadata.airDate': '2024-02-17',
        'metadata.cast': [
          {'name': 'Avery Lane', 'role': 'Sailor'},
        ],
        'metadata.certification': 'PG-13',
        'metadata.countries': ['US'],
        'metadata.directors': ['Robin Shore'],
        'metadata.genres': ['Drama', 'Adventure'],
        'metadata.kind': 'movie',
        'metadata.originalTitle': 'Les lumières du port',
        'metadata.overview': 'A sailor returns home.',
        'metadata.runtime': 102,
        'metadata.title': 'Harbor Lights',
        'metadata.year': 2024,
        'wall.cards': 1,
        'wall.movieFilter': 1,
        'wall.ratingBadge': '8.2',
        'wall.title': 'Harbor Lights',
      };
      expect({
        for (final field in expectedShared.keys) field: file[field],
      }, equals(expectedShared));

      // Each pair is [SMB, Jellyfin]. Move repaired fields into expectedShared.
      const knownGaps = <String, List<Object?>>{};
      // Keep source identity and fetchable asset references scoped to their
      // providers. The visible rating is already asserted above.
      final providerValues = {
        'artwork.backdrop.ref': [
          'https://image.tmdb.org/t/p/original/backdrop.jpg',
          'artwork:backdrop:movie-fixture',
        ],
        'artwork.logo.ref': [
          'https://image.tmdb.org/t/p/original/logo.png',
          'artwork:logo:movie-fixture',
        ],
        'artwork.poster.ref': [
          'https://image.tmdb.org/t/p/original/poster.jpg',
          'artwork:poster:movie-fixture',
        ],
        'identity.selectedProvider': ['tmdb', 'server:jf-parity'],
        'metadata.castProfiles': [
          ['https://image.tmdb.org/t/p/original/actor.jpg'],
          ['source-artwork:jf-parity:artwork:poster:actor'],
        ],
        'metadata.directorProfiles': [
          {'Robin Shore': 'https://image.tmdb.org/t/p/original/director.jpg'},
          {'Robin Shore': 'source-artwork:jf-parity:artwork:poster:director'},
        ],
        'metadata.popularity': [16.5, '<absent>'],
        'metadata.ratings': [
          {
            'tmdb': {'value': 8.2, 'max': 10, 'votes': 42},
          },
          {
            'server': {'value': 8.2, 'max': 10},
          },
        ],
      };
      expect(
        allKeys,
        unorderedEquals([
          ...expectedShared.keys,
          ...knownGaps.keys,
          ...providerValues.keys,
        ]),
      );
      expect(differences, equals({...knownGaps, ...providerValues}));
    });
  });

  test('Jellyfin refreshes movie extras through the library scan', () async {
    final catalog = _JellyfinCatalog();
    final jellyfin = JellyfinPlugin(_jellyfin, catalog);
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    final sources = _Sources(_jellyfin, jellyfin);
    addTearDown(jellyfin.dispose);
    addTearDown(library.close);
    addTearDown(sources.dispose);
    final browsing = await sources.browse(_jellyfin.id, const BrowseRequest());
    expect(browsing.entries.single.relatedScanNodes, isEmpty);
    expect(catalog.extraRequests, 0);

    final scope = library.addFileSource(_jellyfin.id);
    await library.scan(scope, sources);
    final movie = (await library.queryAsync(topLevel: true)).single;
    final detail = MediaDetailController(service: library, media: movie);
    addTearDown(detail.dispose);
    final extra = detail.extras.single;
    expect(detail.versions(extra.id).single.ref.id, 'extra-fixture');
    expect(catalog.extraRequests, 1);

    catalog.failExtras = true;
    await expectLater(
      library.scan(scope, sources),
      throwsA(isA<PluginException>()),
    );
    expect(detail.extras.single.id, extra.id);

    catalog.failExtras = false;
    await library.scan(scope, sources);
    expect(detail.extras.single.id, extra.id);
    expect(catalog.extraRequests, 3);

    catalog.hasExtra = false;
    await library.scan(scope, sources);
    expect(detail.extras, isEmpty);
    expect(catalog.extraRequests, 3);
    expect(
      (await library.queryAsync(topLevel: true)).single['id'],
      movie['id'],
    );
  });

  group('metadata parity edge cases', () {
    test('cast items with empty or null role omit role key and trim names on both TMDB and Jellyfin', () async {
      final tmdb = TmdbMetadataPlugin((path, query) async {
        if (path == '/configuration') {
          return _tmdbCatalog(path, query);
        }
        expect(path, '/movie/202');
        return {
          'id': 202,
          'title': 'Cast Parity',
          'credits': {
            'cast': [
              {'name': '  Avery Lane  ', 'character': '  Sailor  '},
              {'name': 'Jordan Lee', 'character': ''},
              {'name': 'Sam Rivera', 'character': '   '},
              {'name': 'Taylor Kim', 'character': null},
            ],
            'crew': [
              {'name': '  Robin Shore  ', 'job': 'Director'},
            ],
          },
        };
      });
      final tmdbRecord = (await tmdb.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('tmdb', MediaKind.movie, '202'),
        ),
        CallContext.forInstance('tmdb'),
      )).records.single;

      final jfHttp = _EdgeCaseJellyfinHttp({
        'Id': 'jf-202',
        'Name': 'Cast Parity',
        'Type': 'Movie',
        'People': [
          {'Name': '  Avery Lane  ', 'Type': 'Actor', 'Role': '  Sailor  '},
          {'Name': 'Jordan Lee', 'Type': 'Actor', 'Role': ''},
          {'Name': 'Sam Rivera', 'Type': 'Actor', 'Role': '   '},
          {'Name': 'Taylor Kim', 'Type': 'Actor', 'Role': null},
          {'Name': '  Robin Shore  ', 'Type': 'Director'},
        ],
      });
      final jf = JellyfinPlugin(_jellyfin, jfHttp);
      addTearDown(jf.dispose);
      final jfRecord = (await jf.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('server:jf-parity', MediaKind.movie, 'jf-202'),
        ),
        CallContext.forInstance(_jellyfin.id),
      )).records.single;

      const expectedCast = [
        {'name': 'Avery Lane', 'role': 'Sailor'},
        {'name': 'Jordan Lee'},
        {'name': 'Sam Rivera'},
        {'name': 'Taylor Kim'},
      ];
      expect(tmdbRecord.fields['cast'], expectedCast);
      expect(jfRecord.fields['cast'], expectedCast);
      expect(tmdbRecord.fields['directors'], ['Robin Shore']);
      expect(jfRecord.fields['directors'], ['Robin Shore']);
    });

    test('empty overview, originalTitle, genres, cast, and directors are omitted symmetrically', () async {
      final tmdb = TmdbMetadataPlugin((path, query) async {
        if (path == '/configuration') {
          return _tmdbCatalog(path, query);
        }
        expect(path, '/movie/203');
        return {
          'id': 203,
          'title': 'Sparse Movie',
          'original_title': '',
          'overview': '',
          'genres': const <Map<String, Object?>>[],
          'credits': {
            'cast': const <Map<String, Object?>>[],
            'crew': const <Map<String, Object?>>[],
          },
        };
      });
      final tmdbRecord = (await tmdb.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('tmdb', MediaKind.movie, '203'),
        ),
        CallContext.forInstance('tmdb'),
      )).records.single;

      final jfHttp = _EdgeCaseJellyfinHttp({
        'Id': 'jf-203',
        'Name': 'Sparse Movie',
        'Type': 'Movie',
        'OriginalTitle': '   ',
        'Overview': '',
        'Genres': const <String>[],
        'People': const <Map<String, Object?>>[],
      });
      final jf = JellyfinPlugin(_jellyfin, jfHttp);
      addTearDown(jf.dispose);
      final jfRecord = (await jf.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.movie,
          ref: MetadataRef('server:jf-parity', MediaKind.movie, 'jf-203'),
        ),
        CallContext.forInstance(_jellyfin.id),
      )).records.single;

      for (final field in [
        'overview',
        'originalTitle',
        'genres',
        'cast',
        'directors',
      ]) {
        expect(tmdbRecord.fields.containsKey(field), isFalse, reason: field);
        expect(jfRecord.fields.containsKey(field), isFalse, reason: field);
      }
    });

    test('Jellyfin Episode maps Primary image tag to thumbnail and resolves attachment URL', () async {
      final jfHttp = _EdgeCaseJellyfinHttp({
        'Id': 'ep-101',
        'Name': 'Pilot',
        'Type': 'Episode',
        'ParentIndexNumber': 1,
        'IndexNumber': 1,
        'ImageTags': {'Primary': 'ep-thumb-tag'},
      });
      final jf = JellyfinPlugin(_jellyfin, jfHttp);
      addTearDown(jf.dispose);

      final record = (await jf.lookup(
        MetadataRequest(
          action: MetadataAction.details,
          kind: MediaKind.episode,
          ref: MetadataRef('server:jf-parity', MediaKind.episode, 'ep-101'),
        ),
        CallContext.forInstance(_jellyfin.id),
      )).records.single;

      expect(record.artwork.map((a) => a.type).toList(), ['thumbnail']);
      final thumb = record.artwork.single;
      expect(thumb.source?.id, 'artwork:thumbnail:ep-101');

      final bytes = await jf.readAttachment(
        thumb.source!,
        CallContext.forInstance(_jellyfin.id),
        maxBytes: 1024 * 1024,
      );
      expect(bytes, [1, 2, 3]);
      expect(jfHttp.lastAttachmentPath, 'Items/ep-101/Images/Primary/0');
      expect(jfHttp.lastAttachmentQuery, {'MaxWidth': '780', 'Quality': '85'});
    });

    test('Jellyfin RunTimeTicks rounds to nearest minute', () async {
      Future<Object?> runtimeFor(int ticks) async {
        final jfHttp = _EdgeCaseJellyfinHttp({
          'Id': 'jf-rt',
          'Name': 'Runtime Test',
          'Type': 'Movie',
          'RunTimeTicks': ticks,
        });
        final jf = JellyfinPlugin(_jellyfin, jfHttp);
        addTearDown(jf.dispose);
        final record = (await jf.lookup(
          MetadataRequest(
            action: MetadataAction.details,
            kind: MediaKind.movie,
            ref: MetadataRef('server:jf-parity', MediaKind.movie, 'jf-rt'),
          ),
          CallContext.forInstance(_jellyfin.id),
        )).records.single;
        return record.fields['runtime'];
      }

      // 102.5 min -> rounds up to 103 (previously truncated to 102)
      expect(await runtimeFor(61500000000), 103);
      // 102 min 29.9s -> rounds down to 102
      expect(await runtimeFor(61499999999), 102);
      // < 1 min -> omitted
      expect(await runtimeFor(599999999), isNull);
    });
  });
}

class _EdgeCaseJellyfinHttp extends SourceHttp {
  _EdgeCaseJellyfinHttp(this.item) : super(_jellyfin, 'fixture-token');

  final Map<String, dynamic> item;
  String? lastAttachmentPath;
  Map<String, String>? lastAttachmentQuery;

  @override
  Future<Map<String, dynamic>> json(
    String path, [
    Map<String, String> query = const {},
  ]) async => item;

  @override
  Future<List<int>> attachment(
    String path, {
    required int maxBytes,
    Map<String, String> query = const {},
    bool subtitle = false,
    Future<void>? cancelled,
  }) async {
    lastAttachmentPath = path;
    lastAttachmentQuery = query;
    return [1, 2, 3];
  }
}
