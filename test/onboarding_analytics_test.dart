import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';
import 'package:openplayx/data/analytics/onboarding_analytics.dart';
import 'package:openplayx/data/remote_access/relay_subscription.dart';
import 'package:openplayx/data/remote_access/social_sign_in.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/sources/add_video_page.dart';
import 'package:openplayx/presentation/sources/controllers/source_form_controller.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import 'app_test_host.dart';

class _Manager extends SourceManager {
  Object? failure;
  Object? saveFailure;
  Completer<void>? pending;
  @override
  Future<void> load() async {}
  @override
  Future<String?> storedSecret(String id) async => null;
  @override
  Future<void> testDraft(SourceConfig draft, String secret) async {
    await pending?.future;
    if (failure case final error?) throw error;
  }

  @override
  Future<void> save(SourceConfig config, String secret) async {
    if (saveFailure case final error?) throw error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sent = <(String, Map<String, Object>)>[];
  setUp(() {
    sent.clear();
    AnalyticsService.instance.forwardTo(
      (event, properties) async => sent.add((event, properties)),
    );
  });
  Map<String, Object> last(String event) =>
      sent.lastWhere((e) => e.$1 == event).$2;

  test('leaving an untouched form reports its type and no input', () {
    SourceFormController(
      manager: _Manager(),
      initialKind: SourceKind.local,
      onFailure: (_) {},
    ).dispose();
    expect(sent.map((e) => e.$1), [
      'source_form_opened',
      'source_form_detail',
      'source_form_closed',
    ]);
    expect(last('source_form_detail'), {
      'source_type': 'local',
      'source_stage': 'blocked_on_exit',
      'source_field': 'folder',
    });
    expect(last('source_form_closed'), {
      'source_type': 'local',
      'form_step': 'opened',
      'input_started': false,
      'attempt_count': 0,
      'duration_ms': isA<int>(),
    });
  });

  test(
    'failed and successful attempts are reported without the address',
    () async {
      final manager = _Manager()
        ..failure = const PluginException(
          'authRequired',
          'secret-host refused',
        );
      final form = SourceFormController(
        manager: manager,
        initialKind: SourceKind.smb,
        onFailure: (_) {},
      );
      form.address.text = 'secret-host';
      form.username.text = 'secret-user';
      form.address.text = 'secret-host-corrected';
      expect(await form.save(), isFalse);
      expect(last('source_form_detail'), {
        'source_type': 'smb',
        'source_stage': 'connection_test',
        'status': 'failed',
        'error_category': 'authentication',
        'failure_reason': 'sign_in_required',
      });
      expect(last('source_connect_attempted'), {
        'source_type': 'smb',
        'status': 'failed',
        'error_category': 'authentication',
        'failure_reason': 'sign_in_required',
        'duration_ms': isA<int>(),
      });
      manager.failure = null;
      expect(await form.save(), isTrue);
      form.markAdded();
      form.dispose();
      expect(last('source_form_closed'), {
        'source_type': 'smb',
        'form_step': 'added',
        'input_started': true,
        'attempt_count': 2,
        'duration_ms': isA<int>(),
      });
      final populated = sent
          .where((e) => e.$2['source_stage'] == 'field_populated')
          .map((e) => e.$2['source_field']);
      expect(populated, ['address', 'username']);
      expect('$sent', isNot(contains('secret')));
    },
  );

  test(
    'a failed save is attributed after the connection test passed',
    () async {
      final manager = _Manager()
        ..saveFailure = const PluginException(
          'accessDenied',
          'private config path',
        );
      final form = SourceFormController(
        manager: manager,
        initialKind: SourceKind.smb,
        onFailure: (_) {},
      );
      form.address.text = 'private host';
      expect(await form.save(), isFalse);
      form.dispose();
      final outcomes = sent
          .where((e) => e.$1 == 'source_form_detail' && e.$2['status'] != null)
          .map((e) => (e.$2['source_stage'], e.$2['status']));
      expect(outcomes, [('connection_test', 'success'), ('save', 'failed')]);
      expect('$sent', isNot(contains('private')));
    },
  );

  test('closing the form gives up the attempt in progress', () async {
    final manager = _Manager()..pending = Completer();
    final form = SourceFormController(
      manager: manager,
      initialKind: SourceKind.smb,
      onFailure: (_) {},
    );
    form.address.text = 'nas';
    final saving = form.save();
    await Future<void>.delayed(Duration.zero);
    form.dispose();
    manager.pending!.complete();
    expect(await saving, isFalse);
    expect(
      sent.where((e) => e.$1 == 'source_connect_attempted').single.$2['status'],
      'cancelled',
    );
    expect(last('source_form_closed')['attempt_count'], 1);
  });

  test(
    'editing a source is a connection result, not an attempt to add one',
    () async {
      final manager = _Manager();
      final failures = <String>[];
      final form = SourceFormController(
        manager: manager,
        initial: const SourceConfig(
          id: 'nas',
          kind: SourceKind.smb,
          name: 'NAS',
          address: 'smb://nas',
          username: 'user',
          hasSecret: true,
        ),
        onFailure: (message) => failures.add(message),
      );
      form.address.text = 'nas';
      expect(await form.save(), isTrue, reason: '$failures');
      manager.failure = const PluginException('timeout', '');
      expect(await form.save(), isFalse);
      form.dispose();
      expect(
        [for (final (name, properties) in sent) (name, properties['status'])],
        [
          ('source_connection_completed', 'success'),
          ('source_connection_completed', 'failed'),
        ],
      );
    },
  );

  testWidgets('leaving the type list reports what was seen and focused', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(960, 540);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(TestApp(home: AddVideoPage(sources: _Manager())));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('add-video-s3'));
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    Focus.of(
      tester.element(
        find.descendant(of: row, matching: find.text(SourceKind.s3.label)),
      ),
    ).requestFocus();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    final closed = last('source_picker_closed');
    expect(closed['selected'], isFalse);
    expect(closed['focused_source_type'], 's3');
    expect(closed['scroll_percent'], greaterThan(80));
    expect(closed, isNot(contains('source_type')));
  });

  testWidgets('Android TV is its own platform', (tester) async {
    final service = AnalyticsService.instance;
    service.configure(television: true);
    addTearDown(() => service.configure(television: false));
    expect(
      service.platform,
      Platform.isAndroid ? 'android_tv' : Platform.operatingSystem,
    );
  });

  test('editing a saved source is not reported', () {
    SourceFormController(
      manager: _Manager(),
      initial: const SourceConfig(
        id: 'a',
        name: 'NAS',
        kind: SourceKind.smb,
        address: 'smb://nas/films',
      ),
      onFailure: (_) {},
    ).dispose();
    expect(sent, isEmpty);
  });

  test('provider sign-in reports success, cancel and failure', () async {
    await reportSignIn('apple', () async => true);
    expect(last('sign_in_completed')['status'], 'success');
    await reportSignIn('apple', () async => false);
    expect(last('sign_in_completed')['status'], 'cancelled');
    await expectLater(
      reportSignIn(
        'google',
        () async => throw const RelayApiException('invalid_login', 401),
      ),
      throwsA(isA<RelayApiException>()),
    );
    expect(last('sign_in_completed'), {
      'sign_in_method': 'google',
      'status': 'failed',
      'error_category': 'authentication',
    });
    expect(onboardingFailureCategory(const SocketException('x')), 'network');
    // An Apple account without an email used to be refused by the server.
    await expectLater(
      reportSignIn(
        'apple',
        () async => throw const RelayApiException('oauth_email_required', 400),
      ),
      throwsA(isA<RelayApiException>()),
    );
    expect(last('sign_in_completed'), {
      'sign_in_method': 'apple',
      'status': 'failed',
      'error_category': 'policy',
      'failure_reason': 'email_required',
    });
    for (final (code, reason) in [
      (AuthorizationErrorCode.failed, 'provider_failed'),
      (AuthorizationErrorCode.invalidResponse, 'invalid_response'),
      (AuthorizationErrorCode.notHandled, 'provider_not_handled'),
      (AuthorizationErrorCode.notInteractive, 'provider_not_interactive'),
      (AuthorizationErrorCode.unknown, 'provider_unknown'),
    ]) {
      await expectLater(
        reportSignIn('apple', () async => throw appleSignInFailure(code)),
        throwsA(isA<SocialSignInException>()),
      );
      expect(last('sign_in_completed'), {
        'sign_in_method': 'apple',
        'status': 'failed',
        'error_category': 'provider',
        'failure_reason': reason,
      });
    }
    expect(
      onboardingFailureCategory(const SocialSignInException('network')),
      'network',
    );
    reportWelcomeChoice('skip');
    expect(last('welcome_choice'), {'welcome_choice': 'skip'});
  });
}
