import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:openplayx/capabilities/space/space_model.dart';
import 'package:openplayx/data/remote_access/relay_subscription.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:openplayx/presentation/settings/space_password_page.dart';

import '../../app_test_host.dart';
import '../../data/sync/account_sync_test.dart' show setup;

const _key =
    'OPX1.ee0bcaa2-b92f-44fa-9919-e1cdc2f0aded.'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

class _Space extends SpaceModel {
  _Space(super.service);
  final calls = <String>[];
  Object? failure;

  @override
  Future<void> recover(
    String key, {
    bool reactivate = false,
    String? expectedSpace,
  }) async {
    calls.add(key);
    if (failure case final error?) throw error;
  }
}

void main() {
  final input = find.byKey(const ValueKey('sync-space-recovery-input'));
  final submit = find.byKey(const ValueKey('sync-space-recovery-submit'));

  Future<(_Space, AppLocalizations)> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final space = _Space(setup((_) async => http.Response('{}', 200)).sync);
    addTearDown(space.dispose);
    await tester.pumpWidget(
      TestApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push<bool>(
              MaterialPageRoute(
                builder: (_) => SpacePasswordPage(space: space, recover: true),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(
      tester.element(find.byType(SpacePasswordPage)),
    );
    await tester.tap(find.text(l.flowDetails));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.spacePasswordLegacyRecovery));
    await tester.pumpAndSettle();
    return (space, l);
  }

  testWidgets('a malformed key is reported in the dialog and can be fixed', (
    tester,
  ) async {
    final (space, l) = await open(tester);
    for (final bad in ['', 'not a key']) {
      await tester.enterText(input, bad);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text(l.syncSpaceRecoveryKeyFormat), findsOneWidget);
      expect(tester.widget<TextField>(input).controller!.text, bad);
      expect(space.calls, isEmpty);
    }

    await tester.enterText(input, ' $_key\n');
    await tester.pump();
    expect(find.text(l.syncSpaceRecoveryKeyFormat), findsNothing);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(space.calls, [_key]);
    expect(find.byType(SpacePasswordPage), findsNothing);
  });

  testWidgets('rejected keys and network failures are shown on the page', (
    tester,
  ) async {
    final (space, l) = await open(tester);
    final failures = <Object, String>{
      const RelayApiException('invalid_recovery_key', 401):
          l.syncSpaceRecoveryKeyInvalid,
      const RelayApiException('network_error', 0): l.syncFailureNetwork,
      Exception('unexpected'): l.syncFailureUnavailable,
    };
    var first = true;
    for (final MapEntry(key: failure, value: message) in failures.entries) {
      if (!first) {
        await tester.tap(find.text(l.spacePasswordLegacyRecovery));
        await tester.pumpAndSettle();
      }
      first = false;
      space.failure = failure;
      await tester.enterText(input, _key);
      await tester.tap(submit);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text(message), findsOneWidget);
      expect(find.byType(SpacePasswordPage), findsOneWidget);
    }
  });
}
