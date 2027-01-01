import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/remote_access/social_sign_in.dart';

import '../sources/cloud_sources_test.dart' show Client, Response;

class _PostClient extends Client {
  _PostClient(super.handler);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
}

void _desktopGoogleTests() {
  setUp(
    () => SocialSignIn.debugGoogleDesktopClient = (
      id: 'desktop-client',
      secret: 'desktop-secret',
    ),
  );
  tearDown(() {
    SocialSignIn.debugGoogleDesktopClient = null;
    SocialSignIn.debugBrowser = null;
  });

  Future<SocialCredential?> signIn(
    String Function(Uri login, String callback) browser, {
    Map<String, String>? exchanged,
  }) {
    SocialSignIn.debugBrowser = (login, callback) async =>
        browser(login, callback);
    return HttpOverrides.runZoned(
      () => SocialSignIn.signIn(SocialProvider.google),
      createHttpClient: (_) => _PostClient((request) {
        if (exchanged == null) fail('must not exchange');
        expect(request.uri, Uri.https('oauth2.googleapis.com', '/token'));
        exchanged.addAll(Uri.splitQueryString(request.body.toString()));
        return Response(200, {'id_token': 'id.token.value'});
      }),
    );
  }

  test(
    'Windows and Linux offer Google only with a complete desktop client',
    () {
      expect(SocialSignIn.available(SocialProvider.google), isTrue);
      for (final client in [
        (id: '', secret: 'desktop-secret'),
        (id: 'desktop-client', secret: ''),
      ]) {
        SocialSignIn.debugGoogleDesktopClient = client;
        expect(SocialSignIn.available(SocialProvider.google), isFalse);
      }
    },
  );

  test('desktop Google sign-in returns to a loopback address', () async {
    late Uri login;
    final sent = <String, String>{};
    final credential = await signIn((uri, callback) {
      login = uri;
      return '$callback/?state=${uri.queryParameters['state']}&code=the-code';
    }, exchanged: sent);

    final query = login.queryParameters;
    final redirect = Uri.parse(query['redirect_uri']!);
    expect(login.host, 'accounts.google.com');
    expect(query['client_id'], 'desktop-client');
    expect(query['scope'], 'openid email profile');
    expect(login.toString(), isNot(contains('desktop-secret')));
    expect((redirect.scheme, redirect.host), ('http', '127.0.0.1'));
    expect(redirect.port, greaterThan(1023));
    expect(sent['client_id'], 'desktop-client');
    expect(sent['client_secret'], 'desktop-secret');
    expect(sent['code'], 'the-code');
    expect(sent['redirect_uri'], redirect.toString());
    expect(
      query['code_challenge'],
      base64UrlEncode(
        sha256.convert(ascii.encode(sent['code_verifier']!)).bytes,
      ).replaceAll('=', ''),
    );
    expect(credential!.provider, SocialProvider.google);
    expect(credential.idToken, 'id.token.value');
    expect(credential.nonce, query['nonce']);
  });

  test('cancelling desktop Google sign-in is not an error', () async {
    expect(
      await signIn((_, _) => throw PlatformException(code: 'CANCELED')),
      isNull,
      reason: 'back in the app without an answer',
    );
    expect(
      await signIn(
        (uri, callback) =>
            '$callback/?error=access_denied'
            '&state=${uri.queryParameters['state']}',
      ),
      isNull,
      reason: 'refused at Google',
    );
  });

  test('desktop Google sign-in rejects answers to another request', () async {
    for (final answer in <String Function(Uri, String)>[
      (_, callback) => '$callback/?state=other&code=the-code',
      (uri, _) =>
          'http://127.0.0.1:1/?code=the-code'
          '&state=${uri.queryParameters['state']}',
    ]) {
      await expectLater(signIn(answer), throwsA(isA<SocialSignInException>()));
    }
  });
}

void main() {
  group('desktop Google', _desktopGoogleTests);

  test('parseAppleWebCallback extracts id_token and optional display_name', () {
    final cred = SocialSignIn.parseAppleWebCallback(
      'com.openplayx.client://oauth/apple#state=state123456789012&id_token=tok.abc.def&display_name=Ada+L',
      expectedState: 'state123456789012',
      nonce: 'nonce-1',
    );
    expect(cred, isNotNull);
    expect(cred!.provider, SocialProvider.apple);
    expect(cred.idToken, 'tok.abc.def');
    expect(cred.nonce, 'nonce-1');
    expect(cred.displayName, 'Ada L');
  });

  test('parseAppleWebCallback returns null on user cancellation', () {
    final cred = SocialSignIn.parseAppleWebCallback(
      'com.openplayx.client://oauth/apple#state=state123456789012&error=user_cancelled_authorize',
      expectedState: 'state123456789012',
      nonce: 'nonce-1',
    );
    expect(cred, isNull);
  });

  test(
    'parseAppleWebCallback rejects wrong state, scheme, or missing token',
    () {
      expect(
        () => SocialSignIn.parseAppleWebCallback(
          'com.openplayx.client://oauth/apple#state=wrong&id_token=tok',
          expectedState: 'state123456789012',
          nonce: 'nonce-1',
        ),
        throwsA(isA<SocialSignInException>()),
      );
      expect(
        () => SocialSignIn.parseAppleWebCallback(
          'https://evil.test/oauth/apple#state=state123456789012&id_token=tok',
          expectedState: 'state123456789012',
          nonce: 'nonce-1',
        ),
        throwsA(isA<SocialSignInException>()),
      );
      expect(
        () => SocialSignIn.parseAppleWebCallback(
          'com.openplayx.client://oauth/apple#state=state123456789012',
          expectedState: 'state123456789012',
          nonce: 'nonce-1',
        ),
        throwsA(isA<SocialSignInException>()),
      );
    },
  );
}
