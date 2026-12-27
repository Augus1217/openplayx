import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/capabilities/playback/playback_launcher.dart';
import 'package:openplayx/presentation/player/widgets/player_strain_notice.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_action.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_playback/playback.dart';

import '../../support/player_harness.dart';
import '../../support/series_library.dart';

final _switch = find.byKey(const Key('player-strain-switch'));
final _dismiss = find.byKey(const Key('player-strain-dismiss'));
final _notice = find.byType(PlayerStrainNotice);
const _uhd = Size(3840, 2160);

/// A page that plays a 60 fps video of which the device shows [shown].
class _Slow {
  _Slow(this.h);
  final PlayerHarness h;
  double shown = 41;
  final converted = <int>[];
  final released = <String>[];
  Completer<PlayableStream>? conversion;

  static Future<_Slow> open(
    WidgetTester tester,
    AppInteraction interaction, {
    LibraryService? library,
    MediaSelector? selectMedia,
    Size? size,
  }) async {
    final h = await PlayerHarness.open(
      tester,
      interaction,
      duration: const Duration(hours: 2),
      library: library,
      selectMedia: selectMedia,
      size: size,
    );
    final slow = _Slow(h);
    h.page.controller.strainClock = () => h.log.elapsed;
    h.backend.stats = () {
      final seconds = h.log.elapsed.inMilliseconds / 1000;
      return PlayerStats(
        displayedPictures: (seconds * slow.shown).round(),
        lostPictures: (seconds * (60 - slow.shown)).round(),
      );
    };
    return slow;
  }

  Future<void> play({
    ResourceRef ref = const ResourceRef('server', 'film'),
    bool converts = false,
    Size size = _uhd,
  }) async {
    await h.page.playSelection(
      SourceSelection(
        'Film',
        PlayableStream(
          Uri.https('media.example.test', '/film'),
          release: () async => released.add('film'),
          lighter: !converts
              ? null
              : (lines) {
                  converted.add(lines);
                  return (conversion = Completer<PlayableStream>()).future;
                },
        ),
        ref: ref,
      ),
    );
    await settle();
    picture(size);
  }

  void picture(Size size) {
    final value = h.backend.value;
    h.backend.value = PlayerSnapshot(
      status: value.status,
      position: value.position,
      duration: value.duration,
      canSeek: value.canSeek,
      speed: value.speed,
      volume: value.volume,
      videoSize: size,
    );
  }

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await h.tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await h.tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> close() => h.tester.pumpWidget(const SizedBox.shrink());
}

void main() {
  testWidgets('a device that is too slow is told once, with advice', (
    tester,
  ) async {
    final slow = await _Slow.open(tester, AppInteraction.desktop);
    await slow.play();
    await slow.h.playFor(const Duration(seconds: 10));
    expect(_notice, findsNothing);
    await slow.h.playFor(const Duration(seconds: 8));
    expect(_notice, findsOneWidget);
    expect(find.textContaining('建议换用码率更低的版本'), findsOneWidget);
    expect(_switch, findsNothing, reason: 'there is no easier version');
    await tester.tap(_dismiss);
    await tester.pump();
    expect(_notice, findsNothing);
    await slow.h.playFor(const Duration(seconds: 40));
    expect(_notice, findsNothing);
    expect(slow.h.backend.value.status, PlaybackStatus.playing);
    await slow.close();
  });

  testWidgets('the notice goes away by itself', (tester) async {
    final slow = await _Slow.open(tester, AppInteraction.mobile);
    await slow.play();
    await slow.h.playFor(const Duration(seconds: 18));
    expect(_notice, findsOneWidget);
    await slow.h.playFor(const Duration(seconds: 21));
    expect(_notice, findsNothing);
    await slow.close();
  });

  testWidgets('smooth, small, hidden and faster video is left alone', (
    tester,
  ) async {
    final slow = await _Slow.open(tester, AppInteraction.desktop);
    slow.shown = 58;
    await slow.play();
    await slow.h.playFor(const Duration(seconds: 25));
    expect(_notice, findsNothing, reason: 'smooth');

    slow.shown = 41;
    await slow.play(size: const Size(720, 576));
    await slow.h.playFor(const Duration(seconds: 25));
    expect(_notice, findsNothing, reason: 'small');

    await slow.play();
    slow.h.page.controller.pictureVisible = false;
    await slow.h.playFor(const Duration(seconds: 25));
    expect(_notice, findsNothing, reason: 'hidden');
    slow.h.page.controller.pictureVisible = true;

    await slow.h.page.controller.tools.setSpeed(2);
    await tester.pump();
    await slow.h.playFor(const Duration(seconds: 25));
    expect(_notice, findsNothing, reason: 'faster');
    await slow.close();
  });

  testWidgets('the server converts the video, which goes on where it was', (
    tester,
  ) async {
    final slow = await _Slow.open(tester, AppInteraction.desktop);
    await slow.play(converts: true);
    await slow.h.playFor(const Duration(seconds: 18));
    expect(find.descendant(of: _switch, matching: find.textContaining('1080p')),
        findsOneWidget);
    await tester.tap(_switch);
    await tester.pump();
    expect(slow.converted, [1080]);
    expect(_notice, findsNothing);
    // The playing one goes on until the other is there.
    await slow.h.playFor(const Duration(seconds: 3));
    expect(slow.released, isEmpty);
    final position = slow.h.backend.value.position;
    expect(position, greaterThan(const Duration(seconds: 20)));
    slow.conversion!.complete(
      PlayableStream(Uri.https('media.example.test', '/film-1080')),
    );
    await slow.settle();
    expect(slow.h.backend.opened.last.path, '/film-1080');
    expect(slow.released, ['film']);
    slow.picture(const Size(1920, 1080));
    await slow.settle();
    expect(
      (slow.h.backend.value.position - position).abs(),
      lessThan(const Duration(seconds: 2)),
    );
    await slow.close();
  });

  testWidgets('a failed conversion keeps the video playing', (tester) async {
    final slow = await _Slow.open(tester, AppInteraction.desktop);
    await slow.play(converts: true);
    await slow.h.playFor(const Duration(seconds: 18));
    final opened = slow.h.backend.opened.length;
    await tester.tap(_switch);
    await tester.pump();
    slow.conversion!.completeError(
      const PluginException('offline', 'https://server/?token=secret'),
    );
    await slow.settle();
    expect(slow.h.backend.opened, hasLength(opened));
    expect(slow.released, isEmpty);
    expect(slow.h.backend.value.status, PlaybackStatus.playing);
    expect(find.textContaining('secret'), findsNothing);
    expect(find.textContaining('无法切换版本'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await slow.close();
  });

  testWidgets('a conversion that comes too late is not played', (tester) async {
    final slow = await _Slow.open(tester, AppInteraction.desktop);
    await slow.play(converts: true);
    await slow.h.playFor(const Duration(seconds: 18));
    await tester.tap(_switch);
    await tester.pump();
    final late = slow.conversion!;
    await slow.play();
    final opened = slow.h.backend.opened.length;
    late.complete(
      PlayableStream(
        Uri.https('media.example.test', '/film-1080'),
        release: () async => slow.released.add('film-1080'),
      ),
    );
    await slow.settle();
    expect(slow.h.backend.opened, hasLength(opened));
    expect(slow.released, contains('film-1080'));
    await slow.close();
  });

  testWidgets('a lower version in the library comes before the server', (
    tester,
  ) async {
    const uhd = ResourceRef('test', '/film/Film.2160p.mkv');
    const hd = ResourceRef('test', '/film/Film.1080p.mkv');
    final library = SeriesLibrary();
    addTearDown(library.service.close);
    final media = library.add(1, file: uhd);
    library.add(1, file: hd);
    library.service.db.execute('UPDATE resources SET media_id=?', [media]);
    final requests = <ResourceRef>[];
    final slow = await _Slow.open(
      tester,
      AppInteraction.desktop,
      library: library.service,
      selectMedia: (ref, name, {entry, startFromBeginning = false, wanted}) {
        requests.add(ref);
        return Future.value(
          SourceSelection(
            name,
            PlayableStream(Uri.https('media.example.test', '/hd')),
            ref: ref,
          ),
        );
      },
    );
    await slow.play(ref: uhd, converts: true);
    await slow.h.playFor(const Duration(seconds: 18));
    final position = slow.h.backend.value.position;
    await tester.tap(_switch);
    await slow.settle();
    expect(slow.converted, isEmpty);
    expect(requests.single.id, hd.id);
    expect(slow.h.backend.opened.last.path, '/hd');
    slow.picture(const Size(1920, 1080));
    await slow.settle();
    expect(
      (slow.h.backend.value.position - position).abs(),
      lessThan(const Duration(seconds: 2)),
    );
    await slow.close();
  });

  testWidgets('the TV remote reaches the button above the controls', (
    tester,
  ) async {
    final slow = await _Slow.open(tester, AppInteraction.tv);
    await slow.play(converts: true);
    await slow.h.playFor(const Duration(seconds: 18));
    expect(_notice, findsOneWidget);
    expect(_dismiss, findsNothing);
    bool focused() => tester.widget<TvAction>(_switch).focusNode!.hasFocus;
    expect(focused(), isFalse, reason: 'it never takes the focus itself');
    await slow.h.press(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 400));
    await slow.h.focusTv('play');
    await slow.h.press(LogicalKeyboardKey.arrowUp);
    await tester.pump(const Duration(milliseconds: 400));
    if (!focused()) {
      await slow.h.press(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 400));
    }
    expect(focused(), isTrue);
    await slow.h.press(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focused(), isFalse);
    await slow.h.press(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(focused(), isTrue);
    await slow.h.press(LogicalKeyboardKey.select);
    await tester.pump();
    expect(slow.converted, [1080]);
    slow.conversion!.complete(
      PlayableStream(Uri.https('media.example.test', '/film-1080')),
    );
    await slow.settle();
    expect(slow.h.backend.opened.last.path, '/film-1080');
    expect(FocusManager.instance.primaryFocus?.context, isNotNull);
    await slow.close();
  });

  testWidgets('it fits a small phone in both directions', (tester) async {
    for (final size in const [Size(320, 568), Size(568, 320)]) {
      final slow = await _Slow.open(
        tester,
        AppInteraction.mobile,
        size: size,
      );
      await slow.play(converts: true);
      await slow.h.playFor(const Duration(seconds: 18));
      final bounds = Offset.zero & size;
      final rect = tester.getRect(_notice);
      expect(bounds.contains(rect.topLeft), isTrue, reason: '$size $rect');
      expect(bounds.contains(rect.bottomRight), isTrue, reason: '$size $rect');
      expect(tester.takeException(), isNull);
      await slow.close();
      await tester.pump(const Duration(seconds: 1));
    }
  });
}
