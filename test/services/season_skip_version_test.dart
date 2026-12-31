import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/media_processing/media_processing_service.dart';
import 'package:openplayx/capabilities/media_processing/season_skip_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a replaced file of a local folder loses its old segments', () async {
    final dir = Directory.systemTemp.createTempSync('opx_skip_version_');
    final folder = Directory('${dir.path}/shows')..createSync();
    final file = File('${folder.path}/episode.mkv')..writeAsBytesSync([1]);
    final sources = SourceManager(
      configuration: SourceConfigurationService(sqlite3.openInMemory()),
    );
    await sources.load();
    await sources.save(
      SourceConfig(
        id: 'folder',
        kind: SourceKind.local,
        name: 'Shows',
        address: folder.path,
      ),
      '',
    );
    final db = sqlite3.openInMemory();
    final media = MediaProcessingService(
      db: db,
      sources: sources,
      root: Future.value(dir),
    );
    final store = SeasonSkipService.of(media);
    final ref = ResourceRef('folder', file.path);
    try {
      await store.save(ref, [const SkipSegment('intro', 0, 20000, .9)]);
      expect(await store.segments(ref), hasLength(1));

      // Saved before versions were kept for folders: still used.
      final saved = Directory('${dir.path}/skip_segments')
          .listSync()
          .whereType<File>()
          .singleWhere((f) => f.path.endsWith('.json'));
      final json = jsonDecode(saved.readAsStringSync()) as Map<String, dynamic>;
      expect(json['source_version'], startsWith('1:'));
      final before = saved.readAsStringSync();
      saved.writeAsStringSync(jsonEncode({...json, 'source_version': null}));
      expect(await store.segments(ref), hasLength(1));
      saved.writeAsStringSync(before);

      file.writeAsBytesSync([1, 2]);
      expect(await store.segments(ref), isEmpty);
    } finally {
      media.dispose();
      await sources.dispose();
      db.close();
      dir.deleteSync(recursive: true);
    }
  });
}
