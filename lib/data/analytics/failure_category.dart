/// Converts internal error codes into a bounded analytics value. Messages and
/// provider-supplied codes never leave the call site.
String analyticsFailureCategory(String? code) => switch (code) {
  'configurationRequired' ||
  'missingKey' ||
  'settings' ||
  'recorderMissing' ||
  'backend_not_configured' ||
  'backend_disabled' ||
  'backend_unauthorized' ||
  'model_missing' ||
  'model_not_installed' ||
  'model_not_on_service' ||
  'model_unavailable' ||
  'model_unknown' ||
  'token_missing' ||
  'invalid_url' ||
  'https_required' ||
  'incompatible' ||
  'disabled' ||
  'identityConflict' ||
  'localIdentityUnavailable' ||
  'serviceIdentityMismatch' ||
  'remoteUnavailable' => 'configuration',
  'authRequired' ||
  'authenticationFailed' ||
  'authentication' ||
  'unauthorized' ||
  'external_http_403' ||
  'external_unauthorized' => 'authentication',
  'timeout' ||
  'requestTimeout' ||
  'turnTimeout' ||
  'upstream_timeout' ||
  'backend_timeout' ||
  'external_http_504' ||
  'external_timeout' => 'timeout',
  'networkUnavailable' ||
  'network_unavailable' ||
  'unreachable' ||
  'remoteCoreUnavailable' ||
  'remoteConnectionFailed' ||
  'tls_failed' ||
  'tls_verification_failed' ||
  'backend_unreachable' ||
  'external_unreachable' ||
  'external_tls_failed' => 'network',
  'cellularDenied' ||
  'networkPolicyUnavailable' ||
  'sourceNotWritable' ||
  'permission' ||
  'access_denied' ||
  'upload_not_authorized' ||
  'permissionDenied' => 'policy',
  'protocolMismatch' ||
  'incompleteResponse' ||
  'emptyResponse' ||
  'incompleteToolCall' ||
  'invalidCallIds' ||
  'textToolCall' ||
  'invalidArtwork' ||
  'transcript_empty' ||
  'result_invalid' ||
  'invalidMetadata' ||
  'lengthMismatch' ||
  'external_invalid_response' => 'protocol',
  'requestBudget' ||
  'outputLimit' ||
  'tokenBudget' ||
  'toolBudget' ||
  'contextBudget' ||
  'platform_quota_exceeded' ||
  'quotaExceeded' => 'budget',
  'providerRequestFailed' ||
  'providerUnavailable' ||
  'providerError' ||
  'recognition' ||
  'transcription' ||
  'recognition_failed' ||
  'backend_busy' ||
  'backend_error' ||
  'backend_rejected' ||
  'backend_unavailable' ||
  'engine_unavailable' ||
  'nativeFailure' ||
  'unavailable' ||
  'busy' ||
  'providerBusy' ||
  'requestRateLimited' ||
  'dailyQuotaExceeded' ||
  'rateLimited' ||
  'external_http_429' ||
  'external_http_500' ||
  'external_http_502' ||
  'external_http_503' ||
  'external_tool_error' => 'provider',
  'notFound' ||
  'not_found' ||
  'resource_unavailable' ||
  'audio_unavailable' ||
  'transcript_unavailable' => 'not_found',
  'unsupported' ||
  'no_audio_track' ||
  'audio_track_changed' ||
  'audio_not_decodable' ||
  'audio_format_unsupported' ||
  'language_unsupported' ||
  'inputUnsupported' ||
  'ffmpeg_unavailable' ||
  'audio_format_invalid' => 'unsupported',
  'invalidInput' ||
  'invalid_range' ||
  'range_outside_media' ||
  'duration_unknown' ||
  'empty' ||
  'nothingHeard' ||
  'invalidArgument' ||
  'audio_too_long' ||
  'upload_too_large' ||
  'tooLarge' => 'invalid_input',
  'cancelled' => 'cancelled',
  'conflict' ||
  'resumeConflict' ||
  'writeFailed' ||
  'storage_unavailable' ||
  'no_space' ||
  'historySaveFailed' => 'storage',
  _ => 'unknown',
};
