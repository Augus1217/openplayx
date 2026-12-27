import 'dart:async';
import 'dart:ui' show FlutterView;


import 'analytics_service.dart';

/// Reports each full-screen change of a desktop player. Leaving again within
/// seconds, over and over, is how a wrongly drawn full screen shows: Flutter
/// itself is told the right size then.
class FullscreenAnalytics {
  FullscreenAnalytics({
    required this.playbackId,
    Future<void> Function(String, Map<String, Object>)? emit,
    Duration Function()? clock,
  }) : _emit = emit ?? AnalyticsService.instance.capture {
    final watch = Stopwatch()..start();
    _clock = clock ?? (() => watch.elapsed);
  }

  final String? Function() playbackId;
  final Future<void> Function(String, Map<String, Object>) _emit;
  late final Duration Function() _clock;

  /// Windows and views settle a moment after the change.
  static const _settle = Duration(seconds: 1);
  bool _fullscreen = false;
  Duration? _since;
  Timer? _timer;
  Map<String, Object>? _pending;
  FlutterView? _view;

  /// The window ended up in [value] after [requested] was asked for.
  void changed(bool value, {bool? requested, required FlutterView view}) {
    final failed = requested != null && requested != value;
    // The window also announces what the player asked for.
    if (value == _fullscreen && !failed) return;
    _send();
    final now = _clock();
    _pending = {
      'playback_id': ?playbackId(),
      'fullscreen': requested ?? value,
      'status': failed ? 'failed' : 'success',
      if (_since case final since?) 'duration_ms': (now - since).inMilliseconds,
    };
    if (!failed) {
      _fullscreen = value;
      _since = now;
    }
    _view = view;
    _timer = Timer(_settle, _send);
  }

  void _send() {
    _timer?.cancel();
    _timer = null;
    final report = _pending, view = _view;
    _pending = null;
    if (report == null || view == null) return;
    final display = view.display.size, size = view.physicalSize;
    unawaited(
      _emit('player_fullscreen_changed', {
        ...report,
        if (!display.isEmpty)
          'viewport_display_percent':
              (size.width * size.height / (display.width * display.height) * 100)
                  .round(),
      }),
    );
  }

  void dispose() => _send();
}
