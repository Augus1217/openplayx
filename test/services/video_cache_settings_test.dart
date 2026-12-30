import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/video_cache_pool.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a limit chosen before the automatic one existed is kept', () async {
    final config = SourceConfigurationService(sqlite3.openInMemory())
      ..saveVideoCacheQuotaMb(512);
    final pool = VideoCachePool(
      directory: () async => throw StateError('No filesystem'),
    );
    final sources = SourceManager(configuration: config, videoCache: pool);
    await sources.load();
    expect(sources.videoCacheQuotaMb, 512);
    await sources.dispose();
    config.close();
    await pool.close();
  });
  test('the automatic default and device quota persist with cached contents across restart', () async {
    final root = await Directory.systemTemp.createTemp('opx-cache-setting-');
    var config = SourceConfigurationService(
      sqlite3.open('${root.path}/config.sqlite3'),
    );
    var pool = VideoCachePool(
      directory: () async => Directory('${root.path}/cache'),
    );
    var sources = SourceManager(configuration: config, videoCache: pool);
    try {
      await sources.load();
      expect(sources.videoCacheQuotaMb, SourceManager.videoCacheAutoMb);
      expect(config.videoCacheQuotaMb(), isNull);
      await sources.setVideoCacheQuotaMb(128);
      expect(config.videoCacheQuotaMb(), 128);
      final f = await pool.file(
        scope: 'account/source',
        path: 'film.mp4',
        version: [1],
        length: 4,
      );
      await f.write(0, [1, 2, 3, 4]);
      await expectLater(sources.setVideoCacheQuotaMb(17), throwsArgumentError);
      await sources.dispose();
      config.close();
      await pool.close();
      config = SourceConfigurationService(
        sqlite3.open('${root.path}/config.sqlite3'),
      );
      pool = VideoCachePool(
        directory: () async => Directory('${root.path}/cache'),
      );
      sources = SourceManager(configuration: config, videoCache: pool);
      await sources.load();
      expect(sources.videoCacheQuotaMb, 128);
      expect((await pool.stats()).limitBytes, 128 * 1024 * 1024);
      final reused = await pool.file(
        scope: 'account/source',
        path: 'film.mp4',
        version: [1],
        length: 4,
      );
      expect(await reused.read(0, 4), [1, 2, 3, 4]);
      await sources.clearVideoCache();
      expect((await pool.stats()).bytes, 0);
      await sources.setVideoCacheQuotaMb(SourceManager.videoCacheAutoMb);
      expect(sources.videoCacheQuotaMb, SourceManager.videoCacheAutoMb);
      await sources.setVideoCacheQuotaMb(0);
      expect(sources.videoCacheQuotaMb, 0);
      expect(pool.enabled, isFalse);
    } finally {
      await sources.dispose();
      config.close();
      await pool.close();
      await root.delete(recursive: true);
    }
  });
}
