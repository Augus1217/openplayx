import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/app_platform.dart';
import '../../core/capabilities/source_capability.dart';
import '../../l10n/l10n.dart';
import 'oauth_loopback.dart';
import 'source_config.dart';

/// Public application IDs are supplied by the publisher, never by end users.
class CloudOAuthApp {
  /// Public Microsoft Entra native app client ID (PKCE, personal accounts).
  static const defaultOneDriveClientId = '8ebd85e4-47bb-4a37-b905-ec371f2ed558';

  /// Public iOS-type OAuth client ID (shared across iOS, macOS, and Android).
  static const defaultGoogleClientId =
      '1036011608594-05fgrt9mdu9jolhve40rv7a55gub9v10.apps.googleusercontent.com';

  /// Public Dropbox Scoped App key (PKCE, no client secret).
  static const defaultDropboxClientId = 'ru75cnr96xg9igz';

  CloudOAuthApp(this.kind, {String? clientId, Uri? redirect})
    : clientId = clientId ?? _clientId(kind),
      redirect = redirect ?? _redirect(kind, clientId ?? _clientId(kind)),
      clientSecret = '',
      loopbackRedirects = const [];

  /// Windows and Linux: the redirect leads to this computer. What the
  /// provider has registered for it is a build setting, see
  /// `docs/cloud_drive_sources.md`; without it sign-in is not offered.
  CloudOAuthApp.desktop(
    this.kind, {
    String? clientId,
    String? clientSecret,
    List<Uri>? redirects,
  }) : clientId =
           clientId ??
           (kind == SourceKind.googledrive
               ? const String.fromEnvironment('GOOGLE_DRIVE_DESKTOP_CLIENT_ID')
               : _clientId(kind)),
       clientSecret =
           clientSecret ??
           (kind == SourceKind.googledrive
               ? const String.fromEnvironment(
                   'GOOGLE_DRIVE_DESKTOP_CLIENT_SECRET',
                 )
               : ''),
       loopbackRedirects = redirects ?? _desktopRedirects(kind),
       redirect = Uri();

  CloudOAuthApp._at(CloudOAuthApp app, this.redirect)
    : kind = app.kind,
      clientId = app.clientId,
      clientSecret = app.clientSecret,
      loopbackRedirects = app.loopbackRedirects;

  /// The app as this device signs in to it and refreshes its tokens.
  factory CloudOAuthApp.forDevice(SourceKind kind) => CloudOAuth.usesLoopback
      ? CloudOAuth._desktopApp(kind)
      : CloudOAuthApp(kind);

  static List<Uri> _desktopRedirects(SourceKind kind) => switch (kind) {
    // Google accepts any port of a desktop client without registration.
    SourceKind.googledrive => [Uri.parse('http://127.0.0.1/oauth/googledrive')],
    SourceKind.onedrive => parseRedirects(
      const String.fromEnvironment('ONEDRIVE_DESKTOP_REDIRECT_URI'),
    ),
    _ => parseRedirects(
      const String.fromEnvironment('DROPBOX_DESKTOP_REDIRECT_URI'),
    ),
  };

  /// Addresses separated by commas; what does not lead to this computer is
  /// left out.
  static List<Uri> parseRedirects(String value) => [
    for (final part in value.split(','))
      if (Uri.tryParse(part.trim()) case final uri?
          when OAuthLoopback.accepts(uri))
        uri,
  ];

  static String _clientId(SourceKind kind) => switch (kind) {
    SourceKind.onedrive =>
      const bool.hasEnvironment('ONEDRIVE_CLIENT_ID')
          ? const String.fromEnvironment('ONEDRIVE_CLIENT_ID')
          : defaultOneDriveClientId,
    SourceKind.googledrive =>
      const bool.hasEnvironment('GOOGLE_DRIVE_CLIENT_ID')
          ? const String.fromEnvironment('GOOGLE_DRIVE_CLIENT_ID')
          : defaultGoogleClientId,
    _ =>
      const bool.hasEnvironment('DROPBOX_CLIENT_ID')
          ? const String.fromEnvironment('DROPBOX_CLIENT_ID')
          : defaultDropboxClientId,
  };

  /// Google accepts only its reverse client ID as a native app scheme.
  static Uri _redirect(
    SourceKind kind,
    String clientId,
  ) => Uri.parse(switch (kind) {
    SourceKind.onedrive => const String.fromEnvironment(
      'ONEDRIVE_REDIRECT_URI',
      defaultValue: 'com.openplayx.client://oauth/onedrive',
    ),
    SourceKind.googledrive =>
      const String.fromEnvironment('GOOGLE_DRIVE_REDIRECT_URI').isNotEmpty
          ? const String.fromEnvironment('GOOGLE_DRIVE_REDIRECT_URI')
          : clientId.endsWith(_googleSuffix)
          ? 'com.googleusercontent.apps.'
                '${clientId.substring(0, clientId.length - _googleSuffix.length)}'
                ':/oauth2redirect'
          : 'com.openplayx.client://oauth/googledrive',
    _ => const String.fromEnvironment(
      'DROPBOX_REDIRECT_URI',
      defaultValue: 'com.openplayx.client://oauth/dropbox',
    ),
  });
  static const _googleSuffix = '.apps.googleusercontent.com';

  bool get configured => clientId.isNotEmpty;

  /// Whether a desktop can sign in with what the build provides.
  bool get loopbackConfigured =>
      configured &&
      loopbackRedirects.isNotEmpty &&
      switch (kind) {
        SourceKind.googledrive => clientSecret.isNotEmpty,
        // Microsoft ignores the port of localhost, but of no other host.
        SourceKind.onedrive => loopbackRedirects.every(
          (uri) => uri.hasPort || uri.host == 'localhost',
        ),
        // Dropbox compares the whole address, port included.
        _ => loopbackRedirects.every((uri) => uri.hasPort),
      };

  /// The app with the address one sign-in listens on.
  CloudOAuthApp listeningAt(Uri redirect) => CloudOAuthApp._at(this, redirect);

  final SourceKind kind;
  final String clientId;

  /// Google's desktop clients have one and document it as not confidential.
  /// Empty for every other app.
  final String clientSecret;
  final List<Uri> loopbackRedirects;
  final Uri redirect;
  Uri get authorize => Uri.parse(switch (kind) {
    SourceKind.onedrive =>
      'https://login.microsoftonline.com/consumers/oauth2/v2.0/authorize',
    SourceKind.googledrive => 'https://accounts.google.com/o/oauth2/v2/auth',
    _ => 'https://www.dropbox.com/oauth2/authorize',
  });

  /// Where a device without a browser asks for a code to sign in with. Google
  /// does not allow reading a drive this way and Dropbox has no such sign-in.
  Uri? get deviceCode => kind == SourceKind.onedrive
      ? Uri.parse(
          'https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode',
        )
      : null;
  Uri get token => Uri.parse(switch (kind) {
    SourceKind.onedrive =>
      'https://login.microsoftonline.com/consumers/oauth2/v2.0/token',
    SourceKind.googledrive => 'https://oauth2.googleapis.com/token',
    _ => 'https://api.dropboxapi.com/oauth2/token',
  });
  String get scope => switch (kind) {
    SourceKind.onedrive => 'Files.Read offline_access',
    SourceKind.googledrive => 'https://www.googleapis.com/auth/drive.readonly',
    _ => 'files.metadata.read files.content.read',
  };
}

class CloudTokens {
  const CloudTokens(this.accessToken, this.refreshToken, this.expiresAt);
  final String accessToken;
  final String refreshToken;
  final DateTime expiresAt;
  bool get needsRefresh =>
      expiresAt.isBefore(DateTime.now().add(const Duration(minutes: 2)));
  String encode() => jsonEncode({
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAt': expiresAt.toUtc().toIso8601String(),
  });
  factory CloudTokens.decode(String value) {
    try {
      final j = jsonDecode(value) as Map<String, dynamic>;
      return CloudTokens(
        j['accessToken'] as String,
        j['refreshToken'] as String,
        DateTime.parse(j['expiresAt'] as String),
      );
    } catch (_) {
      throw PluginException('authRequired', appStrings.cloudReauthorize);
    }
  }
}

/// What the user enters on another device to sign this one in.
class CloudDeviceCode {
  const CloudDeviceCode(this.userCode, this.verificationUri);
  final String userCode;
  final Uri verificationUri;
}

/// One attempt owns its state and verifier. Never logs tokens or callback URLs.
class CloudOAuthAttempt {
  CloudOAuthAttempt(this.app) : state = _random(), verifier = _random();
  final CloudOAuthApp app;
  final String state;
  final String verifier;
  static String _random() =>
      base64UrlEncode(List.generate(32, (_) => Random.secure().nextInt(256)))
          .replaceAll('=', '');
  Uri get loginUri => app.authorize.replace(
    queryParameters: {
      'client_id': app.clientId,
      'response_type': 'code',
      'redirect_uri': app.redirect.toString(),
      'state': state,
      'scope': app.scope,
      'code_challenge_method': 'S256',
      'code_challenge': base64UrlEncode(
        sha256.convert(ascii.encode(verifier)).bytes,
      ).replaceAll('=', ''),
      if (app.kind == SourceKind.dropbox) 'token_access_type': 'offline',
      if (app.kind == SourceKind.onedrive) 'prompt': 'select_account',
      // Google returns a refresh token only for offline access with consent.
      if (app.kind == SourceKind.googledrive) ...{
        'access_type': 'offline',
        'prompt': 'select_account consent',
      },
    },
  );
  String? code(Uri callback) {
    if (callback.scheme != app.redirect.scheme ||
        callback.host != app.redirect.host ||
        callback.port != app.redirect.port ||
        callback.path != app.redirect.path ||
        callback.hasFragment ||
        callback.queryParametersAll.values.any((v) => v.length != 1) ||
        callback.queryParameters['state'] != state) {
      throw PluginException('authRequired', appStrings.cloudCallbackInvalid);
    }
    if (callback.queryParameters['error'] == 'access_denied') return null;
    final value = callback.queryParameters['code'];
    if (callback.queryParameters.containsKey('error') ||
        value == null ||
        value.isEmpty) {
      throw PluginException('authRequired', appStrings.cloudSignInFailed);
    }
    return value;
  }
}

class CloudOAuth {
  /// Windows and Linux receive the browser's answer over a loopback address.
  /// [AppPlatform] tells them from smart TVs, whose engines can report Linux.
  static bool get usesLoopback =>
      debugDesktopApp != null ||
      const {'windows', 'linux'}.contains(AppPlatform.operatingSystem);

  /// Makes this device behave like a Windows or Linux one with these apps.
  @visibleForTesting
  static CloudOAuthApp Function(SourceKind kind)? debugDesktopApp;

  static CloudOAuthApp _desktopApp(SourceKind kind) =>
      debugDesktopApp?.call(kind) ?? CloudOAuthApp.desktop(kind);

  /// Whether this build can sign in to [kind] on this device. Drives that are
  /// already set up do not depend on it.
  static bool available(SourceKind kind) {
    if (!kind.oauth) return true;
    if (usesLoopback) return _desktopApp(kind).loopbackConfigured;
    if (AppPlatform.isSmartTv) {
      final app = CloudOAuthApp(kind);
      return app.configured && app.deviceCode != null;
    }
    return const {
          'macos',
          'ios',
          'android',
        }.contains(AppPlatform.operatingSystem) &&
        CloudOAuthApp(kind).configured;
  }

  /// Why [available] is false: the system, or the settings of this build.
  static String unavailableMessage(SourceKind kind) =>
      AppPlatform.isSmartTv && CloudOAuthApp(kind).deviceCode == null
      ? appStrings.cloudUnsupportedOnTv
      : appStrings.cloudNotConfigured;

  /// Returns null when the user cancels. [cancelled] ends the wait for the
  /// browser where the system does not report a closed sign-in page.
  /// Without a browser, [onDeviceCode] receives the code to show if the drive
  /// can be signed in to from another device.
  static Future<CloudTokens?> signIn(
    SourceKind kind, {
    Future<void>? cancelled,
    void Function(CloudDeviceCode code)? onDeviceCode,
  }) async {
    if (!available(kind)) {
      throw PluginException('unsupported', unavailableMessage(kind));
    }
    if (usesLoopback) {
      return signInWithLoopback(_desktopApp(kind), cancelled: cancelled);
    }
    final app = CloudOAuthApp(kind);
    Future<CloudTokens?> withoutBrowser() {
      if (app.deviceCode == null || onDeviceCode == null) {
        throw PluginException('unsupported', appStrings.cloudNoBrowser);
      }
      return signInWithDeviceCode(
        app,
        onCode: onDeviceCode,
        cancelled: cancelled,
      );
    }

    if (AppPlatform.isSmartTv) return withoutBrowser();
    final attempt = CloudOAuthAttempt(app);
    try {
      final callback = await FlutterWebAuth2.authenticate(
        url: attempt.loginUri.toString(),
        callbackUrlScheme: app.redirect.scheme,
        options: const FlutterWebAuth2Options(
          preferEphemeral: true,
          useWebview: false,
        ),
      );
      final code = attempt.code(Uri.parse(callback));
      if (code == null) return null;
      return await exchange(app, {
        'grant_type': 'authorization_code',
        'code': code,
        'code_verifier': attempt.verifier,
        'redirect_uri': app.redirect.toString(),
      });
    } on PlatformException catch (e) {
      if (e.code == 'CANCELED' || e.code == 'cancelled') return null;
      if (e.code == 'NO_BROWSER') return withoutBrowser();
      throw PluginException('authRequired', appStrings.cloudSignInFailed);
    }
  }

  /// Signs in with the system browser and a redirect to this computer.
  static Future<CloudTokens?> signInWithLoopback(
    CloudOAuthApp app, {
    Future<void>? cancelled,
    Duration timeout = const Duration(minutes: 5),
    Future<bool> Function(Uri uri)? openBrowser,
    Future<CloudTokens> Function(CloudOAuthApp app, Map<String, String> fields)?
    exchangeCode,
  }) async {
    final loopback = await OAuthLoopback.bind(app.loopbackRedirects);
    final Uri? callback;
    final CloudOAuthAttempt attempt;
    try {
      attempt = CloudOAuthAttempt(app.listeningAt(loopback.redirect));
      var opened = false;
      try {
        opened =
            await (openBrowser?.call(attempt.loginUri) ??
                launchUrl(
                  attempt.loginUri,
                  mode: LaunchMode.externalApplication,
                ));
      } on PlatformException {
        // Reported like a refused launch.
      }
      if (!opened) {
        throw PluginException('unsupported', appStrings.openBrowserFailed);
      }
      callback = await loopback.callback(
        timeout: timeout,
        cancelled: cancelled,
      );
    } finally {
      await loopback.close();
    }
    if (callback == null) return null;
    final code = attempt.code(callback);
    if (code == null) return null;
    return (exchangeCode ?? exchange)(attempt.app, {
      'grant_type': 'authorization_code',
      'code': code,
      'code_verifier': attempt.verifier,
      'redirect_uri': attempt.app.redirect.toString(),
    });
  }

  /// Shows a code through [onCode] and waits until the user has entered it on
  /// another device (RFC 8628).
  static Future<CloudTokens?> signInWithDeviceCode(
    CloudOAuthApp app, {
    required void Function(CloudDeviceCode code) onCode,
    Future<void>? cancelled,
    @visibleForTesting Future<void> Function(Duration time)? wait,
  }) async {
    var stopped = false;
    unawaited(cancelled?.then((_) => stopped = true));
    final (status, body) = await _post(app.deviceCode!, {
      'client_id': app.clientId,
      'scope': app.scope,
    });
    if (stopped) return null;
    final uri = Uri.tryParse(body['verification_uri'] as String? ?? '');
    if (status != 200 ||
        uri == null ||
        !uri.isScheme('https') ||
        body['device_code'] is! String ||
        body['user_code'] is! String) {
      throw PluginException('authRequired', appStrings.cloudSignInFailed);
    }
    var interval = Duration(
      seconds: max(1, (body['interval'] as num? ?? 5).toInt()),
    );
    var left = Duration(seconds: (body['expires_in'] as num? ?? 900).toInt());
    onCode(CloudDeviceCode(body['user_code'] as String, uri));
    while (left > Duration.zero) {
      await Future.any([
        wait?.call(interval) ?? Future<void>.delayed(interval),
        ?cancelled,
      ]);
      if (stopped) return null;
      left -= interval;
      final (int, Map<String, dynamic>) answer;
      try {
        answer = await _post(app.token, {
          'client_id': app.clientId,
          'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
          'device_code': body['device_code'] as String,
        });
      } on PluginException {
        // The code stays valid through a short interruption.
        continue;
      }
      if (stopped) return null;
      if (answer.$1 == 200) return _tokens(answer.$2);
      switch (answer.$2['error']) {
        case 'authorization_pending':
          break;
        case 'slow_down':
          interval += const Duration(seconds: 5);
        case 'authorization_declined' || 'access_denied':
          return null;
        case 'expired_token':
          left = Duration.zero;
        default:
          throw PluginException('authRequired', appStrings.cloudSignInFailed);
      }
    }
    throw PluginException('timeout', appStrings.cloudSignInTimedOut);
  }

  static Future<CloudTokens> refresh(SourceKind kind, CloudTokens old) =>
      exchange(CloudOAuthApp.forDevice(kind), {
        'grant_type': 'refresh_token',
        'refresh_token': old.refreshToken,
      }, previous: old);

  static Future<CloudTokens> exchange(
    CloudOAuthApp app,
    Map<String, String> fields, {
    CloudTokens? previous,
  }) async {
    if (!app.configured) {
      throw PluginException('unsupported', unavailableMessage(app.kind));
    }
    final (status, body) = await _post(app.token, {
      'client_id': app.clientId,
      if (app.clientSecret.isNotEmpty) 'client_secret': app.clientSecret,
      ...fields,
      if (app.kind == SourceKind.onedrive) 'scope': app.scope,
    });
    if (status != 200) {
      throw PluginException('authRequired', appStrings.cloudReauthorize);
    }
    return _tokens(body, previous: previous);
  }

  static CloudTokens _tokens(Map<String, dynamic> j, {CloudTokens? previous}) {
    final access = j['access_token'] as String? ?? '';
    final refresh =
        j['refresh_token'] as String? ?? previous?.refreshToken ?? '';
    if (access.isEmpty ||
        refresh.isEmpty ||
        j['expires_in'] is! num ||
        (j['expires_in'] as num) <= 0) {
      throw PluginException('authRequired', appStrings.cloudReauthorize);
    }
    return CloudTokens(
      access,
      refresh,
      DateTime.now().add(Duration(seconds: (j['expires_in'] as num).toInt())),
    );
  }

  /// The status and JSON of the provider's answer. A refusal without JSON has
  /// an empty body; a provider that cannot answer now is `networkUnavailable`.
  static Future<(int, Map<String, dynamic>)> _post(
    Uri uri,
    Map<String, String> fields,
  ) async {
    const timeout = Duration(seconds: 30);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.postUrl(uri).timeout(timeout);
      request.followRedirects = false;
      request.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      request.write(Uri(queryParameters: fields).query);
      final response = await request.close().timeout(timeout);
      final status = response.statusCode;
      if (status == 429 || status >= 500) {
        await response.drain<void>();
        throw PluginException(
          'networkUnavailable',
          appStrings.errSourceUnreachable,
          retryable: true,
        );
      }
      final body = await utf8.decoder.bind(response).join().timeout(timeout);
      try {
        return (status, jsonDecode(body) as Map<String, dynamic>);
      } catch (_) {
        if (status != 200) return (status, const <String, dynamic>{});
        rethrow;
      }
    } on SocketException {
      throw PluginException(
        'networkUnavailable',
        appStrings.errSourceUnreachable,
        retryable: true,
      );
    } on TimeoutException {
      throw PluginException(
        'networkUnavailable',
        appStrings.errConnectTimeout,
        retryable: true,
      );
    } on FormatException {
      throw PluginException(
        'networkUnavailable',
        appStrings.errSourceUnreachable,
        retryable: true,
      );
    } finally {
      client.close(force: true);
    }
  }
}

/// Shared by the host for one account instance; merges concurrent refreshes.
class CloudTokenSession {
  CloudTokenSession(
    this.kind,
    this.tokens, {
    required this.persist,
    this.refresh,
  });
  final SourceKind kind;
  CloudTokens tokens;
  final Future<void> Function(CloudTokens) persist;
  final Future<CloudTokens> Function(CloudTokens)? refresh;
  Future<String>? _refreshing;
  bool _closed = false;
  bool get isClosed => _closed;
  final closeListeners = <void Function()>{};
  void close() {
    if (_closed) return;
    _closed = true;
    for (final listener in closeListeners.toList()) {
      listener();
    }
    closeListeners.clear();
  }

  Future<String> access({bool force = false, String? rejectedToken}) async {
    if (_closed) {
      throw PluginException('cancelled', appStrings.errInstanceChanged);
    }
    if (_refreshing != null) return _refreshing!;
    if (force && rejectedToken != null && tokens.accessToken != rejectedToken) {
      return tokens.accessToken;
    }
    if (!force && !tokens.needsRefresh) return tokens.accessToken;
    return _refreshing = (() async {
      try {
        final next =
            await (refresh?.call(tokens) ?? CloudOAuth.refresh(kind, tokens));
        if (_closed) {
          throw PluginException('cancelled', appStrings.errInstanceChanged);
        }
        await persist(next);
        tokens = next;
        return next.accessToken;
      } finally {
        _refreshing = null;
      }
    })();
  }
}
