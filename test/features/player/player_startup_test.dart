import 'dart:async';
import 'dart:ui' show Size;

import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/controllers/player_controller.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/core/diagnostics/playback_startup.dart';
import 'package:openplayx_playback/playback.dart';

import '../../support/analytics_recorder.dart';
import 'player_page_test.dart' show FakeBackend;

class Frames extends FakeBackend {
  int frames = 0;
  Completer<PlayerStats?>? pendingStats;
  PlayerDiscState? discState;

  /// Media whose address contains this shows an error.
  String? broken;

  /// Media whose address contains this throws instead.
  String? refused;
  @override
  Future<void> open(Uri media) async {
    if (refused case final part? when '$media'.contains(part)) {
      throw StateError('refused');
    }
    await super.open(media);
    if (broken case final part? when '$media'.contains(part)) {
      value = const PlayerSnapshot(status: PlaybackStatus.error);
    }
  }

  @override
  Future<PlayerStats?> getStats() async => pendingStats == null
      ? PlayerStats(displayedPictures: frames)
      : pendingStats!.future;
  @override
  Future<PlayerDiscState?> getDiscState() async => discState;
}

/// A successful start; there is no event of its own for it.
bool started((String, Map<String, Object>) event) =>
    event.$1 == 'playback_startup_completed' && event.$2['status'] == 'success';

void main() {
  late Frames backend;
  late PlayerController controller;
  late SourceManager sources;
  setUp(() {
    backend = Frames();
    sources = SourceManager();
    controller = PlayerController(
      backend: backend,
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
  });
  tearDown(() async {
    controller.dispose();
    await controller.releaseStream();
    backend.dispose();
    await sources.dispose();
  });

  testWidgets('playing waits for displayed pictures and completes only once', (
    tester,
  ) async {
    final events = <(String, Map<String, Object>)>[];
    var clock = const Duration(seconds: 4);
    final startup = PlaybackStartup(
      clock: () => clock,
      emit: (e, p) => events.add((e, p)),
      initial: {'source_type': 'smb', 'route': 'relay'},
    );
    startup.mark('resolve_ms');
    controller.beginMedia('Private movie', startup: startup);
    await controller.openSelection(
      SourceSelection(
        'Private movie',
        PlayableStream(Uri.parse('http://127.0.0.1/video'), startup: startup),
        ref: const ResourceRef('source', '/private.mp4'),
      ),
    );
    expect(backend.value.status, PlaybackStatus.playing);
    expect(events.where(started), isEmpty);
    clock = const Duration(seconds: 6);
    backend.frames = 1;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 500));
    final result = events.where(started).single.$2;
    expect(result['startup_ms'], 6000);
    expect(result['startup_boundary'], 'displayed_frame');
    expect(result['sample_interval_ms'], 100);
    expect(result['route'], 'relay');
    expect(result['source_type'], 'smb');
    expect(events.where((e) => e.$1 == 'playback_requested').length, 1);
  });

  for (final (name, fallback) in <(String, Future<PlayableStream> Function())>[
    ('throws', () async => throw const PluginException('timeout', '')),
    ('fails too', () async => PlayableStream(Uri.parse('https://nas/broken'))),
  ]) {
    testWidgets('a break whose replacement stream $name is one failure', (
      tester,
    ) async {
      final events = recordAnalytics();
      final startup = PlaybackStartup(emit: (_, _) {});
      controller.beginMedia('Example', startup: startup);
      await controller.openSelection(
        SourceSelection(
          'Example',
          PlayableStream(
            Uri.parse('https://nas/film'),
            startup: startup,
            fallback: fallback,
          ),
        ),
      );
      backend.value = const PlayerSnapshot(status: PlaybackStatus.playing);
      startup.presented('displayed_frame');
      backend.value = const PlayerSnapshot(
        status: PlaybackStatus.playing,
        position: Duration(minutes: 7),
      );
      backend.broken = 'broken';
      backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
      await tester.pumpAndSettle();
      final failed = events.of('playback_failed').single;
      expect(failed['playback_id'], startup.id);
      expect(failed['position_ms'], 7 * 60 * 1000);
      expect(
        failed['error_category'],
        name == 'throws' ? 'timeout' : 'playback',
      );
      expect(events.of('playback_finished'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('a start whose replacement stream fails too is a failure at once', (
    tester,
  ) async {
    final events = recordAnalytics();
    final startup = PlaybackStartup(
      emit: (e, p) => events.add((e, p)),
    );
    backend.refused = 'film';
    backend.broken = 'broken';
    controller.beginMedia('Example', startup: startup);
    final opening = controller.openSelection(
      SourceSelection(
        'Example',
        PlayableStream(
          Uri.parse('https://nas/film'),
          startup: startup,
          fallback: () async => PlayableStream(Uri.parse('https://nas/broken')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await opening;
    expect(
      events.of('playback_startup_completed').single['status'],
      'failed',
    );
    expect(events.of('playback_failed'), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a late stats reply from replaced media cannot start the next attempt',
    (tester) async {
      final oldEvents = <String>[], newEvents = <String>[];
      final old = PlaybackStartup(
        emit: (e, p) => oldEvents.add('$e ${p['status']}'),
      );
      controller.beginMedia('old', startup: old);
      backend.pendingStats = Completer<PlayerStats?>();
      await controller.openSelection(
        SourceSelection(
          'old',
          PlayableStream(Uri.parse('http://127.0.0.1/old')),
        ),
      );
      final oldStats = backend.pendingStats!;
      final fresh = PlaybackStartup(
        emit: (e, p) => newEvents.add('$e ${p['status']}'),
      );
      controller.beginMedia('new', startup: fresh);
      backend.pendingStats = null;
      await controller.openSelection(
        SourceSelection(
          'new',
          PlayableStream(Uri.parse('http://127.0.0.1/new')),
        ),
      );
      oldStats.complete(const PlayerStats(displayedPictures: 99));
      await tester.pump();
      expect(
        oldEvents.where((e) => e == 'playback_startup_completed success'),
        isEmpty,
      );
      expect(
        newEvents.where((e) => e == 'playback_startup_completed success'),
        isEmpty,
      );
      expect(old.pending, isFalse);
      backend.frames = 1;
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        newEvents
            .where((e) => e == 'playback_startup_completed success')
            .length,
        1,
      );
      controller.endMedia();
    },
  );

  testWidgets(
    'DVD still menu completes startup when video size is ready even at 0 frames',
    (tester) async {
      final events = <(String, Map<String, Object>)>[];
      var clock = const Duration(milliseconds: 200);
      final startup = PlaybackStartup(
        clock: () => clock,
        emit: (e, p) => events.add((e, p)),
        initial: {'source_type': 'local'},
      );
      backend.discState = const PlayerDiscState(
        titles: [PlayerDiscTitle(id: 0, isMenu: true)],
        current: 0,
        menuActive: true,
      );
      controller.beginMedia('DVD', startup: startup);
      await controller.openSelection(
        SourceSelection(
          'DVD',
          PlayableStream(Uri.parse('dvd:///movie/VIDEO_TS'), startup: startup),
        ),
      );
      backend.value = const PlayerSnapshot(
        status: PlaybackStatus.playing,
        videoSize: Size(768, 576),
      );
      // Allow DiscController's 500ms poll + 100ms presentation poll to run.
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 100));
      final result = events.where(started).single.$2;
      expect(result['startup_boundary'], 'disc_menu');
      expect(result['media_kind'], 'video');
      expect(result['startup_ms'], 200);
      controller.endMedia();
    },
  );
}
