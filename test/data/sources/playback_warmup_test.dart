import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/diagnostics/playback_startup.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/data/remote_access/remote_transport.dart';
import 'package:openplayx/data/sources/file_sources.dart';
import 'package:openplayx/data/sources/playback_warmup.dart';
import 'package:openplayx/data/sources/source_config.dart';

void main() {
  test(
    'one playback joins the running preparation, a second does not',
    () async {
      final warmup = PlaybackWarmup();
      expect(await warmup.join(), isFalse);
      final done = Completer<void>();
      var runs = 0;
      Future<void> prepare() {
        runs++;
        return done.future;
      }

      final first = warmup.run(prepare);
      unawaited(warmup.run(prepare));
      expect(runs, 1);
      final joined = warmup.join();
      expect(await warmup.join(), isFalse);
      done.complete();
      expect(await joined, isTrue);
      await first;
      expect(await warmup.join(), isFalse);
    },
  );

  test('a failed preparation is not reported as joined', () async {
    final warmup = PlaybackWarmup();
    final done = Completer<void>();
    unawaited(warmup.run(() => done.future).catchError((Object _) {}));
    final joined = warmup.join();
    done.completeError(StateError('fixture'));
    expect(await joined, isFalse);
  });

  test('preparation is not measured as part of the playback', () async {
    final startup = PlaybackStartup(emit: (_, _) {});
    addTearDown(() => startup.finish('cancelled'));
    PlaybackStartup? seen = startup;
    await runZoned(
      () => PlaybackWarmup().run(() async => seen = PlaybackStartup.current),
      zoneValues: {PlaybackStartup.zoneKey: startup},
    );
    expect(seen, isNull);
  });

  test('SMB playback during warm-up waits for that session', () async {
    final original = RemoteTransport.openManagedSession;
    addTearDown(() => RemoteTransport.openManagedSession = original);
    final keys = <String?>[];
    final gate = Completer<void>();
    RemoteTransport.openManagedSession = (route) async {
      keys.add(route.managedSession!['playbackKey']);
      await gate.future;
      throw const PluginException('quotaExceeded', 'fixture');
    };
    const config = SourceConfig(
      id: 'smb-1',
      kind: SourceKind.smb,
      name: 'NAS',
      address: 'smb://nas.test/share',
      remoteAccess: RemoteAccessConfig(
        proxy: 'smb',
        remotePort: 18000,
        credential: {'uuid': '00000000-0000-0000-0000-000000000001'},
        outbound: {
          'type': 'vless',
          'server': 'relay.test',
          'server_port': 443,
          'tls': {'enabled': true, 'server_name': 'relay.test'},
        },
        managedSession: {
          'spaceId': 'space',
          'nodeId': 'node',
          'serviceId': 'smb',
        },
      ),
    );
    final plugin = SmbPlugin(config, 'fixture');
    addTearDown(plugin.dispose);
    int playbackSessions() => keys.whereType<String>().length;
    await IOOverrides.runZoned(() async {
      final warming = plugin.warmUp();
      await pumpEventQueue();
      expect(playbackSessions(), 1);
      final startup = PlaybackStartup(emit: (_, _) {});
      addTearDown(() => startup.finish('cancelled'));
      final playing = expectLater(
        plugin.resolve(
          ResolveRequest(
            const ResourceRef('smb-1', '/share/movie.mp4'),
            startup: startup,
          ),
          CallContext.forInstance('smb-1'),
        ),
        throwsA(isA<PluginException>()),
      );
      await pumpEventQueue();
      // No second session is requested while the first is being prepared.
      expect(playbackSessions(), 1);
      gate.complete();
      await playing;
      await warming;
      // The preparation failed, so playback opened its own connection.
      expect(startup.properties['warm_connection'], 'none');
      expect(playbackSessions(), greaterThan(1));
    });
  });
}
