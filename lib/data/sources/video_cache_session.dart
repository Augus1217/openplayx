import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:smb_connect/smb_connect.dart' show SmbReadRamp;

import '../../core/diagnostics/playback_startup.dart';
import 'cached_video_reader.dart';
import 'source_config.dart';
import 'video_cache_pool.dart';
import 'video_read_ahead.dart';

/// A source that can ask for exactly the bytes of each read, see
/// `StreamRangeRandomAccessFile`.
abstract interface class ExactRangeReads {
  set exactReads(bool value);
}

/// Bits per second while at least one read is under way. Waiting for the
/// player is left out, so a full player buffer does not look like a slow
/// connection.
class _Throughput {
  static const _sampleTime = Duration(milliseconds: 400);
  static const _sampleBytes = 256 * 1024;
  final _busy = Stopwatch();
  int _reads = 0, _bytes = 0;
  double? latest;

  /// A measurement that [take] has not returned yet.
  bool _fresh = false;

  void started() {
    if (_reads++ == 0) _busy.start();
  }

  void finished(int bytes) {
    _bytes += bytes;
    if (--_reads == 0) _busy.stop();
    final time = _busy.elapsedMicroseconds;
    if (_bytes < _sampleBytes ||
        time < _sampleTime.inMicroseconds && _bytes < 16 * _sampleBytes) {
      return;
    }
    latest = _bytes * 8 * 1e6 / max(1, time);
    _fresh = true;
    _bytes = 0;
    _busy.reset();
  }

  double? take() {
    if (!_fresh) return null;
    _fresh = false;
    return latest;
  }
}

/// Byte ranges, sorted and disjoint.
class _Ranges {
  final _list = <(int, int)>[];
  int get length => _list.fold(0, (n, r) => n + r.$2 - r.$1);
  void add(int start, int end) {
    remove(start, end);
    _list.add((start, end));
  }

  void remove(int start, int end) {
    for (var i = _list.length - 1; i >= 0; i--) {
      final (a, b) = _list[i];
      if (b <= start || a >= end) continue;
      _list.removeAt(i);
      if (a < start) _list.add((a, start));
      if (b > end) _list.add((end, b));
    }
  }
}

/// One playback over the disk cache: hands the player its readers, keeps a
/// window ahead of the viewer on disk and measures what the cache is worth.
///
/// Design: docs/implement/video_cache.md. Reading ahead only happens once the player reports a position, and only
/// while the player itself waits for nothing.
class VideoCacheSession implements VideoReadObserver {
  VideoCacheSession(
    this.cache, {
    required this.open,
    required this.kind,
    required this.route,
    this.startup,
  }) : _adaptive = AdaptiveReadAhead(VideoReadAhead.of(kind, route()));

  /// How much of the past stays for a short jump back.
  static const behind = Duration(seconds: 30);
  static const _chunk = 1024 * 1024;

  /// Reads at once of a distant source.
  static const maxLanes = 3;

  /// Refill only when this much of the window is used up, so that the file is
  /// read in runs instead of in crumbs.
  static const _refillBelow = 0.75;
  static const _interval = Duration(seconds: 2);
  static const _retryAfter = Duration(seconds: 30);
  static const _duplicateWait = Duration(seconds: 3);

  /// The App is not in the foreground. Whatever still plays there (picture in
  /// picture, music) reads ahead as usual; a paused video does not.
  static bool background = false;

  /// Apple forbids sending anything derived from the free disk space off the
  /// device for the reasons declared in PrivacyInfo.xcprivacy.
  @visibleForTesting
  static bool reportsDiskSpace =
      !Platform.isIOS && Platform.operatingSystem != 'tvos';

  final VideoCacheFile cache;
  final Future<RandomAccessFile> Function([SmbReadRamp? ramp]) open;
  final SourceKind kind;
  final VideoSourceRoute Function() route;
  final PlaybackStartup? startup;
  final AdaptiveReadAhead _adaptive;
  final _throughput = _Throughput();
  final _unused = _Ranges();
  int _prefetchTransferred = 0;
  final _clock = Stopwatch()..start();
  late final int _lowSpaceStops = cache.pool.lowSpaceStops;
  late final int _writeFailures = cache.pool.writeFailures;

  bool _closed = false, _paused = false, _filling = false;
  int _playerReads = 0, _served = 0, _epoch = 0;
  int _cachedBytes = 0, _sourceBytes = 0, _prefetched = 0;
  int? _playhead, _bitrate;
  Duration? _blockedUntil;
  Timer? _timer;
  int _cursor = 0;
  final _readers = <CachedVideoReader>[];
  final _pending = <(int, int, Future<void>)>{};

  Duration get target => _adaptive.target;
  int get prefetchedBytes => _prefetched;
  int get unusedPrefetchBytes => _unused.length;

  /// A reader for one request of the player.
  Future<RandomAccessFile> reader([SmbReadRamp? ramp]) async =>
      CachedVideoReader(
        cache,
        open: () => open(ramp),
        ramp: ramp,
        startup: startup,
        observer: this,
      );

  @override
  void sourceStarted() {
    _playerReads++;
    _throughput.started();
  }

  @override
  void sourceFinished(int bytes) {
    _playerReads--;
    _sourceBytes += bytes;
    _throughput.finished(bytes);
  }

  @override
  void served(int offset, int length, {required bool cached}) {
    if (cached) _cachedBytes += length;
    _unused.remove(offset, offset + length);
    _served = offset + length;
  }

  /// The same bytes are already on their way: wait for them instead of
  /// transferring them twice, but never for long.
  @override
  Future<bool> awaitPending(int offset) async {
    final pending = _pending
        .where((p) => offset >= p.$1 && offset < p.$2)
        .firstOrNull;
    if (pending == null) return false;
    await pending.$3.timeout(_duplicateWait, onTimeout: () {});
    return true;
  }

  /// The player is at [position]. Called every few seconds and after a seek.
  void playhead(Duration position, Duration duration, {bool paused = false}) {
    if (_closed || duration <= Duration.zero || cache.length <= 0) return;
    // Constant bitrate is assumed; the window is wide enough for the error.
    final bitrate = _bitrate = max(
      1,
      cache.length * 8 * 1000 ~/ max(1, duration.inMilliseconds),
    );
    final at =
        (cache.length *
                (position.inMilliseconds / max(1, duration.inMilliseconds)))
            .round()
            .clamp(0, cache.length);
    _paused = paused;
    _adaptive.policy = VideoReadAhead.of(kind, route());
    if (_throughput.take() case final speed?) {
      _adaptive.observe(speed / bitrate);
    }
    final old = _playhead;
    _playhead = at;
    final back = min(_bytesFor(behind, bitrate), _share ~/ 4);
    final ahead = _aheadBytes(bitrate);
    cache.pool.protect(this, cache, at - back, at + ahead);
    if (old != null && (at < old - back || at > old + max(ahead, _chunk))) {
      // A long jump: what was being fetched is of no use now.
      unawaited(_abandon());
    }
    // A paused player reports nothing, but its window may not be full yet and
    // other programs still use the disk.
    _timer ??= Timer.periodic(_interval, (_) => _continue());
    _continue();
  }

  void _continue() {
    final at = _playhead, bitrate = _bitrate;
    if (_closed || at == null || bitrate == null) return;
    unawaited(cache.pool.refreshBudget().catchError((Object _) {}));
    if (!_filling) unawaited(_fill(at, _aheadBytes(bitrate)));
  }

  int get _share => cache.pool.limitBytes ~/ cache.pool.activeVideos;
  int _aheadBytes(int bitrate) =>
      min(_bytesFor(target, bitrate), _share * 6 ~/ 10);

  static int _bytesFor(Duration time, int bitrate) =>
      bitrate * time.inMilliseconds ~/ 8000;

  bool get _wanted =>
      !_closed &&
      !(background && _paused) &&
      cache.pool.enabled &&
      _playerReads == 0 &&
      (_blockedUntil == null || _clock.elapsed >= _blockedUntil!);

  Future<void> _fill(int at, int ahead) async {
    if (ahead <= 0 || !_wanted) return;
    _filling = true;
    final epoch = _epoch;
    try {
      final end = min(cache.length, at + ahead);
      // The player holds what it already read in memory. A read near the end
      // of the file only looked for the index.
      final inWindow = _served > at && _served - end < 256 * _chunk;
      if (inWindow && _served >= end) return;
      final from = inWindow ? _served : at;
      final first = await cache.pool.firstMissing(cache, from, end);
      if (first == null || first - at > ahead * _refillBelow) return;
      _cursor = first;
      // Several requests at once hide the round trips of a distant source.
      final lanes = route() == VideoSourceRoute.lan || _sequential
          ? 1
          : maxLanes;
      while (_readers.length < lanes) {
        _readers.add(_prefetchReader());
      }
      await Future.wait([
        for (final reader in _readers.toList()) _lane(reader, end, epoch),
      ]);
    } catch (_) {
      // Reading ahead is optional; the player meets a real error itself.
      _block();
      await _closeReaders();
    } finally {
      _filling = false;
    }
  }

  Future<void> _lane(CachedVideoReader reader, int end, int epoch) async {
    bool active() => _wanted && epoch == _epoch;
    while (active()) {
      final cursor = _cursor;
      final start = await cache.pool.firstMissing(cache, cursor, end);
      if (cursor != _cursor) continue; // Another lane was faster.
      if (start == null || !active()) return;
      _cursor = min(end, start + _chunk);
      final done = Completer<void>();
      final pending = (start, _cursor, done.future);
      _pending.add(pending);
      final wanted = _cursor - start;
      var count = 0;
      try {
        await reader.setPosition(start);
        // A slow source answers in parts.
        while (count < wanted && !_closed && epoch == _epoch) {
          final part = (await reader.read(wanted - count)).length;
          if (part == 0) break;
          count += part;
        }
      } finally {
        _pending.remove(pending);
        done.complete();
      }
      if (_closed || epoch != _epoch) return;
      _prefetched += count;
      _unused.add(start, start + count);
      if (count == 0 ||
          await cache.pool.firstMissing(cache, start, start + 1) != null) {
        // Not stored: too little space, or the cache was just cleared.
        _block();
        return;
      }
    }
  }

  void _block() => _blockedUntil = _clock.elapsed + _retryAfter;

  /// One transfer goes on from window to window: opening another costs FTP a
  /// login, and SFTP already keeps many requests under way in its one session.
  bool get _sequential => kind == SourceKind.ftp || kind == SourceKind.sftp;

  /// The others ask for each block alone. A transfer up to the end of the file
  /// would have to be broken off after every block, and between two windows it
  /// would keep a connection from the player and the rest of the App.
  CachedVideoReader _prefetchReader() => CachedVideoReader(
    cache,
    open: () async {
      final source = await open();
      if (!_sequential && source is ExactRangeReads) {
        (source as ExactRangeReads).exactReads = true;
      }
      return source;
    },
    observer: _PrefetchObserver(this),
  );

  Future<void> _closeReaders() async {
    final readers = _readers.toList();
    _readers.clear();
    for (final reader in readers) {
      try {
        await reader.close();
      } catch (_) {}
    }
  }

  Future<void> _abandon() async {
    _epoch++;
    _blockedUntil = null;
    await _closeReaders();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    cache.pool.unprotect(this);
    _report();
    await _abandon();
  }

  /// Analytics drops larger numbers.
  static int _capped(int bytes) => min(bytes, 2592000000);

  void _report() {
    final attempt = startup;
    if (attempt == null || _cachedBytes + _sourceBytes == 0) return;
    const mib = 1024 * 1024;
    final speed = _throughput.latest, bitrate = _bitrate;
    try {
      attempt.emit('playback_cache_finished', {
        'playback_id': attempt.id!,
        'source_type': kind.name,
        'route': switch (route()) {
          VideoSourceRoute.relay => 'relay',
          VideoSourceRoute.local => 'local',
          _ => 'direct',
        },
        'duration_ms': _clock.elapsedMilliseconds,
        'cache_read_bytes': _capped(_cachedBytes),
        'source_read_bytes': _capped(_sourceBytes + _prefetchTransferred),
        'prefetched_bytes': _capped(_prefetched),
        'unused_prefetch_bytes': _capped(_unused.length),
        'read_ahead_seconds': target.inSeconds,
        if (speed != null) 'throughput_kbps': speed ~/ 1000,
        if (bitrate != null) 'video_bitrate_kbps': bitrate ~/ 1000,
        'cache_used_mb': cache.pool.cachedBytes ~/ mib,
        if (reportsDiskSpace) ...{
          'cache_limit_mb': cache.pool.limitBytes ~/ mib,
          'low_space_count': cache.pool.lowSpaceStops - _lowSpaceStops,
        },
        'write_failure_count': cache.pool.writeFailures - _writeFailures,
        'process_memory_peak_mb': ProcessInfo.maxRss ~/ mib,
      });
    } catch (error) {
      assert(error is! ArgumentError, '$error');
    }
  }
}

class _PrefetchObserver implements VideoReadObserver {
  _PrefetchObserver(this.session);
  final VideoCacheSession session;
  @override
  void sourceStarted() => session._throughput.started();
  @override
  void sourceFinished(int bytes) {
    session._prefetchTransferred += bytes;
    session._throughput.finished(bytes);
  }

  @override
  void served(int offset, int length, {required bool cached}) {}
  @override
  Future<bool> awaitPending(int offset) async => false;
}
