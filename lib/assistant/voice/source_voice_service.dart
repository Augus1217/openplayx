import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../data/configuration/server_environment.dart';
import '../../data/sources/source_config.dart';
import 'voice_service.dart';

/// Connection fields heard in one recording. What was not heard is null.
///
/// It may hold a password: never log it or send it to analytics.
class SourceVoiceDraft {
  const SourceVoiceDraft({
    this.kind,
    this.address,
    this.port,
    this.username,
    this.password,
  });

  factory SourceVoiceDraft.fromJson(Map<String, dynamic> json) {
    String? text(String key) {
      final value = (json[key] as String?)?.trim();
      return value == null || value.isEmpty ? null : value;
    }

    final port = json['port'] as int?;
    return SourceVoiceDraft(
      kind: SourceKind.values.asNameMap()[json['sourceType']],
      address: text('address'),
      port: port != null && port > 0 && port <= 65535 ? port : null,
      username: text('username'),
      password: text('password'),
    );
  }

  final SourceKind? kind;
  final String? address, username, password;
  final int? port;

  bool get hasFields =>
      address != null || port != null || username != null || password != null;

  /// What the server needs to apply a correction to these values.
  Map<String, String> get fields => {
    'address': ?address,
    if (port case final value?) 'port': '$value',
    'username': ?username,
    'password': ?password,
  };
  bool get isEmpty => kind == null && !hasFields;
}

abstract interface class SourceVoiceRecognizer {
  /// Turns a WAV recording into connection fields; null when the speaker
  /// asked to keep the details private. [current] holds values heard earlier,
  /// which the speaker may be correcting. Throws [VoiceFailure].
  Future<SourceVoiceDraft?> recognize(
    Uint8List audio,
    String language, {
    SourceVoiceDraft? current,
  });
  void cancel();
}

/// Recognition by the OpenPlayX server; the App holds no key for it.
class CloudSourceVoiceRecognizer implements SourceVoiceRecognizer {
  CloudSourceVoiceRecognizer({http.Client Function()? client})
    : _newClient = client ?? http.Client.new;
  final http.Client Function() _newClient;
  http.Client? _client;

  @override
  Future<SourceVoiceDraft?> recognize(
    Uint8List audio,
    String language, {
    SourceVoiceDraft? current,
  }) async {
    final client = _client = _newClient();
    try {
      final request =
          http.MultipartRequest(
              'POST',
              ServerEnvironment.origin.resolve('/v1/audio/source-config'),
            )
            ..fields['language'] = language
            ..files.add(
              http.MultipartFile.fromBytes(
                'file',
                audio,
                filename: 'voice.wav',
              ),
            );
      if (current != null && current.hasFields) {
        request.fields['current'] = jsonEncode(current.fields);
      }
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 60));
      switch (response.statusCode) {
        case 200:
          break;
        case 413:
          throw const VoiceFailure('tooLarge');
        case 422:
          throw const VoiceFailure('empty');
        case 429 when _dailyQuotaExceeded(response):
          throw const VoiceFailure('dailyQuotaExceeded');
        case 429 || 503:
          throw const VoiceFailure('unavailable');
        default:
          throw const VoiceFailure('recognition');
      }
      final json =
          jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
      if (json['intent'] == 'enable_privacy') return null;
      final draft = SourceVoiceDraft.fromJson(json);
      if (draft.isEmpty) throw const VoiceFailure('nothingHeard');
      return draft;
    } on VoiceFailure {
      rethrow;
    } catch (_) {
      // The cause may quote the response, so it is not passed on.
      throw const VoiceFailure('recognition');
    } finally {
      if (identical(_client, client)) _client = null;
      client.close();
    }
  }

  /// Other 429s pass within a minute; this one lasts until the next day.
  static bool _dailyQuotaExceeded(http.Response response) {
    try {
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      return switch (json) {
        {'error': {'code': 'platform_quota_exceeded'}} => true,
        _ => false,
      };
    } on FormatException {
      return false;
    }
  }

  @override
  void cancel() {
    _client?.close();
    _client = null;
  }
}
