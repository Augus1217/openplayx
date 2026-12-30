import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:openplayx/capabilities/artwork/artwork_service.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/metadata/metadata_background.dart';
import 'package:openplayx/capabilities/metadata/metadata_queue_runner.dart';
import 'package:openplayx/capabilities/metadata/metadata_runtime.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/configuration/configuration_database.dart';
import 'package:openplayx/data/library/library_database.dart';
import 'package:openplayx/data/metadata/auto_match_policy.dart';
import 'package:openplayx/data/metadata/metadata_queue.dart';
import 'package:openplayx/data/metadata/metadata_reconciler.dart';
import '../support/library_test_helpers.dart';
import 'metadata_page_test.dart' show OfflineSources;

class _StubProvider implements Plugin, MetadataCapability {
  _StubProvider({this.onLookup});
  Future<MetadataResult> Function(MetadataRequest request)? onLookup;
  int calls = 0;

  @override
  PluginManifest get manifest =>
      const PluginManifest('metadata.stub', 'Stub', browseExperience: 'none');

  @override
  Set<MetadataAction> get actions => MetadataAction.values.toSet();

  @override
  Future<MetadataResult> lookup(
    MetadataRequest request,
    CallContext context,
  ) async {
    calls++;
    if (onLookup != null) return onLookup!(request);
    final isDetails = request.action == MetadataAction.details;
    return MetadataResult([
      MetadataRecord(
        ref: const MetadataRef('tmdb', MediaKind.movie, '42'),
        fields: {
          'title': isDetails ? 'Matched Title' : (request.query ?? 'Matched Title'),
          'year': request.year ?? 2020,
        },
      ),
    ]);
  }

  @override
  Future<void> dispose() async {}
}

class _NoopScheduler implements MetadataScheduler {
  @override
  bool get native => false;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> schedule({bool collect = true, bool online = true}) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;
  late LibraryService library;
  late SourceManager sources;
  late ArtworkService artwork;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('opx-automatch-');
    final db = sqlite3.openInMemory();
    final cfg = sqlite3.openInMemory();
    library = LibraryService(db, configuration: cfg, startSync: false);
    sources = OfflineSources();
    artwork = ArtworkService(sources, directory: tempDir);
  });

  tearDown(() async {
    artwork.dispose();
    await sources.dispose();
    library.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  String addMedia({
    required String sourceId,
    required String fileSourceId,
    required String itemPath,
    required String name,
  }) {
    final media = library.register(
      SourceEntry(ResourceRef(sourceId, itemPath), name, isFolder: false),
    );
    addToLibrary(library, media, fileSource: fileSourceId);
    library.db.execute(
      'INSERT OR IGNORE INTO metadata_dirty(media_id) VALUES (?)',
      [media],
    );
    return media;
  }

  test('Global AND Server AND FileSource hierarchy preserves local preferences', () async {
    final fsA1 = library.addFileSource('srv-a', root: '/movies', name: 'Movies');
    final fsA2 = library.addFileSource('srv-a', root: '/torrents', name: 'Torrents');
    final fsB1 = library.addFileSource('srv-b', root: '/shows', name: 'Shows');

    // Defaults are all enabled (old data migration).
    expect(library.autoMatchGlobalEnabled, isTrue);
    expect(library.autoMatchEffectiveForSource('srv-a'), isTrue);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA1), isTrue);

    // Disable only fsA2 (Torrents) on srv-a: fsA1 and srv-b stay enabled.
    await library.setAutoMatchFileSource(fsA2, false);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA2), isFalse);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA1), isTrue);
    expect(library.autoMatchEffectiveForFileSource('srv-b', fsB1), isTrue);

    // Disable srv-a: both fsA1 and fsA2 become effectively off, srv-b stays on.
    await library.setAutoMatchSource('srv-a', false);
    expect(library.autoMatchEffectiveForSource('srv-a'), isFalse);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA1), isFalse);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA2), isFalse);
    expect(library.autoMatchEffectiveForFileSource('srv-b', fsB1), isTrue);

    // Disable global: everything effectively off, but local prefs preserved.
    await library.setAutoMatchGlobal(false);
    expect(library.autoMatchEffectiveForSource('srv-b'), isFalse);
    expect(library.autoMatchSourceEnabled('srv-a'), isFalse);
    expect(library.autoMatchSourceEnabled('srv-b'), isTrue);
    expect(library.autoMatchFileSourceEnabled(fsA1), isTrue);
    expect(library.autoMatchFileSourceEnabled(fsA2), isFalse);

    // Re-enable global: srv-b resumes, srv-a stays off, fsA2 stays off.
    await library.setAutoMatchGlobal(true);
    expect(library.autoMatchEffectiveForSource('srv-b'), isTrue);
    expect(library.autoMatchEffectiveForSource('srv-a'), isFalse);
    await library.setAutoMatchSource('srv-a', true);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA1), isTrue);
    expect(library.autoMatchEffectiveForFileSource('srv-a', fsA2), isFalse);
  });

  test('disabling policy cancels queued items without deleting completed metadata and re-enabling resumes only allowed scope', () async {
    final fs1 = library.addFileSource('srv-1', root: '/a', name: 'A');
    final fs2 = library.addFileSource('srv-1', root: '/b', name: 'B');
    final m1 = addMedia(
      sourceId: 'srv-1',
      fileSourceId: fs1,
      itemPath: '/a/Movie One (2020).mkv',
      name: 'Movie One (2020).mkv',
    );
    final m2 = addMedia(
      sourceId: 'srv-1',
      fileSourceId: fs2,
      itemPath: '/b/Movie Two (2020).mkv',
      name: 'Movie Two (2020).mkv',
    );

    final provider = _StubProvider();
    final registry = MetadataRegistry()..register('tmdb', provider);
    final runner = MetadataQueueRunner(
      library,
      sources,
      registry: registry,
      artwork: artwork,
    );
    addTearDown(runner.dispose);

    // Reconcile both -> queued.
    await runner.reconcile(full: true);
    expect(runner.queue.item(m1)!['state'], 'queued');
    expect(runner.queue.item(m2)!['state'], 'queued');

    // Run 1 item so m1 completes.
    await runner.runBatch(maxItems: 1);
    expect(runner.queue.item(m1)!['state'], 'completed');
    expect(library.metadata.fields(m1)['title'], 'Matched Title');

    // Disable global: queued m2 is cancelled immediately; completed m1 is kept.
    await library.setAutoMatchGlobal(false);
    expect(runner.queue.item(m2)!['state'], 'cancelled');
    expect(runner.queue.item(m1)!['state'], 'completed');
    expect(library.metadata.fields(m1)['title'], 'Matched Title');

    final callsBefore = provider.calls;
    await runner.reconcile(full: true);
    await runner.runBatch();
    expect(provider.calls, callsBefore, reason: 'no automatic lookup when global is off');

    // Disable fs2 locally, then turn global back on: m2 must stay cancelled.
    await library.setAutoMatchFileSource(fs2, false);
    await library.setAutoMatchGlobal(true);
    await runner.reconcile(full: true);
    expect(runner.queue.item(m2)!['state'], 'cancelled');

    // Re-enable fs2: m2 resumes and completes.
    await library.setAutoMatchFileSource(fs2, true);
    await runner.reconcile(full: true);
    expect(runner.queue.item(m2)!['state'], 'queued');
    await runner.runBatch();
    expect(runner.queue.item(m2)!['state'], 'completed');
  });

  test('in-flight match result is rejected before commit if policy is turned off mid-request', () async {
    final fs = library.addFileSource('srv-1', root: '/a', name: 'A');
    final m = addMedia(
      sourceId: 'srv-1',
      fileSourceId: fs,
      itemPath: '/a/Midflight (2020).mkv',
      name: 'Midflight (2020).mkv',
    );
    final started = Completer<void>();
    final gate = Completer<void>();
    final provider = _StubProvider(
      onLookup: (request) async {
        if (!started.isCompleted) started.complete();
        await gate.future;
        return MetadataResult([
          MetadataRecord(
            ref: const MetadataRef('tmdb', MediaKind.movie, '99'),
            fields: {'title': 'Should Not Commit', 'year': 2020},
          ),
        ]);
      },
    );
    final registry = MetadataRegistry()..register('tmdb', provider);
    final runner = MetadataQueueRunner(
      library,
      sources,
      registry: registry,
      artwork: artwork,
    );
    addTearDown(runner.dispose);

    await runner.reconcile(full: true);
    final batchFuture = runner.runBatch();
    await started.future;

    // Flip global off while TMDB lookup is in flight.
    await library.setAutoMatchGlobal(false);
    gate.complete();
    await batchFuture;

    expect(library.metadata.fields(m)['title'], isNot('Should Not Commit'));
    expect(library.metadata.association(m), isNull);
  });

  test('P0-04: 2,669 private videos deduplicate, unmatched never loops, transient errors back off, and file change or manual retry re-queues', () async {
    final fs = library.addFileSource('dlna-1', root: '/personal', name: 'Personal');
    var now = DateTime.utc(2026, 12, 31, 10, 0, 0);
    final queue = MetadataQueue(library.db, clock: () => now);

    // Import 2,669 private videos in a single transaction.
    final ids = <String>[];
    library.transaction(() {
      for (var i = 0; i < 2669; i++) {
        final id = addMedia(
          sourceId: 'dlna-1',
          fileSourceId: fs,
          itemPath: '/personal/VID_${i.toString().padLeft(4, '0')}.flv',
          name: 'VID_${i.toString().padLeft(4, '0')}.flv',
        );
        ids.add(id);
      }
    });

    final added1 = await MetadataReconciler.run(
      library.db,
      library.configuration,
      const {'dlna-1': 1},
      'test-rule-v1',
      full: true,
    );
    expect(added1, 2669);
    expect(queue.counts['queued'], 2669);

    // Re-reconciling unchanged files adds 0 duplicates.
    final added2 = await MetadataReconciler.run(
      library.db,
      library.configuration,
      const {'dlna-1': 1},
      'test-rule-v1',
      full: true,
    );
    expect(added2, 0);

    // Mark 2,668 as unmatched, and 1 as transient network failure with backoff.
    library.transaction(() {
      for (var i = 0; i < 2668; i++) {
        final w = queue.claim('worker');
        expect(w, isNotNull);
        queue.finish(w!['media_id'] as String, 'worker', 'unmatched');
      }
      final netItem = queue.claim('worker')!;
      queue.finish(
        netItem['media_id'] as String,
        'worker',
        'queued',
        error: 'networkUnavailable',
        retryable: true,
      );
    });

    // Unmatched items never loop; network item is backed off in the future.
    expect(queue.counts['unmatched'], 2668);
    expect(queue.ready(), isFalse);
    expect(queue.claim('worker'), isNull);

    // Advancing clock past backoff makes the network item ready again.
    now = now.add(const Duration(seconds: 30));
    expect(queue.ready(), isTrue);
    final retriedNet = queue.claim('worker')!;
    expect(retriedNet['attempts'], 1);
    queue.finish(retriedNet['media_id'] as String, 'worker', 'unmatched');
    expect(queue.ready(), isFalse);

    // Manual retry re-queues a specific unmatched item.
    queue.retry(ids.first);
    expect(queue.item(ids.first)!['state'], 'queued');
    expect(queue.ready(), isTrue);

    // Source revision change re-queues changed items.
    final addedOnChange = await MetadataReconciler.run(
      library.db,
      library.configuration,
      const {'dlna-1': 2},
      'test-rule-v1',
      full: true,
    );
    expect(addedOnChange, 2669);
  });

  test('MetadataRuntime immediately stops and cancels when global switch turns off', () async {
    final fs = library.addFileSource('srv-1', root: '/a', name: 'A');
    final m = addMedia(
      sourceId: 'srv-1',
      fileSourceId: fs,
      itemPath: '/a/RuntimeTest (2020).mkv',
      name: 'RuntimeTest (2020).mkv',
    );
    final provider = _StubProvider();
    final runtime = MetadataRuntime(
      library,
      sources,
      scheduler: _NoopScheduler(),
      runnerFactory: () => MetadataQueueRunner(
        library,
        sources,
        registry: MetadataRegistry()..register('tmdb', provider),
        artwork: artwork,
      ),
    );
    addTearDown(runtime.dispose);

    await library.setAutoMatchGlobal(false);
    await runtime.start();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(provider.calls, 0);
    expect(MetadataQueue(library.db).item(m)?['state'], anyOf(isNull, 'cancelled'));

    await library.setAutoMatchGlobal(true);
    for (var i = 0; i < 40; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (library.metadata.fields(m)['title'] == 'Matched Title') break;
    }
    expect(library.metadata.fields(m)['title'], 'Matched Title');
  });
}
