import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/remote_access/relay_subscription.dart';
import 'package:openplayx/data/remote_access/remote_access_service.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/presentation/settings/connector_connection_details.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../../data/remote_access/relay_subscription_test.dart'
    show profile, joinSpace;
import 'network_source_form_test.dart' show chooseKind, openForm;
import 'source_flow_test.dart' show MemorySources;

const _supported = '远程访问支持 Jellyfin、Emby、Plex、SMB、WebDAV 和 SFTP。';

void main() {
  testWidgets('a forwarded service that no source can use says so', (
    tester,
  ) async {
    final db = sqlite3.openInMemory();
    final config = SourceConfigurationService(db);
    final remote = RemoteAccessService(
      db,
      spaceSubscription: RelaySubscription(
        db,
        namespace: 'sync_space',
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              ...profile(),
              'services': [
                {
                  'serviceId': 'service_a',
                  'remotePort': 18000,
                  'type': 'other_tcp',
                },
              ],
            }),
            200,
          ),
        ),
      ),
    );
    final manager = SourceManager(configuration: config, remoteAccess: remote);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await manager.dispose();
      config.close();
    });
    await tester.runAsync(() => joinSpace(remote));
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ConnectorConnectionDetails(sources: manager),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final details = find.byKey(const ValueKey('remote-connection-details'));
    await tester.ensureVisible(details);
    await tester.tap(details);
    await tester.pumpAndSettle();
    expect(find.text(_supported), findsOneWidget);
  });

  for (final kind in ['S3', 'FTP']) {
    testWidgets('$kind explains that the Connector does not carry it', (
      tester,
    ) async {
      final sources = MemorySources()
        ..network = const RemoteNetwork(
          outbound: {
            'type': 'vless',
            'server': 'relay.example',
            'server_port': 443,
            'tls': {'enabled': true, 'server_name': 'relay.example'},
          },
          credential: {'uuid': '11111111-1111-4111-8111-111111111111'},
          proxies: [RemoteProxy('smb', 18445)],
        );
      await openForm(tester, sources);
      await chooseKind(tester, kind);
      await tester.ensureVisible(find.text('高级'));
      await tester.tap(find.text('高级'));
      await tester.pumpAndSettle();
      expect(find.text(_supported), findsOneWidget);
    });
  }
}
