import 'dart:convert';
import 'dart:io';

import '../../../capabilities/library/library_service.dart';
import '../../../capabilities/sources/source_manager.dart';
import '../../../data/sources/source_config.dart';
import '../../../data/storage/app_directories.dart';

/// Installs the runner's synthetic media in the temporary snapshot profile.
///
/// `episodes` and `movies` set how many to install (2 and 1 without them).
/// `episode.mkv` replaces the clip of the episodes, and `clip.mp4` adds a
/// video that no title is known for.
Future<void> prepareSnapshotMedia(
  LibraryService library,
  SourceManager sources,
  Map<String, String> fixture, {
  Directory? rootDirectory,
  Duration waitTimeout = const Duration(seconds: 45),
}) async {
  final root = Directory(
    '${(rootDirectory ?? await appSupportDirectory()).path}/snapshot-media',
  );
  final movie = Directory('${root.path}/Sample Film (2025)');
  final series = Directory('${root.path}/Sample Series (2025)');
  final season = Directory('${series.path}/Season 01');
  await movie.create(recursive: true);
  await season.create(recursive: true);

  final video = base64Decode(fixture['sample.mp4']!);
  final moviePoster = base64Decode(fixture['movie.jpg']!);
  final seriesPoster = base64Decode(fixture['series.jpg']!);
  final episodeVideo = switch (fixture['episode.mkv']) {
    final String clip => base64Decode(clip),
    null => video,
  };
  final episodeType = fixture.containsKey('episode.mkv') ? 'mkv' : 'mp4';
  final episodes = int.parse(fixture['episodes'] ?? '2');
  final movies = int.parse(fixture['movies'] ?? '1');
  for (var i = 2; i <= movies; i++) {
    final folder = Directory('${root.path}/Sample Film $i (2025)');
    await folder.create();
    await File('${folder.path}/Sample Film $i (2025).mp4').writeAsBytes(video);
    await File('${folder.path}/poster.jpg').writeAsBytes(moviePoster);
    await File('${folder.path}/movie.nfo').writeAsString(
      '<movie><title>Sample Film $i</title><year>2025</year></movie>',
    );
  }
  if (fixture['clip.mp4'] case final clip?) {
    await File('${root.path}/VID_20250101_120000.mp4')
        .writeAsBytes(base64Decode(clip));
  }
  await Future.wait([
    File('${movie.path}/Sample Film (2025).mp4').writeAsBytes(video),
    File('${movie.path}/poster.jpg').writeAsBytes(moviePoster),
    File('${movie.path}/movie.nfo').writeAsString('''
<movie>
  <title>Sample Film</title>
  <year>2025</year>
  <plot>A short test clip for the OpenPlayX screenshot library.</plot>
</movie>
'''),
    File('${series.path}/poster.jpg').writeAsBytes(seriesPoster),
    File('${series.path}/tvshow.nfo').writeAsString('''
<tvshow>
  <title>Sample Series</title>
  <year>2025</year>
  <plot>A sample series for testing the episode list and player.</plot>
</tvshow>
'''),
    for (var i = 1; i <= episodes; i++) ...[
      File('${season.path}/${_episode(i)}.$episodeType')
          .writeAsBytes(episodeVideo),
      File('${season.path}/${_episode(i)}.nfo').writeAsString('''
<episodedetails>
  <title>${switch (i) {
        1 => 'First Episode',
        2 => 'Second Episode',
        _ => 'Episode $i',
      }}</title>
  <showtitle>Sample Series</showtitle>
  <season>1</season>
  <episode>$i</episode>
</episodedetails>
'''),
    ],
  ]);

  const sourceId = 'snapshot-media';
  await sources.save(
    SourceConfig(
      id: sourceId,
      name: 'Sample Media',
      kind: SourceKind.local,
      address: root.path,
    ),
    '',
  );
  final binding = await library.addToHomeAsync(sourceId);
  await library.scan(binding, sources);

  // The existing metadata runtime classifies the movie and series from NFO.
  // Wait for both to appear before opening the home page (Android emulators
  // with seeded sources can take longer than 20s to finish NFO classification).
  final deadline = DateTime.now().add(waitTimeout);
  while (DateTime.now().isBefore(deadline)) {
    if (library.query(contentType: 'movie', limit: 1).isNotEmpty &&
        library.query(contentType: 'series', limit: 1).isNotEmpty) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  throw StateError(
    'sample movie and series did not both appear in the library',
  );
}

String _episode(int number) => 'Sample Series S01E${'$number'.padLeft(2, '0')}';
