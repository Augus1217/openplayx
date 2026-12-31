import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/stream_range_reader.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

final _data = List.generate(600 * 1024, (i) => i % 251);

void main() {
  /// [serve] gets the number of the request, from 0, and its first byte.
  Future<HttpServer> start(
    Future<void> Function(int n, int start, HttpResponse response) serve,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var n = 0;
    server.listen((request) async {
      final range = request.headers.value('range')!.substring(6).split('-');
      try {
        await serve(n++, int.parse(range[0]), request.response);
      } catch (_) {}
    });
    return server;
  }

  void media(HttpResponse response, int start) => response
    ..bufferOutput = false
    ..statusCode = HttpStatus.partialContent
    ..contentLength = _data.length - start;

  StreamRangeRandomAccessFile open(
    HttpServer server, {
    Duration timeout = const Duration(seconds: 5),
  }) {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final file = httpRangeRandomAccessFile(
      client: client,
      uri: Uri.parse('http://127.0.0.1:${server.port}/film.mkv'),
      length: _data.length,
      timeout: timeout,
    );
    addTearDown(file.close);
    return file;
  }

  test('a transfer that goes silent is resumed', () async {
    final starts = <int>[];
    final server = await start((n, start, response) async {
      starts.add(start);
      media(response, start);
      if (n == 0) {
        response.add(_data.sublist(0, 100 * 1024));
        await response.flush();
        return; // Nothing more, and no end either.
      }
      response.add(_data.sublist(start));
      await response.close();
    });
    final file = open(server, timeout: const Duration(milliseconds: 300));
    expect(
      await file.read(_data.length).timeout(const Duration(seconds: 10)),
      _data,
    );
    expect(starts, [0, 100 * 1024]);
  });

  test('a paused player is not taken for silence', () async {
    var requests = 0;
    final server = await start((n, start, response) async {
      requests++;
      media(response, start);
      response.add(_data.sublist(start));
      await response.close();
    });
    final file = open(server, timeout: const Duration(milliseconds: 200));
    final first = await file.read(1000);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect([...first, ...await file.read(_data.length)], _data);
    expect(requests, 1);
  });

  for (final status in [429, 503]) {
    test('HTTP $status is asked again after the wait it names', () async {
      final times = <Duration>[];
      final watch = Stopwatch()..start();
      final server = await start((n, start, response) async {
        times.add(watch.elapsed);
        if (n == 0) {
          response
            ..statusCode = status
            ..headers.set('retry-after', '1');
        } else {
          media(response, start);
          response.add(_data.sublist(start));
        }
        await response.close();
      });
      expect(await open(server).read(_data.length), _data);
      expect(times, hasLength(2));
      expect(
        times[1] - times[0],
        greaterThan(const Duration(milliseconds: 900)),
      );
    });
  }

  test('a server that stays in trouble is given up', () async {
    var requests = 0;
    final server = await start((n, start, response) async {
      requests++;
      response.statusCode = 500;
      await response.close();
    });
    await expectLater(
      open(server).read(10),
      throwsA(isA<RangeStatusException>()),
    );
    expect(requests, 4);
  });

  for (final (status, wait) in [(403, null), (404, null), (429, '3600')]) {
    test('HTTP $status is final (Retry-After: $wait)', () async {
      var requests = 0;
      final server = await start((n, start, response) async {
        requests++;
        response.statusCode = status;
        if (wait != null) response.headers.set('retry-after', wait);
        await response.close();
      });
      await expectLater(
        open(server).read(10),
        throwsA(
          isA<RangeStatusException>().having(
            (e) => e.statusCode,
            'statusCode',
            status,
          ),
        ),
      );
      expect(requests, 1);
    });
  }

  test('a short jump forward stays on the open transfer', () async {
    final starts = <int>[];
    final server = await start((n, start, response) async {
      starts.add(start);
      media(response, start);
      for (var at = start; at < _data.length; at += 10000) {
        response.add(_data.sublist(at, (at + 10000).clamp(0, _data.length)));
        await response.flush();
      }
      await response.close();
    });
    final file = open(server);
    expect(await file.read(10), _data.sublist(0, 10));
    await file.setPosition(200 * 1024);
    expect(await file.read(5000), _data.sublist(200 * 1024, 200 * 1024 + 5000));
    expect(starts, [0]);
    await file.setPosition(20);
    expect(await file.read(100), _data.sublist(20, 120));
    expect(starts, [0, 20]);
  });

  test('playback resumes with the cache switched off', () async {
    final starts = <int>[];
    final server = await start((n, start, response) async {
      starts.add(start);
      media(response, start);
      if (starts.length == 1) {
        response.add(_data.sublist(0, 100 * 1024));
        await response.close(); // Too early, which breaks the connection.
        return;
      }
      response.add(_data.sublist(start));
      await response.close();
    });
    final pool = VideoCachePool(
      directory: () async => fail('The cache is off'),
      limitBytes: 0,
    );
    addTearDown(pool.close);
    final source = SourceHttp(
      SourceConfig(
        id: 'jf',
        kind: SourceKind.jellyfin,
        name: '',
        address: 'http://127.0.0.1:${server.port}',
      ),
      'token',
      cachePool: pool,
    );
    addTearDown(source.close);
    final stream = await source.stream(
      'Videos/1/stream',
      contentLength: _data.length,
      cacheVersion: 'v1',
    );
    addTearDown(stream.release);
    final player = HttpClient();
    addTearDown(() => player.close(force: true));
    final response = await (await player.getUrl(stream.uri)).close();
    expect(await response.expand((c) => c).toList(), _data);
    expect(starts, hasLength(2));
    expect(starts.first, 0);
    expect(starts.last, greaterThan(0));
  });
}
