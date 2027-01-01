import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:openplayx/data/updates/app_update_installation.dart';
import 'package:openplayx/data/updates/app_update_policy.dart';
import 'package:openplayx/data/updates/app_update_service.dart';
import 'package:openplayx/presentation/settings/app_update_widgets.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/components/external_link.dart';
import 'package:shadcn_ui/shadcn_ui.dart' show ShadButton;

import '../../app_test_host.dart';
import '../../support/launched_links.dart';

void main() {
  late Directory directory;
  late AppUpdateService service;
  late int status;
  late String tag;
  late int requests;
  late DateTime now;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('openplayx-update-ui-');
    status = 200;
    tag = 'v0.0.9';
    requests = 0;
    now = DateTime.utc(2026, 11, 30);
    service = AppUpdateService(
      platform: 'macos',
      now: () => now,
      currentVersion: () async => '0.0.8',
      stateFile: () async => File('${directory.path}/state.json'),
      fetch: (_) async {
        requests++;
        return http.Response(
          jsonEncode({
            'tag': tag,
            'url': 'https://github.com/openplayx/openplayx/releases/tag/$tag',
            'assets': [
              {'platform': 'macos'},
            ],
          }),
          status,
        );
      },
    );
  });
  tearDown(() async {
    service.dispose();
    await directory.delete(recursive: true);
  });

  Future<void> check(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('check-app-update')));
      for (var attempt = 0; service.checking && attempt < 500; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(service.checking, isFalse);
    });
    await tester.pumpAndSettle();
  }

  testWidgets('app scope gates navigation and a sync-only policy restores it', (
    tester,
  ) async {
    var scope = 'app';
    final policy = AppUpdatePolicyService(
      installation: () async => const AppUpdateInstallation('tvos', 10),
      cache: () async => File('${directory.path}/policy.json'),
      fetch: (_) async => http.Response(
        jsonEncode({
          'channel': 'tvos',
          'latestBuild': 12,
          'minSupportedBuild': 11,
          'latestVersion': '1.2.3',
          'scope': scope,
          'updateUrl': 'https://apps.apple.com/app/openplayx/id6844934668',
        }),
        200,
      ),
    );
    final gatedService = AppUpdateService(
      policy: policy,
      platform: 'tvos',
      stateFile: () async => File('${directory.path}/gate-state.json'),
    );
    await tester.runAsync(() => gatedService.check());
    await tester.pumpWidget(
      TestApp(
        home: AppUpdateGate(
          service: gatedService,
          child: const Text('Local playback'),
        ),
      ),
    );
    expect(find.text('需要更新'), findsOneWidget);
    expect(find.textContaining('在 Apple TV 上打开 App Store'), findsOneWidget);
    expect(find.text('Local playback'), findsNothing);
    scope = 'sync';
    await tester.runAsync(() => policy.refresh(manual: true));
    await tester.pumpAndSettle();
    expect(find.text('需要更新'), findsNothing);
    expect(find.text('Local playback'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    gatedService.dispose();
    policy.dispose();
  });

  const play = 'https://play.google.com/store/apps/details?id=com.openplayx';
  const download = 'https://openplayx.com/download/';
  const appStore = 'https://apps.apple.com/app/openplayx/id6844934668';

  Future<AppUpdateService> policyService(
    WidgetTester tester,
    String channel,
    String url,
    String scope,
  ) async {
    final policy = AppUpdatePolicyService(
      installation: () async => AppUpdateInstallation(channel, 10),
      cache: () async => File('${directory.path}/policy.json'),
      fetch: (_) async => http.Response(
        jsonEncode({
          'channel': channel,
          'latestBuild': 12,
          'minSupportedBuild': scope == 'none' ? 0 : 11,
          'latestVersion': '1.2.3',
          'scope': scope,
          'updateUrl': url,
        }),
        200,
      ),
    );
    final result = AppUpdateService(
      policy: policy,
      platform: 'test',
      stateFile: () async => File('${directory.path}/tv-state.json'),
    );
    addTearDown(() {
      result.dispose();
      policy.dispose();
    });
    await tester.runAsync(() => result.check());
    return result;
  }

  for (final (channel, url, television, storeOpens, launches) in [
    ('tvos', appStore, true, false, <String>[]),
    ('tizen', download, true, false, <String>[]),
    ('google-play-tv', play, true, false, ['https', 'market']),
    ('google-play-tv', play, true, true, ['https']),
    ('google-play', play, false, false, ['https', 'market', 'https']),
    ('google-play', play, false, true, ['https']),
    ('ios-app-store', appStore, false, false, ['https']),
  ]) {
    testWidgets('View update on $channel, store opens: $storeOpens', (
      tester,
    ) async {
      final launched = recordLaunchedLinks(
        appOpens: storeOpens,
        accept: (link) => storeOpens || !link.startsWith('market:'),
      );
      final updates = await policyService(tester, channel, url, 'none');
      await tester.pumpWidget(
        AppExperience(
          television: television,
          child: TestApp(
            home: Scaffold(body: AppUpdateSettings(service: updates)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('查看更新'));
      await tester.pumpAndSettle();
      expect(launched.map((link) => Uri.parse(link).scheme), launches);
      expect(
        find.textContaining('在 Apple TV 上打开 App Store'),
        channel == 'tvos' ? findsOneWidget : findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(ExternalLinkCode),
          matching: find.text(url),
        ),
        television && channel != 'tvos' && !storeOpens
            ? findsOneWidget
            : findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (channel, url, button) in [
    ('tizen', download, false),
    ('android-tv', download, false),
    ('google-play-tv', play, true),
  ]) {
    testWidgets('a required update shows its code in place on $channel', (
      tester,
    ) async {
      final launched = recordLaunchedLinks();
      final updates = await policyService(tester, channel, url, 'app');
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppExperience(
          television: true,
          child: TestApp(
            home: AppUpdateGate(service: updates, child: const Text('App')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ExternalLinkCode), findsOneWidget);
      expect(find.text(url), findsOneWidget);
      expect(find.text('查看更新'), button ? findsOneWidget : findsNothing);
      // The remote starts on a button that works.
      final focused = find.byWidgetPredicate(
        (widget) => widget is ShadButton && widget.autofocus,
      );
      expect(focused, findsOneWidget);
      if (button) {
        await tester.tap(focused);
        await tester.pump();
        expect(launched, [url]);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('manual checks show newer, current and failed results', (
    tester,
  ) async {
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(body: AppUpdateSettings(service: service)),
      ),
    );
    await check(tester);
    expect(find.text('查看更新'), findsOneWidget);
    expect(find.text('发现新版本 v0.0.9'), findsWidgets);
    tag = 'v0.0.8';
    await check(tester);
    expect(find.text('当前已是最新可用版本。'), findsOneWidget);
    expect(find.text('查看更新'), findsNothing);
    status = 503;
    await check(tester);
    expect(find.text('检查更新失败，请重试。'), findsOneWidget);
    expect(requests, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ignored reminders disappear while manual update remains available',
    (tester) async {
      await tester.runAsync(() => service.check());
      now = now.add(const Duration(days: 3));
      await tester.pumpWidget(
        TestApp(
          home: Scaffold(
            body: Column(
              children: [
                AppUpdateReminder(service: service),
                AppUpdateSettings(service: service),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('忽略此版本'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('忽略此版本'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();
      expect(find.text('忽略此版本'), findsNothing);
      await check(tester);
      expect(find.text('查看更新'), findsOneWidget);
      expect(service.reminder, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('later hides the homepage reminder', (tester) async {
    await tester.runAsync(() => service.check());
    now = now.add(const Duration(days: 3));
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(body: AppUpdateReminder(service: service)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(find.text('查看更新'), findsNothing);
  });
}
