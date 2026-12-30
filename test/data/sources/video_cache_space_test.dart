import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/video_cache_budget.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

const mib = 1024 * 1024, gib = 1024 * mib;

void main() {
  late Directory directory;
  late int? free;
  late DateTime now;
  final pools = <VideoCachePool>[];

  VideoCachePool pool(int quota) {
    final result = VideoCachePool(
      directory: () async => Directory('${directory.path}/cache'),
      limitBytes: quota,
      freeBytes: (_) => free,
      now: () => now,
    );
    pools.add(result);
    return result;
  }

  Future<VideoCacheFile> file(VideoCachePool p, String name) => p.file(
    scope: 'scope',
    path: name,
    version: const [1],
    length: 1000 * mib,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('opx-cache-space-');
    free = 100 * gib;
    now = DateTime(2026);
  });
  tearDown(() async {
    for (final p in pools) {
      await p.close();
    }
    pools.clear();
    await directory.delete(recursive: true);
  });

  Future<List<int>> cached(VideoCacheFile f, int blocks) async => [
    for (var i = 0; i < blocks; i++)
      if (await f.pool.firstMissing(f, i * 10, i * 10 + 1) == null) i,
  ];
  Future<void> fill(VideoCacheFile f, Iterable<int> blocks) async {
    for (final i in blocks) {
      await f.write(i * 10, List.filled(10, i));
    }
  }

  test('other videos go first, then the far past and the far future', () async {
    final p = pool(100);
    final old = await file(p, 'old'), playing = await file(p, 'playing');
    await fill(playing, [0, 1, 2, 3, 4, 5, 6, 7]);
    await fill(old, [0, 1]); // Used last, but not playing.
    p.protect('player', playing, 30, 60);
    await fill(playing, [8]);
    expect(await cached(old, 2), [1]);
    await fill(playing, [9]);
    expect(await cached(old, 2), isEmpty);
    expect(await cached(playing, 12), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);

    // A nearer block replaces the past, a farther one too.
    p.protect('player', playing, 50, 120);
    await fill(playing, [10]);
    expect(await cached(playing, 12), [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);

    // After a jump back the farthest future goes first.
    p.protect('player', playing, 0, 40);
    await fill(playing, [0]);
    expect(await cached(playing, 12), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
    await fill(playing, [20]);
    expect(await cached(playing, 30), isNot(contains(20)));
  });

  test('nothing evicts what the player needs next', () async {
    final p = pool(40);
    final playing = await file(p, 'playing'), other = await file(p, 'other');
    await fill(playing, [0, 1, 2, 3]);
    p.protect('player', playing, 0, 40);
    await fill(other, [0]);
    expect(await cached(playing, 4), [0, 1, 2, 3]);
    expect(await cached(other, 1), isEmpty);
    p.unprotect('player');
    await fill(other, [0]);
    expect(await cached(other, 1), [0]);
  });

  test('several playing videos share one limit', () async {
    final p = pool(60);
    final a = await file(p, 'a'), b = await file(p, 'b');
    p.protect('a', a, 0, 30);
    p.protect('b', b, 0, 30);
    expect(p.activeVideos, 2);
    await Future.wait([
      fill(a, List.generate(8, (i) => i)),
      fill(b, List.generate(8, (i) => i)),
    ]);
    expect((await p.stats()).bytes, lessThanOrEqualTo(60));
    expect(await cached(a, 3), [0, 1, 2]);
    expect(await cached(b, 3), [0, 1, 2]);
  });

  test('writes stop at the reserve and the cache gives space back', () async {
    final p = pool(VideoCacheBudget.auto);
    final f = await file(p, 'film');
    await f.write(0, List.filled(mib, 1));
    expect((await p.stats()).bytes, mib);
    expect((await p.stats()).limitBytes, 2 * gib);
    expect((await p.stats()).lowSpace, isFalse);

    // Another program fills the disk; no periodic check is due yet.
    free = gib + 10;
    await f.write(mib, List.filled(mib, 2));
    final stats = await p.stats();
    expect(stats.bytes, 0);
    expect(stats.limitBytes, 0);
    expect(stats.lowSpace, isTrue);
    expect(p.enabled, isTrue, reason: 'it may recover');

    free = 100 * gib;
    now = now.add(const Duration(seconds: 31));
    await f.write(0, List.filled(mib, 3));
    expect((await f.read(0, 1))!.single, 3);
  });

  test('a paused player gives space back on the periodic check', () async {
    final p = pool(VideoCacheBudget.auto);
    final f = await file(p, 'film');
    await f.write(0, List.filled(mib, 1));
    free = 500 * mib;
    await p.refreshBudget();
    expect(p.cachedBytes, mib);
    now = now.add(const Duration(seconds: 31));
    await p.refreshBudget();
    expect(p.cachedBytes, 0);
  });

  test('small changes of the free space do not move the limit', () async {
    free = 20 * gib;
    final p = pool(VideoCacheBudget.auto);
    expect((await p.stats()).limitBytes, gib);
    for (final (space, limit) in [
      (19 * gib, gib),
      (15 * gib, 768 * mib),
      (16 * gib, 768 * mib),
    ]) {
      free = space;
      now = now.add(const Duration(seconds: 31));
      expect((await p.stats()).limitBytes, limit, reason: '$space');
    }
  });

  test('a refused write is no error and is not repeated at once', () async {
    final p = pool(VideoCacheBudget.auto);
    final f = await file(p, 'film');
    await f.write(0, [1, 2, 3]);
    final blocks = Directory('${directory.path}/cache/blocks');
    await blocks.delete(recursive: true);
    await f.write(10, [4, 5, 6]);
    expect(p.writeFailures, 1);
    await f.write(20, [4, 5, 6]);
    expect(p.writeFailures, 1);
    expect(await f.read(0, 3), isNull);
    await blocks.create();
    now = now.add(const Duration(seconds: 31));
    await f.write(20, [7, 8, 9]);
    expect(await f.read(20, 3), [7, 8, 9]);
  });

  test('the automatic quota survives a restart', () async {
    var p = pool(VideoCacheBudget.auto);
    await p.stats();
    await p.close();
    free = 10 * gib;
    p = pool(8);
    expect((await p.stats()).limitBytes, 512 * mib);
  });
}
