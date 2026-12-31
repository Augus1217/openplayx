import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/files/local_media_picker.dart';
import 'package:openplayx/presentation/player/player_page.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_playback/playback.dart';

import '../../app_test_host.dart';
import 'player_page_test.dart' show FakeBackend;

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

  Future<(FakeBackend, PlayerPageState)> open(
    WidgetTester tester, {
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
    final backend = FakeBackend();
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

  testWidgets('a minimised desktop window keeps playing', (tester) async {
    final (backend, page) = await open(
      tester,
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
