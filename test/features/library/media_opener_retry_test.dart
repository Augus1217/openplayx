import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/library/media_models.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/presentation/library/media_opener.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../../support/fake_sources.dart';

class _Failing extends Sources {
  _Failing(this.kind, {this.remote});
  final SourceKind kind;
  final SourceRemote? remote;
  PluginException error = const PluginException(
    'networkUnavailable',
    'The line broke',
  );
  int attempts = 0;
  @override
  List<SourceConfig> get configs => [
    SourceConfig(
      id: 's',
      kind: kind,
      name: 'S',
      address: 'https://s.test/b',
      remote: remote,
    ),
  ];
  @override
  List<SourceConfig> get visibleConfigs => configs;
  @override
  Future<PlayableStream> resolve(ResourceRef resource) async {
    if (++attempts == 1) throw error;
    return PlayableStream(Uri.parse('http://127.0.0.1/a'));
  }
}

class _Host extends StatefulWidget {
  const _Host(this.sources, this.library, this.artwork, this.played);
  final SourceManager sources;
  final LibraryService library;
  final ArtworkService artwork;
  final ValueChanged<SourceSelection> played;
  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> with MediaOpener<_Host> {
  @override
  SourceManager get openerSources => widget.sources;
  @override
  LibraryService? get openerService => widget.library;
  @override
  ArtworkService get openerArtwork => widget.artwork;
  @override
  ValueChanged<SourceSelection>? get openerPlay => widget.played;
  @override
  Widget build(BuildContext context) => TextButton(
    onPressed: () => playResource(
      context,
      const MediaVersion(id: 'v', ref: ResourceRef('s', '/b/a.mkv'), name: 'a'),
    ),
    child: const Text('Play'),
  );
}

void main() {
  Future<List<SourceSelection>> play(
    WidgetTester tester,
    _Failing sources,
  ) async {
    final library = LibraryService(sqlite3.openInMemory());
    final artwork = ArtworkService(sources);
    addTearDown(library.close);
    addTearDown(artwork.dispose);
    final played = <SourceSelection>[];
    await tester.pumpWidget(
      TestApp(
        home: Scaffold(body: _Host(sources, library, artwork, played.add)),
      ),
    );
    await tester.tap(find.text('Play'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    // The measurement of the start gives up after 30 seconds.
    await tester.pump(const Duration(seconds: 31));
    return played;
  }

  for (final kind in [
    SourceKind.s3,
    SourceKind.onedrive,
    SourceKind.dropbox,
    SourceKind.googledrive,
    SourceKind.webdav,
  ]) {
    testWidgets('${kind.name}: a short network failure is retried', (
      tester,
    ) async {
      final sources = _Failing(kind);
      expect(await play(tester, sources), hasLength(1));
      expect(sources.attempts, 2);
    });
  }

  testWidgets('a source behind a Relay is left to the viewer', (tester) async {
    final sources = _Failing(
      SourceKind.webdav,
      remote: const SourceRemote(proxy: 'dav'),
    );
    expect(await play(tester, sources), isEmpty);
    expect(sources.attempts, 1);
    expect(find.text('The line broke'), findsOneWidget);
  });

  testWidgets('a refusal is not retried and says why', (tester) async {
    final sources = _Failing(SourceKind.s3)
      ..error = const PluginException('permissionDenied', 'No access');
    expect(await play(tester, sources), isEmpty);
    expect(sources.attempts, 1);
    expect(find.text('No access'), findsOneWidget);
  });
}
