import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

const _config = SourceConfig(
  id: 'jf-audio-filter',
  kind: SourceKind.jellyfin,
  name: 'Test Jellyfin',
  address: 'https://jellyfin.example.test',
  userId: 'user',
);

class _AudioCatalog extends SourceHttp {
  _AudioCatalog() : super(_config, 'fixture');

  final List<Map<String, dynamic>> rootItems = [
    {'Id': 'folder-1', 'Name': 'Music', 'Type': 'Folder', 'IsFolder': true},
    {
      'Id': 'movie-1',
      'Name': 'Arrival',
      'Type': 'Movie',
      'MediaType': 'Video',
      'IsFolder': false,
      'ProductionYear': 2016,
      'MediaSources': [
        {'Id': 'ms-movie-1', 'Path': '/movies/Arrival.2016.mkv', 'Size': 4096},
      ],
    },
    {
      'Id': 'audio-1',
      'Name': 'Soundtrack Track 01',
      'Type': 'Audio',
      'MediaType': 'Audio',
      'IsFolder': false,
      'MediaSources': [
        {'Id': 'ms-audio-1', 'Path': '/music/Track01.flac', 'Size': 2048},
      ],
    },
    {
      'Id': 'audio-2',
      'Name': 'Audio Without MediaType',
      'Type': 'Audio',
      'IsFolder': false,
    },
    {
      'Id': 'audio-3',
      'Name': 'Podcast Track',
      'Type': 'Track',
      'MediaType': 'Audio',
      'IsFolder': false,
    },
  ];

  final List<Map<String, dynamic>> folderItems = [
    {
      'Id': 'audio-nested',
      'Name': 'Nested Song',
      'Type': 'Audio',
      'MediaType': 'Audio',
      'IsFolder': false,
    },
  ];

  @override
  Future<Map<String, dynamic>> json(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (path == 'Users/user/Items') {
      final parent = query['ParentId'];
      return {'Items': parent == 'folder-1' ? folderItems : rootItems};
    }
    throw StateError('Unexpected json request: $path');
  }

  @override
  Future<List<dynamic>> jsonList(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (path == 'Users/user/Items/Latest') {
      return rootItems;
    }
    throw StateError('Unexpected jsonList request: $path');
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
  test('Jellyfin browse with forLibraryScan skips Audio items while keeping movies and folders', () async {
    final plugin = JellyfinPlugin(_config, _AudioCatalog());
    addTearDown(plugin.dispose);

    final scanResult = await plugin.browse(
      const BrowseRequest(forLibraryScan: true),
      CallContext.forInstance(_config.id),
    );
    expect(scanResult.entries.map((e) => e.ref.id).toList(), [
      'folder-1',
      'movie-1',
    ]);

    final manualResult = await plugin.browse(
      const BrowseRequest(),
      CallContext.forInstance(_config.id),
    );
    expect(manualResult.entries.map((e) => e.ref.id).toList(), [
      'folder-1',
      'movie-1',
      'audio-1',
      'audio-3',
    ]);
  });

  test('Jellyfin recent excludes Audio items', () async {
    final plugin = JellyfinPlugin(_config, _AudioCatalog());
    addTearDown(plugin.dispose);

    final recent = await plugin.recent(10, CallContext.forInstance(_config.id));
    expect(recent.map((e) => e.ref.id).toList(), ['folder-1', 'movie-1']);
  });

  test(
    'Jellyfin library scan ingests Movie items and skips Audio items',
    () async {
      final library = LibraryService(sqlite3.openInMemory(), startSync: false);
      final plugin = JellyfinPlugin(_config, _AudioCatalog());
      final sources = _Sources(plugin);
      addTearDown(plugin.dispose);
      addTearDown(sources.dispose);
      addTearDown(library.close);

      final scope = library.addFileSource(_config.id);
      await library.scan(scope, sources);

      final items = library.query();
      expect(items, hasLength(1));
      expect(items.single['title'], 'Arrival');
      expect(library.query(contentType: 'movie'), hasLength(1));
      expect(
        library.playableResources(items.single['id'] as String),
        hasLength(1),
      );
    },
  );

  test('Emby library scan supports SpecialFeatures, AdditionalParts, and skips non-video collection folders', () async {
    const emby = SourceConfig(
      id: 'emby-1',
      kind: SourceKind.emby,
      name: 'Emby',
      address: 'https://emby.example.test',
      userId: 'user-1',
    );
    final catalog = _EmbyParityCatalog(emby);
    final plugin = JellyfinPlugin(emby, catalog);
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    final sources = _EmbySources(emby, plugin);
    addTearDown(plugin.dispose);
    addTearDown(sources.dispose);
    addTearDown(library.close);

    final scope = library.addFileSource(emby.id);
    await library.scan(scope, sources);

    expect(catalog.visitedParents, isNot(contains('view-music')));
    expect(catalog.visitedParents, isNot(contains('view-photos')));

    final wall = library.query();
    expect(wall, hasLength(1));
    final movieId = wall.single['id'] as String;
    expect(wall.single['title'], 'The Best of Youth');

    final parts = library.movieParts(movieId);
    expect(parts, hasLength(2));
    expect(
      library.versionList(parts[1].id).single.name,
      'The Best of Youth (2003) Part 2.mkv',
    );

    final extras = library
        .childItems(movieId)
        .where((item) => item.isExtra)
        .toList();
    expect(extras, hasLength(1));
    expect(extras.single.title, 'Behind the Scenes');
  });
}

class _EmbyParityCatalog extends SourceHttp {
  _EmbyParityCatalog(SourceConfig config) : super(config, 'fixture');

  final Set<String> visitedParents = {};

  @override
  Future<Map<String, dynamic>> json(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (path == 'Videos/emby-movie-1/AdditionalParts') {
      return {
        'Items': [
          {
            'Id': 'emby-movie-1-part2',
            'Name': 'Part 2',
            'Type': 'Video',
            'MediaType': 'Video',
            'MediaSources': [
              {
                'Id': 'emby-movie-1-part2',
                'Path': '/movies/The Best of Youth (2003) Part 2.mkv',
                'Size': 2000,
              },
            ],
          },
        ],
      };
    }
    if (query['IncludeItemTypes'] == 'BoxSet') {
      return {'Items': const <dynamic>[]};
    }
    final parent = query['ParentId'];
    if (parent != null) visitedParents.add(parent);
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
            'Id': 'view-music',
            'Name': 'Music',
            'Type': 'CollectionFolder',
            'CollectionType': 'music',
            'IsFolder': true,
          },
          {
            'Id': 'view-photos',
            'Name': 'Photos',
            'Type': 'CollectionFolder',
            'CollectionType': 'photos',
            'IsFolder': true,
          },
        ],
      };
    }
    if (parent == 'view-movies') {
      return {
        'Items': [
          {
            'Id': 'emby-movie-1',
            'Name': 'The Best of Youth',
            'Type': 'Movie',
            'MediaType': 'Video',
            'ProductionYear': 2003,
            'SpecialFeatureCount': 1,
            'PartCount': 2,
            'MediaSources': [
              {
                'Id': 'emby-movie-1',
                'Path': '/movies/The Best of Youth (2003) Part 1.mkv',
                'Size': 1800,
              },
            ],
          },
        ],
      };
    }
    return {'Items': const <dynamic>[]};
  }

  @override
  Future<List<dynamic>> jsonList(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    if (path == 'Users/user-1/Items/emby-movie-1/SpecialFeatures') {
      return [
        {
          'Id': 'emby-extra-1',
          'Name': 'Behind the Scenes',
          'Type': 'Video',
          'MediaType': 'Video',
          'MediaSources': [
            {
              'Id': 'emby-extra-1',
              'Path': '/movies/Extras/Behind the Scenes.mkv',
              'Size': 500,
            },
          ],
        },
      ];
    }
    return const [];
  }
}

class _EmbySources extends SourceManager {
  _EmbySources(this.config, this.plugin);
  final SourceConfig config;
  final JellyfinPlugin plugin;

  @override
  List<SourceConfig> get configs => [config];

  @override
  Future<void> load() async {}

  @override
  Future<void> reload() async {}

  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) =>
      plugin.browse(request, CallContext.forInstance(config.id));
}
