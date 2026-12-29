import 'dart:convert';

import 'package:openplayx_recognition/openplayx_recognition.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../core/capabilities/source_capability.dart';
import 'library_search_text.dart';

/// Movie version groups supplement selected metadata with filename evidence.
/// Library rows and playback resources keep their independent identities.
abstract final class LibraryVersionGroups {
  static const _parser = MediaNameParser();
  static final _tmdbId = RegExp(r'^[1-9]\d{0,11}$');
  static final _imdbId = RegExp(r'^tt\d+$');
  static final _installment = RegExp(
    r'[\s._()\[\]-]*(?:(?:part|pt|vol(?:ume)?)[\s._-]*)?'
    r'([1-9]\d?)(?=$|[\s._()\[\]-])',
    caseSensitive: false,
  );

  /// Shared by the indexed poster wall and the detail/playback queries.
  static String key(String media) =>
      """
    COALESCE((SELECT COALESCE(
      (SELECT group_key FROM library_movie_versions v
       WHERE v.media_id=ms.media_id AND v.association=ms.association),
      json_extract(ms.association,'\$.provider')||':'||
      json_extract(ms.association,'\$.kind')||':'||
      json_extract(ms.association,'\$.id'))
      FROM metadata_state ms WHERE ms.media_id=$media
      AND json_extract(ms.association,'\$.kind') IN ('movie','episode')
      AND NOT EXISTS (SELECT 1 FROM source_media sm WHERE sm.media_id=ms.media_id
        AND sm.kind='${SourceMediaInfo.moviePartKind}')),$media)
  """;

  static void backfill(Database db) {
    final movies = db.select(
      "SELECT media_id FROM metadata_state WHERE json_extract(association,'\$.kind')='movie'",
    );
    for (final movie in movies) {
      refresh(db, movie['media_id'] as String);
    }
  }

  static void refresh(Database db, String media) {
    final row = db
        .select(
          """SELECT ms.association,
      json_extract(ms.association,'\$.kind') AS kind,
      json_extract(ms.association,'\$.provider') AS provider,
      json_extract(ms.association,'\$.id') AS catalog_id,
      COALESCE((SELECT sm.year FROM source_media sm WHERE sm.media_id=ms.media_id AND sm.kind='movie' LIMIT 1),
        json_extract(mp.fields,'\$.year')) AS year,
      (SELECT record FROM metadata_observations mo
       WHERE mo.media_id=ms.media_id AND mo.source_key=json_extract(ms.association,'\$.provider')
         AND mo.missing=0) AS observation,
      EXISTS(SELECT 1 FROM metadata_relations mr WHERE mr.child_id=ms.media_id)
        OR EXISTS(SELECT 1 FROM source_media sm WHERE sm.media_id=ms.media_id AND sm.kind!='movie') AS child
      FROM metadata_state ms LEFT JOIN metadata_projection mp ON mp.media_id=ms.media_id
      WHERE ms.media_id=?""",
          [media],
        )
        .firstOrNull;
    final group = row == null ? null : _movieKey(db, row, media);
    if (group == null) {
      db.execute('DELETE FROM library_movie_versions WHERE media_id=?', [
        media,
      ]);
      return;
    }
    db.execute(
      '''INSERT INTO library_movie_versions(media_id,association,group_key) VALUES (?,?,?)
      ON CONFLICT(media_id) DO UPDATE SET association=excluded.association,group_key=excluded.group_key
      WHERE association IS NOT excluded.association OR group_key IS NOT excluded.group_key''',
      [media, row!['association'], group],
    );
  }

  static String? _movieKey(Database db, Row row, String media) {
    if (row['kind'] != 'movie' || row['child'] == 1) return null;
    final provider = row['provider'] as String?;
    final server = provider?.startsWith('server:') == true;
    if (!server && provider != 'tmdb') return null;
    final observation = row['observation'];
    final external = observation is String
        ? (jsonDecode(observation) as Map<String, dynamic>)['externalIds']
              as List?
        : null;
    final ids = <String, String>{
      for (final id
          in external?.whereType<Map<dynamic, dynamic>>() ??
              const <Map<dynamic, dynamic>>[])
        if (id['kind'] == 'movie' &&
            id['provider'] is String &&
            id['id'] is String)
          id['provider'] as String: id['id'] as String,
    };
    final tmdb = server ? ids['tmdb'] : row['catalog_id'] as String?;
    if (tmdb == null || !_tmdbId.hasMatch(tmdb)) return null;

    final files = db.select(
      "SELECT name FROM resources WHERE media_id=? AND substr(name,1,1)<>'.'",
      [media],
    );
    if (files.isEmpty) return null;
    final catalogYear = row['year'] as int?;
    final names = {
      for (final file in files) _filenameKey(file['name'] as String),
    };
    final name = names.length == 1 ? names.single : null;
    if (name == null) return names.length > 1 ? media : null;
    if (catalogYear != null && catalogYear != name.$2) return media;
    if (server && catalogYear == null) return null;

    final imdb = ids['imdb'];
    return 'tmdb:movie:$tmdb:${jsonEncode([name.$1, name.$2, name.$3, if (imdb != null && _imdbId.hasMatch(imdb)) imdb])}';
  }

  static (String, int, int?)? _filenameKey(String file) {
    final parsed = _parser.parse(file, kind: MediaKind.movie);
    final year = parsed.year;
    if (year == null || parsed.kind != MediaKind.movie || parsed.extra) {
      return null;
    }
    final title = LibrarySearchText.normalize(parsed.title);
    if (title.runes.length < 2) return null;
    final yearMatch = RegExp('(?<!\\d)$year(?!\\d)').firstMatch(file);
    final installment = yearMatch == null
        ? null
        : _installment.matchAsPrefix(file, yearMatch.end)?.group(1);
    return (title, year, installment == null ? null : int.parse(installment));
  }
}
