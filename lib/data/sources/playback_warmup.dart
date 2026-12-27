import 'dart:async';

import '../../core/diagnostics/playback_startup.dart';

/// Prepares one spare playback connection at a time, in the background.
///
/// A new Relay session takes several seconds: the node must fetch and confirm
/// it. A playback that starts meanwhile therefore waits for the connection
/// being prepared ([join]) instead of starting the same work from zero.
class PlaybackWarmup {
  Future<void>? _running;
  bool _joined = false;

  /// Runs [prepare] unless one is already running. It is never part of the
  /// playback that happened to start it, so its steps are not measured there.
  Future<void> run(Future<void> Function() prepare) => _running ??=
      runZoned(
        prepare,
        zoneValues: {PlaybackStartup.zoneKey: null},
      ).whenComplete(() {
        _running = null;
        _joined = false;
      });

  /// Waits for the connection being prepared; false when there is none, it
  /// failed, or another playback already waits for it (it serves only one).
  /// No own time limit: the same steps begun now would end later.
  Future<bool> join() async {
    final running = _running;
    if (running == null || _joined) return false;
    _joined = true;
    try {
      await running;
      return true;
    } catch (_) {
      return false;
    }
  }
}
