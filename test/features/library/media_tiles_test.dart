import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/presentation/library/media_tiles.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_action.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/components/media/media_shelf.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../../support/library_test_helpers.dart';

void main() {
  testWidgets('grid keeps loading while its rows do not fill a large window', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    addTearDown(library.close);
    Future<Set<int>> open(Size size, int count) async {
      tester.view.physicalSize = size;
      final offsets = <int>{};
      await tester.pumpWidget(
        TestApp(
          home: LibraryGridPage(
            key: UniqueKey(),
            title: 'Recently added',
            service: library,
            fetch: (offset, limit) async {
              offsets.add(offset);
              return [
                for (var i = offset; i < count && i < offset + limit; i++)
                  {'id': '$i', 'title': 'Movie $i'},
              ];
            },
            tileBuilder: (_, row) => Text((row as Map)['title'] as String),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return offsets;
    }

    ScrollPosition position() =>
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;

    // Everything fits a 4K window, over several pages, without scrolling.
    expect(await open(const Size(3840, 2160), 130), {0, 60, 120});
    expect(find.text('Movie 129'), findsOneWidget);

    // A long library stops once there is enough to scroll.
    final offsets = await open(const Size(1920, 1080), 2000);
    expect(position().maxScrollExtent, greaterThan(0));
    expect(offsets.length, lessThan(5));

    // Maximizing a window that was filled when small loads the rest.
    final small = await open(const Size(500, 400), 2000);
    expect(small, {0});
    tester.view.physicalSize = const Size(3840, 2160);
    await tester.pumpAndSettle();
    expect(small.length, greaterThan(1));
    expect(position().maxScrollExtent, greaterThan(0));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'poster grid patches title snapshots and repairs structural removals without losing its page',
    (tester) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final ids = <String>[];
      for (var i = 0; i < 70; i++) {
        final id = library.register(
          SourceEntry(
            ResourceRef('nas', '$i.mp4'),
            'Movie $i',
            isFolder: false,
          ),
        );
        ids.add(id);
        addToLibrary(library, id);
        library.db.execute(
          'UPDATE memberships SET added_at=? WHERE media_id=?',
          [1000 + i, id],
        );
      }
      final fetches = <int>[];
      await tester.pumpWidget(
        TestApp(
          home: LibraryGridPage(
            title: 'Movies',
            service: library,
            posterQuery: true,
            fetch: (offset, limit) async {
              fetches.add(offset);
              return library.queryAsync(offset: offset, limit: limit);
            },
            tileBuilder: (_, row) =>
                Center(child: Text(row['title'] as String)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Movie 69'), findsOneWidget);
      final initial = fetches.length;
      library.rename(ids.last, 'Renamed movie');
      await tester.pumpAndSettle();
      expect(find.text('Renamed movie'), findsOneWidget);
      expect(
        fetches.length,
        initial,
        reason: 'A field-only change patches existing card data',
      );
      library.hide(ids.last);
      await tester.pumpAndSettle();
      expect(find.text('Renamed movie'), findsNothing);
      expect(find.text('Movie 68'), findsOneWidget);
      expect(library.query(limit: 100).length, 69);
      library.hide(ids[68]);
      await tester.pumpAndSettle();
      expect(find.text('Movie 68'), findsNothing);
      expect(find.text('Movie 67'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test('tile rating and playback clocks handle absent and invalid values', () {
    expect(MediaTileInfo.rating({}), isNull);
    expect(MediaTileInfo.rating({'ratings': 'invalid'}), isNull);
    expect(
      MediaTileInfo.rating({
        'ratings': {
          'tmdb': {'value': 0},
        },
      }),
      isNull,
    );
    expect(
      MediaTileInfo.rating({
        'ratings': {
          'tmdb': {'value': 8.25},
        },
      }),
      '8.3',
    );
    expect(MediaTileInfo.clock(95000), '01:35');
    expect(MediaTileInfo.clock(3661000), '1:01:01');
  });

  testWidgets(
    'captions use episode numbers, season summaries, dates and years',
    (tester) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final values = <String?>[];
      await tester.pumpWidget(
        TestApp(
          home: Builder(
            builder: (context) {
              values.addAll([
                MediaTileInfo.subtitle(context, library, 'm', {
                  'kind': 'episode',
                  'season': 2,
                  'episode': 3,
                }),
                MediaTileInfo.subtitle(
                  context,
                  library,
                  'm',
                  {'kind': 'series'},
                  childCount: 12,
                  seasonCount: 3,
                ),
                MediaTileInfo.subtitle(context, library, 'm', {
                  'kind': 'season',
                }, childCount: 4),
                MediaTileInfo.subtitle(context, library, 'm', {
                  'kind': 'movie',
                  'airDate': '2024-06-10T00:00:00Z',
                }, fullDate: true),
                MediaTileInfo.subtitle(context, library, 'm', {
                  'kind': 'movie',
                  'year': 2020,
                }),
                MediaTileInfo.subtitle(context, library, 'm', {
                  'kind': 'movie',
                  'airDate': '2021-03-04',
                }),
                MediaTileInfo.subtitle(context, library, 'm', {}),
              ]);
              return const SizedBox();
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(values.take(7), [
        '第2季 第3集',
        '共3季',
        '共1季',
        '2024-06-10',
        '2020',
        '2021',
        null,
      ]);
    },
  );

  testWidgets('poster and resume tiles render snapshots and invoke playback', (
    tester,
  ) async {
    final library = LibraryService(sqlite3.openInMemory());
    final directory = Directory.systemTemp.createTempSync('media-tiles-');
    final sources = SourceManager();
    final art = ArtworkService(sources, directory: directory);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      library.close();
      await sources.dispose();
      directory.deleteSync(recursive: true);
    });
    var taps = 0;
    final id = library.register(
      const SourceEntry(
        ResourceRef('nas', 'movie.mp4'),
        'Movie',
        isFolder: false,
      ),
    );
    addToLibrary(library, id);
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(
          body: Column(
            children: [
              SizedBox(
                width: 160,
                height: 300,
                child: LibraryPosterTile(
                  service: library,
                  artwork: art,
                  media: {
                    'id': id,
                    'title': 'Movie',
                    'metadata_fields': '{"title":"Snapshot","year":2024}',
                  },
                  onTap: () => taps++,
                ),
              ),
              SizedBox(
                width: 300,
                height: 240,
                child: LibraryResumeTile(
                  service: library,
                  artwork: art,
                  row: {
                    'id': id,
                    'title': 'Movie',
                    'position': 5000,
                    'duration': 10000,
                  },
                  onTap: () => taps++,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Snapshot'), findsOneWidget);
    expect(find.text('还剩 1 分钟'), findsOneWidget);
    await tester.tap(find.text('Snapshot'));
    await tester.tap(find.text('Movie'));
    expect(taps, 2);
  });

  testWidgets(
    'grid retries failures, pages on scroll and refreshes changed data',
    (tester) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      final calls = <int>[];
      var failed = true, suffix = '';
      await tester.pumpWidget(
        TestApp(
          home: LibraryGridPage(
            title: 'All movies',
            service: library,
            fetch: (offset, limit) async {
              calls.add(offset);
              if (failed) throw StateError('offline');
              return [
                for (var i = offset; i < (offset == 0 ? 60 : 65); i++)
                  {'id': '$i', 'title': 'Movie $i$suffix'},
              ];
            },
            tileBuilder: (_, row) => Text(row['title'] as String),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('重试'), findsOneWidget);
      failed = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('Movie 0'), findsOneWidget);
      final scroll = find.byType(CustomScrollView);
      await tester.drag(scroll, const Offset(0, -15000));
      await tester.pumpAndSettle();
      expect(calls, contains(60));
      suffix = ' updated';
      library.addFileSource('new-source');
      library.notifyChanged();
      await tester.pumpAndSettle();
      expect(calls.where((v) => v == 0).length, greaterThanOrEqualTo(3));
      expect(tester.takeException(), isNull);
    },
  );

  for (final (landscape, scale) in [(false, 1.0), (false, 2.0), (true, 1.0)]) {
    testWidgets('television wall has large tiles with room for focus '
        '(landscape: $landscape, text: $scale)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 720);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final library = LibraryService(sqlite3.openInMemory(), startSync: false);
      addTearDown(library.close);
      await tester.pumpWidget(
        AppExperience(
          television: true,
          child: TestApp(
            home: LibraryGridPage(
              title: 'Movies',
              service: library,
              landscape: landscape,
              // As a television on Linux would search.
              desktopSearch: !landscape,
              fetch: (offset, _) => [
                if (offset == 0)
                  for (var i = 0; i < 40; i++) {'id': '$i'},
              ],
              tileBuilder: (_, row) {
                final id = (row as Map)['id'] as String;
                return landscape
                    ? LandscapeTile(
                        key: ValueKey('tile-$id'),
                        title: 'A long movie title $id',
                        subtitle: '2026',
                        onTap: () {},
                      )
                    : PosterTile(
                        key: ValueKey('tile-$id'),
                        title: 'A long movie title $id',
                        subtitle: '2026',
                        onTap: () {},
                      );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final width = tester.getSize(find.byKey(const ValueKey('tile-0'))).width;
      expect(
        width,
        inInclusiveRange(landscape ? 260 : 160, landscape ? 310 : 200),
      );

      final clip = tester.getRect(
        find
            .ancestor(
              of: find.byType(CustomScrollView),
              matching: find.byType(ClipRect),
            )
            .first,
      );
      final page = tester.getRect(find.byType(LibraryGridPage));
      void expectRoom() {
        final box =
            FocusManager.instance.primaryFocus!.context!.findRenderObject()!
                as RenderBox;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        final raised = Rect.fromCenter(
          center: rect.center,
          width: rect.width * TvAction.artworkFocusScale,
          height: rect.height * TvAction.artworkFocusScale,
        );
        expect(raised.left, greaterThanOrEqualTo(page.left));
        expect(raised.right, lessThanOrEqualTo(page.right));
        expect(raised.height, lessThan(clip.height));
        expect(raised.top, greaterThanOrEqualTo(clip.top));
        expect(raised.bottom, lessThanOrEqualTo(clip.bottom));
      }

      for (final key in [
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowUp,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
        expectRoom();
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
