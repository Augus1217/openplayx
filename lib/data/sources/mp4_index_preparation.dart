import 'dart:async';
import 'dart:io';

import '../../core/capabilities/source_capability.dart';
import 'cached_video_reader.dart';
import 'mp4_index_cache.dart';
import 'video_cache_pool.dart';

/// Whether [name] is a format with an index that playback needs first and
/// that often lies at the end of the file.
bool hasMp4Index(String name) =>
    const ['.mp4', '.m4v', '.mov'].any(name.toLowerCase().endsWith);

/// Puts the index of an MP4 on disk ahead of playback, which then finds it in
/// the same [cacheFile]. For every source with positioned reads: [open] opens
/// the file at the source. Cancelling closes the read under way. Best effort;
/// failures never matter to playback.
Future<void> prepareMp4Index({
  required VideoCacheFile cacheFile,
  required Future<RandomAccessFile> Function() open,
  required PlaybackPreparationCancellation cancellation,
}) async {
  if (cancellation.cancelled) return;
  RandomAccessFile? source;
  void closeSource() {
    final opened = source;
    source = null;
    if (opened != null) unawaited(opened.close().catchError((Object _) {}));
  }

  final unlisten = cancellation.listen(closeSource);
  try {
    // Only finds and reads the index: the bytes stay in [cacheFile], so the
    // snapshot in memory is dropped with this instance.
    await Mp4IndexCache().prepare(
      scope: cacheFile,
      path: '',
      length: cacheFile.length,
      version: (cacheFile.length, 0, 0),
      open: () async => CachedVideoReader(
        cacheFile,
        open: () async {
          final opened = source = await open();
          if (cancellation.cancelled) closeSource();
          return opened;
        },
      ),
      unchanged: () async => true,
      wanted: () => !cancellation.cancelled,
    );
  } catch (_) {
    // Speculative.
  } finally {
    unlisten();
    closeSource();
  }
}
