import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/playback/online_subtitle_context.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late LibraryService library;
  setUp(() {
    library = LibraryService(sqlite3.openInMemory(), startSync: false);
  });
  tearDown(() => library.close());

  void add(SourceMediaInfo info, {bool folder = false}) => library.register(
    SourceEntry(
      ResourceRef('server', info.id),
      info.title,
      isFolder: folder,
      media: info,
    ),
  );

  OnlineSubtitleContext context(String id) =>
      onlineSubtitleContext(library, ResourceRef('server', id));

  test('a movie of a media server is searched by its TMDB id', () {
    add(
      const SourceMediaInfo(
        id: 'm',
        kind: 'movie',
        title: 'Film',
        externalIds: {'tmdb': '27205'},
      ),
    );
    final found = context('m');
    expect(found.tmdbId, 27205);
    expect(found.seasonNumber, isNull);
    expect(found.seriesTitle, isNull);
  });

  void show({Map<String, String> ids = const {}}) {
    add(
      SourceMediaInfo(id: 's', kind: 'series', title: 'Show', externalIds: ids),
      folder: true,
    );
    add(
      const SourceMediaInfo(
        id: 's1',
        kind: 'season',
        title: 'Season 1',
        parentId: 's',
        season: 1,
      ),
      folder: true,
    );
    add(
      const SourceMediaInfo(
        id: 'e2',
        kind: 'episode',
        title: 'Pilot, Part 2',
        parentId: 's1',
        season: 1,
        episode: 2,
        externalIds: {'tmdb': '62086'},
      ),
    );
  }

  test('an episode is searched by its series and numbers', () {
    show(ids: {'tmdb': '1396'});
    final found = context('e2');
    expect(found.parentTmdbId, 1396);
    // Both ids at once would only find what matches both.
    expect(found.tmdbId, isNull);
    expect(found.seasonNumber, 1);
    expect(found.episodeNumber, 2);
    expect(found.seriesTitle, 'Show');
  });

  test('an episode of a series without an id brings its own and the title', () {
    show();
    final found = context('e2');
    expect(found.parentTmdbId, isNull);
    expect(found.tmdbId, 62086);
    expect(found.seasonNumber, 1);
    expect(found.episodeNumber, 2);
    expect(found.seriesTitle, 'Show');
  });

  test('unknown media has nothing to add', () {
    expect(context('none'), (
      tmdbId: null,
      parentTmdbId: null,
      seasonNumber: null,
      episodeNumber: null,
      seriesTitle: null,
    ));
  });
}
