import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

/// Scans the servers of restricted_folders.sh. Run that script, not this file.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const local = String.fromEnvironment('RESTRICTED_LOCAL');

  for (final (name, kind, address) in [
    ('local', SourceKind.local, local),
    ('smb', SourceKind.smb, 'smb://127.0.0.1:20446/media'),
    ('ftp', SourceKind.ftp, 'ftp://127.0.0.1:22123/media'),
    ('sftp', SourceKind.sftp, 'sftp://127.0.0.1:22224/media'),
    (
      'webdav, refused by rule',
      SourceKind.webdav,
      'http://127.0.0.1:28081/files/rule',
    ),
    (
      'webdav, another account wanted',
      SourceKind.webdav,
      'http://127.0.0.1:28081/files/account',
    ),
    (
      'webdav, file system',
      SourceKind.webdav,
      'http://127.0.0.1:28081/files/system',
    ),
    ('s3', SourceKind.s3, 'http://127.0.0.1:29001/media'),
  ]) {
    test(name, () async {
      HttpOverrides.global = null;
      final manager = SourceManager(
        configuration: SourceConfigurationService(sqlite3.openInMemory()),
      );
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(() async {
        await manager.dispose();
        library.close();
      });
      final signIn = kind != SourceKind.local && kind != SourceKind.s3;
      await manager.save(
        SourceConfig(
          id: 's',
          kind: kind,
          name: '',
          address: address,
          username: signIn ? 'openplayx-test' : '',
        ),
        signIn ? 'test-only-password' : '',
      );
      final top = await manager.browse('s', const BrowseRequest());
      final private = top.entries.where((e) => e.name == 'Private').firstOrNull;
      String? refusal;
      if (private != null) {
        try {
          final inside = await manager.browse(
            's',
            BrowseRequest(node: private.ref),
          );
          refusal = 'opened, ${inside.entries.length} entries';
        } on PluginException catch (error) {
          refusal = error.code;
        }
      }
      printOnFailure('Private: ${refusal ?? 'not listed'}');
      // ignore: avoid_print
      print('$name: Private is ${refusal ?? 'not listed'}');
      expect(refusal, isNot(startsWith('opened')));

      await library.scan(library.addFileSource('s'), manager);
      expect(
        library.db
            .select(
              'SELECT r.item FROM evidence e '
              'JOIN resources r ON r.id=e.resource_id WHERE e.available=1',
            )
            .map((r) => (r['item'] as String).split('/').last)
            .toSet(),
        {'one.mp4', 'three.mp4', 'top.mp4'},
      );
    });
  }
}
