import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/capabilities/source_capability.dart';
import 'failure_category.dart';

/// Why something could not be opened, in more detail than its category. Read
/// from the kind of error only: messages, addresses and paths are never used.
String? failureReason(Object error) => switch (error) {
  PluginException(:final reason?) => reason,
  PluginException(:final code) => switch (code) {
    'notFound' => 'file_missing',
    'permissionDenied' => 'access_denied',
    'authRequired' => 'sign_in_required',
    'timeout' => 'timeout',
    _ => null,
  },
  PathNotFoundException() => 'file_missing',
  PathAccessException() => 'access_denied',
  FileSystemException() => 'storage_error',
  TimeoutException() => 'timeout',
  TlsException() => 'tls',
  SocketException(:final osError, :final message) =>
    message.startsWith('Failed host lookup')
        ? 'host_lookup'
        : _refused.contains(osError?.errorCode)
        ? 'connection_refused'
        : 'unreachable',
  http.ClientException() => 'unreachable',
  HttpException() || FormatException() || TypeError() => 'invalid_response',
  _ => 'other',
};

/// ECONNREFUSED on macOS and iOS, Linux and Android, and Windows.
const _refused = {61, 111, 1225, 10061};

/// For a response that is neither a sign-in problem nor a missing file.
String httpFailureReason(int status) =>
    status >= 500 ? 'server_error' : 'request_rejected';

/// [analyticsFailureCategory] of any error thrown while opening media. A
/// source reports whatever it does not know as a network failure, which the
/// reason corrects.
String openFailureCategory(Object error) => switch (failureReason(error)) {
  'file_missing' || 'source_missing' => 'not_found',
  'access_denied' => 'policy',
  'storage_error' => 'storage',
  'server_error' => 'provider',
  'invalid_response' => 'protocol',
  'timeout' => 'timeout',
  'tls' ||
  'host_lookup' ||
  'connection_refused' ||
  'unreachable' => 'network',
  // An unknown error is no evidence of a network problem.
  'other' => 'unknown',
  _ => analyticsFailureCategory(error is PluginException ? error.code : null),
};
