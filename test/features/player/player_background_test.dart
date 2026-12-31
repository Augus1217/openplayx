import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/adapters/smart_tv_player_backend.dart';
import 'package:openplayx/core/app_platform.dart';
import 'package:openplayx/data/files/local_media_picker.dart';
import 'package:openplayx/presentation/player/player_page.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_playback/playback.dart';
// The video_player platform interface supplies the test replacement for native video.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../../app_test_host.dart';
import 'player_page_test.dart' show FakeBackend;

/// The system player of Samsung and LG televisions.
class _VideoPlatform extends VideoPlayerPlatform {
  final commands = <String>[];

  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async => 1;
  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(
    VideoEvent(
      eventType: VideoEventType.initialized,
      duration: const Duration(minutes: 1),
      size: const Size(1280, 720),
    ),
  );
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox();
  @override
  Future<void> dispose(int playerId) async {}
  @override
  Future<void> play(int playerId) async => commands.add('play');
  @override
  Future<void> pause(int playerId) async => commands.add('pause');
  @override
  Future<void> seekTo(int playerId, Duration position) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  bool isAudioTrackSupportAvailable() => false;
}

void main() {
  const channel = MethodChannel('openplayx/picture_in_picture');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  /// A call of the native side, as from `MainActivity.onStop`.
  Future<void> native(String method) async {
    final done = Completer<void>();
    binding.channelBuffers.push(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, false)),
      (_) => done.complete(),
    );
    await done.future;
  }

  Future<(B, PlayerPageState)> open<B extends PlayerBackend>(
    WidgetTester tester, {
    required B backend,
    required bool television,
    required TargetPlatform platform,
  }) async {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => false,
    );
    addTearDown(
      () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    addTearDown(
      () => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppExperience(
        television: television,
        child: TestApp(
          home: PlayerPage(
            backend: backend,
            pickMedia: () async => LocalMedia(Uri.file('/demo.mp4'), 'Demo'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final page = tester.state<PlayerPageState>(find.byType(PlayerPage));
    await page.openFile();
    await tester.pumpAndSettle();
    expect(backend.value.status, PlaybackStatus.playing);
    return (backend, page);
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('leaving the app on a ${platform.name} television pauses', (
      tester,
    ) async {
      final (backend, page) = await open(
        tester,
        backend: FakeBackend(),
        television: true,
        platform: platform,
      );
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(backend.value.status, PlaybackStatus.paused);

      // Android reports "closed" from onStop, after the lifecycle change.
      await native('closed');
      await tester.pump();
      expect(page.controller.state.background, isTrue);
      // A video that only now finishes opening stays silent too.
      await backend.play();
      await tester.pump();
      expect(backend.value.status, PlaybackStatus.paused);

      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(page.controller.state.background, isFalse);
      expect(backend.value.status, PlaybackStatus.paused);
      await backend.play();
      await tester.pump();
      expect(backend.value.status, PlaybackStatus.playing);
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });
  }

  for (final system in [AppPlatform.tizen, AppPlatform.webos]) {
    testWidgets('leaving the app on a ${system.name} television pauses', (
      tester,
    ) async {
      AppPlatform.debugOperatingSystem = system.name;
      addTearDown(() => AppPlatform.debugOperatingSystem = null);
      final original = VideoPlayerPlatform.instance;
      final platform = _VideoPlatform();
      VideoPlayerPlatform.instance = platform;
      addTearDown(() => VideoPlayerPlatform.instance = original);
      final (backend, _) = await open(
        tester,
        backend: SmartTvPlayerBackend(),
        television: true,
        platform: TargetPlatform.linux,
      );
      platform.commands.clear();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(platform.commands, contains('pause'));
      expect(platform.commands, isNot(contains('play')));
      expect(backend.value.status, PlaybackStatus.paused);

      // The plugin starts a video again that it paused itself.
      platform.commands.clear();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(platform.commands, isEmpty);
      expect(backend.value.status, PlaybackStatus.paused);
      await tester.pumpWidget(const SizedBox());
      unawaited(backend.close());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('a minimised desktop window keeps playing', (tester) async {
    final (backend, page) = await open(
      tester,
      backend: FakeBackend(),
      television: false,
      platform: TargetPlatform.windows,
    );
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await native('closed');
    await tester.pump();
    expect(page.controller.state.background, isFalse);
    expect(backend.value.status, PlaybackStatus.playing);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });
}
