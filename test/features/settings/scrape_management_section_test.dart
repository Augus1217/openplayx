import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/capabilities/metadata/server_metadata_prefs.dart';
import 'package:openplayx/presentation/settings/scrape_management_section.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../sources/source_flow_test.dart' show MemorySources;
import '../../support/library_test_helpers.dart';

class _FakeArtwork extends ArtworkService {
  _FakeArtwork(super.sources);
  int bytes = 2048;
  @override
  Future<int> cacheBytes() async => bytes;
  @override
  Future<void> clear() async => bytes = 0;
  int trims = 0;
  @override
  Future<void> trim() async => trims++;
}

class _QuotaSources extends MemorySources {
  int mb = 256;
  final quotaChanges = <int>[];
  @override
  int get artworkCacheQuotaMb => mb;
  @override
  Future<void> setArtworkCacheQuotaMb(int value) async {
    quotaChanges.add(value);
    mb = value;
  }
}

void main() {
  test('sizes are shown in readable units', () {
    expect(ScrapeManagementSection.formatBytes(512), '512 B');
    expect(ScrapeManagementSection.formatBytes(1536), '1.5 KB');
    expect(ScrapeManagementSection.formatBytes(1536, locale: 'fr'), '1,5 Ko');
    expect(ScrapeManagementSection.formatBytes(5 * 1024 * 1024), '5.0 MB');
    expect(
      ScrapeManagementSection.formatBytes(3 * 1024 * 1024 * 1024),
      '3.0 GB',
    );
  });

  testWidgets('shows scraped count and size, and clears after confirmation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final library = LibraryService(sqlite3.openInMemory());
    addTearDown(library.close);
    final media = library.register(
      const SourceEntry(
        ResourceRef('s', '/Film.2014.mkv'),
        'Film.2014.mkv',
        isFolder: false,
      ),
    );
    addToLibrary(library, media);
    library.transaction(
      () => library.metadata.apply(
        media,
        MetadataRecord(
          ref: const MetadataRef('tmdb', MediaKind.movie, '1'),
          fields: const {'title': 'Film', 'overview': 'Plot'},
        ),
        sourceKey: 'tmdb',
        authority: 100,
        expectedRevision: 0,
        operationId: 'op',
        select: true,
      ),
    );
    final sources = MemorySources();
    final artwork = _FakeArtwork(sources);
    addTearDown(artwork.dispose);
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ScrapeManagementSection(
              library: library,
              sources: sources,
              artwork: artwork,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 条'), findsOneWidget);
    expect(find.textContaining('图片缓存 2.0 KB'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('scrape-clear')));
    await tester.pumpAndSettle();
    expect(find.text('清除已获取的影视资料？'), findsOneWidget);
    // Cancelling keeps everything.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.metadata.scrapedStats().media, 1);

    await tester.tap(find.byKey(const ValueKey('scrape-clear')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ShadButton, '清除已获取的影视资料').last);
    // The clear waits briefly so the progress indicator can paint.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(library.metadata.scrapedStats(), (media: 0, bytes: 0));
    expect(find.text('0 条'), findsOneWidget);
    expect(find.text('已清除影视资料。'), findsOneWidget);
    expect(artwork.bytes, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  for (final width in [1000.0, 390.0]) {
    testWidgets('image cache limit is a setting; lowering it trims at once '
        '(width $width)', (tester) async {
      tester.view.physicalSize = Size(width, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final sources = _QuotaSources();
      final artwork = _FakeArtwork(sources);
      addTearDown(artwork.dispose);
      await tester.pumpWidget(
        TestApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ScrapeManagementSection(
                library: library,
                sources: sources,
                artwork: artwork,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('图片缓存上限'), findsOneWidget);
      expect(find.textContaining('最早下载的图片'), findsOneWidget);
      expect(find.text('256 MB'), findsOneWidget);

      Future<void> pick(String current, String label) async {
        await tester.tap(find.text(current));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label).last);
        await tester.pumpAndSettle();
      }

      // Raising the limit only saves it.
      await pick('256 MB', '1 GB');
      expect(sources.quotaChanges, [1024]);
      expect(artwork.trims, 0);
      expect(find.text('1 GB'), findsOneWidget);
      // Lowering it also evicts down to the new limit right away.
      await pick('1 GB', '128 MB');
      expect(sources.quotaChanges, [1024, 128]);
      expect(artwork.trims, 1);
      expect(find.text('128 MB'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'media server metadata priority defaults to server + fallback enabled and persists changes',
    (tester) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final sources = _QuotaSources();
      final artwork = _FakeArtwork(sources);
      addTearDown(artwork.dispose);

      expect(
        ServerMetadataPrefs.priorityOf(library.metadata),
        ServerMetadataPriority.server,
      );
      expect(ServerMetadataPrefs.fallbackOf(library.metadata), isTrue);

      await tester.pumpWidget(
        TestApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ScrapeManagementSection(
                library: library,
                sources: sources,
                artwork: artwork,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('server-metadata-priority')), findsOneWidget);
      expect(find.byKey(const ValueKey('server-metadata-fallback')), findsOneWidget);
      expect(find.text('优先使用服务器资料'), findsOneWidget);

      // Toggle fallback switch off and verify persistence.
      await tester.tap(find.byKey(const ValueKey('server-metadata-fallback')));
      await tester.pumpAndSettle();
      expect(ServerMetadataPrefs.fallbackOf(library.metadata), isFalse);

      // Switch priority to App scraping: fallback switch hides and pref persists.
      await tester.tap(find.text('优先使用服务器资料'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('优先由本机识别').last);
      await tester.pumpAndSettle();

      expect(
        ServerMetadataPrefs.priorityOf(library.metadata),
        ServerMetadataPriority.app,
      );
      expect(find.byKey(const ValueKey('server-metadata-fallback')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'P0-01: global auto-fetch toggle disables fallback without losing its value and shows paused banner',
    (tester) async {
      final db = sqlite3.openInMemory();
      final cfg = sqlite3.openInMemory();
      final library = LibraryService(db, configuration: cfg, startSync: false);
      addTearDown(() {
        library.close();
        cfg.dispose();
        db.dispose();
      });
      final sources = _QuotaSources();
      final artwork = _FakeArtwork(sources);
      addTearDown(artwork.dispose);

      await tester.pumpWidget(
        TestApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ScrapeManagementSection(
                library: library,
                sources: sources,
                artwork: artwork,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('auto-fetch-media-info')), findsOneWidget);
      expect(find.byKey(const ValueKey('auto-fetch-paused-banner')), findsNothing);
      expect(library.autoMatchGlobalEnabled, isTrue);
      expect(ServerMetadataPrefs.fallbackOf(library.metadata), isTrue);

      // Turn global switch OFF.
      await tester.tap(find.byKey(const ValueKey('auto-fetch-media-info')));
      await tester.pumpAndSettle();

      expect(library.autoMatchGlobalEnabled, isFalse);
      expect(find.byKey(const ValueKey('auto-fetch-paused-banner')), findsOneWidget);
      // Fallback preference is preserved while its switch is disabled.
      expect(ServerMetadataPrefs.fallbackOf(library.metadata), isTrue);
      final fallbackSwitch = tester.widget<ShadSwitch>(
        find.byKey(const ValueKey('server-metadata-fallback')),
      );
      expect(fallbackSwitch.enabled, isFalse);
      expect(fallbackSwitch.value, isTrue);

      // Turn global switch back ON: banner disappears and fallback is re-enabled.
      await tester.tap(find.byKey(const ValueKey('auto-fetch-media-info')));
      await tester.pumpAndSettle();
      expect(library.autoMatchGlobalEnabled, isTrue);
      expect(find.byKey(const ValueKey('auto-fetch-paused-banner')), findsNothing);
      expect(
        tester
            .widget<ShadSwitch>(
              find.byKey(const ValueKey('server-metadata-fallback')),
            )
            .enabled,
        isTrue,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
}
