// Walks the interface on an Apple TV with remote keys and checks where the
// focus goes: first control of each page, nothing passed on the way, dialogs
// not on their X, the player on play. Uses made-up titles in memory, never the
// viewer's library.
//
// Simulator: flutter-tvos run -d <Apple-TV> -t tool/tvos_focus_check.dart
// Apple TV: build it with --profile and sign it with a bundle id of its own,
// so it installs beside the app. Prints one `FOCUS_CHECK` line per step and
// keeps them in tvos-focus-check.txt in the caches directory.
import 'dart:io';
import 'dart:ui' show KeyData, KeyEventType;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shell/app_shell.dart';

import '../test/app_test_host.dart';
import '../test/features/player/player_page_test.dart' show FakeBackend;
import '../test/support/preview_library.dart';
import '../test/support/tv_remote_audit.dart';

const _up = LogicalKeyboardKey.arrowUp;
const _down = LogicalKeyboardKey.arrowDown;
const _left = LogicalKeyboardKey.arrowLeft;
const _right = LogicalKeyboardKey.arrowRight;
const _ok = LogicalKeyboardKey.select;

/// flutter_test knows its keys in debug builds only, and an Apple TV runs none.
class _Remote extends TvRemoteAudit {
  _Remote(super.tester);

  static final _physical = {
    _up: PhysicalKeyboardKey.arrowUp,
    _down: PhysicalKeyboardKey.arrowDown,
    _left: PhysicalKeyboardKey.arrowLeft,
    _right: PhysicalKeyboardKey.arrowRight,
    _ok: PhysicalKeyboardKey.select,
  };

  @override
  Future<void> press(LogicalKeyboardKey key) async {
    for (final type in [KeyEventType.down, KeyEventType.up]) {
      // ignore: deprecated_member_use
      ServicesBinding.instance.keyEventManager.handleKeyData(
        KeyData(
          timeStamp: Duration(
            microseconds: DateTime.now().microsecondsSinceEpoch,
          ),
          type: type,
          physical: _physical[key]!.usbHidUsage,
          logical: key.keyId,
          character: null,
          synthesized: true,
        ),
      );
    }
    await settle();
  }
}

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('focus', (tester) async {
    // Before the preview library puts its own paths in place.
    final report = File('${Directory.systemTemp.path}/tvos-focus-check.txt');
    final lines = <String>[];
    void log(String line) {
      // ignore: avoid_print
      print('FOCUS_CHECK $line');
      lines.add(line);
      report.writeAsStringSync('${lines.join('\n')}\n');
    }

    var failures = 0;
    void check(String step, bool passed, String found) {
      if (!passed) failures++;
      log('${passed ? 'ok  ' : 'FAIL'} $step: $found');
    }

    final seeded = await seedPreviewLibrary(tester, '');
    await tester.pumpWidget(
      AppExperience(
        television: true,
        child: TestApp(
          home: AppShell(
            library: seeded.library,
            sources: PreviewSources(seeded.images),
            backend: FakeBackend(),
          ),
        ),
      ),
    );
    final audit = _Remote(tester);
    await audit.settle();
    String focus() => TvRemoteAudit.describe(audit.focused);
    void on(String step, String name) =>
        check(step, focus().contains(name), focus());
    Future<void> press(LogicalKeyboardKey key, String step, String name) async {
      await audit.press(key);
      on(step, name);
    }

    Future<void> page(String name) async {
      final problems = await audit.page();
      check('$name, every control', problems.isEmpty, problems.join('; '));
    }

    try {
      on('home opens on play', 'tv-home-hero-play');
      await press(_down, 'down: first shelf', '第三盏灯');
      for (var i = 0; i < 4; i++) {
        await audit.press(_right);
      }
      on('the shelf ends with all', '全部');
      await press(_right, 'the end of a line holds', '全部');
      await audit.press(_down);
      for (var i = 0; i < 9 && !focus().contains('北岸灯塔'); i++) {
        await audit.press(_left);
      }
      on('second shelf', '北岸灯塔');
      await audit.press(_ok);
      on('a series opens on play', 'tv-detail-play');
      await press(_down, 'seasons are not passed', 'tv-season');
      await press(_down, 'episodes', 'tv-episode');
      await press(_down, 'cast', '林初');
      await press(_ok, 'a person opens on close', '关闭');
      await audit.menu();
      on('back on the person', '林初');
      await press(_up, 'up: episodes', 'tv-episode');
      await press(_up, 'up: seasons', 'tv-season');
      await press(_up, 'up: play', 'tv-detail-play');

      await press(_ok, 'the player opens on play', 'tv-player-play');
      await press(_right, 'right of play', 'tv-player-forward');
      await press(_left, 'left: play again', 'tv-player-play');
      await audit.menu();
      await audit.press(_down);
      on('controls shown again: play', 'tv-player-play');
      for (var i = 0; i < 3 && !focus().contains('tv-detail-play'); i++) {
        await audit.menu();
      }
      on('back on the series', 'tv-detail-play');
      await audit.menu();

      // The sidebar, then settings.
      for (var i = 0; i < 9 && !focus().contains('tv-nav'); i++) {
        await audit.press(_left);
      }
      for (var i = 0; i < 5 && !focus().contains('tv-nav-settings'); i++) {
        await audit.press(_down);
      }
      await audit.press(_ok);
      on('settings open on their first row', 'settings-space');
      await page('settings');
      for (var i = 0; i < 9 && !focus().contains('settings-player'); i++) {
        await audit.press(_down);
      }
      await audit.press(_ok);
      for (var i = 0; i < 9 && !focus().contains('快退时长'); i++) {
        await audit.press(_down);
      }
      await press(_ok, 'a menu opens on the current choice', '10 秒');
      await audit.menu();
      for (var i = 0; i < 20 && !focus().contains('恢复默认'); i++) {
        await audit.press(_down);
      }
      await press(_ok, 'a question opens on cancel', '取消');
      await audit.menu();
      on('back on the button that asked', '恢复默认');
    } catch (error, stack) {
      failures++;
      log('FAIL $error $stack');
    }
    log('DONE failures: $failures');
  }, timeout: Timeout.none);
}
