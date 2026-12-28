import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late HttpServer server;
  late PlexPlugin plugin;
  late int generalDecisionCode;
  late String partDecision;
  late List<Map<String, String>> decisionQueries;
  late List<String> stoppedSessions;
  late List<Map<String, String>> timelineCalls;
  late List<String> scrobbledKeys;

  setUp(() async {
    generalDecisionCode = 1001;
    partDecision = 'transcode';
    decisionQueries = [];
    stoppedSessions = [];
    timelineCalls = [];
    scrobbledKeys = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final config = SourceConfig(
      id: 'plex-test',
      kind: SourceKind.plex,
      name: 'Plex Test',
      address: 'http://127.0.0.1:${server.port}',
    );
    plugin = PlexPlugin(config, SourceHttp(config, 'plex-secret'));
    server.listen((r) async {
      expect(r.headers.value('x-plex-token'), 'plex-secret');
      switch (r.uri.path) {
        case '/library/metadata/42':
          r.response.headers.contentType = ContentType.json;
          r.response.write(
            jsonEncode({
              'MediaContainer': {
                'Metadata': [
                  {
                    'ratingKey': '42',
                    'Media': [
                      {
                        'Part': [
                          {'key': '/library/parts/42/file.mkv'},
                        ],
                      },
                    ],
                  },
                ],
              },
            }),
          );
        case '/video/:/transcode/universal/decision':
          decisionQueries.add(Map<String, String>.from(r.uri.queryParameters));
          r.response.headers.contentType = ContentType.json;
          r.response.write(
            jsonEncode({
              'MediaContainer': {
                'generalDecisionCode': generalDecisionCode,
                'transcodeDecisionCode': generalDecisionCode,
                'Metadata': [
                  {
                    'Media': [
                      {
                        'Part': [
                          {'decision': partDecision},
                        ],
                      },
                    ],
                  },
                ],
              },
            }),
          );
        case '/video/:/transcode/universal/start.m3u8':
          r.response.headers.contentType = ContentType(
            'application',
            'x-mpegURL',
          );
          r.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\n'
            'session/s1/base/index.m3u8?X-Plex-Token=plex-secret\n',
          );
        case '/video/:/transcode/universal/session/s1/base/index.m3u8':
          r.response.headers.contentType = ContentType(
            'application',
            'x-mpegURL',
          );
          r.response.write('#EXTM3U\n#EXTINF:2.0,\n00000.ts\n');
        case '/video/:/transcode/universal/session/s1/base/00000.ts':
          r.response.add([1, 2, 3, 4]);
        case '/library/metadata/99':
          r.response.headers.contentType = ContentType.json;
          r.response.write(
            jsonEncode({
              'MediaContainer': {
                'Metadata': [
                  {
                    'ratingKey': '99',
                    'type': 'movie',
                    'title': 'Multi Version Movie',
                    'Media': [
                      {
                        'Part': [
                          {
                            'key': '/library/parts/990/4k.mkv',
                            'container': 'mkv',
                          },
                        ],
                      },
                      {
                        'Part': [
                          {
                            'key': '/library/parts/991/1080p.mp4',
                            'container': 'mp4',
                          },
                        ],
                      },
                    ],
                  },
                ],
              },
            }),
          );
        case '/:/timeline':
          timelineCalls.add(Map<String, String>.from(r.uri.queryParameters));
          r.response.statusCode = 200;
        case '/:/scrobble':
          final key = r.uri.queryParameters['key'];
          if (key != null) scrobbledKeys.add(key);
          r.response.statusCode = 200;
        case '/video/:/transcode/universal/stop':
          final session = r.uri.queryParameters['session'];
          if (session != null) stoppedSessions.add(session);
          r.response.statusCode = 200;
        default:
          r.response.statusCode = 404;
      }
      await r.response.close();
    });
  });

  tearDown(() async {
    await plugin.dispose();
    await server.close(force: true);
  });

  Future<(int, String)> get(Uri uri) async {
    final client = HttpClient();
    try {
      final res = await (await client.getUrl(uri)).close();
      return (res.statusCode, await latin1.decoder.bind(res).join());
    } finally {
      client.close(force: true);
    }
  }

  test('DirectPlay falls back to HLS transcoding without leaking token and stops session', () async {
    final direct = await plugin.resolve(
      const ResolveRequest(ResourceRef('plex-test', '/library/metadata/42')),
      CallContext.forInstance('plex-test'),
    );
    expect(direct.playbackMethod, 'DirectPlay');

    final fallback = (await direct.retry())!;
    expect(fallback.playbackMethod, 'Transcode');
    expect(fallback.uri.host, '127.0.0.1');
    expect(fallback.uri.toString(), isNot(contains('plex-secret')));
    expect(decisionQueries.single['directPlay'], '0');
    expect(decisionQueries.single['directStream'], '1');
    expect(decisionQueries.single['protocol'], 'hls');

    final (status, master) = await get(fallback.uri);
    expect(status, 200);
    expect(master, contains('#EXTM3U'));
    expect(master, isNot(contains('plex-secret')));

    final seg = await get(fallback.uri.resolve('session/s1/base/00000.ts'));
    expect(seg, (200, '\x01\x02\x03\x04'));

    await fallback.release();
    await direct.release();
    expect(stoppedSessions, [decisionQueries.single['session']]);
  });

  test('fallback classifies copy decision as Remux and lighter requests capped resolution', () async {
    partDecision = 'copy';
    final direct = await plugin.resolve(
      const ResolveRequest(ResourceRef('plex-test', '/library/metadata/42')),
      CallContext.forInstance('plex-test'),
    );
    final remux = (await direct.retry())!;
    expect(remux.playbackMethod, 'Remux');

    partDecision = 'transcode';
    final lighter = await direct.lighter!(720);
    expect(lighter.playbackMethod, 'Transcode');
    expect(decisionQueries.last['directStream'], '0');
    expect(decisionQueries.last['videoResolution'], '1280x720');
    expect(decisionQueries.last['maxVideoBitrate'], '5000');

    await lighter.release();
    await remux.release();
    await direct.release();
  });

  test('fallback throws unsupported when Plex refuses transcoding', () async {
    generalDecisionCode = 2000;
    final direct = await plugin.resolve(
      const ResolveRequest(ResourceRef('plex-test', '/library/metadata/42')),
      CallContext.forInstance('plex-test'),
    );
    await expectLater(
      direct.retry(),
      throwsA(
        isA<PluginException>().having((e) => e.code, 'code', 'unsupported'),
      ),
    );
    await direct.release();
  });

  test(
    'multi-version part stream supports fallback transcode, lighter, and timeline progress',
    () async {
      final versions = await plugin.browse(
        const BrowseRequest(
          node: ResourceRef('plex-test', 'versions:/library/metadata/99'),
        ),
        CallContext.forInstance('plex-test'),
      );
      expect(versions.entries, hasLength(2));
      final secondVersion = versions.entries[1];
      expect(secondVersion.ref.id, 'part:99:1:0:/library/parts/991/1080p.mp4');

      final direct = await plugin.resolve(
        ResolveRequest(secondVersion.ref),
        CallContext.forInstance('plex-test'),
      );
      expect(direct.playbackMethod, 'DirectPlay');
      expect(direct.canRetry, isTrue);
      expect(direct.lighter, isNotNull);

      await direct.progress!(
        const Duration(seconds: 30),
        const Duration(seconds: 60),
        paused: false,
        completed: true,
      );
      expect(timelineCalls.last['ratingKey'], '99');
      expect(timelineCalls.last['state'], 'playing');
      expect(scrobbledKeys, ['99']);

      final fallback = (await direct.retry())!;
      expect(fallback.playbackMethod, 'Transcode');
      expect(decisionQueries.last['path'], '/library/metadata/99');
      expect(decisionQueries.last['mediaIndex'], '1');
      expect(decisionQueries.last['partIndex'], '0');

      final lighter = await direct.lighter!(720);
      expect(lighter.playbackMethod, 'Transcode');
      expect(decisionQueries.last['mediaIndex'], '1');
      expect(decisionQueries.last['videoResolution'], '1280x720');

      await lighter.release();
      await fallback.release();
      await direct.release();

      // Legacy part:/... refs remain backward-compatible.
      final legacy = await plugin.resolve(
        const ResolveRequest(
          ResourceRef('plex-test', 'part:/library/parts/42/file.mkv'),
        ),
        CallContext.forInstance('plex-test'),
      );
      expect(legacy.uri.host, '127.0.0.1');
      await legacy.release();
    },
  );
}
