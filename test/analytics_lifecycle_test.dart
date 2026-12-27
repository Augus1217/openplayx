import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'support/temp_paths.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('configured analytics sanitizes events, flushes lifecycle usage and survives transport failure', () async {
    final temp = Directory.systemTemp.createTempSync('opx_analytics');
    final originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = TempPaths(temp.path);
    PackageInfo.setMockInitialValues(
      appName: 'OpenPlayX',
      packageName: 'com.openplayx',
      version: '1.2.3',
      buildNumber: '1',
      buildSignature: 'test',
    );
    final calls = <MethodCall>[];
    var fail = false;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('posthog_flutter'),
      (call) async {
        calls.add(call);
        if (fail) throw PlatformException(code: 'offline');
        return null;
      },
    );
    final service = AnalyticsService.instance;
    try {
      await service.load();
      expect(service.enabled, isTrue);
      expect(service.ownsSdk, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await service.screen('LibraryGridPage');
      await service.screen('LibraryGridPage');
      await service.screen('/private/path');
      service.interaction();
      service.interaction();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // A player window opens and is used; its page is sent once.
      service.windowVisible('0', true);
      service.windowScreen('player');
      service.windowScreen('player');
      service.countWindowTap();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // It goes on counting while the main window is hidden.
      const settled = Duration(milliseconds: 350);
      service.didChangeAppLifecycleState(AppLifecycleState.hidden);
      await Future<void>.delayed(settled);
      service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      // Hiding and showing the whole App keeps the page that was used.
      service.didChangeAppLifecycleState(AppLifecycleState.hidden);
      service.windowVisible('0', false);
      await Future<void>.delayed(settled);
      service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      service.windowVisible('0', true);
      await Future<void>.delayed(settled);
      // Closing it returns to the main window.
      service.windowVisible('0', false);
      await Future<void>.delayed(settled);
      // The same with the main window in use.
      service.windowVisible('1', true);
      service.didChangeAppLifecycleState(AppLifecycleState.hidden);
      service.windowVisible('1', false);
      await Future<void>.delayed(settled);
      service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      service.windowVisible('1', true);
      await Future<void>.delayed(settled);
      service.windowVisible('1', false);
      await service.capture('playback_requested', {'source_type': 'smb'});
      await service.capture(r'$exception', {
        'error_type': 'SocketException',
        'engine_role': 'main',
      });
      service.didChangeAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await service.close();
      final captures = calls
          .where((c) => c.method == 'capture')
          .map((c) => c.arguments as Map)
          .toList();
      expect(
        captures.where((c) => c['eventName'] == 'app_session_started'),
        hasLength(1),
      );
      // Time and taps of one visit are one event, also in a separate player
      // window, whose time does not count for the page of the main window.
      final usage = [
        for (final c in captures)
          if (c['eventName'] == 'screen_usage') c['properties'] as Map,
      ];
      expect(
        usage
            .where((u) => u['screen_name'] == 'LibraryGridPage')
            .first['tap_count'],
        2,
      );
      final window = usage.where((u) => u['screen_name'] == 'player').toList();
      expect(window.first['tap_count'], 1);
      // Hidden with the main window left out, then with both.
      expect(window.first['usage_end'], 'background');
      expect(window.first['duration_ms'], greaterThanOrEqualTo(350));
      expect(window.last['usage_end'], 'navigation');
      expect(
        [
          for (final c in captures)
            if (c['eventName'] == r'$screen')
              (c['properties'] as Map)[r'$screen_name'],
        ],
        ['home', 'LibraryGridPage', 'player', 'LibraryGridPage'],
      );
      final playback = captures.firstWhere(
        (c) => c['eventName'] == 'playback_requested',
      );
      expect((playback['properties'] as Map)['app_version'], '1.2.3');
      // First-observed marker is durable across SDK restarts.
      await service.load();
      await service.close();
      expect(
        calls.where(
          (c) =>
              c.method == 'capture' &&
              (c.arguments as Map)['eventName'] == 'app_first_observed',
        ),
        hasLength(1),
      );
      final forwarded = <(String, Map<String, Object>)>[];
      service.forwardTo((event, properties) async {
        forwarded.add((event, properties));
        if (fail) throw StateError('child engine closed');
      });
      service.interaction();
      expect(forwarded.single.$1, AnalyticsService.windowTap);
      // The window reports itself as the player, not as the home page.
      expect(service.tabScreen, 'player');
      forwarded.clear();
      await service.screen('player');
      await service.screen('player');
      service.windowVisible('0', true);
      expect(
        [for (final (event, _) in forwarded) event],
        [r'$screen', AnalyticsService.windowVisibility],
      );
      fail = true;
      await service.capture('playback_failed');
    } finally {
      await service.close();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('posthog_flutter'),
        null,
      );
      PathProviderPlatform.instance = originalPaths;
      temp.deleteSync(recursive: true);
    }
  }, skip: AnalyticsService.token.isEmpty);
}
