import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

/// Lists and reads the subtitles beside a film on the servers of
/// sidecar_subtitles.sh. Run that script, not this file.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const env = {
    'jellyfin': (
      String.fromEnvironment('JELLYFIN_USER_ID'),
      String.fromEnvironment('JELLYFIN_TOKEN'),
    ),
    'emby': (
      String.fromEnvironment('EMBY_USER_ID'),
      String.fromEnvironment('EMBY_TOKEN'),
    ),
  };

  // The subtitles of the film as language and text. Jellyfin and Plex look
  // only beside it and not in `Subs`, MiniDLNA only for the name of the film.
  const named = {'null: No language'};
  const beside = {...named, 'zh: 中文字幕', 'en: English subtitle'};
  // Plex also lists the files of other names.
  const all = {...beside, 'null: Of another film'};
  const files = {...beside, 'fr: Sous-titre'};

  for (final (kind, address, expected) in [
    (SourceKind.smb, 'smb://127.0.0.1:20447/media', files),
    (SourceKind.webdav, 'http://127.0.0.1:28082/media', files),
    (SourceKind.ftp, 'ftp://127.0.0.1:22125/media', files),
    (SourceKind.sftp, 'sftp://127.0.0.1:22226/media', files),
    (SourceKind.s3, 'http://127.0.0.1:29002/media', files),
    (SourceKind.jellyfin, 'http://127.0.0.1:28096', beside),
    (SourceKind.emby, 'http://127.0.0.1:28097', files),
    (SourceKind.plex, 'http://127.0.0.1:23240', all),
    (SourceKind.dlna, '', named),
  ]) {
    test(kind.name, () async {
      HttpOverrides.global = null;
      final manager = SourceManager(
        configuration: SourceConfigurationService(sqlite3.openInMemory()),
      );
      addTearDown(manager.dispose);
      final account = env[kind.name];
      const open = {SourceKind.plex, SourceKind.dlna};
      final relay = kind == SourceKind.dlna ? await _relayDlna() : null;
      if (relay != null) addTearDown(() => relay.close(force: true));
      await manager.save(
        SourceConfig(
          id: 's',
          kind: kind,
          name: '',
          address: relay == null
              ? address
              : 'http://127.0.0.1:${relay.port}/rootDesc.xml',
          username: open.contains(kind) ? '' : 'openplayx-test',
          userId: account?.$1 ?? '',
        ),
        account?.$2 ??
            switch (kind) {
              SourceKind.plex => 'test-token',
              SourceKind.dlna => '',
              _ => 'test-only-password',
            },
      );

      Future<SourceEntry?> find(ResourceRef? folder, int depth) async {
        final page = await manager.browse('s', BrowseRequest(node: folder));
        for (final entry in page.entries) {
          if (!entry.isFolder) {
            if (!entry.name.endsWith('.srt')) return entry;
          } else if (depth < 4) {
            final found = await find(entry.ref, depth + 1);
            if (found != null) return found;
          }
        }
        return null;
      }

      final film = await find(null, 0);
      expect(film, isNotNull);
      final stream = await manager.resolve(film!.ref);
      addTearDown(stream.release);
      final list = stream.subtitles;
      expect(list, isNotNull);
      final never = Completer<void>().future;
      final found = <String>{};
      for (final subtitle in await list!(never)) {
        final text = utf8.decode(await subtitle.read!(never));
        final lines = const LineSplitter()
            .convert(text)
            .where((l) => l.trim().isNotEmpty);
        // ignore: avoid_print
        print(
          '${kind.name}: ${subtitle.name} (${subtitle.language}, '
          'matches: ${subtitle.matchesTitle})',
        );
        expect(
          subtitle.matchesTitle,
          lines.last == 'No language' && kind != SourceKind.plex,
        );
        final language = switch (subtitle.language) {
          'zh' || 'chi' || 'zho' => 'zh',
          'en' || 'eng' => 'en',
          final other => other,
        };
        found.add('$language: ${lines.last}');
      }
      expect(found, expected);
    });
  }
}

/// MiniDLNA names the address of its container, which this computer cannot
/// reach. Passes requests on and puts its own address in the lists.
Future<HttpServer> _relayDlna() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = HttpClient();
  server.listen((request) async {
    final body = await request.expand((bytes) => bytes).toList();
    final upstream = await client.openUrl(
      request.method,
      Uri.parse('http://127.0.0.1:28200${request.uri}'),
    );
    for (final name in ['content-type', 'soapaction', 'range']) {
      final value = request.headers.value(name);
      if (value != null) upstream.headers.set(name, value);
    }
    upstream.contentLength = body.length;
    upstream.add(body);
    final answer = await upstream.close();
    var bytes = await answer.expand((bytes) => bytes).toList();
    final response = request.response..statusCode = answer.statusCode;
    for (final name in ['content-type', 'content-range', 'accept-ranges']) {
      final value = answer.headers.value(name);
      if (value != null) response.headers.set(name, value);
    }
    if ('${answer.headers.contentType}'.contains('xml')) {
      bytes = utf8.encode(
        utf8
            .decode(bytes)
            .replaceAll(
              RegExp(r'http://[\d.]+:8200/'),
              'http://127.0.0.1:${server.port}/',
            ),
      );
    }
    response.contentLength = request.method == 'HEAD'
        ? answer.contentLength
        : bytes.length;
    if (request.method != 'HEAD') response.add(bytes);
    await response.close();
  }, onDone: () => client.close(force: true));
  return server;
}
