import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

String _propfindXml(
  String path,
  List<(String name, bool isDir, int size)> entries,
) {
  final buf = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="utf-8"?>')
    ..writeln('<d:multistatus xmlns:d="DAV:">')
    ..writeln(
      '  <d:response><d:href>$path</d:href><d:propstat><d:prop>'
      '<d:resourcetype><d:collection/></d:resourcetype>'
      '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
    );
  for (final (name, isDir, size) in entries) {
    final href = path.endsWith('/')
        ? '$path$name${isDir ? '/' : ''}'
        : '$path/$name${isDir ? '/' : ''}';
    buf.write('  <d:response><d:href>$href</d:href><d:propstat><d:prop>');
    if (isDir) {
      buf.write('<d:resourcetype><d:collection/></d:resourcetype>');
    } else {
      buf.write(
        '<d:resourcetype/><d:getcontentlength>$size</d:getcontentlength>',
      );
    }
    buf.writeln(
      '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
    );
  }
  buf.writeln('</d:multistatus>');
  return buf.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test(
    'WebDAV: foreground playback resolve preempts saturated background scans and queue overflow',
    () async {
      final rootXml = _propfindXml(
        '/',
        [for (var i = 0; i < 10; i++) ('dir_$i', true, 0)],
      );
      final dirXml = _propfindXml(
        '/dir_0/',
        const [('movie.mp4', false, 65536)],
      );
      final chunk = List<int>.filled(4096, 0x2A);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.method == 'PROPFIND') {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          request.response.statusCode = 207;
          request.response.headers.contentType = ContentType(
            'application',
            'xml',
            charset: 'utf-8',
          );
          request.response.write(request.uri.path == '/' ? rootXml : dirXml);
          await request.response.close();
          return;
        }
        if (request.method == 'GET') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set('Accept-Ranges', 'bytes');
          if (request.headers.value('range') == 'bytes=0-0') {
            request.response.headers.set('Content-Range', 'bytes 0-0/65536');
            request.response.contentLength = 1;
            request.response.add(const [0x2A]);
          } else {
            request.response.headers.set('Content-Range', 'bytes 0-4095/65536');
            request.response.contentLength = chunk.length;
            request.response.add(chunk);
          }
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
      });

      final service = SourceConfigurationService(sqlite3.openInMemory());
      final config = SourceConfig(
        id: 'webdav-priority',
        kind: SourceKind.webdav,
        name: 'WebDAV',
        address: 'http://127.0.0.1:${server.port}/',
        requestTimeoutSeconds: 3,
        maxConcurrentRequests: 2,
      );
      service.save(config, expectedRevision: 0);
      final manager = SourceManager(configuration: service);
      await manager.load();
      addTearDown(() async {
        await manager.dispose();
        service.close();
        await server.close(force: true);
      });

      // Saturate both regular slots AND overflow the 64-item regular wait queue.
      var quotaRejected = 0;
      final bg = <Future<void>>[
        for (var i = 0; i < 70; i++)
          manager
              .browse(
                config.id,
                BrowseRequest(node: ResourceRef(config.id, '/dir_${i % 10}/')),
              )
              .then(
                (_) {},
                onError: (Object e) {
                  if (e is PluginException && e.code == 'quotaExceeded') {
                    quotaRejected++;
                  }
                },
              ),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(quotaRejected, greaterThan(0));

      // Foreground resolve must bypass both the regular cap and the 64-item queue cap.
      final sw = Stopwatch()..start();
      final stream = await manager.resolve(
        ResourceRef(config.id, '/dir_0/movie.mp4'),
      );
      expect(sw.elapsedMilliseconds, lessThan(1000));

      final client = HttpClient();
      try {
        final req = await client.getUrl(stream.uri);
        req.headers.set('Range', 'bytes=0-4095');
        final resp = await req.close().timeout(const Duration(seconds: 2));
        final bytes = await resp.fold<int>(
          0,
          (sum, part) => sum + part.length,
        );
        expect(bytes, 4096);
      } finally {
        client.close(force: true);
        await stream.release();
      }

      await Future.any([
        Future.wait(bg),
        Future<void>.delayed(const Duration(milliseconds: 50)),
      ]);
    },
  );

  test(
    'Emby/MediaServer: foreground playback resolve preempts saturated library scans',
    () async {
      final chunk = List<int>.filled(4096, 0x33);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final path = request.uri.path;
        if (path == '/Users/u1/Items') {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'TotalRecordCount': 1,
              'Items': [
                {'Id': 'm1', 'Name': 'Movie 1', 'Type': 'Movie', 'MediaType': 'Video'},
              ],
            }),
          );
          await request.response.close();
          return;
        }
        if (path == '/Users/u1/Items/m1') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'Id': 'm1',
              'Name': 'Movie 1',
              'MediaType': 'Video',
              'MediaSources': [
                {'Id': 'src1', 'Container': 'mp4'},
              ],
            }),
          );
          await request.response.close();
          return;
        }
        if (path == '/Items/m1/PlaybackInfo') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'PlaySessionId': 'session-1',
              'MediaSources': [
                {'Id': 'src1', 'Container': 'mp4', 'SupportsDirectPlay': true},
              ],
            }),
          );
          await request.response.close();
          return;
        }
        if (path == '/Sessions/Playing/Stopped') {
          request.response.statusCode = HttpStatus.noContent;
          await request.response.close();
          return;
        }
        if (path == '/Videos/m1/stream') {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.set('Accept-Ranges', 'bytes');
          request.response.headers.set('Content-Range', 'bytes 0-4095/65536');
          request.response.contentLength = chunk.length;
          request.response.add(chunk);
          await request.response.close();
          return;
        }
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final service = SourceConfigurationService(sqlite3.openInMemory());
      final config = SourceConfig(
        id: 'emby-priority',
        kind: SourceKind.emby,
        name: 'Emby',
        address: 'http://127.0.0.1:${server.port}',
        userId: 'u1',
        requestTimeoutSeconds: 3,
        maxConcurrentRequests: 2,
      );
      final manager = SourceManager(configuration: service);
      await manager.load();
      await manager.save(config, 'emby-token');
      addTearDown(() async {
        await manager.dispose();
        service.close();
        await server.close(force: true);
      });

      // Saturate both regular slots and queue 30 slow background Emby browse calls.
      final bg = <Future<void>>[
        for (var i = 0; i < 30; i++)
          manager
              .browse(config.id, BrowseRequest(offset: i))
              .then((_) {}, onError: (_) {}),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final sw = Stopwatch()..start();
      final stream = await manager.resolve(ResourceRef(config.id, 'm1'));
      expect(sw.elapsedMilliseconds, lessThan(1000));

      final client = HttpClient();
      try {
        final req = await client.getUrl(stream.uri);
        req.headers.set('Range', 'bytes=0-4095');
        final resp = await req.close().timeout(const Duration(seconds: 2));
        final bytes = await resp.fold<int>(
          0,
          (sum, part) => sum + part.length,
        );
        expect(bytes, 4096);
      } finally {
        client.close(force: true);
        await stream.release();
      }

      await Future.any([
        Future.wait(bg),
        Future<void>.delayed(const Duration(milliseconds: 50)),
      ]);
    },
  );
}
