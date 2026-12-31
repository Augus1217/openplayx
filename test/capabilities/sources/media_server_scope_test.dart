import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/capabilities/sources/source_space_sync.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/library/library_repository.dart';
import 'package:openplayx/data/remote_access/discovered_source.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sync/sync_store.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../data/sync/account_sync_test.dart' show session, source;
import '../../support/space_key_fixture.dart';
import '../../support/space_server.dart';

/// Two libraries of a server and the only film in each, as the server names
/// them: a film's ID says nothing about its library.
const _servers = {
  SourceKind.jellyfin: (
    shared: 'lib1',
    other: 'lib2',
    film: 'f1a7',
    otherFilm: 'c93e',
  ),
  SourceKind.emby: (shared: '12', other: '34', film: '901', otherFilm: '902'),
  SourceKind.plex: (
    shared: '/library/sections/1/all',
    other: '/library/sections/2/all',
    film: '/library/metadata/42',
    otherFilm: '/library/metadata/77',
  ),
  // The same rules, with paths.
  SourceKind.smb: (
    shared: '/movie',
    other: '/private',
    film: '/movie/a.mkv',
    otherFilm: '/private/b.mkv',
  ),
};

class _Server extends SourceManager {
  _Server(this.kind);
  final SourceKind kind;
  @override
  Future<void> load() async {}
  @override
  Future<void> reload() async {}
  @override
  List<SourceConfig> get configs => [
    SourceConfig(
      id: 'server',
      name: 'Server',
      kind: kind,
      address: 'http://server.invalid',
      userId: 'user',
    ),
  ];
  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) async {
    final s = _servers[kind]!, shared = request.node!.id == s.shared;
    return BrowseResult([
      SourceEntry(
        ResourceRef(id, shared ? s.film : s.otherFilm),
        shared ? 'Shared film.mkv' : 'Private film.mkv',
        isFolder: false,
        size: 1024,
      ),
    ]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final MapEntry(key: kind, value: s) in _servers.entries) {
    late LibraryService library;
    late SyncStore store;
    late _Server sources;
    void share(List<String> roots, {List<String> exclusions = const []}) =>
        store.put('a', 'config', 'source:$source', {
          'version': 1,
          'values': {'scan_roots': roots, 'scan_exclusions': exclusions},
        });
    Set<Object?> titles() => {
      for (final row in library.repository.query()) row['title'],
    };
    void open({required String role}) {
      library = LibraryService(sqlite3.openInMemory(), startSync: false);
      addTearDown(library.close);
      sources = _Server(kind);
      addTearDown(sources.dispose);
      session(library.configuration, 'a');
      store = SyncStore(library.configuration);
      store.put('a', 'meta', 'device', {'role': role});
      store.put('a', 'source', source, {
        'protocol': kind.name,
        'namespace': 'connector:connector-test:service_$source',
      });
      store.put('a', 'source_binding', 'server', {
        'local_id': 'server',
        'source_uid': source,
        'root': '',
      });
    }

    test(
      '${kind.name}: scanning and showing follow the shared library',
      () async {
        open(role: 'member');
        // Everything was shared when both libraries were scanned.
        share([]);
        final shared = await library.addFileSourceAsync(
          'server',
          root: s.shared,
        );
        final other = await library.addFileSourceAsync('server', root: s.other);
        await library.scan(shared, sources);
        await library.scan(other, sources);
        expect(titles(), hasLength(2));

        final root = s.shared.replaceFirst('/', '');
        share([root]);
        expect(titles(), hasLength(1));
        expect('${titles().single}', contains('Shared'));

        // A new scan finds the same: the shared film again, nothing else.
        await library.scan(shared, sources);
        await library.scan(other, sources);
        expect(titles(), hasLength(1));
        expect('${titles().single}', contains('Shared'));

        // A library excluded for everybody is hidden, not the other one.
        share([], exclusions: [root]);
        expect('${titles().single}', contains('Private'));
        share([root], exclusions: [root]);
        expect(titles(), isEmpty);
        share(['somewhere-else']);
        expect(titles(), isEmpty);
      },
    );

    test(
      '${kind.name}: a library never scanned while shared stays out',
      () async {
        open(role: 'member');
        share([s.shared.replaceFirst('/', '')]);
        final other = await library.addFileSourceAsync('server', root: s.other);
        await library.scan(other, sources);
        expect(
          library.db.select('SELECT 1 FROM evidence WHERE file_source_id=?', [
            other,
          ]),
          isEmpty,
        );
        expect(titles(), isEmpty);
      },
    );

    if (kind == SourceKind.smb) continue;
    test('${kind.name}: folders spelled by older versions recover', () async {
      open(role: 'admin');
      share(['/${s.shared}', s.shared]);
      final id = await library.addFileSourceAsync('server', root: s.shared);
      await library.scan(id, sources);
      expect('${titles().single}', contains('Shared'));
      await library.removeFileSourceAsync(id);
      expect(
        (store.get('a', 'config', 'source:$source')!['values']
            as Map)['scan_roots'],
        isEmpty,
      );
    });

    test('${kind.name}: administrator and member keep one folder', () async {
      final space = SpaceServer(), key = spaceKeyFixture();
      final a = spaceDevice(space, key), b = spaceDevice(space, key);
      final local = SourceConfig(
        id: 'connector:a/c/service_$source',
        name: 'Server',
        kind: kind,
        address: 'http://server.opx.invalid',
        userId: 'user',
        remote: DiscoveredSource(
          accountId: 'a',
          connectorId: 'c',
          serviceId: 'service_$source',
          name: 'Server',
          connectorName: 'NAS',
          type: kind.name,
          status: 'enabled',
        ).remote,
      );
      List<List<Object?>> folders(SpaceDevice d) => d.sync.configuration
          .select('SELECT root FROM file_sources')
          .map((r) => r.values)
          .toList();
      void chosen(SpaceDevice d, String id, String root) =>
          d.sync.configuration.execute(
            'INSERT INTO file_sources(id,source_id,root,name,enabled,created) VALUES (?,?,?,?,1,1)',
            [id, local.id, root, 'Films'],
          );
      final relative = s.shared.replaceFirst('/', '');

      await a.sources.save(local, 'token');
      a.sync.store.put('a', 'meta', 'device', {'role': 'admin'});
      chosen(a, 'chosen', s.shared);
      // The duplicate an older version added beside the chosen library.
      chosen(
        a,
        'sync-folder:a:$source:${local.id}:${Uri.encodeComponent(s.shared)}',
        '/${s.shared}',
      );
      await SourceSpaceSync(a.sync, a.sources).run('a');
      expect(space.values(source)['scan_roots'], [relative]);
      a.sync.projectCatalog('a');
      expect(folders(a), [
        [s.shared],
      ]);

      // A member keeps the duplicate's identity, with the library's real ID.
      await b.sources.save(local, 'token');
      await b.sync.pull('a');
      await SourceSpaceSync(b.sync, b.sources).run('a');
      final scope =
          'sync-folder:a:$source:${local.id}:${Uri.encodeComponent(relative)}';
      chosen(b, scope, '/${s.shared}');
      for (final (id, item) in [('one', s.film), ('two', s.otherFilm)]) {
        b.sync.store.put('a', 'resource', id, {
          'resource_uid': id,
          'media_uid': 'media-$id',
          'source_uid': source,
          'item_id': item,
          'name': id,
          'generation': 'initial',
          'version': 1,
        });
        b.sync.store.put('a', 'locator', id, {
          'source_uid': source,
          'resource_uid': id,
          'item_id': item,
          'version': 1,
        });
      }
      b.sync.projectCatalog('a');
      expect(folders(b), [
        [s.shared],
      ]);
      // The catalog cannot tell which of the two is shared.
      expect(b.sync.library.select('SELECT 1 FROM evidence'), isEmpty);
      final repository = LibraryRepository(
        b.sync.library,
        configuration: b.sync.configuration,
      );
      expect(repository.query(), isEmpty);
    });

    test(
      '${kind.name}: a refused folder edit of an older version is sent again',
      () async {
        final space = SpaceServer();
        final a = spaceDevice(space, null);
        a.sync.store.put('a', 'proposal', 'old', {
          'document': 'source:$source',
          'operation_id': 'old',
          'created': 1,
          'body': {
            'mutation_id': 'old',
            'base_version': 0,
            'patch': {
              'scan_roots': ['/library/sections/1/all'],
            },
          },
        });
        await a.sync.retryConfig('source:$source');
        expect(space.values(source)['scan_roots'], ['library/sections/1/all']);
        expect(a.sync.store.all('a', 'proposal'), isEmpty);
      },
    );
  }
}
