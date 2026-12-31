import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/file_source.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/playback/playback_launcher.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/configuration_database.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/sources/controllers/file_source_controller.dart';
import 'package:openplayx/presentation/sources/controllers/source_form_controller.dart';
import 'package:openplayx/presentation/sources/file_source_browser_page.dart';
import 'package:openplayx/presentation/sources/file_source_path.dart';
import 'package:openplayx/presentation/sources/file_source_row.dart';
import 'package:openplayx/presentation/sources/scan_scope_page.dart';
import 'package:openplayx/presentation/sources/source_page.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import 'source_flow_test.dart' show MemorySources;

const _dlna = SourceConfig(
  id: 'dlna',
  kind: SourceKind.dlna,
  name: 'Media server',
  address: 'http://192.168.1.2/device.xml',
);
const _local = SourceConfig(
  id: 'local',
  kind: SourceKind.local,
  name: 'Folder',
  address: '/films',
);
const _drive = SourceConfig(
  id: 'drive',
  kind: SourceKind.onedrive,
  name: '',
  address: 'onedrive://account',
  username: 'me@example.com',
);

class _Sources extends MemorySources {
  _Sources(SourceConfig config, this.root, {this.children = const {}}) {
    saved.add(config);
  }
  final List<SourceEntry> root;
  final Map<String, List<SourceEntry>> children;
  final resolved = <String>[];

  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) async =>
      BrowseResult(
        request.node == null ? root : children[request.node!.id] ?? const [],
      );

  @override
  Future<PlayableStream> resolve(ResourceRef resource) {
    resolved.add(resource.id);
    return super.resolve(resource);
  }
}

SourceEntry _entry(
  SourceConfig config,
  String id,
  String name, {
  bool folder = false,
  bool disc = false,
}) => SourceEntry(
  ResourceRef(config.id, id),
  name,
  isFolder: folder,
  isDisc: disc,
);

void main() {
  for (final (config, entry) in [
    (_dlna, _entry(_dlna, 'i:7', 'A film without suffix')),
    (_local, _entry(_local, '/films/Old disc', 'Old disc', disc: true)),
  ]) {
    group('${config.kind.name} entry without a media suffix', () {
      Future<_Sources> open(
        WidgetTester tester,
        Widget Function(_Sources) page,
      ) async {
        final sources = _Sources(config, [
          entry,
          _entry(config, '/films/.hidden', '.hidden', folder: true),
        ]);
        addTearDown(sources.dispose);
        await tester.pumpWidget(TestApp(home: page(sources)));
        await tester.pumpAndSettle();
        return sources;
      }

      testWidgets('plays from the sources page', (tester) async {
        SourceSelection? played;
        final sources = await open(
          tester,
          (s) => SourcePage(
            manager: s,
            initialSource: config,
            onPlay: (v) => played = v,
          ),
        );
        await tester.tap(find.text(entry.name));
        await tester.pumpAndSettle();
        expect(sources.resolved, [entry.ref.id]);
        expect(played?.name, entry.name);
        played!.stream.startup!.finish('cancelled');
      });

      testWidgets('plays from the folder browser', (tester) async {
        SourceSelection? played;
        final sources = await open(
          tester,
          (s) => FileSourceBrowserPage(
            manager: s,
            sourceId: config.id,
            title: 'Films',
            onPlay: (v) => played = v,
          ),
        );
        await tester.tap(find.text(entry.name));
        await tester.pumpAndSettle();
        expect(sources.resolved, [entry.ref.id]);
        expect(played?.name, entry.name);
        played!.stream.startup!.finish('cancelled');
      });

      testWidgets('is previewed when choosing what to scan', (tester) async {
        final sources = _Sources(config, [entry]);
        addTearDown(sources.dispose);
        await tester.pumpWidget(
          TestApp(
            home: ScanScopePage(sources: sources, source: config.id),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(entry.name), findsOneWidget);
        expect(find.text('此目录没有可浏览的媒体。'), findsNothing);
      });
    });
  }

  testWidgets('a film in several versions does not make a library look empty', (
    tester,
  ) async {
    final sources = _Sources(_dlna, [
      _entry(_dlna, 'versions:1', 'Two versions', folder: true),
    ]);
    addTearDown(sources.dispose);
    await tester.pumpWidget(
      TestApp(
        home: ScanScopePage(sources: sources, source: 'dlna'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Two versions'), findsOneWidget);
    expect(find.text('此目录没有可浏览的媒体。'), findsNothing);
  });

  test('a local disc folder found while browsing really opens', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final root = Directory.systemTemp.createTempSync('opx_disc_browse');
    const access = MethodChannel('openplayx/source_access');
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      access,
      (call) async => call.method == 'restore' ? root.path : 'bookmark',
    );
    for (final name in [
      'VIDEO_TS.IFO',
      'VIDEO_TS.BUP',
      'VTS_01_0.IFO',
      'VTS_01_1.VOB',
    ]) {
      File('${root.path}/My DVD/VIDEO_TS/$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync([1]);
    }
    final configuration = SourceConfigurationService(sqlite3.openInMemory());
    final manager = SourceManager(configuration: configuration);
    addTearDown(() async {
      await manager.dispose();
      configuration.close();
      root.deleteSync(recursive: true);
      binding.defaultBinaryMessenger.setMockMethodCallHandler(access, null);
    });
    await manager.save(_local.copyWith(address: root.path), '');
    final page = await manager.browse('local', const BrowseRequest());
    final disc = page.entries.single;
    expect(
      isPlayableEntry(manager.configs.single, disc, const ['mkv']),
      isTrue,
    );
    final selection = await PlaybackLauncher(manager)
        .select(disc.ref, disc.name, entry: disc);
    expect(selection!.stream.uri.scheme, 'dvd');
    expect(selection.name, 'My DVD');
    selection.stream.startup!.finish('cancelled');
    await selection.stream.release();
  });

  group('readable folder names', () {
    test('IDs and content URIs are never shown as a path', () {
      const trail = [(id: 'a1', name: 'Films'), (id: 'b2', name: '2024')];
      expect(readableScopePath('b2', trail, _drive), 'Films/2024');
      // Saved before the names were kept.
      expect(readableScopePath('b2', const [], _drive), isNull);
      expect(readableScopePath('b2', const [], null), isNull);
      expect(readableScopePath('c:12', const [], _dlna), isNull);
      expect(readableScopePath('/films/2024', const [], _local), '/films/2024');
      expect(
        readableScopePath(
          'content://com.android.externalstorage.documents/tree/primary%3AMovies/document/primary%3AMovies%2F2024',
          const [],
          _local,
        ),
        'Movies/2024',
      );
      const provider =
          'content://com.example.provider/tree/9/document/msf%3A42';
      expect(readableScopePath(provider, const [], _local), isNull);
      expect(readableScopePath(provider, trail, _local), 'Films/2024');
    });

    test('an older database gains the column and hides inner addresses', () {
      final configuration = sqlite3.openInMemory();
      configuration.execute('''CREATE TABLE file_sources (
        id TEXT PRIMARY KEY, source_id TEXT NOT NULL, root TEXT, name TEXT,
        enabled INTEGER NOT NULL DEFAULT 1, created INTEGER NOT NULL)''');
      configuration.execute(
        "INSERT INTO file_sources VALUES ('old','drive','b2','OneDrive · onedrive://account',1,1)",
      );
      ConfigurationDatabase.initialize(configuration);
      ConfigurationDatabase.initialize(configuration);
      final library = LibraryService(
        sqlite3.openInMemory(),
        configuration: configuration,
      );
      addTearDown(library.close);
      final old = library.fileSourceList().single;
      expect(old.root, 'b2');
      expect(old.name, isNull);
      expect(old.rootTrail, isEmpty);
      configuration.execute(
        "UPDATE file_sources SET root_trail='[broken', name='Films'",
      );
      expect(library.fileSourceList().single.rootTrail, isEmpty);
      expect(library.fileSourceList().single.name, 'Films');
    });

    testWidgets('a chosen cloud folder keeps its names on every screen', (
      tester,
    ) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final sources = _Sources(
        _drive,
        [_entry(_drive, 'a1', 'Films', folder: true)],
        children: {
          'a1': [_entry(_drive, 'b2', '2024', folder: true)],
        },
      );
      addTearDown(sources.dispose);
      ScanScopeSelection? chosen;
      await tester.pumpWidget(
        TestApp(
          home: Builder(
            builder: (context) => GestureDetector(
              onTap: () async =>
                  chosen = await Navigator.of(context).push<ScanScopeSelection>(
                    PageRouteBuilder(
                      pageBuilder: (_, _, _) => ScanScopePage(
                        sources: sources,
                        source: 'drive',
                        library: library,
                      ),
                    ),
                  ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Films'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('2024'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认扫描此范围'));
      await tester.pumpAndSettle();
      expect(chosen!.trail.map((s) => s.name), ['Films', '2024']);

      library.addFileSource(
        'drive',
        root: chosen!.entry!.ref.id,
        name: 'New films',
        rootTrail: chosen!.trail,
      );
      final saved = library.fileSourceList().single;
      expect(saved.rootTrail, chosen!.trail);

      final controller = FileSourceController(library, sources);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        TestApp(
          home: FileSourceRow(
            fileSource: saved,
            controller: controller,
            connection: _drive,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Films/2024'), findsOneWidget);
      expect(find.textContaining('b2'), findsNothing);
      await tester.tap(find.byKey(ValueKey('file-source-${saved.id}')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('browser-title-path-trigger')),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('OneDrive · me@example.com / New films / Films / 2024'),
        findsOneWidget,
      );

      // Choosing the parent warns with the names of the folder inside it.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        TestApp(
          home: ScanScopePage(
            sources: sources,
            source: 'drive',
            library: library,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Films'));
      await tester.pumpAndSettle();
      expect(find.textContaining('（Films/2024）'), findsOneWidget);
      expect(
        library
            .detectScopeOverlaps(
              'drive',
              'c3',
              rootTrail: const [
                (id: 'a1', name: 'Films'),
                (id: 'b2', name: '2024'),
                (id: 'c3', name: 'May'),
              ],
            )
            .single
            .kind,
        ScopeOverlapKind.coveredByExisting,
      );
    });
  });

  test('a missing Android folder picker is not a denied permission', () async {
    Future<(LocalFolderPickStatus, List<String>)> pick(String code) async {
      final failures = <String>[];
      final sources = MemorySources();
      final form = SourceFormController(
        manager: sources,
        chooseDirectory: () async => throw PlatformException(code: code),
        onFailure: failures.add,
      );
      await form.pickDirectory();
      final status = form.localPickStatus;
      form.dispose();
      await sources.dispose();
      return (status, failures);
    }

    final (status, failures) = await pick('picker_unavailable');
    expect(status, LocalFolderPickStatus.idle);
    expect(failures.single, contains('没有提供文件夹选择器'));
    expect(
      (await pick('persist_failed')).$1,
      LocalFolderPickStatus.permissionDenied,
    );
  });

  test('clips go to OpenPlayX and downloads to its Downloads folder', () async {
    // The widget test binding answers every request with 400.
    HttpOverrides.global = null;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 201;
      await request.response.close();
    });
    final folder = Directory.systemTemp.createTempSync('opx_clip');
    addTearDown(() => folder.deleteSync(recursive: true));
    final clip = File('${folder.path}/clip.mp4')
      ..writeAsBytesSync(utf8.encode('clip'));
    final configuration = SourceConfigurationService(sqlite3.openInMemory());
    final manager = SourceManager(configuration: configuration);
    addTearDown(() async {
      await manager.dispose();
      configuration.close();
    });
    await manager.save(
      SourceConfig(
        id: 'dav',
        kind: SourceKind.webdav,
        name: 'DAV',
        address: 'http://127.0.0.1:${server.port}/dav',
      ),
      '',
    );
    const near = ResourceRef('dav', '/dav/Films/a.mkv');
    final saved = await manager.writeNewFile(near, 'clip.mp4', clip);
    expect(saved.ref.id, '/dav/OpenPlayX/clip.mp4');
    final streamed = await manager.writeNewStream(
      'dav',
      'a.mp4',
      clip.openRead(),
      4,
    );
    expect(streamed.ref.id, '/dav/OpenPlayX/Downloads/a.mp4');
    final cached = await manager.writeNewStream(
      'dav',
      'b.mp4',
      const Stream.empty(),
      4,
      cachedFile: clip,
    );
    expect(cached.ref.id, '/dav/OpenPlayX/Downloads/b.mp4');
  });
}
