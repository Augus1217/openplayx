import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_media/openplayx_media.dart' show SubtitleStage;

import '../../support/player_harness.dart';

/// The subtitles leave room for the lower controls while these are shown.
void main() {
  SubtitleStage stage(WidgetTester tester) =>
      tester.widget<SubtitleStage>(find.byType(SubtitleStage));

  for (final (interaction, first) in [
    (AppInteraction.desktop, const Key('player-control-bar')),
    (AppInteraction.mobile, const Key('player-control-bar')),
    (AppInteraction.tv, const ValueKey('tv-player-seek')),
  ]) {
    testWidgets('subtitles make room for the controls: ${interaction.name}', (
      tester,
    ) async {
      await PlayerHarness.open(tester, interaction);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      final screen = tester.view.physicalSize;
      expect(stage(tester).view, screen);
      final shown = stage(tester).clearance;
      final controls = screen.height - tester.getRect(find.byKey(first)).top;
      // Bars begin with an empty gradient; the TV timeline is below buttons.
      expect(shown, greaterThan(controls - 36));
      expect(shown, lessThan(screen.height / 2));

      await tester.pump(const Duration(seconds: 10));
      await tester.pump(const Duration(seconds: 1));
      expect(stage(tester).clearance, 0);
    });
  }

  testWidgets('controls below an upright phone picture do not lift subtitles', (
    tester,
  ) async {
    await PlayerHarness.open(
      tester,
      AppInteraction.mobile,
      size: const Size(390, 844),
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(stage(tester).view.width, 390);
    expect(stage(tester).view.height, lessThan(300));
    expect(stage(tester).clearance, 0);
  });
}
