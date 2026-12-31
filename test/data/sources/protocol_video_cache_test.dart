import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/cloud_file_source.dart';
import 'package:openplayx/data/sources/cloud_oauth.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/network_file_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

class _FakeCloudSource extends CloudFileSource {
  _FakeCloudSource(
    super.config,
    super.session,
    this.downloadUri,
    this.fileSize, {
    super.cachePool,
  });

  final Uri downloadUri;
  final int fileSize;

  @override
  String get apiHost => '127.0.0.1';

  @override
  Future<CloudFile> root() async =>
      const CloudFile('root', 'Root', folder: true);

  @override
  Future<CloudFile> metadata(String id) async =>
      CloudFile('f1', 'movie.mkv', folder: false, parent: 'root', size: fileSize);

  @override
  Future<(List<CloudFile>, String?)> children(String id, String? cursor) async =>
      const (<CloudFile>[], null);

  @override
  Future<Uri> download(String id) async => downloadUri;

  @override
  Future<HttpClientResponse> content(
    String method,
    String id, {
    String? range,
  }) async {
    final req = await client.openUrl(method, downloadUri);
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    return req.close();
  }
}

class _FakeSshClient implements SSHClient {
  @override
  bool get isClosed => false;

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSftpFile implements SftpFile {
  _FakeSftpFile(this._payload, this._onRead);
  final Uint8List _payload;
  final void Function() _onRead;

  @override
  Stream<Uint8List> read({
    int? length,
    int offset = 0,
    int? chunkSize,
    int? maxPendingRequests,
    void Function(int bytesRead)? onProgress,
  }) async* {
    _onRead();
    final end = length == null
        ? _payload.length
        : (offset + length).clamp(offset, _payload.length);
    if (offset >= end) return;
    yield Uint8List.sublistView(_payload, offset, end);
  }

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSftpClient implements SftpClient {
  _FakeSftpClient(this._payload, this._onRead);
  final Uint8List _payload;
  final void Function() _onRead;

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async =>
      SftpFileAttrs(
        size: _payload.length,
        modifyTime: 1735600000,
        mode: const SftpFileMode.value(0x81a4),
      );

  @override
  Future<SftpFile> open(
    String path, {
    SftpFileOpenMode mode = SftpFileOpenMode.read,
  }) async => _FakeSftpFile(_payload, _onRead);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Future<({HttpServer server, int Function() rangeGets})> _startVersionedServer(
  List<int> payload, {
  String etag = '"v1"',
}) async {
  var gets = 0;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    req.response.headers.set(HttpHeaders.etagHeader, etag);
    if (req.method == 'HEAD') {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = payload.length;
      await req.response.close();
      return;
    }
    final range = req.headers.value(HttpHeaders.rangeHeader);
    if (range != null && range.startsWith('bytes=')) {
      final parts = range.substring(6).split('-');
      final start = int.parse(parts[0]);
      final end = parts.length > 1 && parts[1].isNotEmpty
          ? int.parse(parts[1]).clamp(start, payload.length - 1)
          : payload.length - 1;
      if (!(start == 0 && end == 0)) gets++;
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${payload.length}',
      );
      req.response.headers.contentLength = end - start + 1;
      req.response.add(payload.sublist(start, end + 1));
    } else {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentLength = payload.length;
      req.response.add(payload);
    }
    await req.response.close();
  });
  return (server: server, rangeGets: () => gets);
}

Future<List<int>> _fetchRange(
  HttpClient http,
  Uri uri,
  int start,
  int end,
) async {
  final req = await http.getUrl(uri);
  req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
  final res = await req.close();
  expect(res.statusCode, HttpStatus.partialContent);
  return res.expand((c) => c).toList();
}

/// Verifies BOTH sparse disk caching (0 upstream requests on repeat read) AND
/// active background read-ahead (calling playhead() prefetches upcoming blocks
/// into VideoCachePool so a forward read hits disk with 0 upstream requests).
Future<void> _verifyCacheAndReadAhead({
  required String label,
  required PlayableStream stream,
  required VideoCachePool pool,
  required List<int> payload,
  required int Function() upstreamReads,
}) async {
  expect(stream.playhead, isNotNull, reason: '$label must attach VideoCacheSession');
  final http = HttpClient();
  try {
    // 1. Player reads first 64 KiB -> fetches from upstream and populates disk.
    final first = await _fetchRange(http, stream.uri, 0, 65535);
    expect(first, payload.sublist(0, 65536));
    final readsAfterFirst = upstreamReads();
    expect(readsAfterFirst, greaterThanOrEqualTo(1));

    // 2. Repeat read of [0..65535] -> 0 new upstream requests (disk hit).
    final repeat = await _fetchRange(http, stream.uri, 0, 65535);
    expect(repeat, payload.sublist(0, 65536));
    expect(upstreamReads(), readsAfterFirst, reason: '$label repeat seek must hit cache');
    final bytesAfterRead = (await pool.stats()).bytes;
    expect(bytesAfterRead, greaterThanOrEqualTo(65536));

    // 3. Report playhead at 0s of a 30s video -> triggers active read-ahead
    //    for upcoming blocks beyond 64 KiB!
    stream.playhead!(Duration.zero, const Duration(seconds: 30), paused: false);
    var bytesAfterPrefetch = bytesAfterRead;
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      bytesAfterPrefetch = (await pool.stats()).bytes;
      if (bytesAfterPrefetch >= 256 * 1024) break;
    }
    expect(
      bytesAfterPrefetch,
      greaterThan(bytesAfterRead),
      reason: '$label active read-ahead must prefetch bytes ahead of playhead',
    );

    // 4. Forward read at [128 KiB .. 192 KiB] hits prefetched disk cache with
    //    0 new upstream requests!
    final readsBeforeForward = upstreamReads();
    final forward = await _fetchRange(http, stream.uri, 128 * 1024, 192 * 1024 - 1);
    expect(forward, payload.sublist(128 * 1024, 192 * 1024));
    expect(
      upstreamReads(),
      readsBeforeForward,
      reason: '$label forward read must hit actively prefetched cache',
    );

    // ignore: avoid_print
    print(
      'CACHE_OK [$label] readBytes=$bytesAfterRead prefetchedBytes=$bytesAfterPrefetch upstreamReads=$readsBeforeForward',
    );
  } finally {
    http.close(force: true);
  }
}

void main() {
  // 2 MiB payload so active read-ahead has plenty of upcoming blocks to prefetch.
  final payload = Uint8List.fromList(List<int>.generate(2 * 1024 * 1024, (i) => i % 251));

  test('DLNA verifies disk cache + active read-ahead', () async {
    final mediaSrv = await _startVersionedServer(payload);
    addTearDown(() => mediaSrv.server.close(force: true));
    final dlnaSrv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => dlnaSrv.close(force: true));
    final didl = '''
<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/">
  <item id="v1">
    <dc:title>video.mkv</dc:title>
    <res protocolInfo="http-get:*:video/x-matroska:*" size="${payload.length}">http://127.0.0.1:${mediaSrv.server.port}/video.mkv</res>
  </item>
</DIDL-Lite>''';
    dlnaSrv.listen((req) async {
      await utf8.decoder.bind(req).join();
      if (req.uri.path == '/desc.xml') {
        req.response.write('''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device>
  <serviceList><service>
    <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
    <controlURL>/ctl</controlURL>
  </service></serviceList>
</device></root>''');
      } else {
        req.response.write('''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
  <u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
    <Result>${const HtmlEscape().convert(didl)}</Result>
    <NumberReturned>1</NumberReturned><TotalMatches>1</TotalMatches>
  </u:BrowseResponse></s:Body></s:Envelope>''');
      }
      await req.response.close();
    });

    final dir = await Directory.systemTemp.createTemp('opx-verify-dlna-');
    addTearDown(() async => dir.delete(recursive: true));
    final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
    addTearDown(pool.close);

    final plugin = DlnaPlugin(
      SourceConfig(
        id: 'dlna-v',
        kind: SourceKind.dlna,
        name: 'DLNA',
        address: 'http://127.0.0.1:${dlnaSrv.port}/desc.xml',
      ),
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('dlna-v', 'i:v1')),
      CallContext.forInstance('dlna-v'),
    );
    addTearDown(stream.release);
    await _verifyCacheAndReadAhead(
      label: 'DLNA',
      stream: stream,
      pool: pool,
      payload: payload,
      upstreamReads: mediaSrv.rangeGets,
    );
  });

  test('WebDAV verifies disk cache + active read-ahead', () async {
    final srv = await _startVersionedServer(payload);
    addTearDown(() => srv.server.close(force: true));
    final dir = await Directory.systemTemp.createTemp('opx-verify-webdav-');
    addTearDown(() async => dir.delete(recursive: true));
    final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
    addTearDown(pool.close);

    final plugin = WebDavPlugin(
      SourceConfig(
        id: 'wd-v',
        kind: SourceKind.webdav,
        name: 'WebDAV',
        address: 'http://127.0.0.1:${srv.server.port}/dav',
      ),
      '',
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('wd-v', '/dav/video.mkv')),
      CallContext.forInstance('wd-v'),
    );
    addTearDown(stream.release);
    await _verifyCacheAndReadAhead(
      label: 'WebDAV',
      stream: stream,
      pool: pool,
      payload: payload,
      upstreamReads: srv.rangeGets,
    );
  });

  test('FTP verifies disk cache + active read-ahead', () async {
    var retrCount = 0;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((control) {
      unawaited(control.done.catchError((Object _) {}));
      control.write('220 Ready\r\n');
      ServerSocket? passive;
      var rest = 0;
      var buf = '';
      control.listen((data) async {
        buf += utf8.decode(data);
        while (buf.contains('\r\n')) {
          final idx = buf.indexOf('\r\n');
          final line = buf.substring(0, idx);
          buf = buf.substring(idx + 2);
          if (line.startsWith('USER')) {
            control.write('331 Password\r\n');
          } else if (line.startsWith('PASS')) {
            control.write('230 Logged in\r\n');
          } else if (line.startsWith('TYPE') || line.startsWith('OPTS')) {
            control.write('200 OK\r\n');
          } else if (line.startsWith('SIZE')) {
            control.write('213 ${payload.length}\r\n');
          } else if (line.startsWith('MDTM')) {
            control.write('213 20261231070000\r\n');
          } else if (line.startsWith('PASV')) {
            await passive?.close();
            passive = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
            final p = passive!.port;
            control.write('227 Entering Passive Mode (127,0,0,1,${p ~/ 256},${p % 256})\r\n');
          } else if (line.startsWith('REST')) {
            rest = int.parse(line.split(' ').last);
            control.write('350 Restarting at $rest\r\n');
          } else if (line.startsWith('RETR')) {
            retrCount++;
            final listener = passive!;
            final offset = rest;
            rest = 0;
            control.write('150 Opening data\r\n');
            final dataSock = await listener.first;
            // The App hangs up once it has what it needs.
            unawaited(dataSock.done.catchError((Object _) {}));
            try {
              dataSock.add(payload.sublist(offset));
              await dataSock.flush();
              await dataSock.close();
            } catch (_) {}
            await listener.close();
            control.write('226 Complete\r\n');
          } else if (line.startsWith('QUIT')) {
            control.write('221 Bye\r\n');
            control.destroy();
          } else {
            control.write('502 Not implemented\r\n');
          }
        }
      }, onError: (Object _) {});
    });

    final dir = await Directory.systemTemp.createTemp('opx-verify-ftp-');
    addTearDown(() async => dir.delete(recursive: true));
    final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
    addTearDown(pool.close);

    final plugin = FtpPlugin(
      SourceConfig(
        id: 'ftp-v',
        kind: SourceKind.ftp,
        name: 'FTP',
        address: 'ftp://127.0.0.1:${server.port}/pub',
        username: 'viewer',
      ),
      'secret',
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('ftp-v', '/pub/video.mkv')),
      CallContext.forInstance('ftp-v'),
    );
    addTearDown(stream.release);
    await _verifyCacheAndReadAhead(
      label: 'FTP',
      stream: stream,
      pool: pool,
      payload: payload,
      upstreamReads: () => retrCount,
    );
  });

  test('SFTP verifies disk cache + active read-ahead', () async {
    var reads = 0;
    final dir = await Directory.systemTemp.createTemp('opx-verify-sftp-');
    addTearDown(() async => dir.delete(recursive: true));
    final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
    addTearDown(pool.close);

    final plugin = SftpPlugin(
      const SourceConfig(
        id: 'sftp-v',
        kind: SourceKind.sftp,
        name: 'SFTP',
        address: 'sftp://127.0.0.1:22/pub',
        username: 'viewer',
      ),
      'secret',
      connector: () async => (_FakeSshClient(), _FakeSftpClient(payload, () => reads++)),
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('sftp-v', '/pub/video.mkv')),
      CallContext.forInstance('sftp-v'),
    );
    addTearDown(stream.release);
    await _verifyCacheAndReadAhead(
      label: 'SFTP',
      stream: stream,
      pool: pool,
      payload: payload,
      upstreamReads: () => reads,
    );
  });

  test('S3 verifies disk cache + active read-ahead', () async {
    final srv = await _startVersionedServer(payload);
    addTearDown(() => srv.server.close(force: true));
    final dir = await Directory.systemTemp.createTemp('opx-verify-s3-');
    addTearDown(() async => dir.delete(recursive: true));
    final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
    addTearDown(pool.close);

    final plugin = S3Plugin(
      SourceConfig(
        id: 's3-v',
        kind: SourceKind.s3,
        name: 'S3',
        address: 'http://127.0.0.1:${srv.server.port}',
      ),
      '',
      cachePool: pool,
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('s3-v', '/bucket/clip.mkv')),
      CallContext.forInstance('s3-v'),
    );
    addTearDown(stream.release);
    await _verifyCacheAndReadAhead(
      label: 'S3',
      stream: stream,
      pool: pool,
      payload: payload,
      upstreamReads: srv.rangeGets,
    );
  });

  for (final kind in [SourceKind.onedrive, SourceKind.dropbox, SourceKind.googledrive]) {
    test('${kind.name} verifies disk cache + active read-ahead', () async {
      final srv = await _startVersionedServer(payload);
      addTearDown(() => srv.server.close(force: true));
      final dir = await Directory.systemTemp.createTemp('opx-verify-${kind.name}-');
      addTearDown(() async => dir.delete(recursive: true));
      final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
      addTearDown(pool.close);

      final session = CloudTokenSession(
        kind,
        CloudTokens('tok', 'ref', DateTime.now().add(const Duration(hours: 1))),
        persist: (_) async {},
      );
      final plugin = _FakeCloudSource(
        SourceConfig(
          id: '${kind.name}-v',
          kind: kind,
          name: kind.name,
          address: '${kind.name}://root',
        ),
        session,
        Uri.parse('http://127.0.0.1:${srv.server.port}/movie.mkv'),
        payload.length,
        cachePool: pool,
      );
      addTearDown(plugin.dispose);
      final stream = await plugin.resolve(
        ResolveRequest(ResourceRef('${kind.name}-v', 'f1')),
        CallContext.forInstance('${kind.name}-v'),
      );
      addTearDown(stream.release);
      await _verifyCacheAndReadAhead(
        label: kind.name,
        stream: stream,
        pool: pool,
        payload: payload,
        upstreamReads: srv.rangeGets,
      );
    });
  }

  for (final kind in [SourceKind.jellyfin, SourceKind.emby, SourceKind.plex]) {
    test('${kind.name} DirectPlay verifies disk cache + active read-ahead', () async {
      final srv = await _startVersionedServer(payload);
      addTearDown(() => srv.server.close(force: true));
      final dir = await Directory.systemTemp.createTemp('opx-verify-${kind.name}-');
      addTearDown(() async => dir.delete(recursive: true));
      final pool = VideoCachePool(directory: () async => dir, limitBytes: 16 * 1024 * 1024);
      addTearDown(pool.close);

      final sourceHttp = SourceHttp(
        SourceConfig(
          id: '${kind.name}-v',
          kind: kind,
          name: kind.name,
          address: 'http://127.0.0.1:${srv.server.port}',
        ),
        'token',
        cachePool: pool,
      );
      addTearDown(sourceHttp.close);

      final direct = await sourceHttp.stream(
        'Videos/1/stream',
        query: const {'Static': 'true', 'MediaSourceId': 'ms1'},
        filename: 'media.mkv',
        contentLength: payload.length,
        cacheVersion: '"v1"',
      );
      addTearDown(direct.release);
      await _verifyCacheAndReadAhead(
        label: '${kind.name}(DirectPlay)',
        stream: direct,
        pool: pool,
        payload: payload,
        upstreamReads: srv.rangeGets,
      );

      // Transcode (no contentLength/cacheVersion) bypasses disk cache.
      final transcode = await sourceHttp.stream(
        'Videos/1/stream.ts',
        filename: 'media.ts',
      );
      addTearDown(transcode.release);
      expect(transcode.playhead, isNull);
    });
  }
}
