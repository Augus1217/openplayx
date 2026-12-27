import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';
import 'package:openplayx/data/analytics/fullscreen_analytics.dart';

void main() {
  testWidgets('reports each change once, with how long the last state held', (
    tester,
  ) async {
    tester.view.display.size = const Size(1920, 1080);
    tester.view.display.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1920, 1080);
    addTearDown(tester.view.reset);
    addTearDown(tester.view.display.reset);
    var clock = Duration.zero;
    final events = <Map<String, Object>>[];
    final reports = FullscreenAnalytics(
      playbackId: () => 'attempt-1',
      clock: () => clock,
      emit: (event, properties) async {
        expectSync(AnalyticsService.events, contains(event));
        expectSync(AnalyticsService.sanitize(properties), properties);
        events.add(properties);
      },
    );
    reports.changed(true, requested: true, view: tester.view);
    // The window announces the same change.
    reports.changed(true, view: tester.view);
    expect(events, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(events, [
      {
        'playback_id': 'attempt-1',
        'fullscreen': true,
        'status': 'success',
        'viewport_display_percent': 100,
      },
    ]);

    clock = const Duration(seconds: 2);
    tester.view.physicalSize = const Size(960, 540);
    reports.changed(false, view: tester.view);
    reports.changed(false, requested: true, view: tester.view);
    reports.dispose();
    expect(events.skip(1), [
      {
        'playback_id': 'attempt-1',
        'fullscreen': false,
        'status': 'success',
        'duration_ms': 2000,
        'viewport_display_percent': 25,
      },
      {
        'playback_id': 'attempt-1',
        'fullscreen': true,
        'status': 'failed',
        'duration_ms': 0,
        'viewport_display_percent': 25,
      },
    ]);
  });
}
