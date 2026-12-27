import 'dart:math' as math;

/// What the player did up to one moment.
class PlaybackSample {
  const PlaybackSample({
    required this.at,
    required this.position,
    this.frames = 0,
    this.lost = 0,
  });

  /// On a clock that never jumps.
  final Duration at;
  final Duration position;

  /// Cumulative pictures the media had until now, lost ones included.
  final int frames;

  /// Cumulative pictures that were not shown.
  final int lost;
}

/// Tells whether the device is too slow for the open video.
///
/// Slow drawing loses pictures while the position keeps up. Slow decoding
/// leaves the picture, and with it the position, behind the sound. Neither
/// shows as buffering.
class PlaybackStrainDetector {
  /// The first pictures after opening or a jump are often late.
  static const settle = Duration(seconds: 4);
  static const window = Duration(seconds: 5);

  /// One bad window may be another app or a scene that is hard to decode.
  static const windows = 2;

  static const _minPace = 0.9, _minShown = 0.8;

  PlaybackSample? _last, _start;
  Duration? _since;
  int _bad = 0;

  /// Playback was interrupted: earlier samples say nothing about the next.
  void reset() {
    _last = _start = null;
    _since = null;
    _bad = 0;
  }

  /// Whether the device is too slow, judged with [next]. A display that
  /// shows fewer pictures than the video has is not the device's fault:
  /// [refreshRate] is what can be shown at all, 0 when unknown. Without
  /// [exactPosition] a position behind the clock proves nothing. When
  /// [hardwareDecoding] is true and no pictures were lost, slow progress is
  /// treated as I/O or timing jitter rather than a slow decoder.
  bool add(
    PlaybackSample next, {
    double speed = 1,
    double refreshRate = 0,
    bool exactPosition = true,
    bool? hardwareDecoding,
  }) {
    final last = _last;
    _last = next;
    if (last == null) {
      _since = next.at;
      return false;
    }
    final passed = _seconds(next.at - last.at);
    final moved = _seconds(next.position - last.position);
    // A jump, a stop, a suspended app or another file.
    if (passed <= 0 ||
        passed > 3 ||
        moved <= 0 ||
        moved > passed * speed * 1.5 + 1 ||
        next.frames < last.frames ||
        next.lost < last.lost) {
      reset();
      _last = next;
      _since = next.at;
      return false;
    }
    if (next.at - _since! < settle) return false;
    final start = _start ??= next;
    if (next.at - start.at < window) return false;
    _start = next;
    _bad = _slow(start, next, speed, refreshRate, exactPosition, hardwareDecoding)
        ? _bad + 1
        : 0;
    return _bad >= windows;
  }

  static bool _slow(
    PlaybackSample from,
    PlaybackSample to,
    double speed,
    double refreshRate,
    bool exactPosition,
    bool? hardwareDecoding,
  ) {
    final wall = _seconds(to.at - from.at);
    final media = _seconds(to.position - from.position);
    final frames = to.frames - from.frames, lost = to.lost - from.lost;
    final paceShowsStrain = exactPosition && (hardwareDecoding != true || lost > 0);
    if (paceShowsStrain && media / (wall * speed) < _minPace) return true;
    if (frames <= 0 || lost <= 0) return false;
    final wanted = frames / media * speed;
    final possible = refreshRate > 0 ? math.min(wanted, refreshRate) : wanted;
    return (frames - lost) / wall / possible < _minShown;
  }

  static double _seconds(Duration value) =>
      value.inMicroseconds / Duration.microsecondsPerSecond;
}
