import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/adapters/tizen_video_platform.dart';
// The platform interface shows which plugin is registered.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
// The messages of the plugin, to stand in for the television.
// ignore: implementation_imports
import 'package:video_player_tizen/src/messages.g.dart';
import 'package:video_player_tizen/video_player_tizen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<String> calls;
  late List<Completer<void>> seeks;
  late bool holdSeeks;
  late Set<double> refused;
  late double speed;
  late TizenVideoPlatform platform;

  Object failure() => <Object?>['player_failed', 'refused', null];

  setUp(() {
    calls = [];
    seeks = [];
    holdSeeks = false;
    refused = {};
    speed = 1;
    platform = TizenVideoPlatform();
    void handle(String method, Future<Object?> Function(Object) reply) {
      const codec = TizenVideoPlayerApi.pigeonChannelCodec;
      final name =
          'dev.flutter.pigeon.video_player_tizen.TizenVideoPlayerApi.$method';
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler(
        name,
        (data) async => codec.encodeMessage(
          await reply((codec.decodeMessage(data)! as List).single as Object),
        ),
      );
      addTearDown(() => messenger.setMockMessageHandler(name, null));
    }

    handle('setPlaybackSpeed', (message) async {
      message as PlaybackSpeedMessage;
      calls.add('speed ${message.speed}');
      if (refused.contains(message.speed)) return failure();
      speed = message.speed;
      return <Object?>[null];
    });
    handle('seekTo', (message) async {
      message as PositionMessage;
      calls.add('seek ${message.position}');
      // The television refuses to seek at other speeds.
      if (speed != 1) return failure();
      if (holdSeeks) {
        final seek = Completer<void>();
        seeks.add(seek);
        await seek.future;
      }
      return <Object?>[null];
    });
    handle('dispose', (_) async => <Object?>[null]);
  });

  test('replaces the registered plugin only', () {
    final original = VideoPlayerPlatform.instance;
    addTearDown(() => VideoPlayerPlatform.instance = original);
    TizenVideoPlatform.install();
    expect(VideoPlayerPlatform.instance, same(original));
    VideoPlayerPlatform.instance = VideoPlayerTizen();
    TizenVideoPlatform.install();
    expect(VideoPlayerPlatform.instance, isA<TizenVideoPlatform>());
  });

  test('seeks at normal speed and returns to the chosen one', () async {
    await platform.seekTo(1, const Duration(seconds: 1));
    expect(calls, ['seek 1000']);
    await platform.setPlaybackSpeed(1, 1.5);
    await platform.seekTo(1, const Duration(seconds: 2));
    await pumpEventQueue();
    expect(calls.skip(1), ['speed 1.5', 'speed 1.0', 'seek 2000', 'speed 1.5']);
  });

  test('a failed seek returns to the chosen speed and reports it', () async {
    await platform.setPlaybackSpeed(1, 2);
    refused.add(1);
    await expectLater(
      platform.seekTo(1, const Duration(seconds: 2)),
      throwsA(isA<PlatformException>()),
    );
    await pumpEventQueue();
    expect(calls.last, 'speed 2.0');
    expect(speed, 2);
  });

  test('a speed refused near the end returns with the next seek', () async {
    await platform.setPlaybackSpeed(1, 2);
    refused.add(2);
    await platform.seekTo(1, const Duration(seconds: 58));
    await pumpEventQueue();
    expect(speed, 1);
    refused.clear();
    await platform.seekTo(1, const Duration(seconds: 5));
    await pumpEventQueue();
    expect(speed, 2);
  });

  test('overlapping seeks return to the latest speed after the last', () async {
    await platform.setPlaybackSpeed(1, 1.5);
    holdSeeks = true;
    // The plugin never completes the overtaken one.
    unawaited(platform.seekTo(1, const Duration(seconds: 2)));
    final last = platform.seekTo(1, const Duration(seconds: 3));
    final chosen = platform.setPlaybackSpeed(1, 2);
    await pumpEventQueue();
    expect(calls, ['speed 1.5', 'speed 1.0', 'seek 2000', 'seek 3000']);
    seeks.last.complete();
    await last;
    await chosen;
    expect(calls.last, 'speed 2.0');
    seeks.first.complete();
    await pumpEventQueue();
    expect(calls, hasLength(5));
  });

  test('another video during a seek does not get its speed', () async {
    await platform.setPlaybackSpeed(1, 1.5);
    holdSeeks = true;
    final seek = platform.seekTo(1, const Duration(seconds: 2));
    await pumpEventQueue();
    await platform.dispose(1);
    seeks.single.complete();
    await seek;
    holdSeeks = false;
    await platform.seekTo(2, const Duration(seconds: 4));
    await pumpEventQueue();
    expect(calls, ['speed 1.5', 'speed 1.0', 'seek 2000', 'seek 4000']);
  });

  testWidgets('a lost seek does not keep the speed', (tester) async {
    unawaited(platform.setPlaybackSpeed(1, 1.5));
    await tester.pump();
    holdSeeks = true;
    unawaited(platform.seekTo(1, const Duration(seconds: 2)));
    await tester.pump(TizenVideoPlatform.seekLimit);
    await tester.pump();
    expect(calls.last, 'speed 1.5');
  });
}
