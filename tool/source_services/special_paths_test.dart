import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/sources/controllers/source_form_controller.dart';
import 'package:sqlite3/sqlite3.dart';

/// Pastes addresses into the source form, saves them and opens the folder on
/// the servers of special_paths.sh. Run that script, not this file.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final video = File('test/fixtures/test_video_short.mp4').readAsBytesSync();
  const spaces = 'My Movies 电影', signs = '100% #1 a+b', escaped = 'My%20Movies';
  final encoded = {
    for (final name in [spaces, signs, escaped])
      name: Uri.encodeComponent(name),
  };

  for (final (kind, port) in [
    (SourceKind.smb, 20445),
    (SourceKind.webdav, 28080),
    (SourceKind.ftp, 22121),
    (SourceKind.sftp, 22222),
    (SourceKind.s3, 29000),
  ]) {
    final root = '${kind.scheme}://127.0.0.1:$port/media';
    for (final (input, folder) in [
      ('$root/$spaces', spaces),
      for (final MapEntry(:key, :value) in encoded.entries)
        ('$root/$value', key),
      // No query or fragment exists here, so `#` needs no escape.
      if (!kind.isHttp) ('$root/100%25 #1 a+b', signs),
      if (kind == SourceKind.smb)
        for (final name in encoded.keys) ('\\\\127.0.0.1\\media\\$name', name),
    ]) {
      test('${kind.name} $input', () async {
        HttpOverrides.global = null;
        final manager = SourceManager(
          configuration: SourceConfigurationService(sqlite3.openInMemory()),
        );
        addTearDown(manager.dispose);
        final form = SourceFormController(
          manager: manager,
          initialKind: kind,
          onFailure: fail,
        );
        addTearDown(form.dispose);
        form.address.text = input;
        form.normalizeAddress();
        expect(form.path.text, 'media/$folder');
        // A Windows path has no port.
        form.port.text = '$port';
        form.username.text = 'openplayx-test';
        form.password.text = 'test-only-password';
        expect(await form.save(), isTrue);

        Future<void> opens() async {
          final page = await manager.browse(
            manager.configs.single.id,
            const BrowseRequest(limit: 10),
          );
          expect(
            [for (final e in page.entries) e.name],
            ['test_video_short.mp4'],
          );
          final stream = await manager.resolve(page.entries.single.ref);
          final client = HttpClient();
          try {
            final request = await client.getUrl(stream.uri);
            request.headers.set('Range', 'bytes=1024-2047');
            final response = await request.close();
            expect(
              await response.expand((bytes) => bytes).toList(),
              video.sublist(1024, 2048),
            );
          } finally {
            client.close(force: true);
            await stream.release();
          }
        }

        await opens();
        final address = manager.configs.single.address;
        final edit = SourceFormController(
          manager: manager,
          initial: manager.configs.single,
          onFailure: fail,
        );
        addTearDown(edit.dispose);
        expect(edit.path.text, 'media/$folder');
        expect(await edit.save(), isTrue);
        expect(manager.configs.single.address, address);
        await opens();
      });
    }
  }
}
