import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';
import 'package:sqlite3/sqlite3.dart';

/// An FTP server with [folders] (real path → children, a child ending in `/`
/// is a folder) and [links] (path → real target).
class _Ftp {
  _Ftp(this._server, this.folders, this.links, {required this.mlsd});
  final ServerSocket _server;
  final Map<String, List<String>> folders;
  final Map<String, String> links;
  final bool mlsd;

  /// Reply to PASS.
  String login = '230 ok';

  /// The data connection stays open and sends nothing.
  bool stalled = false;

  /// Folders the account may not enter, listed as vsftpd does: with success,
  /// and with the folder itself.
  final closed = <String>{};
  int transfers = 0;
  final _sockets = <Socket>[];

  static Future<_Ftp> start(
    Map<String, List<String>> folders, {
    Map<String, String> links = const {},
    bool mlsd = true,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final ftp = _Ftp(server, folders, links, mlsd: mlsd);
    server.listen(ftp._serve);
    addTearDown(() async {
      await server.close();
      for (final socket in ftp._sockets) {
        socket.destroy();
      }
    });
    return ftp;
  }

  String _real(String path) {
    for (final MapEntry(:key, :value) in links.entries) {
      if (path == key || path.startsWith('$key/')) {
        return _real(value + path.substring(key.length));
      }
    }
    return path;
  }

  String _line(String folder, String name) {
    final target = links['$folder/$name'];
    final isFolder = name.endsWith('/');
    final plain = name.replaceAll('/', '');
    if (mlsd) {
      return target != null
          ? 'type=OS.unix=slink:$target; $plain'
          : 'type=${isFolder ? 'dir' : 'file'};size=5; $plain';
    }
    return '${target != null
            ? 'l'
            : isFolder
            ? 'd'
            : '-'}rwxr-xr-x 1 u g 5 '
        'Jan 01 2026 $plain${target == null ? '' : ' -> $target'}';
  }

  void _serve(Socket control) {
    _sockets.add(control);
    unawaited(control.done.catchError((Object _) {}));
    void say(String line) => control.write('$line\r\n');
    ServerSocket? passive;
    var cwd = '/';
    say('220 ready');
    control
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) async {
          final space = line.indexOf(' ');
          final verb = space < 0 ? line : line.substring(0, space);
          final path = space < 0 ? cwd : _real(line.substring(space + 1));
          switch (verb) {
            case 'USER':
              say('331 password');
            case 'PASS':
              say(login);
            case 'TYPE' || 'OPTS':
              say('200 ok');
            case 'CWD':
              final found = folders.containsKey(path) && !closed.contains(path);
              if (found) cwd = path;
              say(found ? '250 ok' : '550 not a folder');
            case 'PWD':
              say('257 "$cwd"');
            case 'EPSV':
              passive = await ServerSocket.bind(
                InternetAddress.loopbackIPv4,
                0,
              );
              say('229 Entering (|||${passive!.port}|)');
            case 'MLSD' when !mlsd:
              say('502 no');
            case 'MLSD' || 'LIST':
              final socket = await passive!.first;
              if (closed.contains(path)) {
                say('150 listing');
                socket.write('${_line('/', '${path.split('/').last}/')}\r\n');
                await socket.close();
                say('226 done');
                return;
              }
              final names = folders[path];
              if (names == null) {
                socket.destroy();
                say('550 no such folder');
                return;
              }
              say('150 listing');
              for (final name in names) {
                socket.write('${_line(path, name)}\r\n');
              }
              await socket.close();
              say('226 done');
            case 'SIZE':
              final slash = path.lastIndexOf('/');
              final parent = slash == 0 ? '/' : path.substring(0, slash);
              final found =
                  folders[parent]?.contains(path.substring(slash + 1)) ?? false;
              say(found ? '213 5' : '550 no such file');
            case 'RETR':
              transfers++;
              final socket = await passive!.first;
              _sockets.add(socket);
              unawaited(socket.done.catchError((Object _) {}));
              say('150 sending');
              if (stalled) {
                stalled = false;
                return;
              }
              socket.write('movie');
              await socket.close();
              say('226 done');
            default:
              say('502 no');
          }
        }, onError: (Object _) {});
  }

  Future<SourceManager> source() async {
    final configuration = SourceConfigurationService(sqlite3.openInMemory());
    final sources = SourceManager(
      configuration: configuration,
      videoCache: VideoCachePool(
        directory: () async => Directory.systemTemp,
        limitBytes: 0,
      ),
    );
    addTearDown(() async {
      await sources.dispose();
      configuration.close();
    });
    await sources.save(
      SourceConfig(
        id: 'ftp',
        kind: SourceKind.ftp,
        name: 'FTP',
        address: 'ftp://127.0.0.1:${_server.port}/pub',
        username: 'viewer',
        requestTimeoutSeconds: 1,
      ),
      'secret',
    );
    return sources;
  }
}

Matcher _fails(String code) =>
    throwsA(isA<PluginException>().having((e) => e.code, 'code', code));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => HttpOverrides.global = null);

  test('a closed folder is not taken for an empty one', () async {
    final ftp = await _Ftp.start({
      '/pub': ['Private/', 'Empty/', 'Same/'],
      '/pub/Private': ['two.mkv'],
      '/pub/Empty': [],
      '/pub/Same': ['Same'],
    }, mlsd: false);
    ftp.closed.add('/pub/Private');
    final sources = await ftp.source();
    Future<List<String>> open(String path) async => [
      for (final entry in (await sources.browse(
        'ftp',
        BrowseRequest(node: ResourceRef('ftp', path)),
      )).entries)
        entry.name,
    ];
    await expectLater(open('/pub/Private'), _fails('notFound'));
    expect(await open('/pub/Empty'), isEmpty);
    expect(await open('/pub/Same'), ['Same']);
  });

  for (final mlsd in [true, false]) {
    test('a scan enters linked FTP folders once (MLSD: $mlsd)', () async {
      final ftp = await _Ftp.start(
        {
          '/pub': ['films/', 'extra', 'up', 'gone', 'Linked.mkv'],
          '/pub/films': ['Arrival.mkv', 'self'],
          '/disk2': ['Dune.mkv', 'back'],
        },
        links: {
          '/pub/extra': '/disk2',
          '/pub/up': '/pub',
          '/pub/gone': '/nowhere',
          '/pub/Linked.mkv': '/disk2/Dune.mkv',
          '/pub/films/self': '/pub/films',
          '/disk2/back': '/disk2',
        },
        mlsd: mlsd,
      );
      final sources = await ftp.source();
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      await library.scan(library.addFileSource('ftp'), sources);
      expect(
        library.db
            .select('SELECT item FROM resource_locators ORDER BY item')
            .map((r) => r['item'])
            .toList(),
        ['/pub/Linked.mkv', '/pub/extra/Dune.mkv', '/pub/films/Arrival.mkv'],
      );
    }, timeout: const Timeout(Duration(seconds: 20)));
  }

  test('a file that is gone is reported as missing', () async {
    final ftp = await _Ftp.start({
      '/pub': ['Arrival.mkv'],
    });
    final sources = await ftp.source();
    await expectLater(
      sources.resolve(const ResourceRef('ftp', '/pub/none.mkv')),
      _fails('notFound'),
    );
  });

  for (final (reply, code) in [
    ('530 Login incorrect', 'authRequired'),
    ('430 Invalid user name or password', 'authRequired'),
    ('421 Too many connections', 'networkUnavailable'),
    ('450 Try again later', 'networkUnavailable'),
  ]) {
    test('login answered with ${reply.substring(0, 3)}: $code', () async {
      final ftp = await _Ftp.start({'/pub': []});
      ftp.login = reply;
      final sources = await ftp.source();
      await expectLater(
        sources.browse('ftp', const BrowseRequest()),
        _fails(code),
      );
    });
  }

  test('a transfer that sends nothing is started again', () async {
    final ftp = await _Ftp.start({
      '/pub': ['Arrival.mkv'],
    });
    ftp.stalled = true;
    final sources = await ftp.source();
    final stream = await sources.resolve(
      const ResourceRef('ftp', '/pub/Arrival.mkv'),
    );
    addTearDown(stream.release);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(stream.uri)).close();
    expect(await response.transform(utf8.decoder).join(), 'movie');
    expect(ftp.transfers, 2);
  }, timeout: const Timeout(Duration(seconds: 15)));
}
