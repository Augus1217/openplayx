import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'SourceManager saves local source when openplayx/source_access is missing (tvOS)',
    () async {
      const channel = MethodChannel('openplayx/source_access');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            throw MissingPluginException('No implementation for ${call.method}');
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      final dir = await Directory.systemTemp.createTemp('opx_src_tvos_');
      addTearDown(() => dir.delete(recursive: true));

      final configService = SourceConfigurationService(sqlite3.openInMemory());
      final manager = SourceManager(configuration: configService);
      addTearDown(manager.dispose);

      await manager.save(
        SourceConfig(
          id: 'snapshot-media',
          name: 'Sample Media',
          kind: SourceKind.local,
          address: dir.path,
        ),
        '',
      );

      final saved = manager.configs.where((c) => c.id == 'snapshot-media').first;
      expect(saved.address, dir.path);
      expect(saved.bookmark, isNull);
    },
  );
}
