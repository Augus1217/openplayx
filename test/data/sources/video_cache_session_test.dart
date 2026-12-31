import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/diagnostics/playback_startup.dart';
import 'package:openplayx/data/analytics/analytics_events.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';
import 'package:openplayx/data/sources/video_cache_session.dart';
import 'package:openplayx/data/sources/video_read_ahead.dart';

const mib = 1024 * 1024;

class Source {
  Source(this.data);
  final Uint8List data;
  final reads = <(int, int)>[];
  int opens = 0, closes = 0;
  Completer<void>? gate;
  bool fail = false;

  /// The most bytes of one answer.
  int? part;
}

class SourceFile implements RandomAccessFile {
  SourceFile(this.source) {
    source.opens++;
  }
  final Source source;
  int at = 0;
  @override
  Future<int> position() async => at;
  @override
  Future<RandomAccessFile> setPosition(int position) async {
    at = position;
    return this;
  }

  @override
  Future<Uint8List> read(int count) async {
    final start = at;
    source.reads.add((start, count));
    await source.gate?.future;
    if (source.fail) throw const FileSystemException('fixture');
    at = min(source.data.length, start + min(count, source.part ?? count));
    return Uint8List.sublistView(source.data, start, at);
  }

  @override
  Future<void> close() async => source.closes++;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late Directory directory;
  late VideoCachePool pool;
  late VideoCacheFile cache;
  late Source source;
  late VideoCacheSession session;
  final events = <(String, Map<String, Object>)>[];
  // 1 MiB per second.
  const duration = Duration(seconds: 64);
  var route = VideoSourceRoute.lan;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('opx-cache-session-');
    pool = VideoCachePool(
      directory: () async => directory,
      limitBytes: 256 * mib,
    );
    source = Source(
      Uint8List.fromList(List.generate(64 * mib, (i) => i % 251)),
    );
    cache = await pool.file(
      scope: 's',
      path: 'film',
      version: const [1],
      length: source.data.length,
    );
    route = VideoSourceRoute.lan;
    events.clear();
    final startup = PlaybackStartup(emit: (e, p) => events.add((e, p)));
    addTearDown(() => startup.finish('cancelled'));
    session = VideoCacheSession(
      cache,
      open: ([ramp]) async => SourceFile(source),
      kind: SourceKind.smb,
      route: () => route,
      startup: startup,
    );
  });
  tearDown(() async {
    VideoCacheSession.background = false;
    await session.close();
    await pool.close();
    await directory.delete(recursive: true);
  });

  Future<void> until(FutureOr<bool> Function() done) async {
    final watch = Stopwatch()..start();
    while (!await done()) {
      if (watch.elapsed > const Duration(seconds: 10)) fail('Timed out');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<bool> has(int fromMib, int toMib) async =>
      await pool.firstMissing(cache, fromMib * mib, toMib * mib) == null;
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 80));

  test(
    'nothing is read ahead before playback; then exactly the window is',
    () async {
      await settle();
      expect(source.opens, 0);
      session.playhead(Duration.zero, duration);
      await until(() => has(0, 5));
      await settle();
      expect(await has(5, 6), isFalse);
      expect(session.prefetchedBytes, 5 * mib);
      // A paused player keeps its window and nothing more.
      session.playhead(Duration.zero, duration, paused: true);
      await settle();
      expect(session.prefetchedBytes, 5 * mib);
      // The player finds it on disk.
      final before = source.reads.length;
      final reader = await session.reader();
      expect(await reader.read(mib), source.data.sublist(0, mib));
      expect(source.reads.length, before);
      expect(session.unusedPrefetchBytes, 4 * mib);
    },
  );

  test('a distant source gets a longer window over several requests', () async {
    route = VideoSourceRoute.relay;
    session.playhead(Duration.zero, duration);
    await until(() => has(0, 15));
    await settle();
    expect(session.prefetchedBytes, 15 * mib);
    expect(source.opens, 3);
    expect(source.reads.toSet(), hasLength(source.reads.length));
  });

  test('a slow source that answers in parts leaves no gaps', () async {
    source.part = 100 * 1024;
    session.playhead(Duration.zero, duration);
    await until(() => has(0, 5));
    for (var i = 1; i < source.reads.length; i++) {
      expect(
        source.reads[i].$1,
        source.reads[i - 1].$1 + min(source.part!, source.reads[i - 1].$2),
      );
    }
  });

  test('the player goes first', () async {
    source.gate = Completer();
    final reader = await session.reader();
    await reader.setPosition(40 * mib);
    final read = reader.read(1000);
    await until(() => source.reads.isNotEmpty);
    session.playhead(Duration.zero, duration);
    await settle();
    expect(source.reads, hasLength(1));
    source.gate!.complete();
    await read;
  });

  test(
    'the player waits for bytes on their way instead of fetching them again',
    () async {
      source.gate = Completer();
      session.playhead(Duration.zero, duration);
      await until(() => source.reads.isNotEmpty);
      final reader = await session.reader();
      final read = reader.read(1000);
      await settle();
      expect(source.reads, hasLength(1));
      source.gate!.complete();
      expect(await read, source.data.sublist(0, 1000));
    },
  );

  test('a long jump drops the old window and reads at the new place', () async {
    source.gate = Completer();
    session.playhead(Duration.zero, duration);
    await until(() => source.reads.isNotEmpty);
    session.playhead(const Duration(seconds: 40), duration);
    source.gate!.complete();
    session.playhead(const Duration(seconds: 40), duration);
    await until(() async {
      session.playhead(const Duration(seconds: 40), duration);
      return has(40, 45);
    });
    expect(await has(1, 2), isFalse);
    expect(source.closes, greaterThan(0));
  });

  test('closing ends reading ahead and reports the playback', () async {
    source.gate = Completer();
    session.playhead(Duration.zero, duration);
    await until(() => source.reads.isNotEmpty);
    final closing = session.close();
    source.gate!.complete();
    await closing;
    await settle();
    expect(source.reads, hasLength(1));
    session.playhead(Duration.zero, duration);
    await settle();
    expect(source.reads, hasLength(1));
  });

  test('the report says what was read ahead in vain', () async {
    session.playhead(Duration.zero, duration);
    await until(() => has(0, 5));
    final reader = await session.reader();
    await reader.read(mib);
    await session.close();
    final report = events.singleWhere((e) => e.$1 == 'playback_cache_finished');
    expect(
      analyticsEvents['playback_cache_finished'],
      containsAll(report.$2.keys),
    );
    expect(report.$2, containsPair('prefetched_bytes', 5 * mib));
    expect(report.$2, containsPair('source_read_bytes', 5 * mib));
    expect(report.$2, containsPair('cache_read_bytes', mib));
    expect(report.$2, containsPair('unused_prefetch_bytes', 4 * mib));
    expect(report.$2, containsPair('source_type', 'smb'));
  });

  test('nothing derived from the free space leaves an Apple device', () async {
    final before = VideoCacheSession.reportsDiskSpace;
    addTearDown(() => VideoCacheSession.reportsDiskSpace = before);
    VideoCacheSession.reportsDiskSpace = false;
    await (await session.reader()).read(10);
    await session.close();
    final report = events.singleWhere((e) => e.$1 == 'playback_cache_finished');
    expect(report.$2, isNot(contains('cache_limit_mb')));
    expect(report.$2, isNot(contains('low_space_count')));
  });

  test('a paused video in the background reads nothing', () async {
    VideoCacheSession.background = true;
    session.playhead(Duration.zero, duration, paused: true);
    await settle();
    expect(source.reads, isEmpty);
    // Picture in picture still plays.
    session.playhead(Duration.zero, duration);
    await until(() => has(0, 5));
  });

  test('a failing source does not disturb the player', () async {
    source.fail = true;
    session.playhead(Duration.zero, duration);
    await until(() => source.reads.isNotEmpty);
    await settle();
    session.playhead(Duration.zero, duration);
    await settle();
    expect(source.reads, hasLength(1), reason: 'it waits before a retry');
  });

  test('without space on disk nothing is fetched over and over', () async {
    await pool.setLimit(0);
    session.playhead(Duration.zero, duration);
    await settle();
    expect(source.reads, isEmpty);
  });
}
