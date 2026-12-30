import 'dart:io';
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../sources/source_manager.dart';
import '../library/library_service.dart';
import '../../data/analytics/background_reports.dart';
import '../../data/metadata/auto_match_policy.dart';
import 'metadata_background.dart';
import 'metadata_queue_runner.dart';
import '../sync/space_upload_runtime.dart';

/// App-scoped coordinator. Android executes the queue through WorkManager;
/// desktop executes the same queue while the application process is running.
class MetadataRuntime with WidgetsBindingObserver {
  MetadataRuntime(
    this.library,
    this.sources, {
    MetadataScheduler? scheduler,
    MetadataQueueRunner Function()? runnerFactory,
  }) : scheduler =
           scheduler ??
           (Platform.operatingSystem == 'tvos'
               ? TVOSMetadataScheduler()
               : AndroidMetadataScheduler()),
       _runnerFactory =
           runnerFactory ?? (() => MetadataQueueRunner(library, sources));
  final LibraryService library;
  final SourceManager sources;
  final MetadataScheduler scheduler;
  final MetadataQueueRunner Function() _runnerFactory;
  MetadataQueueRunner? _runner;
  SpaceUploadRuntime? _spaceUploads;
  StreamSubscription<void>? _changes, _priority;
  Timer? _debounce, _poll;
  Future<void>? _draining;
  bool _closed = false,
      _refreshing = false,
      _nativeReady = false,
      _started = false,
      _tvosBackground = false,
      _paused = false;
  String? _configuration;
  String? _policyRevision;

  /// Whether background metadata reconciliation and scraping are temporarily
  /// paused (e.g. during active video playback).
  bool get paused => _paused;

  /// Pauses or resumes background metadata work without closing the runtime.
  /// Any in-flight batch is stopped immediately and its lease is released so
  /// queued items resume seamlessly when [paused] returns to false.
  void setPaused(bool paused) {
    if (_closed || _paused == paused) return;
    _paused = paused;
    if (paused) {
      _debounce?.cancel();
      final runner = _runner;
      _runner = null;
      if (runner != null) {
        runner.stop();
        final draining = _draining;
        if (draining != null) {
          unawaited(
            draining.whenComplete(
              () => unawaited(runner.dispose().catchError((Object _) {})),
            ),
          );
        } else {
          unawaited(runner.dispose().catchError((Object _) {}));
        }
      }
    } else if (_started && !library.isClosing) {
      _scheduleRefresh();
    }
  }

  /// Inputs of the last full reconcile. Reconcile is O(library) on the UI
  /// isolate, so the 15s poll and app resume skip it when nothing changed.
  bool _dirty = true;
  String? _reconciled;
  Future<void> start() async {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    _changes = library.changes.listen((_) {
      if (_closed || library.isClosing) return;
      final policyRev = AutoMatchPolicy.revisionOf(library.metadata);
      if (_policyRevision != null && policyRev != _policyRevision) {
        _policyRevision = policyRev;
        // Policy changed (e.g. user turned off global/server/file-source
        // auto-match): stop any in-flight batch immediately so no further
        // requests or writes happen, then reconcile the queue.
        _runner?.stop();
        _scheduleRefresh(immediate: true);
        return;
      }
      // Task completion and playback updates are not scan input changes.
      _dirty = library.db
          .select('SELECT 1 FROM metadata_dirty LIMIT 1')
          .isNotEmpty;
      _scheduleRefresh();
    });
    // Boosts are picked up by the running batch's next claim; this only wakes
    // an idle runtime so a boosted item does not wait for the 15s poll.
    _priority = library.priorityRequests.listen((_) => _scheduleRefresh());
    _poll = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _scheduleRefresh(),
    );
    try {
      await scheduler.initialize();
      _nativeReady = scheduler.native;
      if (_nativeReady && Platform.isAndroid && !_closed) {
        _spaceUploads = SpaceUploadRuntime(
          library.configuration,
          library.changes,
        );
        await _spaceUploads!.start();
      }
    } catch (_) {
      _nativeReady = false;
    }
    if (!_closed) await refresh();
  }

  void _scheduleRefresh({bool immediate = false}) {
    if (_closed || library.isClosing || _paused) return;
    // The running batch emits a change per item; a full reconcile after each
    // one is O(library) on the UI isolate. The batch end schedules one instead.
    if (!immediate && _draining != null) return;
    _debounce?.cancel();
    _debounce = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 200),
      () => unawaited(refresh()),
    );
  }

  Future<void> refresh() async {
    if (_closed ||
        library.isClosing ||
        _refreshing ||
        _tvosBackground ||
        _paused) {
      return;
    }
    _refreshing = true;
    try {
      BackgroundReports.send(library.configuration);
      await sources.reload();
      if (_closed || library.isClosing || _paused) return;
      final policyRev = AutoMatchPolicy.revisionOf(library.metadata);
      _policyRevision = policyRev;
      final config =
          '${library.metadata.setting('language')}:${library.metadata.setting('tmdbRevision')}:$policyRev';
      if (_configuration != config) {
        final old = _runner;
        final prevConfig = _configuration;
        _runner = _runnerFactory();
        if (prevConfig != null &&
            AutoMatchPolicy.globalEnabled(library.metadata) &&
            prevConfig.split(':').take(2).join(':') !=
                config.split(':').take(2).join(':')) {
          await _runner!.retryBlocked();
        }
        _configuration = config;
        await old?.dispose();
        if (_closed || library.isClosing || _paused) return;
      }
      _runner ??= _runnerFactory();
      final inputs = [
        config,
        for (final c in sources.configs) '${c.id}:${c.revision}:${c.enabled}',
      ].join('|');
      if (_dirty || _reconciled != inputs) {
        // Cleared first: a change during the reconcile marks it dirty again.
        _dirty = false;
        try {
          await _runner!.reconcile(full: _reconciled != inputs);
          _reconciled = inputs;
        } catch (_) {
          _dirty = true;
          rethrow;
        }
      }
      if (_closed || library.isClosing || _paused) return;
      final runner = _runner;
      if (runner == null) return;
      if (_nativeReady && Platform.operatingSystem != 'tvos') {
        final queue = runner.queue;
        if (queue.pending()) {
          await scheduler.schedule(collect: queue.pending(allowOnline: false));
        }
      } else if (runner.queue.ready() && _draining == null) {
        _draining = runner.runBatch().whenComplete(() {
          _draining = null;
          _scheduleRefresh();
        });
        unawaited(_draining!.catchError((Object _) {}));
      }
    } catch (_) {
      // Queue contents are durable; a source/configuration error must not tear
      // down playback. A later resume, library event or periodic check retries.
    } finally {
      _refreshing = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.operatingSystem == 'tvos') {
      _tvosBackground = state != AppLifecycleState.resumed;
      if (state == AppLifecycleState.paused) {
        _runner?.stop();
        if (_nativeReady && (_runner?.queue.pending() ?? false)) {
          unawaited(scheduler.schedule().catchError((Object _) {}));
        }
      }
    }
    if (state == AppLifecycleState.resumed && !_closed && !library.isClosing) {
      library.checkExternalChanges();
      unawaited(refresh());
    }
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _debounce?.cancel();
    _poll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    await _spaceUploads?.dispose();
    await _changes?.cancel();
    await _priority?.cancel();
    await _runner?.dispose();
  }
}
