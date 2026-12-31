import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late HttpServer server;
  final requests = <HttpRequest>[];
  late Future<void> Function(HttpRequest request) answer;
  late SourceManager sources;

  setUp(() async {
    requests.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      requests.add(request);
      await answer(request);
      await request.response.close();
    });
    sources = SourceManager(
      configuration: SourceConfigurationService(sqlite3.openInMemory()),
    );
    await sources.load();
  });
  tearDown(() async {
    await sources.dispose();
    await server.close(force: true);
  });

  Future<PlayableStream> open(SourceKind kind, String id) async {
    await sources.save(
      SourceConfig(
        id: 'source',
        kind: kind,
        name: 'Test',
        address: 'http://127.0.0.1:${server.port}',
        userId: kind == SourceKind.jellyfin ? 'u' : '',
      ),
      kind == SourceKind.webdav ? '' : 'secret-token',
    );
    return sources.resolve(ResourceRef('source', id));
  }

  test('WebDAV lists files beside the film only when asked', () async {
    const folders = {
      '/films': [
        ('Film.mkv', false, 65536),
        ('Film.zh.srt', false, 9),
        ('Film.sup', false, 21 * 1024 * 1024),
        ('Other.srt', false, 9),
        ('Subs', true, 0),
      ],
      '/films/Subs': [('English.srt', false, 9)],
    };
    answer = (request) async {
      final path = request.uri.path.replaceFirst(RegExp(r'(?<=.)/$'), '');
      // ignore: close_sinks — the server closes every response.
      final response = request.response;
      if (request.method == 'PROPFIND') {
        response.statusCode = 207;
        response.headers.contentType = ContentType('application', 'xml');
        final file = folders['/films']!.firstWhere(
          (f) => path == '/films/${f.$1}' && !f.$2,
          orElse: () => ('', true, 0),
        );
        String item(String href, bool folder, int size) =>
            '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
            '${folder ? '<d:resourcetype><d:collection/></d:resourcetype>' : '<d:resourcetype/><d:getcontentlength>$size</d:getcontentlength>'}'
            '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>'
            '</d:response>';
        response.write(
          '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
          '${item(path, file.$2, file.$3)}'
          '${[for (final (name, folder, size) in folders[path] ?? const <(String, bool, int)>[]) item('$path/$name', folder, size)].join()}'
          '</d:multistatus>',
        );
      } else if (path.endsWith('.srt')) {
        response.write('subtitle!');
      } else {
        response.statusCode = 206;
        response.headers.set('Content-Range', 'bytes 0-0/65536');
        response.add([0]);
      }
    };
    final stream = await open(SourceKind.webdav, '/films/Film.mkv');
    addTearDown(stream.release);
    bool listed() => requests.any(
      (r) => r.method == 'PROPFIND' && r.uri.path.startsWith('/films/Subs'),
    );
    // The start of playback does not wait for it.
    expect(listed(), isFalse);
    final found = await stream.subtitles!(Completer<void>().future);
    expect(listed(), isTrue);
    expect(found.map((s) => (s.name, s.language)), [
      ('Film.zh.srt', 'zh'),
      ('English.srt', 'en'),
    ]);
    expect(
      utf8.decode(await found.first.read!(Completer<void>().future)),
      'subtitle!',
    );
    // Other kinds of files stay out of reach.
    await expectLater(
      sources.readAttachment(const ResourceRef('source', '/films/Film.mkv')),
      throwsA(isA<PluginException>()),
    );
  });

  test(
    'Jellyfin offers external subtitles without telling the token',
    () async {
      final media = {
        'Id': 's',
        'Container': 'mkv',
        'SupportsDirectPlay': true,
        'MediaStreams': [
          {'Type': 'Subtitle', 'Index': 2, 'Codec': 'ass', 'IsExternal': false},
          {
            'Type': 'Subtitle',
            'Index': 3,
            'Codec': 'subrip',
            'IsExternal': true,
            'Language': 'chi',
            'DisplayTitle': 'Chinese',
            'DeliveryUrl': 'http://elsewhere/sub.srt?api_key=secret-token',
          },
          {
            'Type': 'Subtitle',
            'Index': 4,
            'Codec': 'PGSSUB',
            'IsExternal': true,
          },
        ],
      };
      answer = (request) async {
        final path = request.uri.path;
        // ignore: close_sinks — the server closes every response.
        final response = request.response;
        if (path.contains('/Subtitles/')) {
          response.headers.contentType = ContentType('application', 'x-subrip');
          response.write('from server');
          return;
        }
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode(
            path.endsWith('/PlaybackInfo')
                ? {
                    'PlaySessionId': 'p',
                    'MediaSources': [media],
                  }
                : {
                    'Id': 'm',
                    'MediaType': 'Video',
                    'MediaSources': [media],
                  },
          ),
        );
      };
      final stream = await open(SourceKind.jellyfin, 'm');
      addTearDown(stream.release);
      final subtitle = (await stream.subtitles!(Completer<void>().future))
          .single;
      expect(subtitle.name, 'Chinese.srt');
      expect(subtitle.language, 'chi');
      expect(subtitle.id, isNot(contains('secret')));
      expect(
        utf8.decode(await subtitle.read!(Completer<void>().future)),
        'from server',
      );
      final request = requests.last;
      expect(request.uri.path, '/Videos/m/s/Subtitles/3/Stream.srt');
      expect(request.uri.query, isEmpty);
      expect(request.headers.value('authorization'), contains('secret-token'));
    },
  );

  test('Plex offers the external subtitles of the played file', () async {
    Map<String, Object> part(int id) => {
      'id': id,
      'key': '/library/parts/$id/file.mkv',
      'size': 65536,
      'Stream': [
        {'streamType': 3, 'id': 1, 'codec': 'srt'},
        {
          'streamType': 3,
          'id': id * 10,
          'key': '/library/streams/${id * 10}',
          'codec': 'srt',
          'languageCode': 'eng',
          'displayTitle': 'English',
        },
        {
          'streamType': 3,
          'id': 9,
          'key': 'http://elsewhere/library/streams/9',
          'codec': 'srt',
        },
      ],
    };
    answer = (request) async {
      // ignore: close_sinks — the server closes every response.
      final path = request.uri.path, response = request.response;
      if (path == '/library/streams/20') {
        response.write('from plex');
      } else if (path.startsWith('/library/parts/')) {
        response.statusCode = 206;
        response.headers.set('Content-Range', 'bytes 0-0/65536');
        response.add([0]);
      } else {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'MediaContainer': {
              'Metadata': [
                {
                  'ratingKey': '5',
                  'type': 'movie',
                  'title': 'Film',
                  'Media': [
                    {
                      'Part': [part(1)],
                    },
                    {
                      'Part': [part(2)],
                    },
                  ],
                },
              ],
            },
          }),
        );
      }
    };
    final stream = await open(
      SourceKind.plex,
      'part:5:1:0:/library/parts/2/file.mkv',
    );
    addTearDown(stream.release);
    final subtitle = (await stream.subtitles!(Completer<void>().future)).single;
    expect(
      (subtitle.id, subtitle.name, subtitle.language),
      ('20', 'English.srt', 'eng'),
    );
    expect(
      utf8.decode(await subtitle.read!(Completer<void>().future)),
      'from plex',
    );
    expect(requests.last.uri.query, isNot(contains('secret-token')));
  });
}
