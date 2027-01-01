import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  // The source manager needs the binding, which blocks HTTP by default.
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late HttpServer server;
  late JellyfinPlugin plugin;
  late List<Map<String, dynamic>> negotiations;
  late List<String> stopped;

  /// Conversions ended without a word about the watch state.
  late List<String> ended;
  late List<(String, Map<String, dynamic>)> reports;
  late String transcodingUrl;
  late int bytesRequested;
  late List<Uri> hlsRequests;
  late String? playbackErrorCode;
  late String? playbackSourceIdOverride;
  setUp(() async {
    negotiations = [];
    stopped = [];
    ended = [];
    reports = [];
    bytesRequested = 0;
    hlsRequests = [];
    playbackErrorCode = null;
    playbackSourceIdOverride = null;
    transcodingUrl = '/base/Videos/movie/stream.ts?VideoCodec=copy&AudioCodec=copy&ApiKey=secret';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    plugin = JellyfinPlugin(
      SourceConfig(
        id: 'jf',
        kind: SourceKind.jellyfin,
        name: 'Test',
        address: 'http://127.0.0.1:${server.port}/base',
        userId: 'user',
      ),
      SourceHttp(
        SourceConfig(
          id: 'jf',
          kind: SourceKind.jellyfin,
          name: 'Test',
          address: 'http://127.0.0.1:${server.port}/base',
          userId: 'user',
        ),
        'secret',
      ),
    );
    server.listen((r) async {
      expect(r.headers.value('authorization'), contains('Token="secret"'));
      r.response.headers.contentType = ContentType.json;
      Object? response;
      switch (r.uri.path) {
        case '/base/Users/user/Items/movie':
          response = {
            'MediaType': 'Video',
            'MediaSources': [
              {'Id': 'source'},
            ],
          };
        case '/base/Users/user/Items/multi':
          response = {
            'MediaType': 'Video',
            'MediaSources': [
              {'Id': 'src-4k', 'Container': 'mkv'},
              {'Id': 'src-1080p', 'Container': 'mp4'},
            ],
          };
        case '/base/Users/user/Items/film':
          response = {
            'Id': 'film',
            'MediaType': 'Video',
            'MediaSources': [
              {'Id': 'uhd'},
            ],
          };
        case '/base/Items/film/PlaybackInfo':
          expect(r.contentLength, isPositive, reason: 'Emby needs it');
          final body = jsonDecode(
            await utf8.decoder.bind(r).join(),
          ) as Map<String, dynamic>;
          negotiations.add(body);
          final profile = body['DeviceProfile'] as Map<String, dynamic>;
          final hls = (profile['TranscodingProfiles'] as List).any(
            (p) => (p as Map)['Protocol'] == 'hls',
          );
          response = {
            'PlaySessionId': 'session-${negotiations.length}',
            'MediaSources': [
              {
                'Id': 'uhd',
                'Container': 'mkv',
                'SupportsDirectPlay': body['EnableDirectPlay'],
                'SupportsTranscoding': hls,
                'TranscodingSubProtocol': 'hls',
                'TranscodingUrl': transcodingUrl,
              },
            ],
          };
        case '/base/videos/film/master.m3u8':
          hlsRequests.add(r.uri);
          r.response.headers.contentType = ContentType('application', 'x-mpegURL');
          r.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\n'
            'main.m3u8?MediaSourceId=uhd&ApiKey=secret&VideoBitrate=5\n',
          );
        case '/base/videos/film/hls1/main/0.ts':
          hlsRequests.add(r.uri);
          r.response.add([7, 8, 9]);
        case '/base/videos/film/moved.ts':
          r.response.statusCode = 302;
          r.response.headers.set('location', 'http://foreign.invalid/x');
        case '/base/Items/multi/PlaybackInfo':
          final body = jsonDecode(await utf8.decoder.bind(r).join()) as Map<String, dynamic>;
          negotiations.add(body);
          response = {
            'PlaySessionId': 'session-multi',
            'MediaSources': [
              {
                'Id': body['MediaSourceId'],
                'SupportsDirectPlay': true,
                'SupportsDirectStream': true,
                'Container': 'mkv',
              },
            ],
          };
        case '/base/Items/movie/PlaybackInfo':
          final body = jsonDecode(
            await utf8.decoder.bind(r).join(),
          ) as Map<String, dynamic>;
          negotiations.add(body);
          response = {
            'PlaySessionId': 'session-${negotiations.length}',
            if (playbackErrorCode != null) 'ErrorCode': playbackErrorCode,
            'MediaSources': [
              {
                'Id': playbackSourceIdOverride ?? 'source',
                'Container': 'mp4',
                'SupportsDirectPlay': body['EnableDirectPlay'],
                'SupportsTranscoding': transcodingUrl.isNotEmpty,
                'TranscodingSubProtocol': 'http',
                // Emby offers the original once more instead, when it may.
                if (transcodingUrl.isNotEmpty &&
                    (body['EnableDirectPlay'] == true ||
                        body['EnableDirectStream'] == false))
                  'TranscodingUrl': transcodingUrl,
                'MediaStreams': [
                  {'Type': 'Audio'},
                ],
              },
            ],
          };
        case '/base/Sessions/Playing' || '/base/Sessions/Playing/Progress':
          final body = jsonDecode(await utf8.decoder.bind(r).join());
          reports.add((r.uri.path, Map<String, dynamic>.from(body as Map)));
          r.response.statusCode = 204;
        case '/base/Sessions/Playing/Stopped':
          final body = jsonDecode(await utf8.decoder.bind(r).join());
          stopped.add(body['PlaySessionId'] as String);
          reports.add((r.uri.path, Map<String, dynamic>.from(body as Map)));
          r.response.statusCode = 204;
        case '/base/Videos/ActiveEncodings':
          expect(r.method, 'DELETE');
          expect(r.uri.queryParameters['deviceId'], 'jf');
          ended.add(r.uri.queryParameters['playSessionId']!);
          r.response.statusCode = 204;
        case '/base/Videos/movie/stream':
        case '/base/Videos/movie/stream.ts':
          bytesRequested++;
          expect(
            r.uri.queryParameters.keys.any((k) => k.toLowerCase() == 'apikey'),
            isFalse,
          );
          expect(r.headers.value('range'), 'bytes=1-2');
          r.response.statusCode = 206;
          r.response.headers.set('content-range', 'bytes 1-2/4');
          r.response.add([2, 3]);
        default:
          r.response.statusCode = 404;
      }
      if (response != null) r.response.write(jsonEncode(response));
      await r.response.close();
    });
  });
  tearDown(() async {
    await plugin.dispose();
    await server.close(force: true);
  });
  Future<PlayableStream> resolve() => plugin.resolve(
    const ResolveRequest(ResourceRef('jf', 'movie')),
    CallContext.forInstance('jf'),
  );
  test('negotiates direct play, retries remux only once and releases both sessions', () async {
    final direct = await resolve();
    expect(direct.playbackMethod, 'DirectPlay');
    final remux = (await direct.retry())!;
    expect(remux.playbackMethod, 'Remux');
    expect(await direct.retry(), isNull);
    expect(remux.fallback, isNull);
    expect(negotiations.map((n) => n['EnableDirectPlay']), [true, false]);
    Map<Object?, Object?> videoProfile(Map<String, dynamic> negotiation) =>
        ((negotiation['DeviceProfile'] as Map<Object?, Object?>)['DirectPlayProfiles']
                as List<Object?>)
            .cast<Map<Object?, Object?>>()
            .singleWhere((profile) => profile['Type'] == 'Video');
    expect(
      (videoProfile(negotiations.first)['VideoCodec'] as String).split(','),
      contains('vvc'),
    );
    expect(videoProfile(negotiations.last)['VideoCodec'], 'h264');
    for (final stream in [direct, remux]) {
      expect(stream.uri.host, '127.0.0.1');
      expect(stream.uri.toString(), isNot(contains('secret')));
      final c = HttpClient();
      final r = await c.getUrl(stream.uri);
      r.headers.set('Range', 'bytes=1-2');
      final response = await r.close();
      expect(response.statusCode, 206);
      expect(await response.fold<List<int>>([], (a, b) => a..addAll(b)), [
        2,
        3,
      ]);
      c.close(force: true);
      await stream.release();
      await stream.release();
    }
    expect(stopped, isEmpty);
    expect(ended, ['session-2']);
    expect(bytesRequested, 2);
  });
  test(
    'reports the position so the server keeps resume and played state',
    () async {
      final stream = await resolve();
      await stream.report(
        const Duration(seconds: 90),
        const Duration(seconds: 100),
        paused: true,
      );
      await stream.report(
        const Duration(seconds: 99),
        const Duration(seconds: 100),
        completed: true,
      );
      await stream.release();
      await stream.report(Duration.zero, const Duration(seconds: 100));
      expect(reports.map((r) => r.$1.split('/').last), [
        'Playing',
        'Progress',
        'Progress',
        'Stopped',
      ]);
      expect(reports[1].$2['PositionTicks'], 900000000);
      expect(reports[1].$2['IsPaused'], isTrue);
      expect(reports.last.$2['PositionTicks'], 1000000000);
      expect(reports.last.$2['PlaySessionId'], 'session-1');
    },
  );

  test(
    'a stop without any report leaves the server position untouched',
    () async {
      await (await resolve()).release();
      final direct = await resolve();
      final remux = (await direct.retry())!;
      await remux.release();
      await direct.release();
      // Jellyfin takes a stop without a position for watched to the end.
      expect(reports, isEmpty);
      expect(ended, ['session-3']);
    },
  );

  test(
    'rejects foreign origin before credentials or media requests escape',
    () async {
      transcodingUrl = 'https://foreign.invalid/file.ts?ApiKey=secret';
      final direct = await resolve();
      await expectLater(
        direct.retry(),
        throwsA(
          isA<PluginException>().having(
            (e) => e.code,
            'code',
            'permissionDenied',
          ),
        ),
      );
      expect(bytesRequested, 0);
      expect(stopped, isEmpty);
      await direct.release();
    },
  );
  test(
    'release cancels retry and source disposal releases outstanding sessions',
    () async {
      final first = await resolve();
      await first.release();
      expect(await first.retry(), isNull);
      final open = await resolve();
      await open.report(
        const Duration(seconds: 5),
        const Duration(seconds: 100),
      );
      await plugin.dispose();
      expect(stopped, ['session-2']);
    },
  );
  test(
    'multi-version item falls back to first source when unspecified and rejects unknown explicit version',
    () async {
      final stream = await plugin.resolve(
        const ResolveRequest(ResourceRef('jf', 'multi')),
        CallContext.forInstance('jf'),
      );
      expect(negotiations.last['MediaSourceId'], 'src-4k');
      await stream.release();

      await expectLater(
        plugin.resolve(
          const ResolveRequest(ResourceRef('jf', 'version:multi:missing')),
          CallContext.forInstance('jf'),
        ),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'invalidInput'),
        ),
      );
    },
  );

  group('a version converted by the server', () {
    setUp(
      () => transcodingUrl =
          '/base/videos/film/master.m3u8?MediaSourceId=uhd&ApiKey=secret',
    );
    Future<PlayableStream> film() => plugin.resolve(
      const ResolveRequest(ResourceRef('jf', 'film')),
      CallContext.forInstance('jf'),
    );
    Future<(int, String)> get(Uri uri) async {
      final client = HttpClient();
      try {
        final response = await (await client.getUrl(uri)).close();
        return (
          response.statusCode,
          await latin1.decoder.bind(response).join(),
        );
      } finally {
        client.close(force: true);
      }
    }

    test('is asked for with a size and a bit rate, as a playlist', () async {
      final direct = await film();
      final lighter = await direct.lighter!(1080);
      expect(lighter.playbackMethod, 'Transcode');
      expect(lighter.lighter, isNull);
      final asked = negotiations.last;
      expect(asked['MediaSourceId'], 'uhd');
      expect(asked['MaxStreamingBitrate'], 10000000);
      expect(asked['EnableDirectPlay'], isFalse);
      expect(asked['EnableDirectStream'], isFalse);
      expect(asked['AllowVideoStreamCopy'], isFalse);
      expect(
        jsonEncode(asked['DeviceProfile']),
        allOf(
          contains('"Property":"Width","Value":"1920"'),
          contains('"Property":"Height","Value":"1080"'),
        ),
      );
      final smaller = await direct.lighter!(720);
      expect(negotiations.last['MaxStreamingBitrate'], 5000000);
      await lighter.release();
      await smaller.release();
      await direct.release();
      expect(ended, ['session-2', 'session-3']);
    });

    test('reaches the player without the credentials', () async {
      final direct = await film();
      final lighter = await direct.lighter!(1080);
      expect(lighter.uri.host, '127.0.0.1');
      expect(lighter.uri.toString(), isNot(contains('secret')));
      final (status, playlist) = await get(lighter.uri);
      expect(status, 200);
      expect(playlist, isNot(contains('secret')));
      expect(playlist, contains('main.m3u8?MediaSourceId=uhd&VideoBitrate=5\n'));
      expect(hlsRequests.single.toString(), isNot(contains('secret')));
      expect(await get(lighter.uri.resolve('hls1/main/0.ts')), (
        200,
        '\x07\x08\x09',
      ));
      await lighter.release();
      await direct.release();
      await expectLater(get(lighter.uri), throwsA(isA<SocketException>()));
    });

    test('opens nothing but its own folder and follows no redirect', () async {
      final direct = await film();
      final lighter = await direct.lighter!(1080);
      expect((await get(lighter.uri.resolve('moved.ts'))).$1, 502);
      expect((await get(lighter.uri.resolve('/Users/user/Items/film'))).$1, 404);
      final key = lighter.uri.pathSegments.first;
      expect(
        (await get(
          Uri.parse('http://127.0.0.1:${lighter.uri.port}/$key/%2E%2E/movie/stream'),
        )).$1,
        404,
      );
      expect(
        (await get(
          Uri.parse(
            'http://127.0.0.1:${lighter.uri.port}/$key/..%2F..%2FUsers',
          ),
        )).$1,
        404,
      );
      await lighter.release();
      await direct.release();
    });

    test('is offered by the source manager', () async {
      final service = SourceConfigurationService(sqlite3.openInMemory());
      final manager = SourceManager(configuration: service);
      addTearDown(() async {
        await manager.dispose();
        service.close();
      });
      await manager.save(plugin.config, 'secret');
      final direct = await manager.resolve(const ResourceRef('jf', 'film'));
      final lighter = await direct.lighter!(1080);
      expect(lighter.playbackMethod, 'Transcode');
      expect((await get(lighter.uri)).$1, 200);
      await direct.release();
      expect((await get(lighter.uri)).$1, 200);
      await lighter.release();
      expect(ended, ['session-2']);
    });

    test('fails and ends its session when the server refuses', () async {
      transcodingUrl = 'https://foreign.invalid/master.m3u8?ApiKey=secret';
      final direct = await film();
      await expectLater(
        direct.lighter!(1080),
        throwsA(isA<PluginException>()),
      );
      expect(ended, ['session-2']);
      await direct.release();
    });

    test('fallback accepts HLS transcoding through the credential proxy', () async {
      final direct = await film();
      expect(direct.playbackMethod, 'DirectPlay');
      final recovered = (await direct.retry())!;
      expect(recovered.playbackMethod, 'Transcode');
      expect(recovered.uri.host, '127.0.0.1');
      expect(recovered.uri.toString(), isNot(contains('secret')));
      final (status, playlist) = await get(recovered.uri);
      expect(status, 200);
      expect(playlist, isNot(contains('secret')));
      expect(playlist, contains('main.m3u8?MediaSourceId=uhd&VideoBitrate=5\n'));
      await recovered.release();
      await direct.release();
      expect(ended, ['session-2']);
    });

    test('fallback reports unsupported when the server disables transcoding', () async {
      transcodingUrl = '';
      final direct = await resolve();
      await expectLater(
        direct.retry(),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'unsupported'),
        ),
      );
      expect(stopped, isEmpty);
      await direct.release();
    });

    test('PlaybackInfo maps NotAllowed and NoCompatibleStream instead of notFound', () async {
      playbackErrorCode = 'NotAllowed';
      await expectLater(
        resolve(),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'permissionDenied'),
        ),
      );

      playbackErrorCode = 'NoCompatibleStream';
      await expectLater(
        resolve(),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'unsupported'),
        ),
      );
    });

    test('PlaybackInfo falls back to single returned MediaSource when Id differs', () async {
      playbackSourceIdOverride = 'dynamic-strm-source-id';
      final stream = await resolve();
      expect(stream.playbackMethod, 'DirectPlay');
      await stream.release();
    });

    test('PlaybackInfo declares Embed and External SubtitleProfiles so embedded subtitles DirectPlay', () async {
      final stream = await resolve();
      final profile = negotiations.last['DeviceProfile'] as Map<String, dynamic>;
      final subs = (profile['SubtitleProfiles'] as List).cast<Map<String, dynamic>>();
      for (final fmt in const ['subrip', 'srt', 'ass', 'pgssub']) {
        expect(
          subs.any((s) => s['Format'] == fmt && s['Method'] == 'Embed'),
          isTrue,
          reason: 'Missing Embed SubtitleProfile for $fmt',
        );
        expect(
          subs.any((s) => s['Format'] == fmt && s['Method'] == 'External'),
          isTrue,
          reason: 'Missing External SubtitleProfile for $fmt',
        );
      }
      await stream.release();
    });
  });
}
