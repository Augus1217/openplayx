import '../../app_test_host.dart';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/lan_service_discovery.dart';
import 'package:openplayx/l10n/generated/app_localizations.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/sources/source_instance_form.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import 'source_flow_test.dart' show MemorySources, continueSourceForm;

Future<void> openForm(
  WidgetTester tester,
  MemorySources sources, {
  Future<List<DlnaDevice>> Function()? discover,
  Future<List<DiscoveredLanService>> Function(SourceKind kind)? discoverLan,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1000, 1400);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    TestApp(
      home: Builder(
        builder: (context) => Center(
          child: ShadButton(
            onPressed: () => Navigator.of(context).push<bool>(
              MaterialPageRoute(
                builder: (_) => SourceInstanceForm(
                  manager: sources,
                  discoverDlna: discover,
                  discoverLan: discoverLan,
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> chooseKind(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(const ValueKey('source-kind')));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(label).last);
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

class _GuidedSources extends MemorySources {
  final checkedAddresses = <String>[];
  final attemptedSecrets = <String>[];

  @override
  Future<void> checkDraftAddress(SourceConfig config) async {
    checkedAddresses.add(config.address);
    if (Uri.parse(config.address).host == 'offline.test') {
      throw const PluginException('networkUnavailable', 'Server unavailable');
    }
  }

  @override
  Future<void> testDraft(SourceConfig config, String secret) async {
    attemptedSecrets.add(secret);
    if (secret == 'incorrect') {
      throw const PluginException('authRequired', 'Check your credentials');
    }
  }
}

void main() {
  testWidgets('LAN prompt precedes saving and skips local and cloud forms', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const channel = MethodChannel('openplayx/local_network');
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      );
    });
    final sources = MemorySources();
    await openForm(tester, sources);
    expect(calls, isEmpty);
    await chooseKind(tester, 'OneDrive');
    expect(calls, isEmpty);
    await chooseKind(tester, 'S3');
    expect(calls, isEmpty);
    await chooseKind(tester, 'SMB');
    expect(calls.map((call) => call.method), ['request']);
    expect(sources.saved, isEmpty);
    await chooseKind(tester, 'DLNA');
    expect(calls, hasLength(1));
  });

  testWidgets('available source kinds are offered with their icons', (
    tester,
  ) async {
    await openForm(tester, MemorySources());
    await tester.tap(find.byKey(const ValueKey('source-kind')));
    await tester.pumpAndSettle();
    for (final label in [
      'SMB',
      'WebDAV',
      'OneDrive',
      'Dropbox',
      'FTP',
      'SFTP',
      'S3',
      'Plex',
      'Jellyfin',
      'Emby',
      'DLNA',
    ]) {
      expect(find.text(label), findsWidgets, reason: label);
    }
  });

  testWidgets('address and account failures keep users on the relevant step', (
    tester,
  ) async {
    final sources = _GuidedSources();
    addTearDown(sources.dispose);
    await openForm(tester, sources);
    await chooseKind(tester, 'WebDAV');

    final l = AppLocalizations.of(
      tester.element(find.byType(SourceInstanceForm)),
    );
    final address = find.byKey(ValueKey(l.address));
    final username = find.byKey(ValueKey(l.username));
    final password = find.byKey(ValueKey(l.password));
    final save = find.byKey(const ValueKey('source-save'));
    final advanced = find.byKey(const ValueKey('advanced-webdav'));

    expect(advanced, findsOneWidget);
    expect(username, findsNothing);
    expect(save, findsNothing);
    await tester.enterText(address, 'ftp://offline.test/dav');
    await continueSourceForm(tester);
    expect(find.text(l.errInvalidHost), findsOneWidget);
    expect(sources.checkedAddresses, isEmpty);

    await tester.enterText(address, 'https://offline.test/dav');
    await continueSourceForm(tester);
    expect(find.text('Server unavailable'), findsOneWidget);
    expect(username, findsNothing);
    expect(sources.attemptedSecrets, isEmpty);
    expect(sources.saved, isEmpty);

    await tester.enterText(address, 'https://online.test:8443/dav');
    await continueSourceForm(tester);
    expect(find.text('Server unavailable'), findsNothing);
    expect(advanced, findsOneWidget);
    expect(address, findsNothing);
    await tester.enterText(username, 'viewer');
    await tester.enterText(password, 'incorrect');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(find.text('Check your credentials'), findsOneWidget);
    expect(address, findsNothing);
    expect(sources.saved, isEmpty);
    expect(sources.attemptedSecrets, ['incorrect']);
    expect(sources.checkedAddresses, [
      'https://offline.test/dav',
      'https://online.test:8443/dav',
    ]);

    final back = find.byKey(const ValueKey('source-back'));
    await tester.ensureVisible(back);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(address, findsOneWidget);
    expect(find.text('Check your credentials'), findsNothing);
    await tester.enterText(address, 'https://correct.test:8443/dav');
    await continueSourceForm(tester);
    final usernameInput = find.descendant(
      of: username,
      matching: find.byType(EditableText),
    );
    expect(
      tester.widget<EditableText>(usernameInput).controller.text,
      'viewer',
    );

    await tester.enterText(password, 'secret');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(sources.checkedAddresses.last, 'https://correct.test:8443/dav');
    expect(sources.attemptedSecrets, ['incorrect', 'secret']);
    expect(sources.saved.single.address, 'https://correct.test:8443/dav');
    expect(sources.saved.single.username, 'viewer');
    expect(sources.secrets.single, 'secret');
  });

  testWidgets('selecting SMB guest access does not send typed credentials', (
    tester,
  ) async {
    final sources = _GuidedSources();
    addTearDown(sources.dispose);
    await openForm(tester, sources);
    await chooseKind(tester, 'SMB');

    final l = AppLocalizations.of(
      tester.element(find.byType(SourceInstanceForm)),
    );
    final username = find.byKey(ValueKey(l.username));
    final password = find.byKey(ValueKey(l.password));
    await tester.enterText(
      find.byKey(ValueKey(l.address)),
      'smb://nas.test/Movies',
    );
    await continueSourceForm(tester);
    await tester.enterText(username, 'viewer');
    await tester.enterText(password, 'incorrect');
    await tester.tap(find.byKey(const ValueKey('source-auth-mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.sourceGuestAccess).last);
    await tester.pumpAndSettle();
    expect(username, findsNothing);
    expect(password, findsNothing);

    final save = find.byKey(const ValueKey('source-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(sources.attemptedSecrets, ['']);
    expect(sources.saved.single.username, isEmpty);
    expect(sources.secrets.single, isEmpty);
  });

  testWidgets('WebDAV saves address, username and password', (tester) async {
    final sources = MemorySources();
    await openForm(tester, sources);
    await chooseKind(tester, 'WebDAV');
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), 'https://dav.example.com/remote');
    await continueSourceForm(tester);
    await tester.enterText(fields.at(0), 'viewer');
    await tester.enterText(fields.at(1), 'secret');
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('source-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    final saved = sources.saved.single;
    expect(saved.kind, SourceKind.webdav);
    expect(saved.address, 'https://dav.example.com/remote');
    expect(saved.username, 'viewer');
    expect(sources.secrets.single, 'secret');
  });

  testWidgets('Jianguoyun preset keeps WebDAV protocol and default folder', (
    tester,
  ) async {
    final sources = MemorySources();
    await openForm(tester, sources);
    await chooseKind(tester, 'WebDAV');
    await tester.tap(find.text('自定义 WebDAV'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('坚果云').last);
    await tester.pumpAndSettle();
    final fields = find.byType(EditableText);
    await continueSourceForm(tester);
    await tester.enterText(fields.at(0), 'account@example.com');
    await tester.enterText(fields.at(1), 'app-password');
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    final saved = sources.saved.single;
    expect(saved.kind, SourceKind.webdav);
    expect(saved.presetId, 'jianguoyun');
    expect(saved.address, 'https://dav.jianguoyun.com/dav');
    expect(saved.typeLabel, '坚果云');
  });

  testWidgets(
    '123 preset leaves endpoint empty and explains account entitlement',
    (tester) async {
      await openForm(tester, MemorySources());
      await chooseKind(tester, 'WebDAV');
      await tester.tap(find.text('自定义 WebDAV'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('123 云盘').last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText).at(0))
            .controller
            .text,
        isEmpty,
      );
      expect(find.textContaining('WebDAV 权益'), findsOneWidget);
    },
  );

  testWidgets(
    'cloud form offers browser sign-in without developer key or password fields',
    (tester) async {
      await openForm(tester, MemorySources());
      await chooseKind(tester, 'OneDrive');
      expect(find.text('使用浏览器登录'), findsOneWidget);
      expect(find.byType(EditableText), findsNothing);
      await tester.tap(find.byKey(const ValueKey('advanced-onedrive')));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester
            .widget<ShadButton>(find.byKey(const ValueKey('source-save')))
            .enabled,
        isFalse,
      );
    },
  );

  testWidgets('S3 shows key, region and bucket fields', (tester) async {
    final sources = MemorySources();
    await openForm(tester, sources);
    await chooseKind(tester, 'S3');
    expect(find.text('Access Key ID'), findsNothing);
    expect(find.text('Secret Access Key'), findsNothing);
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(0), 'http://minio.lan:9000');
    await tester.enterText(fields.at(1), 'media/movies');
    await tester.enterText(fields.at(2), 'eu-west-1');
    await continueSourceForm(tester);
    expect(find.text('Access Key ID'), findsOneWidget);
    expect(find.text('Secret Access Key'), findsOneWidget);
    await tester.enterText(fields.at(0), 'key');
    await tester.enterText(fields.at(1), 'secret');
    await tester.pumpAndSettle();
    final save = find.byKey(const ValueKey('source-save'));
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    final saved = sources.saved.single;
    expect(saved.address, 'http://minio.lan:9000/media/movies');
    expect(saved.domain, 'eu-west-1');
    expect(saved.rootPath, '/media/movies');
  });

  testWidgets('DLNA picks a discovered device', (tester) async {
    final sources = MemorySources();
    await openForm(
      tester,
      sources,
      discover: () async => [
        DlnaDevice('客厅 NAS', Uri.parse('http://192.168.1.5:8200/rootDesc.xml')),
      ],
    );
    await chooseKind(tester, 'DLNA');
    // Auto-searches on opening DLNA without tapping Search.
    expect(find.text('客厅 NAS'), findsWidgets); // row + name hint
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    final saved = sources.saved.single;
    expect(saved.kind, SourceKind.dlna);
    expect(saved.configuredName, '客厅 NAS');
    expect(saved.address, 'http://192.168.1.5:8200/rootDesc.xml');
    expect(sources.secrets.single, '');
  });

  testWidgets('Step 1 LAN discovery scans and fills the server address', (
    tester,
  ) async {
    final sources = _GuidedSources();
    await openForm(
      tester,
      sources,
      discoverLan: (kind) async => [
        if (kind == SourceKind.smb) ...const [
          DiscoveredLanService(
            kind: SourceKind.smb,
            name: 'Home NAS',
            address: 'smb://192.168.1.211',
            host: '192.168.1.211',
            port: 445,
          ),
          DiscoveredLanService(
            kind: SourceKind.smb,
            name: 'Media PC',
            address: 'smb://192.168.1.212',
            host: '192.168.1.212',
            port: 445,
          ),
        ],
      ],
    );
    await chooseKind(tester, 'S3');
    expect(find.byKey(const ValueKey('source-lan-scan')), findsNothing);

    await chooseKind(tester, 'SMB');
    expect(find.byKey(const ValueKey('source-lan-scan')), findsOneWidget);
    // Auto-scans immediately when opening Step 1 without tapping Search.
    expect(find.text('Home NAS'), findsOneWidget);
    expect(find.text('Media PC'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('lan-service-smb://192.168.1.211')));
    await tester.pumpAndSettle();

    final addressField = tester.widget<EditableText>(
      find.byType(EditableText).first,
    );
    expect(addressField.controller.text, 'smb://192.168.1.211');
  });
}
