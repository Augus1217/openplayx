import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/media_chapter.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/capabilities/playback/controllers/player_controller.dart';
import 'package:openplayx/capabilities/playback/models/player_state.dart';
import 'package:openplayx_playback/playback.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import 'player_page_test.dart' show FakeBackend;

void main() {
  late FakeBackend backend;
  late PlayerController controller;
  setUp(() {
    backend = FakeBackend();
    controller = PlayerController(
      backend: backend,
      sources: SourceManager(),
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
  });
  test(
    'native playback error stops, retries once, then releases old stream',
    () async {
      final order = <String>[];
      final next = PlayableStream(
        Uri.parse('http://localhost/remux.ts'),
        release: () async {
          order.add('release remux');
        },
      );
      final direct = PlayableStream(
        Uri.parse('http://localhost/direct.mp4'),
        fallback: () async {
          order.add('retry');
          expect(backend.stops, 1);
          return next;
        },
        release: () async {
          order.add('release direct');
        },
      );
      controller.beginMedia('Test');
      await controller.openSelection(SourceSelection('Test', direct));
      backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(backend.opened.map((u) => u.path), ['/direct.mp4', '/remux.ts']);
      expect(order, ['release direct', 'retry']);
      backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(backend.opened, hasLength(2));
      await controller.releaseStream();
      expect(order.last, 'release remux');
    },
  );
  test('the stream follows the viewer after a pause and a jump, not on opening', () async {
    final reports = <(int, int, bool)>[];
    final stream = PlayableStream(
      Uri.parse('http://localhost/film.mkv'),
      playhead: (position, duration, {required paused}) =>
          reports.add((position.inSeconds, duration.inSeconds, paused)),
    );
    void at(int seconds, [PlaybackStatus status = PlaybackStatus.playing]) =>
        backend.value = PlayerSnapshot(
          status: status,
          position: Duration(seconds: seconds),
          duration: const Duration(minutes: 1),
          canSeek: true,
        );
    controller.beginMedia('Test');
    await controller.openSelection(SourceSelection('Test', stream));
    at(1);
    expect(reports, isEmpty); // It may still resume elsewhere.
    at(2);
    at(3, PlaybackStatus.paused);
    at(40, PlaybackStatus.paused);
    expect(reports, [(3, 60, true), (40, 60, true)]);
    await controller.releaseStream();
    at(50);
    expect(reports, hasLength(2));
  });
  test('a stream that replaces another goes on where that one was', () async {
    PlayableStream stream(String name) =>
        PlayableStream(Uri.parse('http://localhost/$name'));
    void at(int seconds) => backend.value = PlayerSnapshot(
      status: PlaybackStatus.playing,
      position: Duration(seconds: seconds),
      duration: const Duration(minutes: 1),
      canSeek: true,
    );
    controller.beginMedia('Test');
    await controller.openSelection(SourceSelection('Test', stream('one')));
    at(9);
    controller.beginMedia('Test', retryPosition: const Duration(seconds: 9));
    // The one before still plays and reports.
    at(10);
    expect(backend.seeks, isEmpty);
    await controller.openSelection(SourceSelection('Test', stream('two')));
    expect(backend.opened.last.path, '/two');
    expect(backend.seeks, [const Duration(seconds: 9)]);
    at(11);
    expect(backend.seeks, hasLength(1));
    await controller.releaseStream();
  });
  test('chapters follow the stream that plays', () async {
    List<MediaChapter> chapters(String name) => [
      MediaChapter(Duration.zero, name),
      const MediaChapter(Duration(seconds: 20)),
    ];
    final direct = PlayableStream(
      Uri.parse('http://localhost/direct.mp4'),
      chapters: chapters('direct'),
      fallback: () async => PlayableStream(
        Uri.parse('http://localhost/remux.ts'),
        chapters: chapters('remux'),
      ),
    );
    const playing = PlayerSnapshot(
      status: PlaybackStatus.playing,
      duration: Duration(minutes: 1),
    );
    controller.beginMedia('Test');
    await controller.openSelection(SourceSelection('Test', direct));
    backend.value = playing;
    expect(controller.chapters.items.first.name, 'direct');
    backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
    expect(controller.chapters.isEmpty, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    backend.value = playing;
    expect(controller.chapters.items.first.name, 'remux');
    await controller.releaseStream();
    expect(controller.chapters.isEmpty, isTrue);
  });
  test(
    'cancelled pending fallback is released without opening or replacing media',
    () async {
      final ready = Completer<PlayableStream>();
      var released = 0;
      final direct = PlayableStream(
        Uri.parse('http://localhost/direct.mp4'),
        fallback: () => ready.future,
      );
      controller.beginMedia('Test');
      await controller.openSelection(SourceSelection('Test', direct));
      backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await controller.releaseStream();
      ready.complete(
        PlayableStream(
          Uri.parse('http://localhost/late.ts'),
          release: () async {
            released++;
          },
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(backend.opened, hasLength(1));
      expect(released, 1);
    },
  );
  test(
    'unsupported fallback shows unsupportedFormat and reports no exception',
    () async {
      // A server that cannot convert the media is not an app error
      // (OPENPLAYX-2N, OPENP-381).
      final reported = <Object?>[];
      await Sentry.init((options) {
        options
          ..dsn = 'https://public@example.invalid/1'
          ..beforeSend = (event, hint) {
            reported.add(event.throwable);
            return null;
          };
      });
      addTearDown(Sentry.close);
      final direct = PlayableStream(
        Uri.parse('http://localhost/direct.mp4'),
        fallback: () async => throw const PluginException(
          'unsupported',
          'No playable version.',
        ),
      );
      controller.beginMedia('Test');
      await controller.openSelection(SourceSelection('Test', direct));
      backend.value = const PlayerSnapshot(status: PlaybackStatus.error);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(controller.state.error, PlayerError.unsupportedFormat);
      expect(reported, isEmpty);
    },
  );
}
