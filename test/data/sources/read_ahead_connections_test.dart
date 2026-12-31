import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/remote_access/remote_transport.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/network_file_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

const _mib = 1024 * 1024, _length = 40 * _mib;

Stream<List<int>> _bytes(int count) async* {
  for (var left = count; left > 0; left -= 65536) {
    yield Uint8List(left < 65536 ? left : 65536);
  }
}

/// Any path is a 40 MiB film when asked for a range, otherwise `{}`.
class _Server {
  _Server(this._server) {
    _server.listen(_serve);
  }
  final HttpServer _server;
  final ranges = <(int, int)>[];
  final connections = <int>{};
  String get address => 'http://127.0.0.1:${_server.port}';

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    try {
      final range = RegExp(r'^bytes=(\d+)-(\d*)$')
          .firstMatch(request.headers.value('range') ?? '');
      if (range == null) {
        response.headers.contentType = ContentType.json;
        response.write('{}');
        await response.close();
        return;
      }
      final start = int.parse(range[1]!);
      final end = range[2]!.isEmpty ? _length - 1 : int.parse(range[2]!);
      if (end > 0) {
        ranges.add((start, end));
        connections.add(request.connectionInfo!.remotePort);
      }
      response
        ..statusCode = HttpStatus.partialContent
        ..headers.set('etag', '"1"')
        ..headers.set('content-range', 'bytes $start-$end/$_length')
        ..contentLength = end - start + 1;
      await response.addStream(_bytes(end - start + 1));
      await response.close();
    } catch (_) {
      // The App hung up.
    }
  }
}

/// FTP server of one 40 MiB film that counts logins and transfers.
class _Ftp {
  _Ftp(this._server) {
    _server.listen(_serve);
  }
  final ServerSocket _server;
  int logins = 0;
  final offsets = <int>[];
  final _controls = <Socket>[];
  String get address => 'ftp://127.0.0.1:${_server.port}/';

  Future<void> close() async {
    await _server.close();
    for (final control in _controls) {
      control.destroy();
    }
  }

  void _serve(Socket control) {
    _controls.add(control);
    unawaited(control.done.catchError((Object _) {}));
    void say(String line) => control.write('$line\r\n');
    ServerSocket? passive;
    var rest = 0;
    say('220 ready');
    control
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) async {
          switch (line.split(' ').first) {
            case 'USER':
              logins++;
              say('230 ok');
            case 'TYPE' || 'OPTS':
              say('200 ok');
            case 'SIZE':
              say('213 $_length');
            case 'MDTM':
              say('213 20261231070000');
            case 'EPSV':
              passive = await ServerSocket.bind(
                InternetAddress.loopbackIPv4,
                0,
              );
              say('229 Entering (|||${passive!.port}|)');
            case 'REST':
              rest = int.parse(line.split(' ').last);
              say('350 ok');
            case 'RETR':
              offsets.add(rest);
              say('150 sending');
              final data = await passive!.first;
              unawaited(data.done.catchError((Object _) {}));
              try {
                await data.addStream(_bytes(_length - rest));
                await data.close();
              } catch (_) {}
            default:
              say('502 no');
          }
        }, onError: (Object _) {});
  }
}

void main() {
  late VideoCachePool pool;

  setUp(() async {
    final directory = await Directory.systemTemp.createTemp('opx-lanes-');
    pool = VideoCachePool(
      directory: () async => directory,
      limitBytes: 200 * _mib,
    );
    // The servers are on this machine: read as over the internet.
    RemoteTransport.selectPath('s', false);
    addTearDown(() async {
      RemoteTransport.selectedPaths.remove('s');
      await pool.close();
      await directory.delete(recursive: true);
    });
  });

  Future<_Server> serve() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    return _Server(server);
  }

  Future<void> cached(int bytes) async {
    final watch = Stopwatch()..start();
    while ((await pool.stats()).bytes < bytes) {
      if (watch.elapsed > const Duration(seconds: 15)) {
        fail('Only ${(await pool.stats()).bytes} bytes read ahead');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  void follow(PlayableStream stream) => stream.playhead!(
    Duration.zero,
    const Duration(seconds: 40),
    paused: false,
  );

  /// A request of a player with a full buffer: it stays open.
  Future<void> play(PlayableStream stream, HttpClient player, int from) async {
    final request = await player.getUrl(stream.uri);
    request.headers.set('range', 'bytes=$from-');
    final body = StreamIterator(await request.close());
    expect(await body.moveNext(), isTrue);
  }

  test('reading ahead over the internet reuses its connections', () async {
    final server = await serve();
    final plugin = WebDavPlugin(
      SourceConfig(
        id: 's',
        kind: SourceKind.webdav,
        name: '',
        address: '${server.address}/dav',
      ),
      '',
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('s', '/dav/film.mkv')),
      CallContext.forInstance('s'),
    );
    addTearDown(stream.release);
    follow(stream);
    await cached(12 * _mib);
    final starts = server.ranges.map((r) => r.$1);
    expect(starts.toSet(), hasLength(server.ranges.length));
    expect(server.ranges.every((r) => r.$2 - r.$1 < _mib), isTrue);
    expect(server.connections.length, lessThanOrEqualTo(3));
  });

  for (final limit in [1, 2]) {
    test('a playback leaves connections to the App (limit $limit)', () async {
      final server = await serve();
      final source = SourceHttp(
        SourceConfig(
          id: 's',
          kind: SourceKind.jellyfin,
          name: '',
          address: server.address,
          maxConcurrentRequests: limit,
        ),
        'token',
        cachePool: pool,
      );
      addTearDown(source.close);
      final stream = await source.stream(
        'Videos/1/stream',
        contentLength: _length,
        cacheVersion: 'v1',
      );
      addTearDown(stream.release);
      final player = HttpClient();
      addTearDown(() => player.close(force: true));
      const patience = Duration(seconds: 5);
      await play(stream, player, 0).timeout(patience);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      follow(stream);
      await cached(10 * _mib);
      // The player asks for another place, then the App reports progress.
      await play(stream, player, 38 * _mib).timeout(patience);
      await source.request('Sessions/Playing/Progress').timeout(patience);
    });
  }

  test('FTP reads ahead over one login', () async {
    final ftp = _Ftp(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    addTearDown(ftp.close);
    final plugin = FtpPlugin(
      SourceConfig(
        id: 's',
        kind: SourceKind.ftp,
        name: '',
        address: ftp.address,
      ),
      '',
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('s', '/film.mkv')),
      CallContext.forInstance('s'),
    );
    addTearDown(stream.release);
    final before = ftp.logins;
    follow(stream);
    await cached(12 * _mib);
    expect(ftp.offsets, [0]);
    expect(ftp.logins - before, 1);
  });
}
