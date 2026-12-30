import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/analytics/playback_analytics.dart';
import 'package:openplayx_playback/playback.dart';

/// A successful start; there is no event of its own for it.
bool started((String, Map<String, Object>) event) =>
    event.$1 == 'playback_startup_completed' &&
    event.$2['status'] == 'success';

void main() {
  test('measures startup, playing, buffering and pause separately; ending emits once', () {
    var clock = Duration.zero;
    final events = <(String, Map<String, Object>)>[];
    final tracker = PlaybackAnalytics(
      clock: () => clock,
      emit: (e, p) => events.add((e, p)),
    );
    tracker.begin();
    clock = const Duration(seconds: 2);
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.playing));
    expect(events.where(started), isEmpty);
    tracker.startup!.presented('displayed_frame', sampleIntervalMs: 100);
    expect(
      events.where(started).single.$2['startup_ms'],
      2000,
    );
    clock = const Duration(seconds: 12);
    tracker.update(
      const PlayerSnapshot(status: PlaybackStatus.playing, isBuffering: true),
    );
    clock = const Duration(seconds: 15);
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.paused));
    clock = const Duration(seconds: 25);
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.playing));
    clock = const Duration(seconds: 30);
    tracker.update(
      const PlayerSnapshot(
        status: PlaybackStatus.ended,
        position: Duration(seconds: 15),
        duration: Duration(seconds: 15),
      ),
    );
    tracker.finish();
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.ended));
    final result = events.where((e) => e.$1 == 'playback_finished').single.$2;
    expect(result['playing_ms'], 15000);
    expect(result['buffering_ms'], 3000);
    expect(result['buffering_count'], 1);
    expect(result['completed'], true);
    expect(result['progress_percent'], 100);
  });
  test('the time from a seek until playback goes on is measured', () {
    var clock = Duration.zero;
    final events = <(String, Map<String, Object>)>[];
    final tracker = PlaybackAnalytics(
      clock: () => clock,
      emit: (e, p) => events.add((e, p)),
    );
    const playing = PlayerSnapshot(status: PlaybackStatus.playing);
    void at(int ms, PlayerSnapshot value, {bool seeking = false}) {
      clock = Duration(milliseconds: ms);
      tracker.update(value, seeking: seeking);
    }

    tracker.begin();
    // The jump to the saved position belongs to the start.
    at(0, const PlayerSnapshot(), seeking: true);
    at(1000, playing);
    at(2000, playing, seeking: true);
    at(2500, playing, seeking: true);
    at(
      3000,
      const PlayerSnapshot(status: PlaybackStatus.playing, isBuffering: true),
    );
    at(3700, playing);
    // Paused meanwhile: nobody waited.
    at(5000, playing, seeking: true);
    at(9000, const PlayerSnapshot(status: PlaybackStatus.paused));
    at(9500, playing);
    tracker.finish();
    final result = events.singleWhere((e) => e.$1 == 'playback_finished').$2;
    expect(result['seek_count'], 1);
    expect(result['seek_recovery_ms'], 1700);
  });
  test(
    'seek does not imply completion; switching media finalizes old attempt',
    () {
      var clock = Duration.zero;
      final events = <(String, Map<String, Object>)>[];
      final tracker = PlaybackAnalytics(
        clock: () => clock,
        emit: (e, p) => events.add((e, p)),
      );
      tracker.begin();
      tracker.update(const PlayerSnapshot(status: PlaybackStatus.playing));
      clock = const Duration(seconds: 1);
      tracker.update(
        const PlayerSnapshot(
          status: PlaybackStatus.paused,
          position: Duration(hours: 2),
          duration: Duration(hours: 2),
        ),
      );
      tracker.begin();
      final summaries = events
          .where((e) => e.$1 == 'playback_finished')
          .toList();
      expect(summaries.single.$2['playing_ms'], 1000);
      expect(summaries.single.$2['completed'], false);
      expect(
        events.first.$2['playback_id'],
        isNot(events.last.$2['playback_id']),
      );
      tracker.update(const PlayerSnapshot(status: PlaybackStatus.error));
      // It never started, which the startup result says already.
      expect(events.where((e) => e.$1 == 'playback_failed'), isEmpty);
      expect(
        events
            .lastWhere((e) => e.$1 == 'playback_startup_completed')
            .$2['status'],
        'failed',
      );
      expect(events.where((e) => e.$1 == 'playback_finished').length, 2);
    },
  );

  test('playback_failed is an error after a successful start', () {
    final events = <(String, Map<String, Object>)>[];
    final tracker = PlaybackAnalytics(emit: (e, p) => events.add((e, p)));
    tracker.begin();
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.playing));
    tracker.startup!.presented('displayed_frame');
    tracker.update(
      const PlayerSnapshot(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 9),
      ),
    );
    tracker.update(const PlayerSnapshot(status: PlaybackStatus.error));
    expect(events.where(started).length, 1);
    final failed = events.singleWhere((e) => e.$1 == 'playback_failed').$2;
    expect(failed['playback_id'], tracker.startup!.id);
    expect(failed['position_ms'], 9000);
  });

  test('playback that began after the startup timeout can still fail', () {
    var clock = Duration.zero;
    final events = <(String, Map<String, Object>)>[];
    final tracker = PlaybackAnalytics(
      clock: () => clock,
      emit: (e, p) => events.add((e, p)),
    );
    void play(int seconds) {
      clock = Duration(seconds: 40 + seconds);
      tracker.update(
        PlayerSnapshot(
          status: PlaybackStatus.playing,
          position: Duration(seconds: seconds),
        ),
      );
    }

    for (final seconds in [1, 5]) {
      events.clear();
      tracker.begin();
      tracker.startup!.finish('timeout');
      for (var at = 0; at <= seconds; at++) {
        play(at);
      }
      tracker.update(const PlayerSnapshot(status: PlaybackStatus.error));
      expect(
        [
          for (final (name, properties) in events)
            if (name == 'playback_failed') properties['position_ms'],
        ],
        [if (seconds == 5) 5000],
      );
    }
  });

  test('slow playback without buffering reports its real speed and drops', () async {
    var clock = Duration.zero;
    final events = <(String, Map<String, Object>)>[];
    final tracker = PlaybackAnalytics(
      clock: () => clock,
      emit: (e, p) => events.add((e, p)),
      readFrames: () async => (shown: 400, dropped: 300),
    );
    void play(int atMs, int positionMs) {
      clock = Duration(milliseconds: atMs);
      tracker.update(
        PlayerSnapshot(
          status: PlaybackStatus.playing,
          position: Duration(milliseconds: positionMs),
        ),
      );
    }

    tracker.begin();
    play(1000, 0);
    // Waiting for the first picture does not count as slow playback.
    play(6000, 0);
    tracker.startup!.presented('displayed_frame', sampleIntervalMs: 100);
    for (var second = 1; second <= 10; second++) {
      play(6000 + second * 1000, second * 600);
    }
    // A seek is left out of the measurement.
    play(17000, 900000);
    await Future<void>.delayed(Duration.zero);
    tracker.finish();
    final result = events.singleWhere((e) => e.$1 == 'playback_finished').$2;
    expect(result['expected_media_ms'], 10000);
    expect(result['advanced_media_ms'], 6000);
    expect(result['playback_speed_percent'], 60);
    expect(result['buffering_count'], 0);
    expect(result['dropped_frames'], 300);
  });

  group('video decoding', () {
    late Duration clock;
    late List<(String, Map<String, Object>)> events;
    late Future<Map<String, Object>?> Function() read;
    late PlaybackAnalytics tracker;
    const playing = PlayerSnapshot(status: PlaybackStatus.playing);
    Iterable<Map<String, Object>> reports() =>
        events.where((e) => e.$1 == 'playback_video_decoding').map((e) => e.$2);
    Future<void> playUntil(int seconds) async {
      clock = Duration(seconds: seconds);
      tracker.update(playing);
      await pumpEventQueue();
    }

    setUp(() {
      clock = Duration.zero;
      events = [];
      read = () async => {'decode_mode': 'software', 'video_codec': 'av1'};
      tracker = PlaybackAnalytics(
        clock: () => clock,
        emit: (e, p) => events.add((e, p)),
        readDecoding: () => read(),
        readDevice: () async => {'device_model': 'Apple TV'},
      );
      tracker.begin();
      tracker.update(playing);
    });
    tearDown(() => tracker.finish());

    test('is reported once, after the decoder settled', () async {
      await playUntil(2);
      expect(reports(), isEmpty);
      await playUntil(3);
      await playUntil(10);
      final report = reports().single;
      expect(report['playback_id'], tracker.startup!.id);
      expect(report['decode_mode'], 'software');
      expect(report['video_codec'], 'av1');
      expect(report['device_model'], 'Apple TV');
      tracker.begin();
      tracker.update(playing);
      await playUntil(14);
      expect(reports().length, 2);
    });

    test('audio is never reported and reads are bounded', () async {
      var reads = 0;
      read = () async {
        reads++;
        return null;
      };
      for (var i = 1; i < 30; i++) {
        await playUntil(i);
      }
      expect(reports(), isEmpty);
      expect(reads, 5);
    });

    test('a late reply for replaced media is dropped', () async {
      final pending = Completer<Map<String, Object>?>();
      read = () => pending.future;
      await playUntil(3);
      tracker.begin();
      pending.complete({'decode_mode': 'hardware'});
      await pumpEventQueue();
      expect(reports(), isEmpty);
    });

    test('a failing read does not interrupt playback tracking', () async {
      read = () async => throw StateError('closing');
      await playUntil(3);
      expect(reports(), isEmpty);
      tracker.finish();
      expect(events.last.$1, 'playback_finished');
    });
  });

  group('when no picture is counted', () {
    ({List<(String, Map<String, Object>)> events, PlaybackAnalytics tracker, void Function(int seconds, {int position}) play})
    start(WidgetTester tester, {String? Function()? disc}) {
      final events = <(String, Map<String, Object>)>[];
      var clock = Duration.zero;
      final tracker = PlaybackAnalytics(
        clock: () => clock,
        readDisc: disc,
        emit: (e, p) => events.add((e, p)),
      )..begin();
      return (
        events: events,
        tracker: tracker,
        play: (seconds, {position = 0}) {
          clock = Duration(seconds: seconds);
          tracker.update(
            PlayerSnapshot(
              status: PlaybackStatus.playing,
              position: Duration(seconds: position),
            ),
          );
        },
      );
    }

    Map<String, Object> outcome(List<(String, Map<String, Object>)> events) =>
        events.where((e) => e.$1 == 'playback_startup_completed').single.$2;

    testWidgets('advancing media is no timeout', (tester) async {
      final run = start(tester);
      run.play(2);
      for (var s = 3; s <= 8; s++) {
        run.play(s, position: s - 2);
      }
      await tester.pump(const Duration(seconds: 30));
      final result = outcome(run.events);
      expect(result['status'], 'success');
      expect(result['startup_boundary'], 'playing_state');
      expect(result['startup_ms'], 2000);
      expect(result.containsKey('error_category'), isFalse);
      run.tracker.finish();
    });

    testWidgets('neither is a still disc menu, which is counted apart', (
      tester,
    ) async {
      var disc = 'menu';
      final run = start(tester, disc: () => disc);
      run.play(1);
      run.play(6);
      await tester.pump(const Duration(seconds: 30));
      expect(outcome(run.events)['status'], 'success');
      expect(outcome(run.events)['disc_content'], 'menu');
      disc = 'title';
      run.play(7);
      run.play(17);
      run.tracker.finish();
      final summary = run.events.last.$2;
      expect(summary['disc_content'], 'title');
      expect(summary['disc_menu_ms'], 6000);
      expect(summary['playing_ms'], 16000);
    });

    testWidgets('media that stands still times out, even after a resume seek', (
      tester,
    ) async {
      final run = start(tester);
      run.play(1);
      run.play(2, position: 600);
      run.play(20, position: 600);
      await tester.pump(const Duration(seconds: 30));
      expect(outcome(run.events)['status'], 'timeout');
      run.tracker.finish();
    });
  });

  test('quitting ends the open playback once', () {
    final events = <String>[];
    final tracker = PlaybackAnalytics(emit: (e, _) => events.add(e))..begin();
    PlaybackAnalytics.finishAll();
    PlaybackAnalytics.finishAll();
    tracker.finish();
    expect(events.where((e) => e == 'playback_finished'), hasLength(1));
  });

}
