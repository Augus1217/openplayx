import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../storage/app_directories.dart';
import '../storage/volume_space.dart';
import 'video_cache_budget.dart';

class VideoCacheStats {
  const VideoCacheStats(
    this.bytes,
    this.limitBytes,
    this.blocks, {
    this.freeBytes,
  });

  /// [limitBytes] is what the free space of the device allows now, which can
  /// be less than the quota.
  final int bytes, limitBytes, blocks;

  /// Free space of the volume with the cache; null when unknown.
  final int? freeBytes;
  bool get lowSpace => freeBytes != null && freeBytes! <= VideoCacheBudget.low;
}

/// The part of a playing video that must stay: a little behind the viewer and
/// what comes next.
class _Window {
  _Window(this.resource, this.start, this.end, [this.expires]);
  final String resource;
  final int start, end;
  final DateTime? expires;
}

/// One device-local disk pool for indexes, consumed media and read-ahead.
/// Every blob is atomically published before its SQLite record is committed.
/// Cache failures are recoverable: the source remains the authority.
class VideoCachePool {
  VideoCachePool({
    required Future<Directory> Function() directory,
    int limitBytes = defaultLimitBytes,
    int? Function(String path)? freeBytes,
    DateTime Function()? now,
  }) : _directory = directory,
       _quota = limitBytes,
       _limitBytes = max(0, limitBytes),
       _freeBytes = freeBytes ?? volumeFreeBytes,
       _now = now ?? DateTime.now;

  static const defaultLimitBytes = 512 * 1024 * 1024;
  static final shared = VideoCachePool(
    directory: () async =>
        Directory('${(await appCacheDirectory()).path}/video-pool-v1'),
  );

  /// How often the budget follows the free space while the cache is used.
  static const budgetInterval = Duration(seconds: 30);

  final Future<Directory> Function() _directory;
  final int? Function(String path) _freeBytes;
  final DateTime Function() _now;
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;
  Future<void> _tail = Future.value();
  Database? _db;
  Directory? _root, _blobs;
  /// The chosen quota ([VideoCacheBudget.auto] or bytes) and what of it the
  /// free space allows.
  int _quota, _limitBytes;
  int _bytes = 0, _clock = 0, _generation = 0;
  DateTime? _budgetAt, _writesPausedUntil;
  int _lowSpaceStops = 0, _writeFailures = 0;
  final _windows = <Object, _Window>{};
  bool _closed = false, _configuredLimit = false, _repairing = false;
  final _uncommitted = <File>[];
  bool get enabled => _quota != 0;
  int get limitBytes => _limitBytes;
  int get cachedBytes => _bytes;

  /// Writes given up since the start to protect the free space, and writes
  /// that the system refused.
  int get lowSpaceStops => _lowSpaceStops;
  int get writeFailures => _writeFailures;
  int get generation => _generation;
  final _random = Random.secure();

  Future<T> _run<T>(Future<T> Function() action, {bool transaction = true}) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('Video cache is closed');
      await _open();
      return transaction ? _transaction(action) : action();
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _retry(Database db, String sql) async {
    final watch = Stopwatch()..start();
    while (true) {
      try {
        db.execute(sql);
        return;
      } on SqliteException catch (error) {
        if (error.resultCode != 5 && error.resultCode != 6 ||
            watch.elapsedMilliseconds > 4000)
          rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }

  Future<T> _transaction<T>(Future<T> Function() action) async {
    final db = _db!;
    await _retry(db, 'BEGIN IMMEDIATE');
    _uncommitted.clear();
    try {
      final values = {
        for (final r in db.select('SELECT * FROM meta'))
          r['key'] as String: r['value'] as int,
      };
      _bytes = values['bytes']!;
      _clock = values['clock']!;
      _generation = values['generation']!;
      _limitBytes = values['limit']!;
      _quota = values['quota'] ?? _quota;
      final checked = _budgetAt;
      if (checked == null || _now().difference(checked) >= budgetInterval) {
        await _rebudget();
      }
      final result = await action();
      _saveMeta();
      db.execute('COMMIT');
      _uncommitted.clear();
      return result;
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } on SqliteException {
        // A full disk makes SQLite roll back by itself.
      }
      for (final file in _uncommitted) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      _uncommitted.clear();
      rethrow;
    }
  }

  void _saveMeta() {
    for (final entry in {
      'bytes': _bytes,
      'clock': _clock,
      'generation': _generation,
      'limit': _limitBytes,
      'quota': _quota,
    }.entries) {
      _db!.execute(
        'INSERT INTO meta VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
        [entry.key, entry.value],
      );
    }
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(null);
  }

  String _digest(Object value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  Future<void> _open() async {
    if (_db != null) return;
    _root = await _directory();
    await _root!.create(recursive: true);
    _blobs = Directory('${_root!.path}/blocks');
    await _blobs!.create(recursive: true);
    final db = sqlite3.open('${_root!.path}/index.sqlite3');
    try {
      await _retry(db, 'PRAGMA journal_mode=WAL');
      db.execute('PRAGMA synchronous=NORMAL');
      await _retry(db, 'BEGIN IMMEDIATE');
      db.execute(
        'CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY,value INTEGER NOT NULL)',
      );
      db.execute('''CREATE TABLE IF NOT EXISTS files (
        base TEXT PRIMARY KEY, id TEXT NOT NULL, length INTEGER NOT NULL)''');
      db.execute(
        '''CREATE TABLE IF NOT EXISTS blocks (
        id TEXT PRIMARY KEY, resource TEXT NOT NULL, offset INTEGER NOT NULL,
        length INTEGER NOT NULL, checksum TEXT NOT NULL, accessed INTEGER NOT NULL)''',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS block_ranges ON blocks(resource,offset)',
      );
      db.execute('CREATE INDEX IF NOT EXISTS block_lru ON blocks(accessed)');
      _db = db;
      final meta = {
        for (final row in db.select('SELECT * FROM meta'))
          row['key'] as String: row['value'] as int,
      };
      // Up to 1.2.6 there was only the limit, which was the quota.
      if (!_configuredLimit) _quota = meta['quota'] ?? meta['limit'] ?? _quota;
      db.execute(
        'DELETE FROM blocks WHERE resource NOT IN (SELECT id FROM files)',
      );
      _generation = meta['generation'] ?? 0;
      final records = db.select('SELECT * FROM blocks');
      final known = records.map((r) => '${r['id']}.bin').toSet();
      // A killed process may leave a staged file or a blob without a record.
      await for (final entity in _blobs!.list()) {
        if (entity is File && !known.contains(entity.uri.pathSegments.last)) {
          await entity.delete();
        }
      }
      for (final record in records) {
        final file = _blob(record['id'] as String);
        if (!await file.exists() || await file.length() != record['length']) {
          db.execute('DELETE FROM blocks WHERE id=?', [record['id']]);
          if (await file.exists()) await file.delete();
        }
      }
      _bytes =
          db
                  .select('SELECT COALESCE(SUM(length),0) AS n FROM blocks')
                  .single['n']
              as int;
      _clock =
          db
                  .select('SELECT COALESCE(MAX(accessed),0) AS n FROM blocks')
                  .single['n']
              as int;
      _clock = max(_clock, meta['clock'] ?? 0);
      await _rebudget(force: true);
      _saveMeta();
      db.execute('COMMIT');
    } catch (error) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      _db = null;
      db.close();
      if (!_repairing &&
          error is SqliteException &&
          (error.resultCode == 11 || error.resultCode == 26)) {
        _repairing = true;
        try {
          for (final suffix in ['', '-wal', '-shm']) {
            final file = File('${_root!.path}/index.sqlite3$suffix');
            if (await file.exists()) await file.delete();
          }
          await for (final file in _blobs!.list()) {
            if (file is File) await file.delete();
          }
          await _open();
          return;
        } finally {
          _repairing = false;
        }
      }
      rethrow;
    }
  }

  File _blob(String id) {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid cache block ID');
    }
    return File('${_blobs!.path}/$id.bin');
  }

  bool _valid(VideoCacheFile resource) =>
      identical(resource.pool, this) &&
      _db!
          .select('SELECT id FROM files WHERE base=?', [resource.base])
          .any((row) => row['id'] == resource.id);

  Future<VideoCacheFile> file({
    required String scope,
    required String path,
    required List<Object?> version,
    required int length,
  }) => _run(() async {
    if (length < 0) throw ArgumentError.value(length, 'length');
    final base = _digest([scope, path]);
    final id = _digest([base, version, length]);
    final old = _db!.select('SELECT id FROM files WHERE base=?', [base]);
    if (old.isNotEmpty && old.single['id'] != id) {
      for (final block in _db!.select('SELECT * FROM blocks WHERE resource=?', [
        old.single['id'],
      ])) {
        await _remove(block);
      }
    }
    _db!.execute(
      'INSERT INTO files(base,id,length) VALUES(?,?,?) '
      'ON CONFLICT(base) DO UPDATE SET id=excluded.id,length=excluded.length',
      [base, id, length],
    );
    return VideoCacheFile._(this, base, id, length, _generation);
  });

  Future<Uint8List?> read(VideoCacheFile resource, int offset, int count) =>
      _run(() async {
        if (!_valid(resource) ||
            offset < 0 ||
            count <= 0 ||
            offset >= resource.length)
          return null;
        final rows = _db!.select(
          'SELECT * FROM blocks WHERE resource=? AND offset<=? '
          'AND offset+length>? ORDER BY offset+length DESC',
          [resource.id, offset, offset],
        );
        for (final row in rows) {
          try {
            final data = await _blob(row['id'] as String).readAsBytes();
            if (data.length != row['length'] ||
                sha256.convert(data).toString() != row['checksum']) {
              await _remove(row);
              continue;
            }
            _db!.execute('UPDATE blocks SET accessed=? WHERE id=?', [
              ++_clock,
              row['id'],
            ]);
            final at = offset - (row['offset'] as int);
            return Uint8List.sublistView(
              data,
              at,
              min(data.length, at + count),
            );
          } on FileSystemException {
            await _remove(row);
          }
        }
        return null;
      });

  Future<int?> nextOffset(VideoCacheFile resource, int offset) => _run(
    () async {
      if (!_valid(resource)) return null;
      return _db!.select(
            'SELECT MIN(offset) AS n FROM blocks WHERE resource=? AND offset>?',
            [resource.id, offset],
          ).single['n']
          as int?;
    },
  );

  Future<void> touch(VideoCacheFile resource, int offset, int length) =>
      _run(() async {
        if (!_valid(resource) || length <= 0) return;
        _db!.execute(
          'UPDATE blocks SET accessed=? WHERE resource=? AND offset<? '
          'AND offset+length>?',
          [++_clock, resource.id, offset + length, offset],
        );
      });

  Future<void> write(
    VideoCacheFile resource,
    int offset,
    List<int> bytes, {
    int? generation,
    bool reactivate = false,
  }) {
    final ticket = generation ?? resource.generation;
    if (_closed || !enabled || bytes.isEmpty || ticket != _generation)
      return Future.value();
    // The SMB buffer may be reused before disk I/O completes.
    final data = Uint8List.fromList(bytes);
    return _run(() async {
      if (!identical(resource.pool, this) || ticket != _generation) return;
      if (reactivate &&
          _db!.select('SELECT id FROM files WHERE base=?', [
            resource.base,
          ]).isEmpty) {
        _db!.execute('INSERT INTO files VALUES(?,?,?)', [
          resource.base,
          resource.id,
          resource.length,
        ]);
      }
      if (!_valid(resource) ||
          data.isEmpty ||
          _limitBytes == 0 ||
          data.length > _limitBytes ||
          _paused ||
          offset < 0 ||
          offset + data.length > resource.length)
        return;
      final covering = _db!.select(
        'SELECT * FROM blocks WHERE resource=? AND offset<=? '
        'AND offset+length>=? ORDER BY length DESC LIMIT 1',
        [resource.id, offset, offset + data.length],
      );
      if (covering.isNotEmpty &&
          await _blob(covering.single['id'] as String).exists()) {
        _db!.execute('UPDATE blocks SET accessed=? WHERE id=?', [
          ++_clock,
          covering.single['id'],
        ]);
        return;
      }
      if (covering.isNotEmpty) await _remove(covering.single);
      if (!await _hasSpace(data.length)) return;
      // Larger READs supersede completely covered earlier small READs.
      for (final row in _db!.select(
        'SELECT * FROM blocks WHERE resource=? AND offset>=? '
        'AND offset+length<=?',
        [resource.id, offset, offset + data.length],
      )) {
        await _remove(row);
      }
      if (!await _makeRoom(data.length, resource: resource.id, at: offset)) {
        return;
      }
      final id = List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final finalFile = _blob(id), temporary = File('${_blobs!.path}/$id.tmp');
      try {
        await temporary.writeAsBytes(data);
        await temporary.rename(finalFile.path);
        _uncommitted.add(finalFile);
        _db!.execute('INSERT INTO blocks VALUES(?,?,?,?,?,?)', [
          id,
          resource.id,
          offset,
          data.length,
          sha256.convert(data).toString(),
          ++_clock,
        ]);
        _bytes += data.length;
        _notify();
      } on FileSystemException {
        // Usually a full disk. What was evicted for this write stays evicted,
        // so commit; playback goes on from the source.
        _writeFailures++;
        _writesPausedUntil = _now().add(budgetInterval);
        try {
          if (await temporary.exists()) await temporary.delete();
          if (await finalFile.exists()) await finalFile.delete();
        } on FileSystemException {
          // Removed as an orphan at the next start.
        }
        await _rebudget(force: true);
      } catch (_) {
        if (await temporary.exists()) await temporary.delete();
        if (await finalFile.exists()) await finalFile.delete();
        rethrow;
      }
    });
  }

  Future<void> _remove(Row row) async {
    final file = _blob(row['id'] as String);
    if (await file.exists()) await file.delete();
    _db!.execute('DELETE FROM blocks WHERE id=?', [row['id']]);
    _bytes -= row['length'] as int;
  }

  bool get _paused =>
      _writesPausedUntil != null && _now().isBefore(_writesPausedUntil!);

  int? _free() => _freeBytes(_root!.path);

  /// Follows the free space. Small changes are ignored, so that the limit does
  /// not swing, but little free space takes effect at once.
  Future<void> _rebudget({bool force = false}) async {
    _budgetAt = _now();
    final free = _free();
    final next = VideoCacheBudget.limit(
      quota: _quota,
      free: free,
      cached: _bytes,
    );
    if (next != _limitBytes &&
        (force ||
            free == null ||
            free <= VideoCacheBudget.low ||
            (next == 0) != (_limitBytes == 0) ||
            (next - _limitBytes).abs() > _limitBytes * 0.1)) {
      _limitBytes = next;
      _notify();
    }
    await _makeRoom(0, force: true);
  }

  /// Whether [length] more bytes leave the system its reserve. Checked before
  /// every write: other programs fill the disk between two budgets.
  Future<bool> _hasSpace(int length) async {
    bool fits(int? free) =>
        free == null || free - length >= VideoCacheBudget.reserve;
    if (fits(_free())) return true;
    await _rebudget(force: true);
    if (length <= _limitBytes && fits(_free())) return true;
    _lowSpaceStops++;
    return false;
  }

  List<_Window> _activeWindows() {
    final now = _now();
    _windows.removeWhere((_, w) => w.expires?.isBefore(now) ?? false);
    final merged = <String, _Window>{};
    for (final w in _windows.values) {
      final other = merged[w.resource];
      merged[w.resource] = other == null
          ? w
          : _Window(
              w.resource,
              min(w.start, other.start),
              max(w.end, other.end),
            );
    }
    return merged.values.toList();
  }

  /// Videos being played now, which share the limit.
  int get activeVideos => max(1, _activeWindows().length);

  /// Keeps [start] to [end] of [resource] while [owner] plays it.
  void protect(Object owner, VideoCacheFile resource, int start, int end) =>
      _windows[owner] = _Window(resource.id, start, end);
  void unprotect(Object owner) => _windows.remove(owner);

  /// Protects what surrounds a read for a while, for readers that do not know
  /// the position of the viewer.
  void noteRead(VideoCacheFile resource, int offset) {
    final share = _limitBytes ~/ activeVideos;
    _windows[resource.id] = _Window(
      resource.id,
      offset - min(share ~/ 4, 32 * 1024 * 1024),
      offset + min(share ~/ 2, 64 * 1024 * 1024),
      _now().add(const Duration(minutes: 1)),
    );
  }

  /// Evicts until [reserve] more bytes fit: other videos first, longest unused
  /// first; then of the playing ones what is far behind the viewer, and what
  /// is far ahead. The part around the viewer only goes with [force]; without
  /// it the answer may be that a write at [at] of [resource] is not worth it.
  Future<bool> _makeRoom(
    int reserve, {
    bool force = false,
    String? resource,
    int at = 0,
  }) async {
    if (_bytes + reserve <= _limitBytes) return true;
    // Evict a little more at once, so that not every write has to search.
    final spare = !force && _limitBytes >= 128 * 1024 * 1024
        ? 8 * 1024 * 1024
        : 0;
    bool enough() => _bytes + reserve + spare <= _limitBytes;
    Future<bool> evict(String where, List<Object?> args) async {
      while (!enough()) {
        final rows = _db!.select('SELECT * FROM blocks $where LIMIT 32', args);
        if (rows.isEmpty) return false;
        for (final row in rows) {
          if (enough()) break;
          await _remove(row);
        }
      }
      return true;
    }

    final windows = _activeWindows();
    final marks = List.filled(windows.length, '?').join(',');
    if (await evict('WHERE resource NOT IN ($marks) ORDER BY accessed,id', [
      for (final w in windows) w.resource,
    ])) {
      return true;
    }
    for (final w in windows) {
      if (await evict(
        'WHERE resource=? AND offset+length<=? ORDER BY offset',
        [w.resource, w.start],
      )) {
        return true;
      }
    }
    for (final w in windows) {
      // Never drop nearer data for data that is further ahead.
      final from = w.resource == resource && at >= w.end ? at + 1 : w.end;
      if (await evict(
        'WHERE resource=? AND offset>=? ORDER BY offset DESC',
        [w.resource, from],
      )) {
        return true;
      }
    }
    if (force) await evict('ORDER BY accessed,id', const []);
    return _bytes + reserve <= _limitBytes;
  }

  /// The first byte from [from] up to [to] that is not cached; null when all
  /// are.
  Future<int?> firstMissing(VideoCacheFile resource, int from, int to) =>
      _run(() async {
        if (!_valid(resource)) return from < to ? from : null;
        var at = from;
        for (final row in _db!.select(
          'SELECT offset,length FROM blocks WHERE resource=? AND offset<? '
          'AND offset+length>? ORDER BY offset',
          [resource.id, to, from],
        )) {
          final offset = row['offset'] as int;
          if (offset > at) break;
          at = max(at, offset + (row['length'] as int));
        }
        return at < to ? at : null;
      });

  /// Applies the free space now if the last look at it is [budgetInterval]
  /// old. Reads and writes do this too; a paused player has neither.
  Future<void> refreshBudget() async {
    final checked = _budgetAt;
    if (checked != null && _now().difference(checked) < budgetInterval) return;
    await _run(() async {});
  }

  /// Before first use this only updates configuration, avoiding filesystem
  /// work during ordinary source loading or tests that never play a video.
  ///
  /// [bytes] may be [VideoCacheBudget.auto].
  Future<void> setLimit(int bytes) {
    if (bytes < VideoCacheBudget.auto) {
      throw ArgumentError.value(bytes, 'bytes');
    }
    _configuredLimit = true;
    if (_db == null) {
      _quota = bytes;
      _limitBytes = max(0, bytes);
      return Future.value();
    }
    return _run(() async {
      _quota = bytes;
      await _rebudget(force: true);
      _notify();
    });
  }

  Future<VideoCacheStats> stats() => _run(
    () async => VideoCacheStats(
      _bytes,
      _limitBytes,
      _db!.select('SELECT COUNT(*) AS n FROM blocks').single['n'] as int,
      freeBytes: _free(),
    ),
  );

  Future<void> clear() async {
    await _run(() async {
      _generation++;
      for (final block in _db!.select('SELECT * FROM blocks')) {
        await _remove(block);
      }
      _db!.execute('DELETE FROM files');
      // Remove staging/orphan files too; all files are in our dedicated pool.
      await for (final file in _blobs!.list()) {
        if (file is File) await file.delete();
      }
      _bytes = 0;

      _notify();
    });
    // Reclaim the index pages as well as media blobs. This runs outside a
    // transaction; other engines coordinate through SQLite's writer lock.
    await _run(() async {
      try {
        await _retry(_db!, 'PRAGMA wal_checkpoint(TRUNCATE)');
        await _retry(_db!, 'VACUUM');
      } catch (_) {
        /* Data is already cleared; compaction is best effort. */
      }
    }, transaction: false);
  }

  Future<void> flush() => _tail;
  Future<void> close() async {
    await _tail;
    if (_closed) return;
    _closed = true;
    _db?.close();
    _db = null;
    await _changes.close();
  }
}

class VideoCacheFile {
  const VideoCacheFile._(
    this.pool,
    this.base,
    this.id,
    this.length,
    this.generation,
  );
  final VideoCachePool pool;
  final String base, id;
  final int length, generation;
  Future<Uint8List?> read(int offset, int count) =>
      pool.read(this, offset, count);
  Future<int?> nextOffset(int offset) => pool.nextOffset(this, offset);
  Future<void> touch(int offset, int length) =>
      pool.touch(this, offset, length);
  Future<void> write(int offset, List<int> bytes) =>
      pool.write(this, offset, bytes);
  Future<void> downloaded(int offset, List<int> bytes, int ticket) =>
      pool.write(this, offset, bytes, generation: ticket, reactivate: true);
}
