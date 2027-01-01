import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/capabilities/source_subtitle.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/source_config.dart';

void main() {
  late HttpServer server;
  late String base;
  late String title;

  /// What the item lists besides its video.
  late String extra;
  late int captionStatus;

  setUp(() async {
    HttpOverrides.global = null;
    title = 'Film';
    extra = '';
    captionStatus = 200;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      switch (request.uri.path) {
        case '/desc.xml':
          response.write('''
<root xmlns="urn:schemas-upnp-org:device-1-0"><device><serviceList><service>
<serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
<controlURL>/ctl</controlURL></service></serviceList></device></root>''');
        case '/ctl':
          final didl = const HtmlEscape().convert(
            '<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" '
            'xmlns:sec="http://www.sec.co.kr/" '
            'xmlns:pv="http://www.pv.com/pvns/">'
            '<item id="7"><dc:title>$title</dc:title>$extra</item></DIDL-Lite>',
          );
          response.write('''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
<u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
<Result>$didl</Result><NumberReturned>1</NumberReturned>
<TotalMatches>1</TotalMatches></u:BrowseResponse></s:Body></s:Envelope>''');
        case '/film.mp4':
          response.headers.set('accept-ranges', 'bytes');
          response.contentLength = 4;
          if (request.method != 'HEAD') response.add([1, 2, 3, 4]);
        default:
          response.statusCode = captionStatus;
          response.write('text of ${request.uri.path}');
      }
      await response.close();
    });
  });
  tearDown(() => server.close(force: true));

  final never = Completer<void>().future;
  String video([String attributes = '']) =>
      '<res protocolInfo="http-get:*:video/mp4:*"$attributes>$base/film.mp4'
      '</res>';

  Future<List<SourceSubtitle>?> subtitles() async {
    final plugin = DlnaPlugin(
      SourceConfig(
        id: 'd',
        name: 'DLNA',
        kind: SourceKind.dlna,
        address: '$base/desc.xml',
      ),
    );
    addTearDown(plugin.dispose);
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('d', 'i:7')),
      CallContext.forInstance('d'),
    );
    addTearDown(stream.release);
    return stream.subtitles?.call(never);
  }

  test('no subtitles are offered when the server lists none', () async {
    extra = video();
    expect(await subtitles(), isNull);
  });

  test('the same subtitle is listed once, whichever way it is told', () async {
    final caption = '$base/Captions/7.srt';
    for (final told in [
      '<res protocolInfo="http-get:*:text/srt:*">$caption</res>${video()}',
      '${video()}<sec:CaptionInfoEx sec:type="srt">$caption</sec:CaptionInfoEx>',
      video(' pv:subtitleFileUri="$caption" pv:subtitleFileType="SRT"'),
      '${video()}<res protocolInfo="http-get:*:text/srt:*">$caption</res>'
          '<sec:CaptionInfo sec:type="srt">$caption</sec:CaptionInfo>',
    ]) {
      extra = told;
      final found = (await subtitles())!.single;
      expect(found.name, 'Film.srt');
      expect(found.matchesTitle, isTrue);
      expect(found.id, isNot(contains('127.0.0.1')));
      expect(utf8.decode(await found.read!(never)), 'text of /Captions/7.srt');
    }
  });

  test('names tell languages, but titles do not', () async {
    title = 'It';
    extra = video();
    for (final file in ['It.srt', 'It.zh.ass', '3.vtt', 'It.srt?v=2']) {
      extra +=
          '<res protocolInfo="http-get:*:text/plain:*">$base/s/$file</res>';
    }
    final found = (await subtitles())!;
    expect(
      [for (final s in found) (s.name, s.language, s.matchesTitle)],
      [
        ('It.srt', null, true),
        ('It.zh.ass', 'zh', false),
        ('It.vtt', null, true),
        ('It (2).srt', null, true),
      ],
    );
    expect(found.map((s) => s.id).toSet(), hasLength(4));
  });

  test('other hosts, other files and failed answers give nothing', () async {
    extra =
        '${video()}'
        '<res protocolInfo="http-get:*:text/srt:*">http://10.0.0.9/a.srt</res>'
        '<res protocolInfo="http-get:*:text/plain:*">$base/notes.txt</res>'
        '<res protocolInfo="http-get:*:image/jpeg:*">$base/a.jpg</res>';
    expect(await subtitles(), isNull);

    extra =
        '${video()}<res protocolInfo="http-get:*:text/srt:*">$base/a.srt</res>';
    captionStatus = 404;
    final found = (await subtitles())!.single;
    await expectLater(found.read!(never), throwsA(isA<PluginException>()));
  });

  test('a subtitle is never played as the media', () async {
    extra = '<res protocolInfo="http-get:*:text/srt:*">$base/a.srt</res>';
    await expectLater(
      subtitles(),
      throwsA(isA<PluginException>().having((e) => e.code, 'code', 'notFound')),
    );
  });
}
