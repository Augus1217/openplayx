import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_space_sync.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_credential_broker.dart';
import 'package:openplayx/data/remote_access/discovered_source.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/source_sign_in.dart';
import 'package:openplayx/data/sync/space_crypto.dart';

import '../../support/space_key_fixture.dart';
import '../../support/space_server.dart';

String _uid(int n) => '3333333$n-3333-4333-8333-333333333333';

SourceAuthorization _authorization(SpaceDevice d, SourceConfig config) =>
    SourceCredentialBroker(() => d.sources.configuration!)
        .status(config)
        .authorization;

/// A Connector service the Space shares, with the account it publishes.
Future<DiscoveredSource> _publish(
  SpaceServer space,
  SpaceKey key,
  int n,
  SourceKind kind, {
  String username = '',
  String? password,
}) async {
  final uid = _uid(n);
  final entry = DiscoveredSource(
    accountId: 'a',
    connectorId: 'c',
    serviceId: 'service_$uid',
    name: '${kind.name} $n',
    connectorName: 'NAS',
    type: kind.name,
    status: 'enabled',
    descriptor: {
      'connection': {
        'username': username,
        if (password != null)
          'secret': await SpaceCrypto.sealSecret(key, password, 'a', uid),
      },
    },
  );
  final admin = spaceDevice(space, key);
  await admin.sync.registerSource(
    'x$n',
    name: entry.name,
    protocol: kind.name,
    namespace: 'connector:c:service_$uid',
    sourceUid: uid,
  );
  await admin.sync.patchConfig('source:$uid', {
    'scan_roots': ['movie'],
  });
  return entry;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'every Connector source reaches a member, whatever the others do',
    () async {
      final space = SpaceServer(), key = spaceKeyFixture();
      final entries = [
        await _publish(space, key, 1, SourceKind.jellyfin),
        await _publish(
          space,
          key,
          2,
          SourceKind.emby,
          username: 'zyl',
          password: 'wrong',
        ),
        await _publish(space, key, 3, SourceKind.sftp),
        await _publish(space, key, 4, SourceKind.plex),
        await _publish(
          space,
          key,
          5,
          SourceKind.jellyfin,
          username: 'zyl',
          password: 'right',
        ),
        await _publish(
          space,
          key,
          6,
          SourceKind.smb,
          username: 'zyl',
          password: 'nas',
        ),
        await _publish(space, key, 7, SourceKind.smb),
        await _publish(space, key, 8, SourceKind.webdav, username: 'zyl'),
      ];
      final b = spaceDevice(space, key);
      b.sources.directory.addAll(entries);
      await b.sync.pull('a');
      var attempts = 0;
      SourceSpaceSync runner() => SourceSpaceSync(
        b.sync,
        b.sources,
        signIn: (config, password) async {
          attempts++;
          if (password != 'right') {
            throw const PluginException('authRequired', '');
          }
          return const JellyfinSession('user-1', 'device-token');
        },
      );
      expect(await runner().run('a'), isTrue);

      SourceConfig? at(int n) => b.sources.configs
          .where((c) => c.remote!.proxy == 'service_${_uid(n)}')
          .firstOrNull;
      // No account, or a refused one: still offered among the discovered ones.
      expect([at(1), at(2), at(3)], [null, null, null]);
      expect(_authorization(b, at(4)!), SourceAuthorization.missing);
      expect(at(5)!.userId, 'user-1');
      expect(b.sources.configuration!.readSecret(at(5)!.id), 'device-token');
      expect(b.sources.configuration!.readSecret(at(6)!.id), 'nas');
      expect(_authorization(b, at(7)!), SourceAuthorization.notRequired);
      expect(_authorization(b, at(8)!), SourceAuthorization.missing);
      expect(b.sync.sourceBindings(), hasLength(5));

      // A refused account is not repeated, also after a restart.
      expect(attempts, 2);
      expect(await runner().run('a'), isFalse);
      expect(attempts, 2);

      // Until the Connector publishes another password.
      b.sources.directory[1] = await _publish(
        space,
        key,
        2,
        SourceKind.emby,
        username: 'zyl',
        password: 'right',
      );
      expect(await runner().run('a'), isTrue);
      expect(at(2)!.userId, 'user-1');
    },
  );

  test('a server that does not answer is left for later', () async {
    final space = SpaceServer(), key = spaceKeyFixture();
    final b = spaceDevice(space, key);
    b.sources.directory.addAll([
      await _publish(
        space,
        key,
        1,
        SourceKind.jellyfin,
        username: 'zyl',
        password: 'right',
      ),
      await _publish(space, key, 2, SourceKind.smb),
    ]);
    await b.sync.pull('a');
    var attempts = 0;
    final runner = SourceSpaceSync(
      b.sync,
      b.sources,
      signInTimeout: const Duration(milliseconds: 20),
      signIn: (_, _) {
        attempts++;
        return Completer<JellyfinSession>().future;
      },
    );
    expect(await runner.run('a'), isTrue);
    expect(b.sources.configs.single.kind, SourceKind.smb);
    expect(await runner.run('a'), isFalse);
    expect(attempts, 1);
  });

  test('a source the Space refuses does not keep others from it', () async {
    final space = SpaceServer(), key = spaceKeyFixture();
    final a = spaceDevice(space, key);
    for (final n in [1, 2]) {
      await a.sources.save(
        DiscoveredSource(
          accountId: 'a',
          connectorId: 'c',
          serviceId: 'service_${_uid(n)}',
          name: 'NAS $n',
          connectorName: 'NAS',
          type: 'smb',
          status: 'enabled',
        ).draft(),
        '',
      );
    }
    await a.sources.save(
      const SourceConfig(
        id: 'direct',
        name: '',
        kind: SourceKind.smb,
        address: 'smb://192.168.1.9',
      ),
      '',
    );
    space.refused.add(_uid(1));
    expect(await SourceSpaceSync(a.sync, a.sources).run('a'), isTrue);
    expect(space.sources, hasLength(2));
    expect(space.sources.keys, contains(_uid(2)));
  });

  test('two folders of one cloud account stay two sources', () async {
    final space = SpaceServer(), key = spaceKeyFixture();
    final a = spaceDevice(space, key), b = spaceDevice(space, key);
    SourceConfig drive(String id, String folder) => SourceConfig(
      id: id,
      name: folder,
      kind: SourceKind.onedrive,
      address: 'onedrive://account',
      username: 'someone@example.com',
      cloudDriveId: 'drive',
      cloudRootId: folder,
    );
    await a.sources.saveAwaitingSignIn(drive('a1', 'movies'));
    await SourceSpaceSync(a.sync, a.sources).run('a');
    await b.sources.saveAwaitingSignIn(drive('b1', 'tv'));
    await b.sync.pull('a');
    await SourceSpaceSync(b.sync, b.sources).run('a');
    expect(
      {for (final c in b.sources.configs) c.cloudRootId},
      {'movies', 'tv'},
    );
    expect(b.sources.configs.firstWhere((c) => c.id == 'b1').cloudRootId, 'tv');
    expect(space.sources, hasLength(2));

    // The same folder is still the same source, and an existing link stays.
    final c = spaceDevice(space, key);
    await c.sources.saveAwaitingSignIn(drive('c1', 'movies'));
    await c.sync.pull('a');
    await SourceSpaceSync(c.sync, c.sources).run('a');
    expect(c.sources.configs, hasLength(2));
    expect(space.sources, hasLength(2));
  });

  test(
    'without the space key an account waits for sign-in, a guest does not',
    () async {
      final space = SpaceServer(), key = spaceKeyFixture();
      final a = spaceDevice(space, key), b = spaceDevice(space, null);
      SourceConfig nas(String id, SourceKind kind, String user) => SourceConfig(
        id: id,
        name: id,
        kind: kind,
        address: '${kind.name}://192.168.1.9/$id',
        username: user,
      );
      await a.sources.save(nas('account', SourceKind.smb, 'zyl'), 'secret');
      await a.sources.save(nas('guest', SourceKind.smb, ''), '');
      await a.sources.save(nas('sftp', SourceKind.sftp, 'zyl'), 'secret');
      await SourceSpaceSync(a.sync, a.sources).run('a');
      await b.sync.pull('a');
      final runner = SourceSpaceSync(b.sync, b.sources);
      await runner.run('a');
      SourceConfig at(String name) =>
          b.sources.configs.firstWhere((c) => c.address.endsWith(name));
      expect(_authorization(b, at('account')), SourceAuthorization.missing);
      expect(_authorization(b, at('sftp')), SourceAuthorization.missing);
      expect(_authorization(b, at('guest')), SourceAuthorization.notRequired);

      // Switching it off and on, here or for the Space, does not sign it in.
      await b.sources.setEnabled(at('account').id, false);
      await runner.run('a');
      await b.sources.setEnabled(at('account').id, true);
      expect(_authorization(b, at('account')), SourceAuthorization.missing);

      giveSpaceKey(b.sync, key);
      await runner.run('a');
      expect(b.sources.configuration!.readSecret(at('account').id), 'secret');
    },
  );
}
