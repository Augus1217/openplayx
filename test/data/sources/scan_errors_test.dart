import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/directory_worker.dart';
import 'package:openplayx/data/sources/file_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:sqlite3/sqlite3.dart';

Matcher _fails(String code, [String? message]) => throwsA(
  isA<PluginException>()
      .having((e) => e.code, 'code', code)
      .having((e) => e.message, 'message', message ?? anything),
);

final _context = CallContext.forInstance('local');

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  const access = MethodChannel('openplayx/source_access');
  late Directory root;
  late SourceConfigurationService configuration;
  late SourceManager sources;
  late LibraryService library;

  setUp(() async {
    HttpOverrides.global = null;
    root = Directory(
      await (await Directory.systemTemp.createTemp('opx-scan-'))
          .resolveSymbolicLinks(),
    );
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      access,
      (call) async => call.method == 'restore' ? root.path : 'bookmark',
    );
    configuration = SourceConfigurationService(sqlite3.openInMemory());
    sources = SourceManager(configuration: configuration);
    library = LibraryService(sqlite3.openInMemory());
  });
  tearDown(() async {
    LocalFolderPlugin.debugAndroid = null;
    library.close();
    await sources.dispose();
    configuration.close();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(access, null);
    if (await root.exists()) {
      await Process.run('chmod', ['-R', 'u+rwX', root.path]);
      await root.delete(recursive: true);
    }
  });

  SourceConfig local(String address) => SourceConfig(
    id: 'local',
    kind: SourceKind.local,
    name: 'Folder',
    address: address,
  );
  List<Object?> titles() => [
    for (final row in library.db.select('SELECT title FROM media'))
      row['title'],
  ];

  test('a scan passes over a local folder it may not read', () async {
    await Directory('${root.path}/a-locked').create();
    await Directory('${root.path}/b-films').create();
    await File('${root.path}/b-films/Arrival.mkv').writeAsBytes([1]);
    await Process.run('chmod', ['000', '${root.path}/a-locked']);
    await sources.save(local(root.path), '');

    await library.scan(library.addFileSource('local'), sources);

    expect(titles(), hasLength(1));
    expect(library.db.select('SELECT * FROM scan_tasks'), isEmpty);
  }, skip: Platform.isWindows);

  test('a scan fails when the local root may not be read', () async {
    await sources.save(local(root.path), '');
    await Process.run('chmod', ['000', root.path]);
    await expectLater(
      library.scan(library.addFileSource('local'), sources),
      _fails('permissionDenied', appStrings.errPathDenied),
    );
  }, skip: Platform.isWindows);

  test('a drive unplugged during a scan does not empty the library', () async {
    final plugin = LocalFolderPlugin(local(root.path));
    addTearDown(plugin.dispose);
    final film = File('${root.path}/films/Arrival.mkv');
    await film.create(recursive: true);
    final folder = ResourceRef('local', '${root.path}/films');

    // Only the folder is gone: the scan passes over it.
    await film.parent.rename('${root.path}/other');
    await expectLater(
      plugin.browse(BrowseRequest(node: folder), _context),
      _fails('notFound'),
    );
    await root.rename('${root.path}-gone');
    addTearDown(() => Directory('${root.path}-gone').delete(recursive: true));
    for (final node in [folder, null]) {
      await expectLater(
        plugin.browse(BrowseRequest(node: node), _context),
        _fails('networkUnavailable'),
      );
    }
  });

  test('a WebDAV folder answered with 403 is passed over', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    String entry(String path, {bool folder = true}) =>
        '<d:response><d:href>$path</d:href><d:propstat><d:prop>'
        '<d:resourcetype>${folder ? '<d:collection/>' : ''}</d:resourcetype>'
        '${folder ? '' : '<d:getcontentlength>9</d:getcontentlength>'}'
        '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
        '</d:response>';
    server.listen((request) async {
      await request.drain<void>();
      final path = request.uri.path.replaceFirst(RegExp(r'/$'), '');
      final body = switch (path) {
        '/dav' => [
          entry('/dav/'),
          entry('/dav/a-locked/'),
          entry('/dav/b-films/'),
        ],
        '/dav/b-films' => [
          entry('/dav/b-films/'),
          entry('/dav/b-films/Arrival.mkv', folder: false),
        ],
        _ => null,
      };
      request.response.statusCode = body == null ? 403 : 207;
      if (body != null) {
        request.response
          ..headers.contentType = ContentType('application', 'xml')
          ..write(
            '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
            '${body.join()}</d:multistatus>',
          );
      }
      await request.response.close();
    });
    await sources.save(
      SourceConfig(
        id: 'dav',
        kind: SourceKind.webdav,
        name: 'DAV',
        address: 'http://127.0.0.1:${server.port}/dav',
        username: 'viewer',
      ),
      'secret',
    );

    await library.scan(library.addFileSource('dav'), sources);

    expect(titles(), hasLength(1));
  });

  test('the background worker keeps the kind and language of errors', () async {
    final before = appStrings;
    addTearDown(() => setAppStrings(before));
    setAppStrings(lookupAppLocalizations(const Locale('de')));
    final worker = DirectoryWorker(local(root.path), '');
    addTearDown(worker.close);
    await expectLater(
      worker.browse(
        BrowseRequest(node: ResourceRef('local', '${root.path}/missing')),
      ),
      _fails('notFound', appStrings.errFileNotFound),
    );
    // An SMB server that is not there: no plugin error, but the same shape.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final smb = DirectoryWorker(
      SourceConfig(
        id: 'nas',
        kind: SourceKind.smb,
        name: 'NAS',
        address: 'smb://127.0.0.1:$port/video',
      ),
      '',
    );
    addTearDown(smb.close);
    await expectLater(
      smb.browse(const BrowseRequest()),
      _fails('networkUnavailable'),
    );
  });

  group('legacy Android shared storage', () {
    // The path only decides about the rule; the folder cannot exist here, so
    // the listing runs on a link-free stand-in through IOOverrides.
    Future<BrowseResult> browse(List<String> folders) async {
      for (final name in folders) {
        await Directory('${root.path}/$name').create();
      }
      LocalFolderPlugin.debugAndroid = true;
      const address = '/storage/emulated/0/Movies';
      final plugin = LocalFolderPlugin(local(address));
      addTearDown(plugin.dispose);
      return IOOverrides.runZoned(
        () => plugin.browse(const BrowseRequest(), _context),
        createDirectory: (path) => _Standin(path, address, root),
        fseGetType: (path, follow) async => FileSystemEntityType.directory,
        stat: (path) => root.stat(),
      );
    }

    test('a root that holds only folders is listed', () async {
      final page = await browse(['Films', 'Series']);
      expect(page.entries.map((e) => e.name), ['Films', 'Series']);
    });
    test('an empty root is taken as missing permission', () async {
      await expectLater(browse([]), _fails('permissionDenied'));
    });
  }, skip: Platform.isWindows);
}

/// Shows the content of [real] under the path [address].
class _Standin implements Directory {
  _Standin(this.path, this.address, this.real);
  @override
  final String path;
  final String address;
  final Directory real;
  @override
  Uri get uri => Uri.directory(path);
  @override
  Future<String> resolveSymbolicLinks() async => path;
  @override
  Future<bool> exists() async => true;
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    await for (final child in real.list()) {
      yield _Standin(
        child.path.replaceFirst(real.path, address),
        address,
        real,
      );
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
