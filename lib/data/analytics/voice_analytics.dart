import 'dart:async';

import 'analytics_service.dart';
import 'failure_category.dart';

/// How one voice input ended. [errorCode] is a `VoiceFailure` code; what was
/// said never comes here. [recognition] is the time since recording stopped.
void reportVoiceInput(
  String purpose, {
  String? errorCode,
  bool cancelled = false,
  Duration? recognition,
}) => unawaited(
  AnalyticsService.instance.capture('voice_input_completed', {
    'voice_purpose': purpose,
    'status': cancelled
        ? 'cancelled'
        : errorCode == null
        ? 'success'
        : 'failed',
    if (!cancelled && errorCode != null)
      'error_category': analyticsFailureCategory(errorCode),
    'duration_ms': ?recognition?.inMilliseconds,
  }),
);
