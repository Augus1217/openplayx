import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

void main() {
  late HttpServer server;
  late String descriptionXml;
  late String browseXml;
  late int statusCode;

  setUp(() async {
    statusCode = 200;
    descriptionXml = '''
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <device>
    <deviceType>urn:schemas-upnp-org:device:MediaServer:1</deviceType>
    <friendlyName>Test DLNA</friendlyName>
    <serviceList>
      <service>
        <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
        <controlURL>/ctl/ContentDir</controlURL>
      </service>
    </serviceList>
  </device>
</root>''';
    browseXml = '';
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      await utf8.decoder.bind(req).join();
      req.response.statusCode = statusCode;
      if (req.uri.path == '/desc.xml') {
        req.response.write(descriptionXml);
      } else {
        req.response.write(browseXml);
      }
      await req.response.close();
    });
  });

  tearDown(() async => server.close(force: true));

  SourceConfig config() => SourceConfig(
    id: 'dlna-1',
    name: 'DLNA',
    kind: SourceKind.dlna,
    address: 'http://127.0.0.1:${server.port}/desc.xml',
  );

  test('DlnaPlugin browses containers/items, handles pagination, and resolves streams', () async {
    final plugin = DlnaPlugin(config());
    addTearDown(plugin.dispose);
    expect(plugin.manifest.id, isNotEmpty);

    const didl = '''
<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/">
  <container id="movies"><dc:title>Movies</dc:title></container>
  <item id="vid1">
    <dc:title>Clip</dc:title>
    <res protocolInfo="http-get:*:image/jpeg:*">http://127.0.0.1:PORT/thumb.jpg</res>
    <res protocolInfo="http-get:*:video/mp4:*">http://127.0.0.1:PORT/clip.mp4</res>
  </item>
  <item id="fallback">
    <dc:title>Fallback</dc:title>
    <res protocolInfo="http-get:*:application/octet-stream:*">http://127.0.0.1:PORT/raw.bin</res>
  </item>
</DIDL-Lite>''';
    final escaped = const HtmlEscape().convert(
      didl.replaceAll('PORT', '${server.port}'),
    );
    browseXml =
        '''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
    <Result>$escaped</Result>
    <NumberReturned>3</NumberReturned>
    <TotalMatches>5</TotalMatches>
  </u:BrowseResponse></s:Body>
</s:Envelope>''';

    final ctx = CallContext.forInstance('dlna-1');
    final page = await plugin.browse(
      const BrowseRequest(offset: 0, limit: 3),
      ctx,
    );
    expect(page.entries, hasLength(3));
    expect(page.entries.first.isFolder, isTrue);
    expect(page.nextOffset, 3);

    // Invalid non-container node throws invalidInput.
    await expectLater(
      plugin.browse(
        BrowseRequest(node: const ResourceRef('dlna-1', 'i:vid1')),
        ctx,
      ),
      throwsA(isA<PluginException>()),
    );

    // Resolve picks the video/mp4 URL over image/jpeg.
    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('dlna-1', 'i:vid1')),
      ctx,
    );
    addTearDown(stream.release);
    expect(stream.uri.port, isNot(server.port));
    expect(stream.uri.pathSegments.last, 'clip.mp4');

    // Resolve rejects container refs.
    await expectLater(
      plugin.resolve(
        const ResolveRequest(ResourceRef('dlna-1', 'c:movies')),
        ctx,
      ),
      throwsA(isA<PluginException>()),
    );

    // Empty DIDL returns notFound on resolve.
    browseXml = '''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
    <Result></Result>
    <NumberReturned>0</NumberReturned>
    <TotalMatches>0</TotalMatches>
  </u:BrowseResponse></s:Body>
</s:Envelope>''';
    await expectLater(
      plugin.resolve(
        const ResolveRequest(ResourceRef('dlna-1', 'i:missing')),
        ctx,
      ),
      throwsA(isA<PluginException>()),
    );
  });

  test('DlnaPlugin rejects foreign control host, missing ContentDirectory, and HTTP errors', () async {
    final ctx = CallContext.forInstance('dlna-1');

    // Foreign host controlURL.
    descriptionXml = '''
<root><device><serviceList><service>
  <serviceType>urn:schemas-upnp-org:service:ContentDirectory:1</serviceType>
  <controlURL>http://evil.example/ctl</controlURL>
</service></serviceList></device></root>''';
    final p1 = DlnaPlugin(config());
    addTearDown(p1.dispose);
    await expectLater(
      p1.browse(const BrowseRequest(), ctx),
      throwsA(isA<PluginException>()),
    );

    // Not a media server (no ContentDirectory).
    descriptionXml =
        '<root><device><serviceList></serviceList></device></root>';
    final p2 = DlnaPlugin(config());
    addTearDown(p2.dispose);
    await expectLater(
      p2.browse(const BrowseRequest(), ctx),
      throwsA(isA<PluginException>()),
    );

    // HTTP 500 error.
    statusCode = 500;
    final p3 = DlnaPlugin(config());
    addTearDown(p3.dispose);
    await expectLater(
      p3.browse(const BrowseRequest(), ctx),
      throwsA(isA<PluginException>()),
    );
  });

  test('DlnaPlugin parses res size and filters non-video items during library scan', () async {
    final plugin = DlnaPlugin(config());
    addTearDown(plugin.dispose);

    const didl = '''
<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
  <container id="movies">
    <dc:title>Movies</dc:title>
    <upnp:class>object.container.storageFolder</upnp:class>
  </container>
  <container id="music">
    <dc:title>Music</dc:title>
    <upnp:class>object.container.album.musicAlbum</upnp:class>
  </container>
  <container id="photos">
    <dc:title>Photos</dc:title>
    <upnp:class>object.container.album.photoAlbum</upnp:class>
  </container>
  <item id="vid1">
    <dc:title>Harbor Lights (2024).1080p.mkv</dc:title>
    <upnp:class>object.item.videoItem.movie</upnp:class>
    <res protocolInfo="http-get:*:image/jpeg:*" size="12000">http://127.0.0.1:PORT/thumb.jpg</res>
    <res protocolInfo="http-get:*:video/x-matroska:*" size="123456789">http://127.0.0.1:PORT/movie.mkv</res>
  </item>
  <item id="aud1">
    <dc:title>Track 01.flac</dc:title>
    <upnp:class>object.item.audioItem.musicTrack</upnp:class>
    <res protocolInfo="http-get:*:audio/flac:*" size="50000">http://127.0.0.1:PORT/01.flac</res>
  </item>
  <item id="img1">
    <dc:title>IMG_0001.jpg</dc:title>
    <upnp:class>object.item.imageItem.photo</upnp:class>
    <res protocolInfo="http-get:*:image/jpeg:*" size="40000">http://127.0.0.1:PORT/photo.jpg</res>
  </item>
</DIDL-Lite>''';
    final escaped = const HtmlEscape().convert(
      didl.replaceAll('PORT', '${server.port}'),
    );
    browseXml =
        '''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
    <Result>$escaped</Result>
    <NumberReturned>6</NumberReturned>
    <TotalMatches>6</TotalMatches>
  </u:BrowseResponse></s:Body>
</s:Envelope>''';

    final ctx = CallContext.forInstance('dlna-1');
    final scanPage = await plugin.browse(
      const BrowseRequest(forLibraryScan: true),
      ctx,
    );
    expect(scanPage.entries.map((e) => e.ref.id), ['c:movies', 'i:vid1']);
    expect(scanPage.entries.last.size, 123456789);

    // Manual browsing still lists audio and music containers (never raw images).
    final browsePage = await plugin.browse(const BrowseRequest(), ctx);
    expect(browsePage.entries.map((e) => e.ref.id), [
      'c:movies',
      'c:music',
      'c:photos',
      'i:vid1',
      'i:aud1',
    ]);
    expect(browsePage.entries.last.size, 50000);
  });

  test('DlnaPlugin caches range-capable HTTP media in VideoCachePool and serves repeat seeks locally', () async {
    final payload = Uint8List.fromList(List.generate(128 * 1024, (i) => i % 251));
    var getCount = 0;
    final mediaServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mediaServer.close(force: true));
    mediaServer.listen((req) async {
      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      if (req.method == 'HEAD') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentLength = payload.length;
        await req.response.close();
        return;
      }
      getCount++;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      var start = 0;
      var end = payload.length - 1;
      if (range != null && range.startsWith('bytes=')) {
        final parts = range.substring(6).split('-');
        start = int.parse(parts[0]);
        if (parts.length > 1 && parts[1].isNotEmpty) {
          end = int.parse(parts[1]).clamp(start, payload.length - 1);
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
      } else {
        req.response.statusCode = HttpStatus.ok;
      }
      req.response.headers.contentLength = end - start + 1;
      req.response.add(payload.sublist(start, end + 1));
      await req.response.close();
    });

    final didl = '''
<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/">
  <item id="vid_cached">
    <dc:title>OldMovie.mpg</dc:title>
    <res protocolInfo="http-get:*:video/mpeg:*" size="${payload.length}">http://127.0.0.1:${mediaServer.port}/OldMovie.mpg</res>
  </item>
</DIDL-Lite>''';
    final escaped = const HtmlEscape().convert(didl);
    browseXml =
        '''
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
  <s:Body><u:BrowseResponse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
    <Result>$escaped</Result>
    <NumberReturned>1</NumberReturned>
    <TotalMatches>1</TotalMatches>
  </u:BrowseResponse></s:Body>
</s:Envelope>''';

    final cacheDir = await Directory.systemTemp.createTemp('opx-dlna-cache-');
    addTearDown(() async {
      if (await cacheDir.exists()) await cacheDir.delete(recursive: true);
    });
    final pool = VideoCachePool(
      directory: () async => cacheDir,
      limitBytes: 16 * 1024 * 1024,
    );
    addTearDown(pool.close);

    final plugin = DlnaPlugin(config(), cachePool: pool);
    addTearDown(plugin.dispose);
    final ctx = CallContext.forInstance('dlna-1');

    final stream = await plugin.resolve(
      const ResolveRequest(ResourceRef('dlna-1', 'i:vid_cached')),
      ctx,
    );
    addTearDown(stream.release);
    // Routed through local StreamGateway with active VideoCacheSession read-ahead.
    expect(stream.uri.port, isNot(mediaServer.port));
    expect(stream.playhead, isNotNull);

    final http = HttpClient();
    addTearDown(() => http.close(force: true));

    Future<List<int>> fetchRange(int start, int end) async {
      final req = await http.getUrl(stream.uri);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final res = await req.close();
      expect(res.statusCode, HttpStatus.partialContent);
      return res.expand((c) => c).toList();
    }

    // First read fetches from DLNA server and populates VideoCachePool.
    final first = await fetchRange(0, 65535);
    expect(first, payload.sublist(0, 65536));
    expect(getCount, 1);

    // Second read of the same range is served entirely from local disk cache.
    final second = await fetchRange(0, 65535);
    expect(second, payload.sublist(0, 65536));
    expect(getCount, 1);

    // Cache stats reflect the stored DLNA blocks.
    final stats = await pool.stats();
    expect(stats.bytes, greaterThan(0));
  });
}
