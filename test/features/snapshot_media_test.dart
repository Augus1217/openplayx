import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/metadata/metadata_queue_runner.dart';
import 'package:openplayx/capabilities/metadata/metadata_runtime.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/storage/app_directories.dart';
import 'package:openplayx/presentation/shell/state/snapshot_media.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../support/temp_paths.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('snapshot media is scanned into a file-backed library through its writer', () async {
    final temp = await Directory.systemTemp.createTemp('opx-snapshot-media-');
    final previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = TempPaths(
      await temp.resolveSymbolicLinks(),
    );
    addTearDown(() async {
      PathProviderPlatform.instance = previous;
      await temp.delete(recursive: true);
    });
    final support = await appSupportDirectory();
    const bookmarks = MethodChannel('openplayx/source_access');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      bookmarks,
      (call) async => switch (call.method) {
        'create' => 'snapshot-bookmark',
        'restore' => '${support.path}/snapshot-media',
        'releaseAll' => null,
        _ => throw MissingPluginException(call.method),
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(bookmarks, null));
    final library = await LibraryService.openPaths(
      '${support.path}/library.sqlite3',
      '${support.path}/configuration.sqlite3',
      startSync: false,
      watchExternalChanges: false,
    );
    final sources = SourceManager();
    final runtime = MetadataRuntime(
      library,
      sources,
      runnerFactory: () =>
          MetadataQueueRunner(library, sources, credentials: () async => null),
    );
    addTearDown(() async {
      await runtime.dispose();
      await sources.dispose();
      library.close();
    });
    library.followSources(sources);
    await runtime.start();

    final clip = base64Encode(
      await File('test/fixtures/test_video_short.mp4').readAsBytes(),
    );
    const poster =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg==';
    await prepareSnapshotMedia(library, sources, {
      'sample.mp4': clip,
      'movie.jpg': poster,
      'series.jpg': poster,
      'episode.mkv': clip,
      'clip.mp4': clip,
      'episodes': '12',
      'movies': '3',
    });
    expect(sources.configs.single.id, 'snapshot-media');
    expect(
      library.query(contentType: 'movie').map((movie) => movie['title']),
      containsAll(['Sample Film', 'Sample Film 2', 'Sample Film 3']),
    );
    final media = Directory('${support.path}/snapshot-media');
    final files = media
        .listSync(recursive: true)
        .map((file) => file.path.split(RegExp(r'[/\\]')).last);
    expect(files.where((name) => name.endsWith('.mkv')), hasLength(12));
    expect(files, contains('Sample Series S01E12.mkv'));
    expect(files, contains('Sample Film 3 (2025).mp4'));
    expect(files, contains('VID_20250101_120000.mp4'));
    expect(
      library.query(contentType: 'series').single['title'],
      'Sample Series',
    );
  });
}
