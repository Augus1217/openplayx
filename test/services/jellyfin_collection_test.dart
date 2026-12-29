import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

const _config = SourceConfig(
  id: 'jellyfin',
  kind: SourceKind.jellyfin,
  name: 'Jellyfin',
  address: 'https://jellyfin.example.test',
  userId: 'user',
);

class _CollectionCatalog extends SourceHttp {
  _CollectionCatalog({this.failBoxSetQuery = false})
    : super(_config, 'fixture');

  final bool failBoxSetQuery;
  int boxSetRequests = 0;
  int boxSetChildRequests = 0;

  static const _matrix2 = <String, dynamic>{
    'Id': 'movie-matrix-2',
    'Name': 'The Matrix Reloaded',
    'Type': 'Movie',
    'MediaType': 'Video',
    'ProductionYear': 2003,
    'PremiereDate': '2003-05-15T00:00:00Z',
    'MediaSourceCount': 1,
    'MediaSources': [
      {
        'Id': 'movie-matrix-2',
        'Path': '/movies/The Matrix Reloaded (2003).mkv',
        'Size': 2000,
      },
    ],
  };

  static const _matrix1 = <String, dynamic>{
    'Id': 'movie-matrix-1',
    'Name': 'The Matrix',
    'Type': 'Movie',
    'MediaType': 'Video',
    'ProductionYear': 1999,
    'PremiereDate': '1999-03-31T00:00:00Z',
    'MediaSourceCount': 2,
    'MediaSources': [
      {
        'Id': '4k',
        'Name': 'The Matrix 4K',
        'Path': '/movies/The.Matrix.1999.2160p.mkv',
        'Size': 4000,
      },
      {
        'Id': '1080p',
        'Name': 'The Matrix 1080p',
        'Path': '/movies/The.Matrix.1999.1080p.mkv',
        'Size': 1500,
      },
    ],
  };

  static const _standalone = <String, dynamic>{
    'Id': 'movie-inception',
    'Name': 'Inception',
    'Type': 'Movie',
    'MediaType': 'Video',
    'ProductionYear': 2010,
    'PremiereDate': '2010-07-16T00:00:00Z',
    'MediaSourceCount': 1,
    'MediaSources': [
      {
        'Id': 'movie-inception',
        'Path': '/movies/Inception (2010).mkv',
        'Size': 3000,
      },
    ],
  };

  static const _boxSet = <String, dynamic>{
    'Id': 'boxset-matrix',
    'Name': 'The Matrix Collection',
    'Type': 'BoxSet',
    'IsFolder': true,
    'ProviderIds': {'Tmdb': '2344'},
  };

  static const _customBoxSet = <String, dynamic>{
    'Id': 'boxset-custom',
    'Name': 'Nolan Favorites',
    'Type': 'BoxSet',
    'IsFolder': true,
  };

  @override
  Future<Map<String, dynamic>> json(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (path == 'Users/user/Items/movie-matrix-1') {
      return _matrix1;
    }
    if (path != 'Users/user/Items') {
      throw StateError('Unexpected request $path');
    }

    if (query['IncludeItemTypes'] == 'BoxSet') {
      boxSetRequests++;
      if (failBoxSetQuery) {
        throw StateError('BoxSet endpoint unavailable');
      }
      return {
        'Items': [_boxSet, _customBoxSet],
      };
    }

    final parent = query['ParentId'];
    if (parent == 'boxset-matrix') {
      if (query['IncludeItemTypes'] == 'Movie') {
        boxSetChildRequests++;
      }
      return {
        'Items': [_matrix2, _matrix1],
      };
    }
    if (parent == 'boxset-custom') {
      if (query['IncludeItemTypes'] == 'Movie') {
        boxSetChildRequests++;
      }
      return {
        'Items': [_standalone],
      };
    }
    if (parent == null) {
      return {
        'Items': [
          {
            'Id': 'view-movies',
            'Name': 'Movies',
            'Type': 'CollectionFolder',
            'CollectionType': 'movies',
            'IsFolder': true,
          },
          {
            'Id': 'view-collections',
            'Name': 'Collections',
            'Type': 'CollectionFolder',
            'CollectionType': 'boxsets',
            'IsFolder': true,
          },
        ],
      };
    }
    if (parent == 'view-movies') {
      return {
        'Items': [_matrix2, _matrix1, _standalone],
      };
    }
    if (parent == 'view-collections') {
      return {
        'Items': [_boxSet],
      };
    }
    throw StateError('Unexpected ParentId: $parent');
  }
}

class _Sources extends SourceManager {
  _Sources(this.plugin);
  final JellyfinPlugin plugin;

  @override
  List<SourceConfig> get configs => [_config];

  @override
  Future<void> load() async {}

  @override
  Future<void> reload() async {}

  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) =>
      plugin.browse(request, CallContext.forInstance(_config.id));
}

void main() {
  test('Jellyfin BoxSet movies populate collection metadata, sort chronologically, and exclude BoxSets from poster wall', () async {
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    final catalog = _CollectionCatalog();
    final plugin = JellyfinPlugin(_config, catalog);
    final sources = _Sources(plugin);
    addTearDown(plugin.dispose);
    addTearDown(sources.dispose);
    addTearDown(library.close);

    final scope = library.addFileSource(_config.id);
    await library.scan(scope, sources);

    final wall = await library.queryAsync(topLevel: true);
    final titles = wall.map((row) => row['title'] as String).toSet();
    expect(titles, {'The Matrix', 'The Matrix Reloaded', 'Inception'});
    expect(wall, hasLength(3));

    final matrix1Id =
        wall.singleWhere((row) => row['title'] == 'The Matrix')['id'] as String;
    final matrix2Id =
        wall.singleWhere((row) => row['title'] == 'The Matrix Reloaded')['id']
            as String;
    final inceptionId =
        wall.singleWhere((row) => row['title'] == 'Inception')['id'] as String;

    expect(library.metadata.fields(matrix1Id)['collection'], {
      'id': '2344',
      'name': 'The Matrix Collection',
    });
    expect(library.metadata.fields(matrix2Id)['collection'], {
      'id': '2344',
      'name': 'The Matrix Collection',
    });
    expect(library.metadata.fields(inceptionId)['collection'], {
      'id': 'server:jellyfin:boxset:boxset-custom',
      'name': 'Nolan Favorites',
    });
    expect(library.versionList(matrix1Id).map((v) => v.name), [
      'The.Matrix.1999.2160p.mkv',
      'The.Matrix.1999.1080p.mkv',
    ]);

    expect(library.collectionItems(matrix2Id).map((m) => m.id).toList(), [
      matrix1Id,
      matrix2Id,
    ]);
    expect(library.collectionItems(matrix1Id).map((m) => m.id).toList(), [
      matrix1Id,
      matrix2Id,
    ]);
    expect(library.collectionItems(inceptionId).map((m) => m.id).toList(), [
      inceptionId,
    ]);

    // BoxSet index is fetched once and cached for the scan.
    expect(catalog.boxSetRequests, 1);
    expect(catalog.boxSetChildRequests, 2);
  });

  test('non-scan browse does not query BoxSets', () async {
    final catalog = _CollectionCatalog();
    final plugin = JellyfinPlugin(_config, catalog);
    addTearDown(plugin.dispose);

    await plugin.browse(
      const BrowseRequest(node: ResourceRef('jellyfin', 'view-movies')),
      CallContext.forInstance(_config.id),
    );
    expect(catalog.boxSetRequests, 0);
    expect(catalog.boxSetChildRequests, 0);
  });

  test('BoxSet query failure does not break library scan', () async {
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    final catalog = _CollectionCatalog(failBoxSetQuery: true);
    final plugin = JellyfinPlugin(_config, catalog);
    final sources = _Sources(plugin);
    addTearDown(plugin.dispose);
    addTearDown(sources.dispose);
    addTearDown(library.close);

    final scope = library.addFileSource(_config.id);
    await library.scan(scope, sources);

    final wall = await library.queryAsync(topLevel: true);
    expect(wall, hasLength(3));
    for (final row in wall) {
      expect(
        library.metadata.fields(row['id'] as String)['collection'],
        isNull,
      );
    }
  });
}
