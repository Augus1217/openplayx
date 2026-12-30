import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/video_cache_budget.dart';
import 'package:openplayx/data/sources/video_read_ahead.dart';
import 'package:openplayx/data/storage/volume_space.dart';

const mib = 1024 * 1024, gib = 1024 * mib;

int auto(int free, [int cached = 0]) => VideoCacheBudget.limit(
  quota: VideoCacheBudget.auto,
  free: free,
  cached: cached,
);

void main() {
  test('the automatic limit follows the free space', () {
    expect(auto(128 * mib), 0);
    expect(auto(512 * mib), 0);
    expect(auto(gib), 0);
    expect(auto(gib + 31 * mib), 0);
    expect(auto(gib + 32 * mib), 32 * mib);
    expect(auto(2 * gib) ~/ mib, 102);
    expect(auto(5 * gib), 256 * mib);
    expect(auto(10 * gib), 512 * mib);
    expect(auto(20 * gib), gib);
    expect(auto(40 * gib), 2 * gib);
    expect(auto(100 * gib), 2 * gib);
    expect(auto(500 * gib), 2 * gib);
  });

  test('a growing cache does not shrink its own limit', () {
    expect(auto(10 * gib - 400 * mib, 400 * mib), auto(10 * gib));
  });

  test('a chosen limit yields to the reserve of the system as well', () {
    int manual(int quota, int? free, [int cached = 0]) =>
        VideoCacheBudget.limit(quota: quota, free: free, cached: cached);
    expect(manual(4 * gib, 100 * gib), 4 * gib);
    expect(manual(4 * gib, 3 * gib), 2 * gib);
    expect(manual(512 * mib, gib), 0);
    expect(manual(512 * mib, gib + 16 * mib), 0);
    expect(manual(0, 100 * gib), 0);
  });

  test('unknown free space never lets the cache grow', () {
    for (final quota in [VideoCacheBudget.auto, 512 * mib]) {
      expect(
        VideoCacheBudget.limit(quota: quota, free: null, cached: 40 * mib),
        40 * mib,
      );
      expect(VideoCacheBudget.limit(quota: quota, free: null, cached: 0), 0);
    }
  });

  test('the free space of a volume is what the system reports', () async {
    final path = Directory.systemTemp.path;
    final free = volumeFreeBytes(path);
    expect(free, isNotNull);
    final df = await Process.run('df', ['-Pk', path]);
    final fields = (df.stdout as String).trim().split('\n').last;
    final reported =
        int.parse(RegExp(r'\s(\d+)\s+\d+%').firstMatch(fields)![1]!) * 1024;
    // Other programs write meanwhile.
    expect((free! - reported).abs(), lessThan(2 * gib));
    expect(volumeFreeBytes('$path/does-not-exist'), isNull);
  }, skip: Platform.isWindows);

  test('sources start with their own read-ahead', () {
    (int, int) of(SourceKind kind, VideoSourceRoute route) {
      final p = VideoReadAhead.of(kind, route);
      return (p.initial.inSeconds, p.maximum.inSeconds);
    }

    expect(of(SourceKind.local, VideoSourceRoute.local), (0, 0));
    expect(of(SourceKind.smb, VideoSourceRoute.lan), (5, 15));
    expect(of(SourceKind.jellyfin, VideoSourceRoute.lan), (5, 15));
    expect(of(SourceKind.webdav, VideoSourceRoute.lan), (10, 30));
    expect(of(SourceKind.sftp, VideoSourceRoute.lan), (10, 30));
    expect(of(SourceKind.plex, VideoSourceRoute.internet), (15, 60));
    expect(of(SourceKind.smb, VideoSourceRoute.relay), (15, 60));
  });

  test('LAN addresses are told from public ones', () {
    for (final host in [
      '192.168.1.10',
      '10.0.0.2',
      '172.16.0.1',
      '172.31.9.9',
      '127.0.0.1',
      '169.254.1.1',
      'fd00::1',
      'fe80::1',
      'nas',
      'nas.local',
    ]) {
      expect(isLanHost(host), isTrue, reason: host);
    }
    for (final host in [
      '8.8.8.8',
      '172.32.0.1',
      '192.169.0.1',
      '2606:4700::1',
      'example.com',
    ]) {
      expect(isLanHost(host), isFalse, reason: host);
    }
  });

  group('adaptive read-ahead', () {
    AdaptiveReadAhead relay() => AdaptiveReadAhead(
      VideoReadAhead.of(SourceKind.smb, VideoSourceRoute.relay),
    );
    void feed(AdaptiveReadAhead a, double ratio, int times) {
      for (var i = 0; i < times; i++) {
        a.observe(ratio);
      }
    }

    test(
      'grows on a tight connection, bounded, and returns when it recovers',
      () {
        final a = relay();
        feed(a, 1.2, 2);
        expect(a.target.inSeconds, 15, reason: 'not confirmed yet');
        feed(a, 1.2, 1);
        expect(a.target.inSeconds, 30);
        feed(a, 1.2, 60);
        expect(a.target.inSeconds, 120);
        feed(a, 10, 100);
        expect(a.target.inSeconds, 15);
      },
    );

    test('one outlier changes nothing', () {
      final a = relay();
      feed(a, 2, 5);
      a.observe(0.2);
      feed(a, 2, 5);
      expect(a.target.inSeconds, 15);
    });

    test('too little bandwidth does not grow the window', () {
      final a = relay();
      feed(a, 0.5, 100);
      expect(a.target.inSeconds, 15);
      final b = relay();
      feed(b, 1.2, 60);
      feed(b, 0.3, 100);
      expect(b.target.inSeconds, lessThanOrEqualTo(60));
    });

    test('a new route starts over', () {
      final a = relay();
      feed(a, 1.2, 3);
      a.policy = VideoReadAhead.of(SourceKind.smb, VideoSourceRoute.lan);
      expect(a.target.inSeconds, 5);
    });
  });
}
