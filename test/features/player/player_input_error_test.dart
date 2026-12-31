import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/capabilities/display/screen_awake.dart';
import 'package:openplayx/capabilities/playback/controllers/player_controller.dart';
import 'package:openplayx/capabilities/playback/models/player_state.dart';
import 'package:openplayx_media/openplayx_media.dart';

import 'player_page_test.dart' show FakeBackend;

/// The other engine was tried too.
class _FellBack extends RoutedPlayerBackend {
  @override
  bool get fellBack => true;
}

void main() {
  PlayerController create(PlayerBackend backend, SourceManager sources) =>
      PlayerController(
        backend: backend,
        screenAwake: ScreenAwakeSession(
          coordinator: ScreenAwakeCoordinator(setEnabled: (_) async {}),
        ),
        sources: sources,
        attempt: (action) async {
          await action();
          return true;
        },
        canControl: () => true,
        onSaveFailed: () {},
        onTitle: (_) {},
        onSleepFinished: () {},
        onCommandFailed: () {},
        onStatusChanged: () {},
        onBoostEnded: () {},
      );

  test('the error goes when the media plays after all', () async {
    final backend = _FellBack();
    final sources = SourceManager();
    final controller = create(backend, sources);
    addTearDown(() async {
      controller.dispose();
      await controller.releaseStream();
      backend.dispose();
      await sources.dispose();
    });
    controller.beginMedia('film.mp4');
    void report(PlaybackStatus status) =>
        backend.value = PlayerSnapshot(status: status);

    report(PlaybackStatus.error);
    expect(controller.state.error, PlayerError.unsupportedFormat);
    report(PlaybackStatus.playing);
    expect(controller.state.error, isNull);

    // The error of a command stays.
    controller.failOpen(
      const MediaInputUnsupported(MediaInputProblem.dataDisc),
    );
    report(PlaybackStatus.paused);
    report(PlaybackStatus.playing);
    expect(controller.state.error, PlayerError.unsupportedFormat);
  });

  for (final entry in {
    MediaInputProblem.audioDiscRequired: PlayerError.audioDiscRequired,
    MediaInputProblem.protectedAudio: PlayerError.protectedAudio,
    MediaInputProblem.dataDisc: PlayerError.unsupportedFormat,
  }.entries) {
    test('shows the specific input error for ${entry.key}', () async {
      final backend = FakeBackend();
      final sources = SourceManager();
      var failures = 0;
      final controller = PlayerController(
        backend: backend,
        screenAwake: ScreenAwakeSession(
          coordinator: ScreenAwakeCoordinator(setEnabled: (_) async {}),
        ),
        sources: sources,
        attempt: (action) async {
          await action();
          return true;
        },
        canControl: () => true,
        onSaveFailed: () {},
        onTitle: (_) {},
        onSleepFinished: () {},
        onCommandFailed: () {
          failures++;
        },
        onStatusChanged: () {},
        onBoostEnded: () {},
      );
      try {
        await controller.command(
          () async => throw MediaInputUnsupported(entry.key),
        );
        expect(controller.state.error, entry.value);
        expect(failures, 1);
      } finally {
        controller.dispose();
        await controller.releaseStream();
        backend.dispose();
        await sources.dispose();
      }
    });
  }
}
