import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:openplayx/presentation/library/library_search_page.dart';
import 'package:openplayx/presentation/library/metadata_page.dart';
import 'package:openplayx/presentation/settings/account_sync_page.dart';
import 'package:openplayx/presentation/settings/billing_page.dart';
import 'package:openplayx/presentation/settings/sync_space_page.dart';
import 'package:openplayx/presentation/settings/usage_page.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shell/welcome_page.dart';
import 'package:sqlite3/sqlite3.dart';

import '../app_test_host.dart';
import '../features/settings/billing_pages_test.dart' as billing;
import '../features/settings/sync_space_page_test.dart' as space;
import '../space_test_model.dart';
import '../support/preview_library.dart';
import '../support/tv_remote_audit.dart';

/// Pages the walk in tv_remote_pages_test.dart cannot open: each starts on
/// [focus] and the remote can use all of it.
void main() {
  Future<TvRemoteAudit> check(
    WidgetTester tester,
    Widget page,
    String focus,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppExperience(television: true, child: TestApp(home: page)),
    );
    final audit = TvRemoteAudit(tester);
    await audit.settle();
    expect(TvRemoteAudit.describe(audit.focused), contains(focus));
    expect(await audit.page(), isEmpty);
    return audit;
  }

  Future<void> end(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 20));
    debugDefaultTargetPlatformOverride = null;
  }

  for (final (recovering, focus) in [(false, '显示二维码'), (true, '重试同步恢复')]) {
    testWidgets('welcome, recovering: $recovering', (tester) async {
      final sync = space.fixture(tester, (_) async => http.Response('{}', 500));
      await check(
        tester,
        WelcomePage(
          space: spaceTestModel(sync),
          recovering: recovering,
          snapshotPreview: true,
          onContinue: ({required bool joinedSpace}) {},
        ),
        focus,
      );
      await end(tester);
    });
  }

  testWidgets('joining a space', (tester) async {
    final sync = space.fixture(tester, (_) async => http.Response('{}', 500));
    await check(
      tester,
      SyncSpaceJoinPage(space: spaceTestModel(sync), snapshotPreview: true),
      '取消',
    );
    await end(tester);
  });

  testWidgets('billing and its plans', (tester) async {
    final audit = await check(
      tester,
      BillingPage(
        sources: billing.PreviewSources(
          billing.PreviewRemote(
            sqlite3.openInMemory(),
            billing.PreviewAccount(
              sqlite3.openInMemory(),
              planIndex: 1,
              source: 'stripe',
              autoRenew: true,
            ),
          ),
        ),
      ),
      '选择套餐',
    );
    await tester.tap(find.byKey(const ValueKey('billing-open-plans')));
    await audit.settle();
    expect(TvRemoteAudit.describe(audit.focused), contains('免费版'));
    expect(await audit.page(), isEmpty);
    await end(tester);
  });

  testWidgets('usage starts on its only control', (tester) async {
    await check(
      tester,
      UsagePage(
        sources: billing.PreviewSources(
          billing.PreviewRemote(
            sqlite3.openInMemory(),
            billing.PreviewAccount(sqlite3.openInMemory()),
          ),
        ),
      ),
      '刷新用量',
    );
    await end(tester);
  });

  for (final (section, focus) in [
    (SpaceSettingsSection.overview, '我的空间'),
    (SpaceSettingsSection.devices, '添加设备'),
    (SpaceSettingsSection.media, 'field'),
    (SpaceSettingsSection.connections, '下载并安装 Connector'),
  ]) {
    testWidgets('a joined space: ${section.name}', (tester) async {
      final seeded = await seedPreviewLibrary(tester, '');
      addTearDown(seeded.library.close);
      await check(
        tester,
        AccountSyncPage(
          library: seeded.library,
          sources: PreviewSources(seeded.images),
          snapshotJoined: true,
          section: section,
        ),
        focus,
      );
      await end(tester);
    });
  }

  testWidgets('searching the library', (tester) async {
    final seeded = await seedPreviewLibrary(tester, '');
    addTearDown(seeded.library.close);
    final audit = await check(
      tester,
      LibrarySearchPage(
        service: seeded.library,
        sources: PreviewSources(seeded.images),
        onPlay: (_) async {},
      ),
      'field',
    );
    await tester.enterText(find.byType(EditableText).first, '极');
    await tester.pump(const Duration(seconds: 1));
    await audit.settle();
    expect(await audit.page(), isEmpty);
    await end(tester);
  });

  testWidgets('matching a title by hand', (tester) async {
    final seeded = await seedPreviewLibrary(tester, '');
    addTearDown(seeded.library.close);
    await check(
      tester,
      MetadataPage(
        library: seeded.library,
        sources: PreviewSources(seeded.images),
        media:
            seeded.library.db
                    .select('SELECT id FROM media LIMIT 1')
                    .first
                    .values
                    .first!
                as String,
      ),
      '导入同一文件夹里的 NFO 和图片',
    );
    await end(tester);
  });
}
