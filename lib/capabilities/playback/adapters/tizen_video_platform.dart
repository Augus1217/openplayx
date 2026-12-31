import 'dart:async';

import 'package:flutter/foundation.dart';
// The platform interface lets the app adjust Samsung's video plugin.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:video_player_tizen/video_player_tizen.dart';

/// Samsung's video plugin, able to seek at every speed.
///
/// The television seeks only at normal speed. This also covers the seeks that
/// VideoPlayerController makes by itself at the end and for a replay.
class TizenVideoPlatform extends VideoPlayerTizen {
  /// Replaces the registered plugin before the first player is created.
  static void install() {
    final registered = VideoPlayerPlatform.instance;
    if (registered is VideoPlayerTizen && registered is! TizenVideoPlatform) {
      VideoPlayerPlatform.instance = TizenVideoPlatform();
    }
  }

  /// The plugin never completes a seek that a newer one overtook, and might
  /// lose the last one: the chosen speed returns after this time regardless.
  @visibleForTesting
  static const seekLimit = Duration(seconds: 10);

  final _speeds = <int, _Speed>{};

  _Speed _of(int id) => _speeds[id] ??= _Speed();

  @override
  Future<void> setPlaybackSpeed(int textureId, double speed) {
    final state = _of(textureId)..chosen = speed;
    // Applied, with its outcome, once the seek is over.
    return state.seeking?.future ?? _apply(textureId, state, speed);
  }

  @override
  Future<void> seekTo(int textureId, Duration position) async {
    final state = _of(textureId);
    final seek = ++state.seeks;
    state.seeking ??= Completer<void>()..future.ignore();
    state.limit?.cancel();
    state.limit = Timer(seekLimit, () => _finish(textureId, state, seek));
    if (state.applied != 1) {
      // Not awaited, so that seeks reach the television in their order. If
      // this fails, the seek reports it.
      _apply(textureId, state, 1).ignore();
    }
    try {
      await super.seekTo(textureId, position);
    } finally {
      _finish(textureId, state, seek);
    }
  }

  /// Returns to the chosen speed after the latest seek.
  void _finish(int id, _Speed state, int seek) {
    final seeking = state.seeking;
    if (seeking == null || seek != state.seeks) return;
    state.limit?.cancel();
    state.seeking = null;
    // Refused in the last seconds of a video, where it plays on at 1x.
    seeking.complete(
      state.applied == state.chosen || !identical(_speeds[id], state)
          ? null
          : _apply(id, state, state.chosen),
    );
  }

  Future<void> _apply(int id, _Speed state, double speed) async {
    state.applied = speed;
    try {
      await super.setPlaybackSpeed(id, speed);
    } catch (_) {
      state.applied = null;
      rethrow;
    }
  }

  @override
  Future<void> dispose(int textureId) {
    final state = _speeds.remove(textureId);
    state?.limit?.cancel();
    state?.seeking?.complete();
    state?.seeking = null;
    return super.dispose(textureId);
  }
}

class _Speed {
  /// Chosen by the viewer, and last sent to the television; null when that
  /// failed.
  double chosen = 1;
  double? applied = 1;

  /// Pending while a seek is under way.
  Completer<void>? seeking;
  int seeks = 0;
  Timer? limit;
}
