import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/data/sources/cloud_file_source.dart';
import 'package:openplayx/data/sources/cloud_oauth.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/lan_service_discovery.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/source_connection.dart';
import 'package:openplayx/data/sources/source_sign_in.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:openplayx/presentation/shared/components/forms/secret_input.dart';
import 'package:openplayx/presentation/sources/controllers/source_form_controller.dart';
import 'package:openplayx/presentation/sources/source_instance_form.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import 'source_flow_test.dart' show MemorySources;

/// Records what the form asks for; nothing leaves the test.
class _Sources extends MemorySources {
  _Sources([SourceConfig? existing]) {
    if (existing != null) saved.add(existing);
  }

  String secret = 'old';
  final tests = <(SourceConfig, String)>[];
  PluginException? Function(SourceConfig draft)? refuse;

  @override
  Future<String?> storedSecret(String id) async => secret;
  @override
  Future<void> testDraft(SourceConfig config, String secret) async {
    tests.add((config, secret));
    if (refuse?.call(config) case final error?) throw error;
  }

  @override
  Future<CloudTokenSession> cloudTokenSession(SourceConfig config) async =>
      CloudTokenSession(config.kind, _tokens('saved'), persist: (_) async {});
}

CloudTokens _tokens(String access) => CloudTokens(
  access,
  'refresh',
  DateTime.now().add(const Duration(hours: 1)),
);

/// One account's drive. A folder of another account is not found, or refused
/// by its drive id where the service has one.
class _Drive extends CloudFileSource {
  _Drive(
    super.config,
    super.session, {
    required this.folders,
    this.error,
    super.ownsSession,
  });
  final Set<String> folders;
  final PluginException? error;

  @override
  String get apiHost => 'drive.test';
  @override
  Future<CloudFile> root() async {
    if (error case final e?) throw e;
    final id = config.cloudRootId;
    if (id.isEmpty || id == 'ROOT') {
      return const CloudFile('ROOT', '/', folder: true);
    }
    if (!folders.contains(id)) {
      throw const PluginException('notFound', 'missing');
    }
    return CloudFile(id, 'Movies', folder: true);
  }

  @override
  Future<CloudFile> metadata(String id) async =>
      CloudFile(id, 'Movies', folder: true);
  @override
  Future<(List<CloudFile>, String?)> children(String id, String? c) async =>
      (<CloudFile>[], null);
  @override
  Future<Uri> download(String id) async => Uri();
}

class _MediaSignIn extends SourceSignIn {
  final passwords = <String>[];
  @override
  Future<JellyfinSession> jellyfin(SourceConfig config, String password) async {
    passwords.add(password);
    if (password != 'right') {
      throw const PluginException('authRequired', 'denied');
    }
    return const JellyfinSession('user', 'new-token');
  }
}

class _PlexSignIn extends SourceSignIn {
  _PlexSignIn(this.found);
  final List<PlexServer> found;
  @override
  Future<PlexPin> startPlex(String instanceId, {bool strong = true}) async =>
      PlexPin(1, 'CODE', DateTime(2100), Uri.parse('https://app.plex.tv/auth'));
  @override
  Future<String?> pollPlex(String instanceId, PlexPin pin) async => 'account';
  @override
  Future<String?> plexUser(String instanceId, String token) async => 'alice';
  @override
  Future<List<PlexServer>> plexServers(String id, String token) async => found;
  @override
  Future<Uri> connectPlex(String id, PlexServer server) async =>
      server.connections.first;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('address', () {
    // What is entered, and the folder that has to be opened.
    for (final (kind, input, folder) in [
      (SourceKind.smb, r'\\nas\My Movies', 'My Movies'),
      (SourceKind.smb, r'\\nas\100% #1?\电影', '100% #1?/电影'),
      (SourceKind.smb, r'\\nas\My%20Movies', 'My%20Movies'),
      (SourceKind.smb, r'nas\电影\4K', '电影/4K'),
      (SourceKind.smb, 'smb://nas/My%20Movies', 'My Movies'),
      (SourceKind.smb, 'smb://nas/电影/a#b', '电影/a#b'),
      (SourceKind.ftp, 'ftp://nas/50%25 off #2', '50% off #2'),
      (SourceKind.sftp, 'sftp://nas/srv/电影', 'srv/电影'),
      (SourceKind.webdav, 'http://nas:5005/dav/My Movies', 'dav/My Movies'),
      (SourceKind.webdav, 'http://nas:5005/%E7%94%B5%E5%BD%B1', '电影'),
      (SourceKind.webdav, 'http://nas:5005/a%23b%25c', 'a#b%c'),
      (SourceKind.s3, 'http://nas:9000/bucket/电影', 'bucket/电影'),
    ]) {
      test('$kind opens the folder of $input, also after editing', () async {
        final sources = _Sources();
        final form = SourceFormController(
          manager: sources,
          initialKind: kind,
          onFailure: fail,
        );
        addTearDown(form.dispose);
        form.address.text = input;
        // Leaving the field splits it; the user sees the plain name.
        form.normalizeAddress();
        expect(form.path.text, folder);
        if (kind == SourceKind.s3) {
          form.setS3AccessMode(S3AccessMode.publicAccess);
        }
        form.username.text = 'u';
        form.password.text = 'p';
        expect(await form.save(), isTrue);
        final saved = sources.saved.single;
        expect(Uri.parse(saved.address).pathSegments.join('/'), folder);

        final edit = SourceFormController(
          manager: sources,
          initial: saved,
          onFailure: fail,
        );
        addTearDown(edit.dispose);
        expect(edit.path.text, folder);
        expect(await edit.save(), isTrue);
        expect(sources.saved.single.address, saved.address);
      });
    }

    test('a typed folder keeps % and #, and no address crashes', () {
      expect(
        SourceConnection.address(SourceKind.webdav, 'nas', path: '100% #1'),
        'http://nas/100%25%20%231',
      );
      expect(
        () => SourceConnection.address(SourceKind.webdav, 'http://nas/%FF'),
        throwsFormatException,
      );
      expect(
        () => SourceConnection.address(SourceKind.webdav, 'http://nas/a?b=c'),
        throwsFormatException,
      );
      expect(
        () => SourceConnection.address(SourceKind.smb, 'nas', path: 'a/../b'),
        throwsFormatException,
      );
    });
  });

  group('cloud sign-in', () {
    const saved = SourceConfig(
      id: 'cloud',
      kind: SourceKind.dropbox,
      name: '',
      address: 'dropbox://account',
      cloudRootId: 'MOVIES',
      hasSecret: true,
    );

    (SourceFormController, _Sources, List<String>) open({
      Set<String> folders = const {'MOVIES'},
      PluginException? failure,
    }) {
      final sources = _Sources(saved);
      final failures = <String>[];
      final form = SourceFormController(
        manager: sources,
        initial: saved,
        onFailure: failures.add,
        signInCloud: (_) async => _tokens('new'),
        cloudProviderFactory: (config, session, {required ownsSession}) =>
            _Drive(
              config,
              session,
              ownsSession: ownsSession,
              folders: folders,
              error: failure,
            ),
      );
      addTearDown(form.dispose);
      return (form, sources, failures);
    }

    test('editing names the saved folder instead of the root', () async {
      final (form, _, _) = open();
      expect(form.cloudFolderName, isEmpty);
      await form.loadSavedCloudFolder();
      expect(form.cloudFolderName, 'Movies');
      expect(form.cloudRootId, 'MOVIES');
    });

    test('an expired sign-in is shown when editing starts', () async {
      final (form, _, _) = open(
        failure: const PluginException('authRequired', 'expired'),
      );
      await form.loadSavedCloudFolder();
      expect(form.cloudAuthStatus, CloudAuthStatus.expiredOrRevoked);
    });

    test('the same account keeps its folder', () async {
      final (form, sources, failures) = open();
      await form.loginCloud();
      expect(form.cloudFolderName, 'Movies');
      expect(form.cloudJustAuthorized, isFalse);
      expect(await form.save(), isTrue);
      expect(sources.saved.single.cloudRootId, 'MOVIES');
      expect(failures, isEmpty);
    });

    test('an account without that folder starts at its root', () async {
      final (form, sources, _) = open(folders: const {});
      await form.loginCloud();
      expect(form.cloudJustAuthorized, isTrue);
      expect(await form.save(), isTrue);
      expect(sources.saved.single.cloudRootId, 'ROOT');
    });

    test('being offline after sign-in does not lose the folder', () async {
      final (form, _, failures) = open(
        failure: const PluginException('networkUnavailable', 'offline'),
      );
      await form.loginCloud();
      expect(failures, ['offline']);
      expect(form.cloudRootId, 'MOVIES');
      expect(form.cloudAuthStatus, CloudAuthStatus.authorized);
    });
  });

  group('Jellyfin and Emby at a new address', () {
    for (final kind in [SourceKind.jellyfin, SourceKind.emby]) {
      final saved = SourceConfig(
        id: 'media',
        kind: kind,
        name: '',
        address: 'https://media.test:8096',
        username: 'bob',
        userId: 'user',
        hasSecret: true,
      );
      (SourceFormController, _Sources, _MediaSignIn, List<String>, List<String>)
      open({bool? answer, SourceRemote? remote}) {
        final initial = saved.copyWith(remote: remote);
        final sources = _Sources(initial);
        final signIn = _MediaSignIn();
        final asked = <String>[], failures = <String>[];
        final form = SourceFormController(
          manager: sources,
          initial: initial,
          signIn: signIn,
          onFailure: failures.add,
          confirmReuseSignIn: (host) async {
            asked.add(host);
            return answer!;
          },
        );
        addTearDown(form.dispose);
        return (form, sources, signIn, asked, failures);
      }

      test('$kind: another port reuses the sign-in without asking', () async {
        final (form, sources, signIn, asked, _) = open();
        form.port.text = '8920';
        expect(await form.save(), isTrue);
        expect(sources.tests.single.$2, '');
        expect(signIn.passwords, isEmpty);
        expect(asked, isEmpty);
        expect(sources.saved.single.address, 'https://media.test:8920');
      });

      test('$kind: another host reuses it once the user agrees', () async {
        final (form, sources, signIn, asked, _) = open(answer: true);
        form.address.text = 'nas.test';
        expect(await form.save(), isTrue);
        expect(asked, ['nas.test']);
        expect(sources.tests, hasLength(1));
        expect(signIn.passwords, isEmpty);
      });

      test('$kind: another LAN host asks', () async {
        final (form, sources, _, asked, failures) = open(
          answer: true,
          remote: SourceRemote(
            proxy: 'home',
            mode: RemoteConnectionMode.automatic,
            localAddress: 'https://lan.test:8920',
            localTlsSha256: 'a' * 64,
          ),
        );
        form.localEndpoint.text = 'https://other.test:8920';
        expect(await form.save(), isTrue, reason: '$failures');
        expect(asked, ['other.test']);
        expect(sources.tests, hasLength(1));
      });

      test('$kind: a declined host never sees the sign-in', () async {
        final (form, sources, signIn, _, failures) = open(answer: false);
        form.address.text = 'nas.test';
        expect(await form.save(), isFalse);
        expect(sources.tests, isEmpty);
        expect(signIn.passwords, ['']);
        expect(failures, [appStrings.errPasswordForNewAddress]);
        form.password.text = 'right';
        expect(await form.save(), isTrue);
        expect(sources.tests.single.$2, 'new-token');
      });

      test('$kind: dropping HTTPS asks, a refusal needs a password', () async {
        final (form, sources, _, asked, failures) = open(answer: true);
        sources.refuse = (_) => const PluginException('authRequired', 'no');
        form.setHttps(false);
        form.port.text = '8096';
        expect(await form.save(), isFalse);
        expect(asked, ['media.test']);
        expect(failures, [appStrings.errPasswordForNewAddress]);
      });
    }

    test('a real server receives the saved token at its new address', () async {
      HttpOverrides.global = null;
      final tokens = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        tokens.add(
          '${request.headers.value('authorization')} '
          '${request.headers.value('x-emby-token')}',
        );
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({'Items': <Object>[], 'TotalRecordCount': 0}),
        );
        await request.response.close();
      });
      final service = SourceConfigurationService(sqlite3.openInMemory());
      final manager = SourceManager(configuration: service);
      addTearDown(manager.dispose);
      await manager.save(
        const SourceConfig(
          id: 'media',
          kind: SourceKind.jellyfin,
          name: '',
          address: 'http://127.0.0.1:1',
          username: 'bob',
          userId: 'user',
        ),
        'saved-token',
      );
      final form = SourceFormController(
        manager: manager,
        initial: manager.configs.single,
        onFailure: fail,
      );
      addTearDown(form.dispose);
      form.port.text = '${server.port}';
      expect(await form.save(), isTrue);
      expect(tokens, everyElement(contains('saved-token')));
      expect(tokens, isNotEmpty);
      expect(await manager.storedSecret('media'), 'saved-token');
      expect(manager.configs.single.address, 'http://127.0.0.1:${server.port}');
    });
  });

  group('A saved password at a new address', () {
    for (final (kind, address, missing) in [
      (SourceKind.smb, 'smb://nas.test/video', null),
      (SourceKind.webdav, 'https://nas.test:5006/dav', null),
      (SourceKind.ftp, 'ftp://nas.test/video', null),
      (SourceKind.sftp, 'sftp://nas.test/video', null),
      (SourceKind.s3, 'https://nas.test/bucket', 'secret'),
      (SourceKind.plex, 'https://nas.test:32400', 'token'),
    ]) {
      final saved = SourceConfig(
        id: 'files',
        kind: kind,
        name: '',
        address: address,
        username: kind == SourceKind.plex ? '' : 'bob',
        hasSecret: true,
      );
      Future<(SourceFormController, _Sources, List<String>, List<String>)> open(
        bool? answer, {
        SourceConfig? source,
      }) async {
        final initial = source ?? saved;
        final sources = _Sources(initial);
        final asked = <String>[], failures = <String>[];
        final form = SourceFormController(
          manager: sources,
          initial: initial,
          onFailure: failures.add,
          confirmReuseSignIn: answer == null
              ? null
              : (host) async {
                  expect(sources.tests, isEmpty);
                  asked.add(host);
                  return answer;
                },
        );
        addTearDown(form.dispose);
        if (kind == SourceKind.plex) form.setManualPlex(true);
        await pumpEventQueue();
        return (form, sources, asked, failures);
      }

      SecretController field(SourceFormController form) =>
          kind == SourceKind.plex ? form.manualToken : form.password;

      test('${kind.name}: another port or path does not ask', () async {
        final (form, sources, asked, _) = await open(true);
        form.port.text = '4567';
        if (kind != SourceKind.plex) form.path.text = 'other';
        expect(await form.save(), isTrue);
        expect(asked, isEmpty);
        expect(sources.tests.single.$2, '');
        expect(sources.saved.single.address, contains(':4567'));
      });

      test('${kind.name}: another host is used once agreed', () async {
        final (form, sources, asked, _) = await open(true);
        form.address.text = 'other.test';
        expect(await form.save(), isTrue);
        expect(asked, ['other.test']);
        expect(sources.tests, hasLength(1));
        expect(sources.saved.single.address, contains('other.test'));
      });

      test('${kind.name}: a declined host needs it entered again', () async {
        for (final answer in [false, null]) {
          final (form, sources, _, failures) = await open(answer);
          expect(field(form).text, 'old');
          form.address.text = 'other.test';
          expect(await form.save(), isFalse);
          expect(await form.save(), isFalse);
          expect(sources.tests, isEmpty);
          expect(sources.saved.single.address, address);
          expect(field(form).text, isEmpty);
          expect(failures.toSet().single, switch (missing) {
            'secret' => appStrings.s3SecretKeyRequired,
            'token' => appStrings.enterToken,
            _ => appStrings.errPasswordForNewAddress,
          });
          // The same password, now entered for this host.
          field(form).text = 'old';
          expect(await form.save(), isTrue);
          expect(sources.tests.single.$2, 'old');
        }
      });

      test('${kind.name}: a new password does not ask', () async {
        final (form, sources, asked, _) = await open(false);
        form.address.text = 'other.test';
        field(form).text = 'new';
        expect(await form.save(), isTrue);
        expect(asked, isEmpty);
        expect(sources.tests.single.$2, 'new');
      });

      if (kind.isHttp) {
        test('${kind.name}: dropping HTTPS asks', () async {
          final (form, sources, asked, _) = await open(false);
          form.setHttps(false);
          expect(await form.save(), isFalse);
          expect(asked, ['nas.test']);
          expect(sources.tests, isEmpty);
        });
      }

      if (kind.remoteCapable) {
        SourceRemote relay(String proxy, [String? local]) => SourceRemote(
          proxy: proxy,
          mode: local == null
              ? RemoteConnectionMode.remoteOnly
              : RemoteConnectionMode.automatic,
          localAddress: local,
          localTlsSha256: local == null ? null : 'a' * 64,
        );

        test('${kind.name}: another relay asks', () async {
          final (form, sources, asked, _) = await open(
            false,
            source: saved.copyWith(remote: relay('home')),
          );
          form.setRemoteProxy('office');
          expect(await form.save(), isFalse);
          expect(asked, ['nas.test']);
          expect(sources.tests, isEmpty);
        });

        if (!kind.remoteOnly) {
          test('${kind.name}: another LAN host asks', () async {
            final (form, sources, asked, _) = await open(
              false,
              source: saved.copyWith(
                remote: relay('home', 'https://lan.test:8920'),
              ),
            );
            form.localEndpoint.text = 'https://other.test:8920';
            expect(await form.save(), isFalse);
            expect(asked, ['other.test']);
            form.address.text = 'new.test';
            expect(await form.save(), isFalse);
            expect(asked.last, 'new.test, other.test');
            expect(sources.tests, isEmpty);
          });
        }
      }
    }

    test('a real server sees the password only after the answer', () async {
      HttpOverrides.global = null;
      final sent = <String?>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        sent.add(request.headers.value('authorization'));
        request.response.statusCode = 207;
        request.response.headers.contentType = ContentType('text', 'xml');
        request.response.write(
          '<d:multistatus xmlns:d="DAV:"><d:response><d:href>/</d:href>'
          '<d:propstat><d:prop><d:resourcetype><d:collection/>'
          '</d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status>'
          '</d:propstat></d:response></d:multistatus>',
        );
        await request.response.close();
      });
      final manager = SourceManager(
        configuration: SourceConfigurationService(sqlite3.openInMemory()),
      );
      addTearDown(manager.dispose);
      await manager.save(
        SourceConfig(
          id: 'files',
          kind: SourceKind.webdav,
          name: '',
          address: 'http://nas.test:${server.port}',
          username: 'bob',
        ),
        'old',
      );
      var answer = false;
      final failures = <String>[];
      final form = SourceFormController(
        manager: manager,
        initial: manager.configs.single,
        onFailure: failures.add,
        confirmReuseSignIn: (_) async => answer,
      );
      addTearDown(form.dispose);
      form.address.text = '127.0.0.1';
      expect(await form.save(), isFalse);
      expect(sent, isEmpty);
      answer = true;
      expect(await form.save(), isTrue, reason: '$failures');
      expect(sent, isNotEmpty);
      expect(
        sent,
        everyElement('Basic ${base64Encode(utf8.encode('bob:old'))}'),
      );
      expect(await manager.storedSecret('files'), 'old');
    });

    test('guest access at another host has nothing to ask about', () async {
      const saved = SourceConfig(
        id: 'files',
        kind: SourceKind.smb,
        name: '',
        address: 'smb://nas.test/video',
        username: 'bob',
        hasSecret: true,
      );
      final sources = _Sources(saved);
      final form = SourceFormController(
        manager: sources,
        initial: saved,
        onFailure: fail,
        confirmReuseSignIn: (_) async => fail('asked'),
      );
      addTearDown(form.dispose);
      await pumpEventQueue();
      form.address.text = 'other.test';
      expect(await form.save(guest: true), isTrue);
      final (draft, secret) = sources.tests.single;
      expect((draft.username, draft.hasSecret, secret), ('', false, ''));
    });
  });

  group('Plex sign-in again', () {
    PlexServer server(String id, String uri, {String? token}) => PlexServer(
      id: id,
      name: id,
      token: token ?? 'token-$id',
      connections: [Uri.parse(uri)],
    );
    Future<SourceFormController> login(
      String address,
      List<PlexServer> found,
    ) async {
      final saved = SourceConfig(
        id: 'plex',
        kind: SourceKind.plex,
        name: '',
        address: address,
        hasSecret: true,
      );
      final form = SourceFormController(
        manager: _Sources(saved),
        initial: saved,
        signIn: _PlexSignIn(found),
        openBrowser: (_) async => true,
        onFailure: fail,
      );
      addTearDown(form.dispose);
      await form.loginPlex();
      return form;
    }

    test('returns to the same server', () async {
      for (final (address, own) in [
        ('http://10.0.0.2:32400', server('own', 'http://10.0.0.2:32400')),
        (
          'https://10-0-0-2.abc.plex.direct:32400',
          server('own', 'https://10-0-0-9.abc.plex.direct:32400'),
        ),
        (
          'http://10.0.0.2:32400',
          server('own', 'http://10.0.0.9:32400', token: 'old'),
        ),
      ]) {
        final form = await login(address, [
          server('other', 'https://10-0-0-2.def.plex.direct:32400'),
          own,
        ]);
        expect(form.server?.id, 'own');
        expect(form.canSave, isTrue);
      }
    });

    test('never switches to another server by itself', () async {
      final form = await login('http://10.0.0.2:32400', [
        server('other', 'http://10.0.0.3:32400'),
      ]);
      expect(form.server, isNull);
      expect(form.canSave, isFalse);
      form.selectServer(form.servers.single);
      expect(form.canSave, isTrue);
    });
  });

  group('discovery', () {
    const nas = DiscoveredLanService(
      kind: SourceKind.smb,
      name: 'Living room NAS',
      address: '192.168.1.5',
      host: '192.168.1.5',
    );
    final tv = DlnaDevice(
      'Media box',
      Uri.parse('http://192.168.1.6:8200/rootDesc.xml'),
    );
    SourceFormController open(
      _Sources sources,
      SourceKind kind, {
      List<DiscoveredLanService> lan = const [nas],
    }) {
      final form = SourceFormController(
        manager: sources,
        initialKind: kind,
        discoverLan: (_) async => lan,
        discoverDlna: () async => [tv],
        onFailure: fail,
      );
      addTearDown(form.dispose);
      return form;
    }

    test('the only device is filled in for every kind', () async {
      final smb = open(_Sources(), SourceKind.smb);
      await smb.searchLanServices();
      expect(smb.address.text, '192.168.1.5');
      expect(smb.discoveredName, 'Living room NAS');

      final dlna = open(_Sources(), SourceKind.dlna);
      await dlna.searchDlna();
      expect(dlna.address.text, '${tv.location}');
    });

    test('what the user typed stays, and names nothing', () async {
      final smb = open(_Sources(), SourceKind.smb);
      smb.address.text = 'mine';
      await smb.searchLanServices();
      expect(smb.address.text, 'mine');

      final dlna = open(_Sources(), SourceKind.dlna);
      dlna.address.text = 'http://mine/rootDesc.xml';
      await dlna.searchDlna();
      expect(dlna.address.text, 'http://mine/rootDesc.xml');

      final sources = _Sources();
      final changed = open(sources, SourceKind.smb);
      await changed.searchLanServices();
      changed.address.text = 'other.local';
      expect(await changed.save(guest: true), isTrue);
      expect(sources.saved.single.configuredName, isEmpty);
    });

    test('several devices wait for a choice', () async {
      final smb = open(
        _Sources(),
        SourceKind.smb,
        lan: const [
          nas,
          DiscoveredLanService(
            kind: SourceKind.smb,
            name: 'Second',
            address: '192.168.1.7',
            host: '192.168.1.7',
          ),
        ],
      );
      await smb.searchLanServices();
      expect(smb.address.text, isEmpty);
    });
  });

  testWidgets('editing to guest access clears the saved password', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final kind in [SourceKind.smb, SourceKind.webdav, SourceKind.ftp]) {
      final service = SourceConfigurationService(sqlite3.openInMemory());
      final manager = _RealSources(service);
      await manager.save(
        SourceConfig(
          id: 'nas',
          kind: kind,
          name: '',
          address: '${kind.isHttp ? 'http' : kind.scheme}://nas/video',
          username: 'bob',
        ),
        'secret',
      );
      Future<void> edit() async {
        await tester.pumpWidget(
          TestApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push<bool>(
                  MaterialPageRoute(
                    builder: (_) => SourceInstanceForm(
                      manager: manager,
                      initial: manager.configs.single,
                    ),
                  ),
                ),
                child: const Text('edit'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('edit'));
        await tester.pumpAndSettle();
      }

      await edit();
      expect(find.byKey(const ValueKey('用户名')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('source-auth-mode')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appStrings.sourceGuestAccess).last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('用户名')), findsNothing);
      await tester.ensureVisible(find.byKey(const ValueKey('source-save')));
      await tester.tap(find.byKey(const ValueKey('source-save')));
      await tester.pumpAndSettle();
      expect(find.byType(SourceInstanceForm), findsNothing, reason: kind.name);
      expect(manager.configs.single.username, isEmpty);
      expect(manager.configs.single.hasSecret, isFalse);
      expect(await manager.storedSecret('nas'), anyOf(isNull, isEmpty));

      // Opening it again shows guest access; an account needs its name.
      await edit();
      expect(find.byKey(const ValueKey('用户名')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('source-auth-mode')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(appStrings.sourceAccountAndPassword).last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('source-save')));
      await tester.pumpAndSettle();
      expect(
        find.text(appStrings.errKindUsernameRequired(kind.label)),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      unawaited(manager.dispose());
    }
  });

  testWidgets('remote access is offered to every kind that supports it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final kind in SourceKind.values.where(
      (k) => !k.oauth && k != SourceKind.local && k != SourceKind.dlna,
    )) {
      await tester.pumpWidget(
        TestApp(
          key: ValueKey(kind),
          home: SourceInstanceForm(
            manager: _Sources(),
            initialKind: kind,
            providerSelected: true,
            discoverLan: (_) async => const [],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('advanced-${kind.name}')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote-switch')),
        kind.remoteCapable ? findsOneWidget : findsNothing,
        reason: kind.name,
      );
      if (kind.remoteCapable) {
        // The message for the other kinds names each of these.
        expect(appStrings.errRemoteKinds, contains(kind.label));
      }
    }
    final preset = SourceFormController(
      manager: _Sources(),
      initialKind: SourceKind.webdav,
      onFailure: fail,
    );
    addTearDown(preset.dispose);
    preset.setRemoteEnabled(true);
    preset.changePreset(SourcePreset.values.first);
    expect(preset.remoteEnabled, isFalse);
  });

  testWidgets('the form asks before a file source uses another host', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const saved = SourceConfig(
      id: 'files',
      kind: SourceKind.webdav,
      name: 'NAS',
      address: 'https://nas.test/dav',
      username: 'bob',
      hasSecret: true,
    );
    final sources = _Sources(saved);
    await tester.pumpWidget(
      TestApp(
        home: SourceInstanceForm(manager: sources, initial: saved),
      ),
    );
    await tester.pumpAndSettle();
    final host = find.byWidgetPredicate(
      (w) => w is EditableText && w.controller.text == 'nas.test',
    );
    await tester.enterText(host, 'other.test');
    await tester.tap(find.byKey(const ValueKey('source-save')));
    // The save button keeps spinning while the question is open.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.text(appStrings.sourceReuseSignInTitle('other.test')),
      findsOneWidget,
    );
    expect(sources.tests, isEmpty);
    await tester.tap(find.text(appStrings.sourceReuseSignInAgain));
    await tester.pumpAndSettle();
    expect(sources.tests, isEmpty);
    expect(find.text(appStrings.errPasswordForNewAddress), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('source-save')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(const ValueKey('source-reuse-sign-in')));
    await tester.pumpAndSettle();
    expect(sources.tests, hasLength(1));
    expect(sources.saved.single.address, 'https://other.test/dav');
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('disconnecting an account asks like removing a source', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const saved = SourceConfig(
      id: 'cloud',
      kind: SourceKind.dropbox,
      name: 'My Dropbox',
      address: 'dropbox://account',
      cloudRootId: 'MOVIES',
      hasSecret: true,
    );
    final sources = _Sources(saved);
    await tester.pumpWidget(
      TestApp(
        home: SourceInstanceForm(
          manager: sources,
          initial: saved,
          fileSources: 3,
          cloudProviderFactory: (config, session, {required ownsSession}) =>
              _Drive(
                config,
                session,
                ownsSession: ownsSession,
                folders: const {'MOVIES'},
              ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Movies'), findsOneWidget);
    await tester.tap(find.text(appStrings.cloudDisconnect));
    await tester.pumpAndSettle();
    expect(
      find.text(appStrings.removeSourceTitle('My Dropbox')),
      findsOneWidget,
    );
    expect(
      find.text(appStrings.removeSourceClearConnectionItems(3)),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(
        of: find.byType(ShadDialog),
        matching: find.text(appStrings.cancel),
      ),
    );
    await tester.pumpAndSettle();
    expect(sources.saved, hasLength(1));
    await tester.tap(find.text(appStrings.cloudDisconnect));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('confirm-remove-source')));
    await tester.pumpAndSettle();
    expect(sources.saved, isEmpty);
  });
}

/// The real configuration and password store; only the network is left out.
class _RealSources extends SourceManager {
  _RealSources(SourceConfigurationService service)
    : super(configuration: service);
  @override
  Future<void> testDraft(SourceConfig draft, String secret) async {}
}
