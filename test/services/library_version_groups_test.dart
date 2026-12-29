import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/library/library_performance_schema.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late LibraryService library;

  setUp(() => library = LibraryService(sqlite3.openInMemory()));
  tearDown(() => library.close());

  SourceEntry jellyfinMovie({
    required String itemId,
    required String fileName,
    required String title,
    required int year,
    required int size,
    String? tmdbId,
    String? imdbId,
  }) => SourceEntry(
    ResourceRef('jf', itemId),
    fileName,
    isFolder: false,
    size: size,
    media: SourceMediaInfo(
      id: itemId,
      kind: 'movie',
      title: title,
      year: year,
      externalIds: {'tmdb': ?tmdbId, 'imdb': ?imdbId},
    ),
  );

  String scanJellyfin(String scope, SourceEntry entry) {
    final media = library.register(entry);
    final resource =
        library.db.select(
              'SELECT resource_id FROM resource_locators WHERE source=? AND item=?',
              [entry.ref.instanceId, entry.ref.id],
            ).single['resource_id']
            as String;
    library.db.execute('INSERT OR REPLACE INTO evidence VALUES (?,?,?,1)', [
      scope,
      resource,
      'batch',
    ]);
    library.repository.observeMedia(scope, media);
    library.repository.observeMembership(
      media,
      DateTime.now().millisecondsSinceEpoch,
    );
    return media;
  }

  String scanSmbWithTmdb({
    required String scope,
    required String path,
    required String fileName,
    required int size,
    required String title,
    required int year,
    required String tmdbId,
    String? imdbId,
  }) {
    final entry = SourceEntry(
      ResourceRef('smb', path),
      fileName,
      isFolder: false,
      size: size,
    );
    final media = library.register(entry);
    final resource =
        library.db.select(
              'SELECT resource_id FROM resource_locators WHERE source=? AND item=?',
              ['smb', path],
            ).single['resource_id']
            as String;
    library.db.execute('INSERT OR REPLACE INTO evidence VALUES (?,?,?,1)', [
      scope,
      resource,
      'batch',
    ]);
    library.repository.observeMedia(scope, media);
    library.repository.observeMembership(
      media,
      DateTime.now().millisecondsSinceEpoch,
    );
    library.transaction(
      () => library.metadata.apply(
        media,
        MetadataRecord(
          ref: MetadataRef('tmdb', MediaKind.movie, tmdbId),
          fields: {'title': title, 'kind': 'movie', 'year': year},
          externalIds: [
            if (imdbId != null) MetadataRef('imdb', MediaKind.movie, imdbId),
          ],
        ),
        sourceKey: 'tmdb',
        authority: 200,
        expectedRevision: library.metadata.revision(media),
        operationId: 'op-$path',
        select: true,
      ),
    );
    return media;
  }

  test('merges duplicate Jellyfin movie versions into one card and keeps all resources', () {
    final scope = library.addFileSource('jf');
    final hd720 = scanJellyfin(
      scope,
      jellyfinMovie(
        itemId: 'jf-escape-720',
        fileName: 'The.Great.Escape.1963.720p.BluRay.x264.mkv',
        title: '大逃亡',
        year: 1963,
        size: 4 << 30,
        tmdbId: '5925',
        imdbId: 'tt0057115',
      ),
    );
    final hd1080 = scanJellyfin(
      scope,
      jellyfinMovie(
        itemId: 'jf-escape-1080',
        fileName: 'The.Great.Escape.1963.1080p.BluRay.x264.mkv',
        title: '大逃亡',
        year: 1963,
        size: 10 << 30,
        tmdbId: '5925',
        imdbId: 'tt0057115',
      ),
    );

    final wall = library.query();
    expect(wall, hasLength(1));
    expect(wall.single['total'], 1);

    final card = wall.single['id'] as String;
    final versions = library.versionList(card);
    expect(versions, hasLength(2));
    expect(versions.map((v) => v.name), [
      'The.Great.Escape.1963.1080p.BluRay.x264.mkv',
      'The.Great.Escape.1963.720p.BluRay.x264.mkv',
    ]);
    expect(versions.map((v) => v.ref.id), ['jf-escape-1080', 'jf-escape-720']);
    expect(library.versionList(hd720), hasLength(2));
    expect(library.versionList(hd1080), hasLength(2));

    // Watching one version marks the merged movie card watched.
    final res = versions.first.id;
    library.saveProgress(
      res,
      library.beginSession(res),
      const Duration(minutes: 170),
      const Duration(minutes: 172),
      completed: true,
    );
    expect(library.query(watched: true), hasLength(1));
    expect(library.query(watched: false), isEmpty);
  });

  test('keeps distinct installments separate even when server title and external IDs collide', () {
    final jfScope = library.addFileSource('jf');
    final part1 = scanJellyfin(
      jfScope,
      jellyfinMovie(
        itemId: 'jf-odyssey-1',
        fileName: 'A.Chinese.Odyssey.1995.1.1080p.BluRay.x264.mkv',
        title: '大话西游',
        year: 1995,
        size: 8 << 30,
        tmdbId: '18570',
        imdbId: 'tt0112778',
      ),
    );
    final part2 = scanJellyfin(
      jfScope,
      jellyfinMovie(
        itemId: 'jf-odyssey-2',
        fileName: 'A.Chinese.Odyssey.1995.2.1080p.BluRay.x264.mkv',
        title: '大话西游',
        year: 1995,
        size: 9 << 30,
        tmdbId: '18570',
        imdbId: 'tt0112778',
      ),
    );

    final jfWall = library.query();
    expect(jfWall, hasLength(2));
    expect(jfWall.map((r) => r['id']), unorderedEquals([part1, part2]));
    expect(library.versionList(part1).map((v) => v.ref.id), ['jf-odyssey-1']);
    expect(library.versionList(part2).map((v) => v.ref.id), ['jf-odyssey-2']);

    // Same safeguard applies when SMB items are matched to the same TMDB ID.
    library.setFileSourceEnabled(jfScope, false);
    final smbScope = library.addFileSource('smb');
    final smbPart1 = scanSmbWithTmdb(
      scope: smbScope,
      path: '/movies/A.Chinese.Odyssey.1995.1.1080p.mkv',
      fileName: 'A.Chinese.Odyssey.1995.1.1080p.mkv',
      size: 8 << 30,
      title: '大话西游',
      year: 1995,
      tmdbId: '18570',
      imdbId: 'tt0112778',
    );
    final smbPart2 = scanSmbWithTmdb(
      scope: smbScope,
      path: '/movies/A.Chinese.Odyssey.1995.2.1080p.mkv',
      fileName: 'A.Chinese.Odyssey.1995.2.1080p.mkv',
      size: 9 << 30,
      title: '大话西游',
      year: 1995,
      tmdbId: '18570',
      imdbId: 'tt0112778',
    );

    final smbWall = library.query();
    expect(smbWall, hasLength(2));
    expect(smbWall.map((r) => r['id']), unorderedEquals([smbPart1, smbPart2]));
    expect(library.versionList(smbPart1), hasLength(1));
    expect(library.versionList(smbPart2), hasLength(1));
  });

  test('groups matching SMB and Jellyfin versions across sources and respects source toggles', () {
    final jfScope = library.addFileSource('jf');
    final smbScope = library.addFileSource('smb');
    scanJellyfin(
      jfScope,
      jellyfinMovie(
        itemId: 'jf-escape-1080',
        fileName: 'The.Great.Escape.1963.1080p.BluRay.mkv',
        title: '大逃亡',
        year: 1963,
        size: 10 << 30,
        tmdbId: '5925',
        imdbId: 'tt0057115',
      ),
    );
    scanSmbWithTmdb(
      scope: smbScope,
      path: '/movies/The.Great.Escape.1963.720p.BluRay.mkv',
      fileName: 'The.Great.Escape.1963.720p.BluRay.mkv',
      size: 4 << 30,
      title: '大逃亡',
      year: 1963,
      tmdbId: '5925',
      imdbId: 'tt0057115',
    );

    final wall = library.query();
    expect(wall, hasLength(1));
    final card = wall.single['id'] as String;
    expect(library.versionList(card).map((v) => v.ref.instanceId), [
      'jf',
      'smb',
    ]);

    library.setFileSourceEnabled(jfScope, false);
    final smbOnlyWall = library.query();
    expect(smbOnlyWall, hasLength(1));
    expect(
      library
          .versionList(smbOnlyWall.single['id'] as String)
          .map((v) => v.ref.instanceId),
      ['smb'],
    );
  });

  test('does not merge when filename year contradicts catalog year', () {
    final scope = library.addFileSource('jf');
    final real = scanJellyfin(
      scope,
      jellyfinMovie(
        itemId: 'jf-real',
        fileName: 'The.Great.Escape.1963.1080p.mkv',
        title: '大逃亡',
        year: 1963,
        size: 10 << 30,
        tmdbId: '5925',
        imdbId: 'tt0057115',
      ),
    );
    final mismatch = scanJellyfin(
      scope,
      jellyfinMovie(
        itemId: 'jf-mismatch',
        fileName: 'The.Great.Escape.1999.1080p.mkv',
        title: '大逃亡',
        year: 1963,
        size: 8 << 30,
        tmdbId: '5925',
        imdbId: 'tt0057115',
      ),
    );

    expect(library.query(), hasLength(2));
    expect(library.versionList(real), hasLength(1));
    expect(library.versionList(mismatch), hasLength(1));
  });

  test(
    'backfills existing databases when upgrading to library_movie_versions',
    () {
      final scope = library.addFileSource('jf');
      scanJellyfin(
        scope,
        jellyfinMovie(
          itemId: 'jf-escape-720',
          fileName: 'The.Great.Escape.1963.720p.mkv',
          title: '大逃亡',
          year: 1963,
          size: 4 << 30,
          tmdbId: '5925',
          imdbId: 'tt0057115',
        ),
      );
      scanJellyfin(
        scope,
        jellyfinMovie(
          itemId: 'jf-escape-1080',
          fileName: 'The.Great.Escape.1963.1080p.mkv',
          title: '大逃亡',
          year: 1963,
          size: 10 << 30,
          tmdbId: '5925',
          imdbId: 'tt0057115',
        ),
      );

      // Simulate a pre-upgrade DB without library_movie_versions.
      library.db.execute('DROP TABLE library_movie_versions');
      library.db.execute("UPDATE library_display SET version_group=media_id");
      expect(library.query(), hasLength(2));

      LibraryPerformanceSchema.initialize(library.db);
      final wall = library.query();
      expect(wall, hasLength(1));
      expect(library.versionList(wall.single['id'] as String), hasLength(2));
    },
  );
}
