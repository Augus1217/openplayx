import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:sqlite3/sqlite3.dart';

class _ScanSources extends SourceManager {
  _ScanSources(SourceConfigurationService configuration)
    : super(configuration: configuration);

  @override
  List<SourceConfig> get configs => const [
    SourceConfig(
      id: 'smb',
      kind: SourceKind.smb,
      name: 'SMB',
      address: 'smb://nas.test/share',
    ),
    SourceConfig(
      id: 'webdav',
      kind: SourceKind.webdav,
      name: 'WebDAV',
      address: 'https://nas.test/share',
    ),
  ];

  @override
  Future<void> load() async {}

  @override
  Future<void> reload() async {}

  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) async =>
      BrowseResult([
        for (final name in [
          'Movie.iso',
          'Concert.ISO',
          '.Hidden.ISO',
          'Film.mkv',
        ])
          SourceEntry(ResourceRef(id, '/share/$name'), name, isFolder: false),
      ]);
}

void main() {
  test('parses mixed separators and leading dots', () {
    expect(parseScanExtensions('mp4, .MKV；*.avi  mp4'), ['mp4', 'mkv', 'avi']);
  });
  test('matches by case-insensitive suffix; empty keeps everything', () {
    expect(matchesScanExtension('a.MKV', ['mkv']), isTrue);
    expect(matchesScanExtension('a.srt', ['mkv']), isFalse);
    expect(matchesScanExtension('noext', ['mkv']), isFalse);
    expect(matchesScanExtension('a.srt', const []), isTrue);
  });
  test('always drops dot-prefixed hidden files', () {
    expect(matchesScanExtension('._movie.mp4', ['mp4']), isFalse);
    expect(matchesScanExtension('.DS_Store', const []), isFalse);
    expect(matchesScanExtension('.hidden.mkv', const []), isFalse);
  });
  test('default presets: unique, lower case, includes iso, no playlists', () {
    expect(defaultScanExtensions.toSet().length, defaultScanExtensions.length);
    for (final e in defaultScanExtensions) {
      expect(e, e.toLowerCase());
    }
    expect(defaultScanExtensions, contains('iso'));
    for (final e in ['pls', 'asx', 'm3u', 'cue', 'strm', 'img']) {
      expect(defaultScanExtensions, isNot(contains(e)));
    }
    expect(matchesScanExtension('Concert.DSF', defaultScanExtensions), isTrue);
    expect(matchesScanExtension('show.wtv', defaultScanExtensions), isTrue);
    expect(matchesScanExtension('Show.DVR-MS', defaultScanExtensions), isTrue);
    expect(matchesScanExtension('song.mp+', defaultScanExtensions), isTrue);
    for (final suffix in ['266', 'h266', 'vvc', 'H266', 'VVC']) {
      expect(
        matchesScanExtension('movie.$suffix', defaultScanExtensions),
        isTrue,
      );
    }
  });
  test('every default can be saved, with room for custom suffixes', () {
    expect(defaultScanExtensions.every(isValidScanExtension), isTrue);
    expect(defaultScanExtensions.length, lessThan(maxScanExtensions - 50));
    for (final e in ['', '-a', 'a_b', 'a/b', 'A', 'a' * 17]) {
      expect(isValidScanExtension(e), isFalse, reason: e);
    }
  });

  test('library scans include ISO by default across file sources', () async {
    final library = LibraryService(sqlite3.openInMemory(), startSync: false);
    final sources = _ScanSources(
      SourceConfigurationService(library.configuration),
    );
    addTearDown(library.close);
    addTearDown(sources.dispose);

    final smb = library.addFileSource('smb');
    final webdav = library.addFileSource('webdav');
    Iterable<Object?> titles(String source) =>
        library.query(source: source).map((row) => row['title']);

    await library.scan(smb, sources);
    await library.scan(webdav, sources);
    expect(
      titles('smb'),
      unorderedEquals(['Movie.iso', 'Concert.ISO', 'Film.mkv']),
    );
    expect(
      titles('webdav'),
      unorderedEquals(['Movie.iso', 'Concert.ISO', 'Film.mkv']),
    );

    // An explicit custom filter without iso excludes ISO on every source.
    await sources.setScanExtensions(['mkv']);
    await library.scan(smb, sources);
    await library.scan(webdav, sources);
    expect(titles('smb'), ['Film.mkv']);
    expect(titles('webdav'), ['Film.mkv']);
    expect(sources.customScanExtensions, ['mkv']);

    await sources.setScanExtensions([]);
    expect(sources.scanExtensionsFor('smb'), isEmpty);
    expect(sources.scanExtensionsFor('webdav'), isEmpty);

    await sources.restoreScanExtensions();
    expect(sources.customScanExtensions, isNull);
    expect(sources.scanExtensionsFor('smb'), contains('iso'));
    expect(sources.scanExtensionsFor('webdav'), contains('iso'));
  });
}
