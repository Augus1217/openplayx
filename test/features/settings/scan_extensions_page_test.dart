import '../../app_test_host.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/remote_access/remote_access_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/settings/scan_extensions_page.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  testWidgets('chips toggle presets, custom ones are added and saved', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final config = SourceConfigurationService(sqlite3.openInMemory());
    final manager = SourceManager(
      configuration: config,
      remoteAccess: RemoteAccessService.memory(),
    );
    await manager.save(
      const SourceConfig(
        id: 'nas',
        kind: SourceKind.jellyfin,
        name: 'NAS',
        address: 'http://nas.invalid:8096',
        userId: 'user',
      ),
      'token',
    );
    await manager.setScanExtensions(['mp4', 'mkv', 'strm']);
    addTearDown(() async {
      await manager.dispose();
      config.close();
    });
    await tester.pumpWidget(
      TestApp(home: ScanExtensionsPage(sources: manager)),
    );
    await tester.pumpAndSettle();

    // A non-preset value lands under Custom as a removable chip.
    expect(find.byKey(const ValueKey('scan-ext-strm')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('scan-ext-mkv')));
    await tester.tap(find.byKey(const ValueKey('scan-ext-flac')));
    await tester.ensureVisible(find.byKey(const ValueKey('scan-ext-input')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('scan-ext-input')),
      '.IMG',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('scan-ext-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('scan-ext-add')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('scan-ext-img')), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('scan-ext-input')), 'a_b');
    await tester.tap(find.byKey(const ValueKey('scan-ext-add')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('scan-ext-a_b')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('scan-ext-strm')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('scan-ext-save')));
    // Let scrolling and layout settle before tapping the save button.
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('scan-ext-save')));
    await tester.pumpAndSettle();
    expect(manager.scanExtensions, ['mp4', 'flac', 'img']);
  });

  testWidgets('restore defaults clears the global override for SMB', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final config = SourceConfigurationService(sqlite3.openInMemory());
    final manager = SourceManager(
      configuration: config,
      remoteAccess: RemoteAccessService.memory(),
    );
    addTearDown(() async {
      await manager.dispose();
      config.close();
    });
    await manager.save(
      const SourceConfig(
        id: 'smb',
        kind: SourceKind.smb,
        name: 'NAS',
        address: 'smb://nas.invalid/media',
      ),
      '',
    );
    await manager.setScanExtensions(['mp4', 'mkv']);
    expect(manager.scanExtensionsFor('smb'), isNot(contains('iso')));

    await tester.pumpWidget(
      TestApp(home: ScanExtensionsPage(sources: manager)),
    );
    await tester.pumpAndSettle();
    final restore = find.byKey(const ValueKey('scan-ext-defaults'));
    await tester.ensureVisible(restore);
    await tester.pumpAndSettle();
    await tester.tap(restore);
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('scan-ext-save'));
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(config.scanExtensions(), isNull);
    expect(manager.scanExtensionsFor('smb'), contains('iso'));
  });
}
