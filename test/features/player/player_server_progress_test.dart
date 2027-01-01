import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/playback/controllers/playback_history.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/configuration_database.dart';
import 'package:openplayx/data/sync/sync_store.dart';
import 'package:openplayx/presentation/player/state/player_prefs.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_playback/playback.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../data/sync/account_sync_test.dart' as sync_test;
import '../../support/player_harness.dart';
import '../../support/series_library.dart';
import 'player_page_test.dart' show FakeBackend;

Duration _s(num seconds) => Duration(milliseconds: (seconds * 1000).round());

/// The player with a media server that knows [server], over a library that
/// may know something itself.
Future<({List<Duration> seeks, List<int> reports, int? saved})> _play(
  WidgetTester tester, {
  SourceWatchState? server,
  int? local,
  bool startFromBeginning = false,
  Object? seekError,
  int? jump,
}) async {
  final LibraryService service = SeriesLibrary.season(1).service;
  addTearDown(service.close);
  final id = service.resourceFor(SeriesLibrary.ref(1))!['id'] as String;
  if (local != null) {
    service.saveProgress(id, service.beginSession(id), _s(local), _s(600));
  }
  final h = await PlayerHarness.open(
    tester,
    AppInteraction.values.first,
    duration: _s(600),
    prefs: const PlayerPrefs(resumeRewind: Duration.zero),
    library: service,
  );
  if (seekError != null) h.backend.seekBehavior = SeekBehavior.fails(seekError);
  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(_s(.005)));
      await tester.pump(_s(.02));
    }
  }

  final reports = <int>[];
  h.backend.seeks.clear();
  await h.page.playSelection(
    SourceSelection(
      'e1',
      PlayableStream(
        Uri.https('media.example.test', '/e1'),
        watchState: server,
        progress: (position, _, {required paused, required completed}) async =>
            reports.add(position.inSeconds),
      ),
      ref: SeriesLibrary.ref(1),
      startFromBeginning: startFromBeginning,
    ),
  );
  await settle();
  await h.playFor(_s(2));
  if (jump != null) {
    await h.backend.seek(_s(jump));
    h.backend.report(position: _s(jump));
    await h.playFor(_s(2));
  }
  expect(await h.page.stopPlayback(), isTrue);
  await settle();
  final seeks = [...h.backend.seeks];
  final saved = service.checkpoint(id)?['position'] as int?;
  await tester.pumpWidget(const SizedBox());
  await tester.pumpAndSettle();
  return (seeks: seeks, reports: reports, saved: saved);
}

SourceWatchState _at(int seconds, {Duration ago = Duration.zero}) =>
    SourceWatchState(
      position: _s(seconds),
      duration: _s(600),
      at: DateTime.now().subtract(ago),
    );

void main() {
  testWidgets('goes on from the server when nothing was played here', (
    tester,
  ) async {
    final p = await _play(
      tester,
      server: _at(300, ago: const Duration(days: 2)),
    );
    expect(p.seeks, [_s(300)]);
    expect(p.reports, isNotEmpty);
    // Never the start, which would cost the server its place.
    expect(p.reports, everyElement(greaterThanOrEqualTo(300)));
    expect(p.saved, greaterThanOrEqualTo(300000));
  });

  testWidgets('the newer of both places counts', (tester) async {
    final older = await _play(
      tester,
      local: 100,
      server: _at(300, ago: const Duration(days: 2)),
    );
    expect(older.seeks, [_s(100)]);
    expect(older.reports, everyElement(inInclusiveRange(100, 110)));
    final newer = await _play(
      tester,
      local: 100,
      server: _at(300, ago: const Duration(minutes: -5)),
    );
    expect(newer.seeks, [_s(300)]);
  });

  testWidgets('the last position reaches the server when playback stops', (
    tester,
  ) async {
    // Soon after the report at the start, so that no other one is due.
    final p = await _play(tester, server: _at(300), jump: 400);
    expect(p.reports.first, 300);
    expect(p.reports.last, inInclusiveRange(401, 410));
  });

  testWidgets('from the beginning is the choice of the viewer', (tester) async {
    final p = await _play(tester, server: _at(300), startFromBeginning: true);
    expect(p.seeks, isEmpty);
    expect(p.reports.last, lessThan(10));
  });

  testWidgets('a place that is not reached stays on the server', (
    tester,
  ) async {
    final p = await _play(
      tester,
      server: _at(300),
      seekError: StateError('offline'),
    );
    expect(p.seeks, isNotEmpty);
    expect(p.reports, isEmpty);
  });

  for (final (title, version, position, minutes, expected) in [
    ('an empty Space leaves the place of the server', 0, 0, 0, 300),
    ('an older place of the Space gives way', 1, 60, 60, 300),
    ('a newer place of the Space counts', 1, 60, -5, 60),
  ]) {
    test(title, () async {
      final configuration = sqlite3.openInMemory();
      ConfigurationDatabase.initialize(configuration);
      sync_test.session(configuration, 'a');
      final library = LibraryService(
        sqlite3.openInMemory(),
        configuration: configuration,
        startSync: false,
      );
      const ref = ResourceRef('s', '/shared.mp4');
      final media = library.register(
        const SourceEntry(ref, 'shared.mp4', isFolder: false),
      );
      final local = library.resources(media).first['id'] as String;
      SyncStore(configuration)
        ..put('a', 'meta', 'consent', {'enabled': true})
        ..put('a', 'resource_binding', local, {
          'local_id': local,
          'media_id': media,
          'resource_uid': sync_test.resource,
        })
        ..put('a', 'progress', sync_test.resource, {
          ...sync_test.progress(version: version, position: position * 1000),
          'updated_at': DateTime.now()
              .subtract(Duration(minutes: minutes))
              .toUtc()
              .toIso8601String(),
        });
      final backend = FakeBackend();
      final stream = PlayableStream(
        Uri.https('media.example.test', '/shared'),
        watchState: _at(300, ago: const Duration(minutes: 10)),
      );
      final history = PlaybackHistory(
        backend: backend,
        attempt: (action) async {
          await action();
          return true;
        },
        onSaveFailed: () => fail('not saved'),
        onTitle: (_) {},
        onTracked: () {},
        currentStream: () => stream,
        library: library,
      );
      addTearDown(() {
        history.dispose();
        backend.dispose();
        library.close();
        configuration.close();
      });
      await history.track(ref, 'shared.mp4');
      history.onPlayback(
        backend.value = PlayerSnapshot(
          status: PlaybackStatus.playing,
          duration: _s(600),
          canSeek: true,
        ),
      );
      expect(backend.seeks, [_s(expected)]);
    });
  }
}
