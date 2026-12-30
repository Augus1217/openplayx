import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/data/sources/source_address_probe.dart';
import 'package:openplayx/data/sources/source_config.dart';

SourceConfig _source(SourceKind kind, String address) => SourceConfig(
  id: 'address-probe',
  kind: kind,
  name: '',
  address: address,
  username: 'viewer',
);

Matcher _probeFailure(String code) =>
    isA<PluginException>().having((error) => error.code, 'code', code);

void main() {
  test('probes the configured WebDAV path without authenticating', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <(String, String, String?, String?)>[];
    server.listen((request) async {
      requests.add((
        request.method,
        request.uri.path,
        request.headers.value('depth'),
        request.headers.value(HttpHeaders.authorizationHeader),
      ));
      await request.drain<void>();
      request.response.statusCode = HttpStatus.unauthorized;
      await request.response.close();
    });

    await probeSourceAddress(
      _source(SourceKind.webdav, 'http://127.0.0.1:${server.port}/cloud/dav'),
    );

    expect(requests, [('PROPFIND', '/cloud/dav/', '0', null)]);
  });

  test('recognizes the expected media server beneath a URL prefix', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        '{"ServerName":"demo","Id":"server-id","Version":"10.11.0",'
        '"ProductName":"Jellyfin Server"}',
      );
      await request.response.close();
    });
    final address = 'http://127.0.0.1:${server.port}/media';
    await probeSourceAddress(_source(SourceKind.jellyfin, address));
    await expectLater(
      probeSourceAddress(_source(SourceKind.emby, address)),
      throwsA(_probeFailure('unsupported')),
    );
    expect(paths, List.filled(2, '/media/System/Info/Public'));
  });

  test(
    'S3 checks the bucket without treating its prefix as an object',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <(String, String, String?)>[];
      server.listen((request) async {
        requests.add((
          request.method,
          request.uri.path,
          request.headers.value(HttpHeaders.authorizationHeader),
        ));
        request.response.statusCode = HttpStatus.movedPermanently;
        request.response.headers.set('x-amz-bucket-region', 'ap-southeast-2');
        await request.response.close();
      });

      await probeSourceAddress(
        _source(SourceKind.s3, 'http://127.0.0.1:${server.port}/media/movies'),
      );

      expect(requests, [('HEAD', '/media', null)]);
    },
  );

  test('accepts SSH identification after an informational line', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((connection) async {
      connection.write('Welcome\r\nSSH-2.0-OpenSSH\r\n');
      await connection.close();
      connection.destroy();
    });
    final host = '127.0.0.1:${server.port}';

    await probeSourceAddress(_source(SourceKind.sftp, 'sftp://$host'));
    await expectLater(
      probeSourceAddress(_source(SourceKind.ftp, 'ftp://$host')),
      throwsA(_probeFailure('unsupported')),
    );
  });

  test('times out and closes a socket that never sends a banner', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final disconnected = Completer<void>();
    server.listen((connection) async {
      try {
        await connection.drain<void>();
      } finally {
        connection.destroy();
        disconnected.complete();
      }
    });
    final draft = _source(
      SourceKind.ftp,
      'ftp://127.0.0.1:${server.port}',
    ).copyWith(requestTimeoutSeconds: 1);

    await expectLater(
      probeSourceAddress(draft),
      throwsA(_probeFailure('timeout')),
    );
    await disconnected.future.timeout(const Duration(seconds: 2));
  });

  test(
    'does not fall back to the given address when its Relay is unavailable',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((request) async {
        requests++;
        await request.response.close();
      });
      final draft =
          _source(
            SourceKind.webdav,
            'http://127.0.0.1:${server.port}/dav',
          ).copyWith(
            remoteAccess: const RemoteAccessConfig(
              proxy: 'test-dav',
              remotePort: 18000,
              credential: {'uuid': 'test-credential'},
              outbound: {},
              remoteReady: false,
              mode: RemoteConnectionMode.remoteOnly,
            ),
          );

      await expectLater(
        probeSourceAddress(draft),
        throwsA(_probeFailure('remoteUnavailable')),
      );
      expect(requests, 0);
    },
  );
}
