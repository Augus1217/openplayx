import 'dart:io';

import 'source_config.dart';

/// Where the bytes of a source come from.
enum VideoSourceRoute { local, lan, internet, relay }

/// Whether [host] is on this network, as far as its name tells.
bool isLanHost(String host) {
  final address = InternetAddress.tryParse(host);
  if (address == null) {
    return !host.contains('.') ||
        [
          '.local',
          '.lan',
          '.home',
          '.home.arpa',
          '.internal',
        ].any(host.toLowerCase().endsWith);
  }
  final b = address.rawAddress;
  if (address.isLoopback || address.isLinkLocal) return true;
  return address.type == InternetAddressType.IPv4
      ? b[0] == 10 ||
            b[0] == 172 && b[1] >= 16 && b[1] < 32 ||
            b[0] == 192 && b[1] == 168
      : b[0] & 0xfe == 0xfc;
}

/// Seconds of video to keep on disk ahead of the viewer. It never delays the
/// start of playback.
class VideoReadAhead {
  const VideoReadAhead(this.initial, this.maximum);
  final Duration initial, maximum;

  static const none = VideoReadAhead(Duration.zero, Duration.zero);

  /// Bounds on a connection that is hardly faster than the video.
  static const weak = VideoReadAhead(
    Duration(seconds: 30),
    Duration(seconds: 120),
  );

  static VideoReadAhead of(SourceKind kind, VideoSourceRoute route) {
    if (kind == SourceKind.local || route == VideoSourceRoute.local) {
      return none;
    }
    if (route != VideoSourceRoute.lan) {
      return const VideoReadAhead(Duration(seconds: 15), Duration(seconds: 60));
    }
    return switch (kind) {
      SourceKind.webdav || SourceKind.ftp || SourceKind.sftp =>
        const VideoReadAhead(Duration(seconds: 10), Duration(seconds: 30)),
      _ => const VideoReadAhead(Duration(seconds: 5), Duration(seconds: 15)),
    };
  }
}

enum _Supply { short, tight, normal, ample }

/// Adjusts the read-ahead to how much faster than the video the connection is.
/// A change needs several agreeing measurements in a row.
class AdaptiveReadAhead {
  AdaptiveReadAhead(this._policy) : _target = _policy.initial;

  static const confirmations = 3;
  static const _smoothing = 0.4;

  VideoReadAhead _policy;
  Duration _target;
  double? _ratio;
  _Supply? _supply;
  int _seen = 0;

  Duration get target => _target;

  /// The route changed in the middle of playback.
  set policy(VideoReadAhead value) {
    if (value.initial == _policy.initial && value.maximum == _policy.maximum) {
      return;
    }
    _policy = value;
    _target = value.initial;
    _ratio = _supply = null;
    _seen = 0;
  }

  /// [ratio] is the measured throughput divided by the bitrate of the video.
  void observe(double ratio) {
    if (!ratio.isFinite || ratio < 0 || _policy.maximum == Duration.zero) {
      return;
    }
    final smooth = _ratio = _ratio == null
        ? ratio
        : _ratio! + (ratio - _ratio!) * _smoothing;
    final supply = smooth > 3
        ? _Supply.ample
        : smooth >= 1.5
        ? _Supply.normal
        : smooth >= 1
        ? _Supply.tight
        : _Supply.short;
    if (supply != _supply) {
      _supply = supply;
      _seen = 0;
    }
    if (++_seen < confirmations) return;
    _seen = 0;
    _target = switch (supply) {
      // Room to spare: return to the initial target step by step.
      _Supply.ample => _atLeast(_target * 0.8, _policy.initial),
      _Supply.normal => _target,
      _Supply.tight => _atMost(
        _atLeast(_target * 1.5, VideoReadAhead.weak.initial),
        VideoReadAhead.weak.maximum,
      ),
      // No buffer makes up for too little bandwidth: stay bounded.
      _Supply.short => _atMost(_target, _policy.maximum),
    };
  }

  static Duration _atLeast(Duration a, Duration b) => a > b ? a : b;
  static Duration _atMost(Duration a, Duration b) => a < b ? a : b;
}
