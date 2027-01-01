import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/capabilities/source_subtitle.dart';
import 'package:openplayx/data/sources/media_server_sources.dart';
import 'package:openplayx/data/sources/media_server_subtitles.dart';
import 'package:openplayx/data/sources/source_config.dart';

Map<String, dynamic> _plexStream(
  int id, {
  String language = 'xx',
  String codec = 'srt',
  bool inside = false,
}) => {
  'id': id,
  if (!inside) 'key': '/library/streams/$id',
  'streamType': 3,
  'codec': codec,
  'languageTag': language,
  'languageCode': language == 'xx' ? '' : language,
  'extendedDisplayTitle': '$language (SRT External)',
};

List<SourceSubtitle> _plex(List<Map<String, dynamic>> streams) => plexSubtitles(
  {
    'MediaContainer': {
      'Metadata': [
        {
          'Media': [
            {
              'Part': [
                {'Stream': streams},
              ],
            },
          ],
        },
      ],
    },
  },
  mediaIndex: 0,
  partIndex: 0,
  read: (_, _) async => const [],
);

List<SourceSubtitle> _jellyfin(List<Map<String, dynamic>> streams) =>
    mediaBrowserSubtitles(
      'item',
      {
        'Id': 'source',
        'MediaStreams': [
          for (final stream in streams)
            {'Type': 'Subtitle', 'Codec': 'subrip', ...stream},
        ],
      },
      converted: true,
      read: (_, _) async => const [],
    );

void main() {
  // Plex labels every subtitle as `text/html`.
  test('a subtitle is read whatever type the server gives it', () async {
    HttpOverrides.global = null;
    var body = '';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      request.response.headers.contentType = ContentType.html;
      request.response.add(utf8.encode(body));
      await request.response.close();
    });
    final http = SourceHttp(
      SourceConfig(
        id: 'p',
        kind: SourceKind.plex,
        name: 'Plex',
        address: 'http://127.0.0.1:${server.port}',
      ),
      'token',
    );
    final never = Completer<void>().future;
    for (final text in [
      '1\n00:00:00,000 --> 00:00:09,000\n<i>中文字幕</i>\n',
      '<SAMI><HEAD></HEAD><BODY></BODY></SAMI>',
      '1\n00:00:00,000 --> 00:00:09,000\n<html> is a tag\n',
    ]) {
      body = text;
      expect(
        utf8.decode(await http.subtitle('/library/streams/5', never)),
        text,
      );
    }
    for (final page in [
      '<!DOCTYPE html><title>Sign in</title>',
      '\uFEFF\n <html lang="en"><body>Sign in</body></html>',
    ]) {
      body = page;
      await expectLater(
        http.subtitle('/library/streams/5', never),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'notFound'),
        ),
      );
    }
  });

  test('the only Plex file without a language belongs to the film', () {
    final found = _plex([
      _plexStream(3),
      _plexStream(4, language: 'zh'),
      _plexStream(5, codec: 'pgs'),
      _plexStream(6, inside: true),
    ]);
    expect(found.map((s) => s.id), ['3', '4']);
    expect(found.map((s) => s.language), [null, 'zh']);
    expect(found.map((s) => s.matchesTitle), [true, false]);

    // Of two, either may be of another film.
    expect(_plex([_plexStream(3), _plexStream(4)]).map((s) => s.matchesTitle), [
      false,
      false,
    ]);
  });

  test('a Jellyfin file without a language or title is the film\'s own', () {
    final found = _jellyfin([
      {'Index': 0, 'IsExternal': true},
      {'Index': 1, 'IsExternal': true, 'Language': 'und'},
      {'Index': 2, 'IsExternal': true, 'Language': 'chi'},
      {'Index': 3, 'IsExternal': true, 'Title': 'Commentary'},
      {'Index': 4, 'IsExternal': false},
    ]);
    expect(found.map((s) => s.language), [null, null, 'chi', null, null]);
    expect(found.map((s) => s.matchesTitle), [true, true, false, false, false]);
  });
}
