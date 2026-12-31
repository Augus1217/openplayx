import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/capabilities/source_capability.dart';
import '../remote_access/relay_subscription.dart';
import '../remote_access/social_sign_in.dart';
import 'analytics_service.dart';
import 'failure_category.dart';
import 'failure_reason.dart';

/// Bounded category of a sign-in or connection error; its message, address
/// and account never leave the call site.
String onboardingFailureCategory(Object error) => switch (error) {
  FormatException() => 'invalid_input',
  TimeoutException() => 'timeout',
  SocketException() ||
  HandshakeException() ||
  http.ClientException() => 'network',
  RelayApiException(:final code, :final status) =>
    status == 0
        ? 'network'
        : status >= 500
        ? 'provider'
        : status == 401 || status == 403 || code == 'invalid_login'
        ? 'authentication'
        : code == 'oauth_email_required'
        ? 'policy'
        : analyticsFailureCategory(code),
  SocialSignInException(:final code) => switch (code) {
    'oauth_not_configured' => 'configuration',
    'network' => 'network',
    'oauth_failed' => 'provider',
    _ => analyticsFailureCategory(code),
  },
  PluginException(:final code) => analyticsFailureCategory(code),
  _ => 'unknown',
};

/// What exactly was wrong, when the provider or the server says so.
String? signInFailureReason(Object? error) => switch (error) {
  SocialSignInException(:final reason) => reason,
  RelayApiException(code: 'oauth_email_required') => 'email_required',
  _ => null,
};

/// What a new installation picked on the welcome page.
void reportWelcomeChoice(String choice) => unawaited(
  AnalyticsService.instance.capture('welcome_choice', {
    'welcome_choice': choice,
  }),
);

void reportSignInResult(
  String method,
  String status, {
  Object? error,
  String? category,
  bool? inputStarted,
}) => unawaited(
  AnalyticsService.instance.capture('sign_in_completed', {
    'sign_in_method': method,
    'status': status,
    if (category != null)
      'error_category': category
    else if (error != null)
      'error_category': onboardingFailureCategory(error),
    'failure_reason': ?signInFailureReason(error),
    'input_started': ?inputStarted,
  }),
);

/// Runs a provider sign-in, where false means the user cancelled.
Future<bool> reportSignIn(String method, Future<bool> Function() signIn) async {
  try {
    final done = await signIn();
    reportSignInResult(method, done ? 'success' : 'cancelled');
    return done;
  } catch (error) {
    reportSignInResult(method, 'failed', error: error);
    rethrow;
  }
}

/// How far a new source got, in order. Only the furthest step is reported.
enum SourceFormStep {
  opened('opened'),
  input('input'),
  signIn('sign_in'),
  connectFailed('connect_failed'),
  connected('connected'),
  added('added');

  const SourceFormStep(this.value);
  final String value;
}

/// One visit to the form that adds a source: which type was chosen, how each
/// connection attempt ended, and where the user left.
class SourceFormAnalytics {
  /// With [editing], a form for a source that already exists: only its
  /// connection attempts count, as `source_connection_completed`.
  SourceFormAnalytics({this.editing = false});
  final bool editing;
  final _open = Stopwatch()..start();
  var _step = SourceFormStep.opened;
  int _attempts = 0;
  bool _inputStarted = false, _closed = false;

  void opened(String sourceType) {
    if (editing) return;
    unawaited(
      AnalyticsService.instance.capture('source_form_opened', {
        'source_type': sourceType,
      }),
    );
  }

  final _populatedFields = <(String, String)>{};

  void populated(String sourceType, String field) {
    reached(SourceFormStep.input);
    if (_populatedFields.add((sourceType, field))) {
      detail(sourceType, 'field_populated', field: field);
    }
  }

  void detail(
    String sourceType,
    String stage, {
    String? field,
    String? status,
    Object? error,
    String? reason,
  }) {
    if (editing || _closed) return;
    unawaited(
      AnalyticsService.instance.capture('source_form_detail', {
        'source_type': sourceType,
        'source_stage': stage,
        'source_field': ?field,
        'status': ?status,
        if (error != null) 'error_category': onboardingFailureCategory(error),
        'failure_reason':
            ?(reason ?? (error == null ? null : failureReason(error))),
      }),
    );
  }

  void reached(SourceFormStep step) {
    if (step == SourceFormStep.input) _inputStarted = true;
    if (step.index > _step.index) _step = step;
  }

  /// Covers everything behind the connect button, including input checks and
  /// media server sign-in, which happen before the connection test.
  /// [cancelled] when the form was closed before it ended.
  void attempted(
    String sourceType,
    Duration duration, {
    Object? error,
    bool cancelled = false,
  }) {
    _attempts++;
    if (!cancelled) {
      reached(
        error == null ? SourceFormStep.connected : SourceFormStep.connectFailed,
      );
    }
    final properties = {
      'source_type': sourceType,
      'status': cancelled
          ? 'cancelled'
          : error == null
          ? 'success'
          : 'failed',
      'duration_ms': duration.inMilliseconds,
      if (error != null) ...{
        'error_category': onboardingFailureCategory(error),
        'failure_reason': ?failureReason(error),
      },
    };
    unawaited(
      editing
          ? AnalyticsService.instance.capture(
              'source_connection_completed',
              properties,
            )
          : AnalyticsService.instance.capture(
              'source_connect_attempted',
              properties,
            ),
    );
  }

  void closed(String sourceType) {
    if (_closed || editing) return;
    _closed = true;
    unawaited(
      AnalyticsService.instance.capture('source_form_closed', {
        'source_type': sourceType,
        'form_step': _step.value,
        'input_started': _inputStarted,
        'attempt_count': _attempts,
        'duration_ms': _open.elapsedMilliseconds,
      }),
    );
  }
}

/// One visit to the page that lists source types. Tells leaving after seeing
/// every type from leaving without looking further down.
class SourcePickerAnalytics {
  double _seen = 0;
  String? _focused, _selected;

  void scrolled(double seenEnd, double total) {
    if (total <= 0) return;
    final percent = (seenEnd / total * 100).clamp(0, 100).toDouble();
    if (percent > _seen) _seen = percent;
  }

  void focused(String sourceType) => _focused = sourceType;
  void selected(String sourceType) => _selected = sourceType;

  void closed() => unawaited(
    AnalyticsService.instance.capture('source_picker_closed', {
      'selected': _selected != null,
      'source_type': ?_selected,
      'focused_source_type': ?_focused,
      'scroll_percent': _seen.round(),
    }),
  );
}
