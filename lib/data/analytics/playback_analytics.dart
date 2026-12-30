import 'dart:async';

import 'package:openplayx_playback/playback.dart';

import '../../core/diagnostics/playback_startup.dart';
import 'failure_reason.dart';

/// Measures wall time in each playback state, excluding paused time and seeks.
/// Does not retain media names, URLs, paths or resource identities.
class PlaybackAnalytics {
  PlaybackAnalytics({
    required this.emit,
    this.readDecoding,
    this.readDevice,
    this.readFrames,
    this.readDisc,
    Duration Function()? clock,
  }) {
    final timer = Stopwatch()..start();
    _clock = clock ?? (() => timer.elapsed);
  }
  final void Function(String, Map<String, Object>) emit;

  /// Reads the active video decoder; null when no video is being decoded.
  final Future<Map<String, Object>?> Function()? readDecoding;
  final Future<Map<String, Object>> Function()? readDevice;

  /// Cumulative pictures shown and dropped for the open media.
  final Future<({int shown, int dropped})?> Function()? readFrames;

  /// What of a disc is playing, `menu` or `title`; null for other media.
  final String? Function()? readDisc;

  static final _active = <PlaybackAnalytics>{};

  /// Ends every open playback because the App quits.
  static void finishAll() {
    for (final playback in _active.toList()) {
      playback.finish();
    }
  }

  /// A hardware decoder can still fall back to software on its first frames.
  static const _decodingSettleMs = 3000;
  static const _decodingAttempts = 5;
  int _decodingReads = 0;
  bool _decodingBusy = false, _decodingDone = false;
  late final Duration Function() _clock;
  Duration? _last, _lastReport;
  PlaybackStartup? startup;
  PlayerSnapshot _previous = const PlayerSnapshot();
  int _playing = 0, _buffering = 0, _bufferCount = 0;
  bool _hasPlayed = false;

  /// Where it last played: an error or a reopened stream resets the position.
  Duration _lastPosition = Duration.zero;
  String? _id;

  /// Media time that should have passed, and did, since the first picture.
  /// Slow decoding shows no buffering but falls behind here.
  double _expected = 0, _advanced = 0;

  /// The same before any picture was counted.
  double _advancedPending = 0;
  static const _playingProofMs = 3000;
  int _discMenu = 0;

  /// Jumps of the viewer that played on, and the time until they did.
  int _seeks = 0, _seekRecovery = 0;
  Duration? _seekStarted;
  String? _disc;

  /// Too little playback says more about startup than about speed.
  static const _speedSampleMs = 5000;
  static const _framesInterval = Duration(seconds: 5);
  ({int shown, int dropped})? _frames;
  Duration? _lastFrames;

  void begin({PlaybackStartup? attempt}) {
    finish();
    _last = _lastReport = _clock();
    final origin = _clock();
    startup =
        attempt ?? PlaybackStartup(emit: emit, clock: () => _clock() - origin);
    startup!
      ..claim()
      ..isPlaying = _isPlaying;
    _active.add(this);
    _playing = _buffering = _bufferCount = 0;
    _expected = _advanced = _advancedPending = 0;
    _discMenu = 0;
    _seeks = _seekRecovery = 0;
    _seekStarted = null;
    _disc = null;
    _frames = null;
    _lastFrames = null;
    _hasPlayed = false;
    _lastPosition = Duration.zero;
    _decodingReads = 0;
    _decodingBusy = _decodingDone = false;
    _previous = const PlayerSnapshot();
    _id = startup!.id;
  }

  bool _isPlaying() =>
      _id != null &&
      _hasPlayed &&
      _previous.status == PlaybackStatus.playing &&
      !_previous.isBuffering &&
      (_advancedPending >= _playingProofMs || _disc == 'menu');

  void _account(Duration now) {
    if (_last == null) return;
    final ms = (now - _last!).inMilliseconds;
    if (_hasPlayed && _previous.isBuffering) {
      _buffering += ms;
    } else if (_hasPlayed && _previous.status == PlaybackStatus.playing) {
      _playing += ms;
      if (_disc == 'menu') _discMenu += ms;
    }
    _last = now;
  }

  /// Compares two consecutive playing snapshots. A backward or larger forward
  /// jump is a seek and leaves the interval out.
  void _measureSpeed(PlayerSnapshot value, Duration now) {
    if (_last == null ||
        _previous.status != PlaybackStatus.playing ||
        value.status != PlaybackStatus.playing ||
        _previous.isBuffering) {
      return;
    }
    final expected = (now - _last!).inMilliseconds * _previous.speed;
    final advanced = (value.position - _previous.position).inMilliseconds;
    if (advanced < 0 || advanced > expected * 1.5 + 1000) return;
    if (startup?.pending != false) {
      _advancedPending += advanced;
      return;
    }
    _expected += expected;
    _advanced += advanced;
  }

  Future<void> _sampleFrames() async {
    final attempt = startup;
    try {
      final frames = await readFrames?.call();
      if (_id != null && identical(attempt, startup)) {
        _frames = frames ?? _frames;
      }
    } catch (_) {
      // Optional diagnostics must never interrupt playback.
    }
  }

  void _measureSeek(PlayerSnapshot value, Duration now, bool seeking) {
    if (seeking) {
      if (_hasPlayed) _seekStarted ??= now;
      return;
    }
    final started = _seekStarted;
    if (started == null || value.isBuffering) return;
    _seekStarted = null;
    // Paused during the jump: nobody waited for it.
    if (value.status != PlaybackStatus.playing) return;
    _seeks++;
    _seekRecovery += (now - started).inMilliseconds;
  }

  Map<String, Object> get _summary => {
    'playback_id': _id!,
    'playing_ms': _playing,
    'buffering_ms': _buffering,
    'buffering_count': _bufferCount,
    if (_seeks > 0) ...{
      'seek_count': _seeks,
      'seek_recovery_ms': _seekRecovery,
    },
    if (_expected >= _speedSampleMs) ...{
      'expected_media_ms': _expected.round(),
      'advanced_media_ms': _advanced.round(),
      'playback_speed_percent': (_advanced / _expected * 100).round(),
    },
    if (_frames case final frames?) ...{
      'shown_frames': frames.shown,
      'dropped_frames': frames.dropped,
    },
    if (_disc case final disc?) ...{
      'disc_content': disc,
      'disc_menu_ms': _discMenu,
    },
    'position_ms': _previous.position.inMilliseconds,
    'media_duration_ms': _previous.duration.inMilliseconds,
    if (_previous.duration.inMilliseconds > 0)
      'progress_percent':
          (_previous.position.inMilliseconds /
                  _previous.duration.inMilliseconds *
                  100)
              .clamp(0, 100),
  };

  void update(PlayerSnapshot value, {bool seeking = false}) {
    if (_id == null) return;
    final now = _clock();
    _measureSpeed(value, now);
    _measureSeek(value, now, seeking);
    _account(now);
    if (_hasPlayed && value.isBuffering && !_previous.isBuffering) {
      _bufferCount++;
    }
    _previous = value;
    if (value.position > Duration.zero &&
        (value.status == PlaybackStatus.playing ||
            value.status == PlaybackStatus.paused)) {
      _lastPosition = value.position;
    }
    _disc = readDisc?.call() ?? _disc;
    if (_disc case final disc?) startup?.context({'disc_content': disc});
    if (!_hasPlayed &&
        value.status == PlaybackStatus.playing &&
        !value.isBuffering) {
      _hasPlayed = true;
      startup?.mark('ready_ms');
    }
    if (value.status == PlaybackStatus.ended) {
      finish(completed: true);
    } else if (value.status == PlaybackStatus.error) {
      fail();
    } else if (now - _lastReport! >= const Duration(minutes: 1)) {
      _lastReport = now;
      // Progress reports are cumulative; final summaries are a separate event.
      emit('playback_progress', _summary);
    }
    if (_id != null &&
        readFrames != null &&
        _hasPlayed &&
        value.status == PlaybackStatus.playing &&
        now - (_lastFrames ?? Duration.zero) >= _framesInterval) {
      _lastFrames = now;
      unawaited(_sampleFrames());
    }
    // Later reads, for a decoder that was not ready, are a second apart.
    if (_id != null &&
        !_decodingDone &&
        !_decodingBusy &&
        _decodingReads < _decodingAttempts &&
        value.status == PlaybackStatus.playing &&
        _playing >= _decodingSettleMs + _decodingReads * 1000) {
      unawaited(_reportDecoding());
    }
  }

  /// Whether something was playing: it started, or did so after the startup
  /// had been given up as a timeout.
  bool get _started => switch (startup?.properties['status']) {
    'success' => true,
    'timeout' => _advanced >= _playingProofMs,
    _ => false,
  };

  /// Ends this playback with an error, [error] where the player shows none of
  /// its own. A failure to start is the outcome of
  /// `playback_startup_completed`; `playback_failed` interrupted something
  /// that was playing.
  void fail([Object? error]) {
    if (_id == null) return;
    final category = error == null ? null : openFailureCategory(error);
    final reason = error == null ? null : failureReason(error);
    startup?.context({'error_category': ?category, 'failure_reason': ?reason});
    startup?.finish('failed');
    if (_started) {
      emit('playback_failed', {
        'playback_id': _id!,
        'error_category': category ?? 'playback',
        'failure_reason': ?reason,
        'source_type': ?startup?.properties['source_type'],
        'playback_engine': ?startup?.properties['playback_engine'],
        'position_ms': _lastPosition.inMilliseconds,
      });
    }
    finish();
  }

  /// Reports once per playback how its video is decoded.
  Future<void> _reportDecoding() async {
    final read = readDecoding;
    if (read == null) return;
    final attempt = startup;
    bool current() => _id != null && identical(attempt, startup);
    _decodingReads++;
    _decodingBusy = true;
    try {
      final decoding = await read();
      if (!current() || decoding == null) return;
      final device = await readDevice?.call();
      if (!current()) return;
      _decodingDone = true;
      emit('playback_video_decoding', {
        'playback_id': _id!,
        'source_type': ?attempt?.properties['source_type'],
        ...?device,
        ...decoding,
      });
    } catch (error) {
      // Optional diagnostics must never interrupt playback.
      assert(error is! ArgumentError, '$error');
    } finally {
      if (identical(attempt, startup)) _decodingBusy = false;
    }
  }

  void finish({bool completed = false}) {
    if (_id == null) return;
    _account(_clock());
    startup?.finish('cancelled');
    emit('playback_finished', {..._summary, 'completed': completed});
    _id = null;
    _last = null;
    _active.remove(this);
  }
}
