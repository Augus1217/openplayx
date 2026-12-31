import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/capabilities/web_playback/web_playback_catalog.dart';
import 'package:openplayx/capabilities/web_playback/web_playback_service.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../support/library_test_helpers.dart';

class _Sources extends SourceManager {
  final reports = <(int, bool)>[];
  int released = 0;
  @override
  Future<PlayableStream> resolve(ResourceRef resource) async => PlayableStream(
    Uri.file('/films/a.mp4'),
    watchState: const SourceWatchState(
      position: Duration(minutes: 10),
      duration: Duration(hours: 1),
    ),
    progress: (position, _, {required paused, required completed}) async =>
        reports.add((position.inSeconds, completed)),
    release: () async => released++,
  );
}

void main() {
  test(
    'the browser goes on where the media server is and reports to it',
    () async {
      final library = LibraryService(sqlite3.openInMemory());
      final sources = _Sources();
      final scope = library.addFileSource('a', name: 'Movies');
      const ref = ResourceRef('a', '/films/a.mp4');
      addToLibrary(
        library,
        library.register(const SourceEntry(ref, 'a.mp4', isFolder: false)),
        fileSource: scope,
      );
      final service = WebPlaybackService(
        LibraryWebPlaybackCatalog(library, sources),
      );
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await service.shutdown();
        service.dispose();
        library.close();
        await sources.dispose();
      });
      await service.start(InternetAddress.loopbackIPv4, port: 0);
      await service.setSharedScopes({scope});

      Cookie? cookie;
      Future<Map<String, dynamic>> send(
        String method,
        String path, [
        Object? body,
      ]) async {
        final r = await client.openUrl(
          method,
          Uri.parse('${service.address}$path'),
        );
        if (cookie case final c?)
          r.headers.set('Cookie', '${c.name}=${c.value}');
        r.headers.set('X-OpenPlayX', '1');
        r.headers.contentType = ContentType.json;
        if (body != null) r.write(jsonEncode(body));
        final response = await r.close();
        cookie ??= response.cookies.firstOrNull;
        final text = await utf8.decoder.bind(response).join();
        expect(response.statusCode, 200, reason: text);
        return text.isEmpty ? {} : jsonDecode(text) as Map<String, dynamic>;
      }

      await send('POST', '/api/pair', {
        'code': service.pairingCode,
        'device': 'Living room',
      });
      final id = library.resourceFor(ref)!['id'];
      final session = await send('POST', '/api/playback', {'id': id});
      expect(session['positionMs'], 600000);

      Future<void> at(int seconds, {bool completed = false}) =>
          send('POST', '/api/playback/${session['id']}/progress', {
            'positionMs': seconds * 1000,
            'durationMs': 3600000,
            'completed': completed,
          });
      await at(605);
      await at(610);
      expect(sources.reports, [(605, false)]);
      await at(3600, completed: true);
      expect(sources.reports.last, (3600, true));
      await at(20);
      await at(25);
      await service.stop();
      expect(sources.reports.last, (25, false));
      expect(sources.released, 1);
    },
  );
}
