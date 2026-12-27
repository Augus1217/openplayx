import 'package:sqlite3/sqlite3.dart';

import 'library_search_text.dart';

/// Maintains the additive `library_search_terms` table and its FTS5 trigram
/// index (`library_search_v2`) for normalized, T2S, and Pinyin search.
///
/// All triggers use standard SQLite SQL only (no custom Dart functions),
/// keeping the database readable and writable if rolled back to older binaries.
abstract final class LibrarySearchIndex {
  static void initialize(Database db) {
    final termsFresh = db
        .select("SELECT 1 FROM sqlite_master WHERE name='library_search_terms'")
        .isEmpty;
    final ftsFresh = db
        .select("SELECT 1 FROM sqlite_master WHERE name='library_search_v2'")
        .isEmpty;

    db.execute('''CREATE TABLE IF NOT EXISTS library_search_terms (
      media_id TEXT PRIMARY KEY,
      source_title TEXT NOT NULL,
      norm_title TEXT NOT NULL,
      pinyin_full TEXT NOT NULL,
      pinyin_initials TEXT NOT NULL)''');

    db.execute(
      "CREATE VIRTUAL TABLE IF NOT EXISTS library_search_v2 USING fts5("
      "norm_title,pinyin_full,pinyin_initials,"
      "content='library_search_terms',content_rowid='rowid',tokenize='trigram')",
    );

    db.execute(
      "CREATE TRIGGER IF NOT EXISTS library_search_v2_insert "
      "AFTER INSERT ON library_search_terms BEGIN "
      "INSERT INTO library_search_v2(rowid,norm_title,pinyin_full,pinyin_initials) "
      "VALUES (NEW.rowid,NEW.norm_title,NEW.pinyin_full,NEW.pinyin_initials); END",
    );
    db.execute(
      "CREATE TRIGGER IF NOT EXISTS library_search_v2_delete "
      "AFTER DELETE ON library_search_terms BEGIN "
      "INSERT INTO library_search_v2(library_search_v2,rowid,norm_title,pinyin_full,pinyin_initials) "
      "VALUES ('delete',OLD.rowid,OLD.norm_title,OLD.pinyin_full,OLD.pinyin_initials); END",
    );
    db.execute(
      "CREATE TRIGGER IF NOT EXISTS library_search_v2_update "
      "AFTER UPDATE ON library_search_terms BEGIN "
      "INSERT INTO library_search_v2(library_search_v2,rowid,norm_title,pinyin_full,pinyin_initials) "
      "VALUES ('delete',OLD.rowid,OLD.norm_title,OLD.pinyin_full,OLD.pinyin_initials); "
      "INSERT INTO library_search_v2(rowid,norm_title,pinyin_full,pinyin_initials) "
      "VALUES (NEW.rowid,NEW.norm_title,NEW.pinyin_full,NEW.pinyin_initials); END",
    );

    // Keep terms in sync when media rows are deleted or renamed directly.
    db.execute(
      'CREATE TRIGGER IF NOT EXISTS library_search_terms_media_delete '
      'AFTER DELETE ON media BEGIN '
      'DELETE FROM library_search_terms WHERE media_id=OLD.id; END',
    );
    db.execute(
      'CREATE TRIGGER IF NOT EXISTS library_search_terms_media_update '
      'AFTER UPDATE OF title ON media WHEN OLD.title IS NOT NEW.title BEGIN '
      'DELETE FROM library_search_terms WHERE media_id=OLD.id; END',
    );

    // Clean up any stale orphan rows (e.g. if written by an older binary).
    if (!termsFresh) {
      db.execute(
        'DELETE FROM library_search_terms WHERE media_id NOT IN (SELECT id FROM media)',
      );
    }

    // Backfill any missing or outdated media titles (e.g. upgraded databases).
    syncMissing(db);

    if (ftsFresh && !termsFresh) {
      db.execute(
        "INSERT INTO library_search_v2(library_search_v2) VALUES ('rebuild')",
      );
    }
  }

  /// Inserts or replaces the indexed search terms for a single media item.
  static void upsert(Database db, String mediaId, String title) {
    final entry = LibrarySearchText.buildIndex(title);
    db.execute(
      'INSERT OR REPLACE INTO library_search_terms'
      '(media_id,source_title,norm_title,pinyin_full,pinyin_initials) '
      'VALUES (?,?,?,?,?)',
      [
        mediaId,
        title,
        entry.normTitle,
        entry.pinyinFull,
        entry.pinyinInitials,
      ],
    );
  }

  /// Backfills all `media` rows missing from or out-of-date in
  /// `library_search_terms`.
  static int syncMissing(Database db) {
    final missing = db.select(
      'SELECT m.id, m.title FROM media m '
      'LEFT JOIN library_search_terms s ON s.media_id=m.id '
      'WHERE s.media_id IS NULL OR s.source_title IS NOT m.title',
    );
    if (missing.isEmpty) return 0;
    final stmt = db.prepare(
      'INSERT OR REPLACE INTO library_search_terms'
      '(media_id,source_title,norm_title,pinyin_full,pinyin_initials) '
      'VALUES (?,?,?,?,?)',
    );
    try {
      for (final row in missing) {
        final id = row['id'] as String;
        final title = row['title'] as String;
        final entry = LibrarySearchText.buildIndex(title);
        stmt.execute([
          id,
          title,
          entry.normTitle,
          entry.pinyinFull,
          entry.pinyinInitials,
        ]);
      }
    } finally {
      stmt.dispose();
    }
    return missing.length;
  }

  /// Fast check whether every `media` row currently has an up-to-date
  /// `library_search_terms` entry.
  static bool isComplete(Database db) {
    final mediaCount =
        db.select('SELECT COUNT(*) AS n FROM media').single['n'] as int;
    final termsCount =
        db.select('SELECT COUNT(*) AS n FROM library_search_terms').single['n']
            as int;
    return mediaCount == termsCount;
  }
}
