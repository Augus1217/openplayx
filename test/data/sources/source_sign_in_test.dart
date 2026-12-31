import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/source_connection.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:openplayx/data/sources/source_sign_in.dart';

void main() {
  test('connection fields use protocol defaults, accept full URLs and preserve reverse proxy paths', () {
    expect(
      SourceConnection.address(SourceKind.smb, 'nas.local'),
      'smb://nas.local',
    );
    expect(
      SourceConnection.address(
        SourceKind.smb,
        'nas.local',
        path: 'media/Movies',
      ),
      'smb://nas.local/media/Movies',
    );
    expect(
      SourceConnection.address(SourceKind.jellyfin, '192.168.1.10'),
      'http://192.168.1.10:8096',
    );
    expect(
      SourceConnection.address(
        SourceKind.jellyfin,
        'https://media.test/jellyfin',
      ),
      'https://media.test/jellyfin',
    );
    expect(
      SourceConnection.address(
        SourceKind.jellyfin,
        'media.test',
        port: '18096',
        path: 'jellyfin',
      ),
      'http://media.test:18096/jellyfin',
    );
    const existing = SourceConfig(
      id: 'j',
      kind: SourceKind.jellyfin,
      name: 'J',
      address: 'http://media.test/jellyfin',
      userId: 'u',
    );
    final values = SourceConnection.fromConfig(existing);
    expect(
      SourceConnection.address(
        existing.kind,
        values.host,
        port: '${values.port}',
        path: values.path,
        https: values.https,
      ),
      existing.address,
    );
    expect(
      SourceConnection.address(SourceKind.smb, r'\\192.168.1.10\Movies\4K'),
      'smb://192.168.1.10/Movies/4K',
    );
    expect(
      SourceConnection.address(SourceKind.smb, '//nas.local/media'),
      'smb://nas.local/media',
    );
    expect(
      SourceConnection.address(SourceKind.smb, 'host', port: '1445'),
      'smb://host:1445',
    );
    expect(
      SourceConnection.address(SourceKind.smb, 'host', port: '445'),
      'smb://host',
    );
    expect(
      () => SourceConnection.address(SourceKind.smb, 'host', port: '99999'),
      throwsFormatException,
    );
    expect(
      () => SourceConnection.address(
        SourceKind.jellyfin,
        'https://user:password@host',
      ),
      throwsFormatException,
    );
  });

  test(
    'SMB address normalizes cifs://, backslashes, stray spaces, and spaces in share names without double-encoding',
    () {
      expect(
        SourceConnection.address(SourceKind.smb, 'cifs://fritz.box/FRITZ.NAS'),
        'smb://fritz.box/FRITZ.NAS',
      );
      expect(
        SourceConnection.address(SourceKind.smb, 'CIFS://192.168.178.1'),
        'smb://192.168.178.1',
      );
      expect(
        SourceConnection.address(SourceKind.smb, r'smb://192.168.178.1\Movies'),
        'smb://192.168.178.1/Movies',
      );
      expect(
        SourceConnection.address(SourceKind.smb, 'smb:// 192.168.178.1'),
        'smb://192.168.178.1',
      );
      final withSpaces = SourceConnection.address(
        SourceKind.smb,
        r'\\192.168.178.1\My Movies\Filme 4K',
      );
      expect(withSpaces, 'smb://192.168.178.1/My%20Movies/Filme%204K');
      expect(Uri.parse(withSpaces).pathSegments, ['My Movies', 'Filme 4K']);

      final parsed = SourceConnection.fromConfig(
        SourceConfig(
          id: 'smb-space',
          kind: SourceKind.smb,
          name: 'NAS',
          address: withSpaces,
        ),
      );
      expect(parsed.path, 'My Movies/Filme 4K');
      expect(
        SourceConnection.address(
          SourceKind.smb,
          parsed.host,
          port: '${parsed.port}',
          path: parsed.path,
        ),
        withSpaces,
      );
    },
  );
  test(
    'media server sign-in distinguishes bad credentials and denied access',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final signIn = SourceSignIn();
      addTearDown(() async {
        signIn.close();
        await server.close(force: true);
      });
      var status = HttpStatus.unauthorized;
      server.listen((request) async {
        await request.drain<void>();
        request.response.statusCode = status;
        await request.response.close();
      });
      final config = SourceConfig(
        id: 'jellyfin',
        kind: SourceKind.jellyfin,
        name: 'Jellyfin',
        address: 'http://127.0.0.1:${server.port}',
        username: 'viewer',
      );
      for (final (http, code) in [
        (HttpStatus.unauthorized, 'authRequired'),
        (HttpStatus.forbidden, 'permissionDenied'),
        (HttpStatus.serviceUnavailable, 'networkUnavailable'),
      ]) {
        status = http;
        await expectLater(
          signIn.jellyfin(config, 'test-password'),
          throwsA(isA<PluginException>().having((e) => e.code, 'code', code)),
        );
      }
    },
  );

  test('an address that is not a media server asks to check it', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final signIn = SourceSignIn();
    addTearDown(() async {
      signIn.close();
      await server.close(force: true);
    });
    server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/emby/Users/AuthenticateByName') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'User': {'Id': 'user'},
            'AccessToken': 'token',
          }),
        );
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });
    Future<JellyfinSession> connect(String pasted) => signIn.jellyfin(
      SourceConfig(
        id: 'instance',
        kind: SourceKind.emby,
        name: 'Emby',
        address: SourceConnection.address(SourceKind.emby, pasted),
        username: 'viewer',
      ),
      'test-password',
    );
    final origin = 'http://127.0.0.1:${server.port}';
    expect(
      (await connect('$origin/emby/web/index.html#!/home')).token,
      'token',
    );
    await expectLater(
      connect('$origin/other'),
      throwsA(
        isA<PluginException>()
            .having((e) => e.code, 'code', 'notFound')
            .having(
              (e) => e.message,
              'message',
              appStrings.sourceAddressProtocolMismatch,
            ),
      ),
    );
  });

  test('Jellyfin logs in with username and password; Plex authorizes, lists servers and uses server-specific credentials', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = 'http://127.0.0.1:${server.port}';
    final signIn = SourceSignIn(
      plexApi: Uri.parse('$origin/api/v2/'),
      plexResources: Uri.parse('$origin/api/v2/resources'),
    );
    addTearDown(() async {
      signIn.close();
      await server.close(force: true);
    });
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/jellyfin/Users/AuthenticateByName':
          final body = jsonDecode(await utf8.decoder.bind(request).join());
          expect(body, {'Username': 'viewer', 'Pw': 'account-password'});
          expect(
            request.headers.value('authorization'),
            contains('DeviceId="instance"'),
          );
          request.response.write(
            jsonEncode({
              'User': {'Id': 'resolved-user'},
              'AccessToken': 'session-token',
            }),
          );
        case '/api/v2/pins':
          expect(request.method, 'POST');
          expect(request.uri.queryParameters['strong'], 'true');
          expect(
            request.headers.value('x-plex-client-identifier'),
            'openplayx-instance',
          );
          request.response.write(
            jsonEncode({'id': 42, 'code': 'sign-in-code', 'expiresIn': 300}),
          );
        case '/api/v2/pins/42':
          request.response.write(jsonEncode({'authToken': 'account-token'}));
        case '/api/v2/resources':
          expect(request.headers.value('x-plex-token'), 'account-token');
          request.response.write(
            jsonEncode([
              {
                'name': 'Home Server',
                'clientIdentifier': 'server-id',
                'provides': 'server',
                'accessToken': 'server-token',
                'connections': [
                  {
                    'uri': '$origin/plex',
                    'local': true,
                    'relay': false,
                    'protocol': 'http',
                  },
                ],
              },
              {
                'provides': 'player',
                'accessToken': 'ignore',
                'connections': <Object?>[],
              },
            ]),
          );
        case '/plex/identity':
          expect(request.headers.value('x-plex-token'), 'server-token');
          request.response.write('{}');
        default:
          request.response.statusCode = 401;
      }
      await request.response.close();
    });
    final jellyfin = await signIn.jellyfin(
      SourceConfig(
        id: 'instance',
        kind: SourceKind.jellyfin,
        name: 'Jellyfin',
        address: '$origin/jellyfin',
        username: 'viewer',
      ),
      'account-password',
    );
    expect(jellyfin.userId, 'resolved-user');
    expect(jellyfin.token, 'session-token');
    final pin = await signIn.startPlex('instance');
    expect(pin.loginUri.host, 'app.plex.tv');
    expect(
      Uri.splitQueryString(pin.loginUri.fragment.substring(1))['clientID'],
      'openplayx-instance',
    );
    expect(pin.loginUri.toString(), isNot(contains('account-token')));
    final token = await signIn.pollPlex('instance', pin);
    final servers = await signIn.plexServers('instance', token!);
    expect(servers.single.name, 'Home Server');
    expect(
      await signIn.connectPlex('instance', servers.single),
      Uri.parse('$origin/plex'),
    );
    await expectLater(
      signIn.pollPlex(
        'instance',
        PlexPin(
          1,
          'old',
          DateTime.now().subtract(const Duration(seconds: 1)),
          pin.loginUri,
        ),
      ),
      throwsA(isA<PluginException>()),
    );
    await expectLater(
      signIn.jellyfin(
        SourceConfig(
          id: 'i',
          kind: SourceKind.jellyfin,
          name: 'Bad',
          address: origin,
          username: 'bad',
        ),
        'bad',
      ),
      throwsA(
        isA<PluginException>().having((e) => e.code, 'code', 'authRequired'),
      ),
    );
  });

  test('Plex TV link-code mode omits strong=true to request a 4-char PIN', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = 'http://127.0.0.1:${server.port}';
    final signIn = SourceSignIn(plexApi: Uri.parse('$origin/api/v2/'));
    addTearDown(() async {
      signIn.close();
      await server.close(force: true);
    });
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      expect(request.uri.path, '/api/v2/pins');
      expect(request.uri.queryParameters.containsKey('strong'), isFalse);
      request.response.write(
        jsonEncode({'id': 77, 'code': 'ABCD', 'expiresIn': 300}),
      );
      await request.response.close();
    });
    final pin = await signIn.startPlex('tv-inst', strong: false);
    expect(pin.id, 77);
    expect(pin.code, 'ABCD');
    expect(pin.loginUri.toString(), contains('code=ABCD'));
  });
}
