import 'dart:math';

/// How much disk the video cache may use, see docs/implement/video_cache.md.
abstract final class VideoCacheBudget {
  static const _mib = 1024 * 1024, _gib = 1024 * _mib;

  /// The quota that follows the free space of the device.
  static const auto = -1;
  static const autoShare = 0.05;
  static const autoMaximum = 2 * _gib;

  /// Always left to the system and other apps.
  static const reserve = _gib;

  /// Below this much free space the cache gives way without waiting.
  static const low = 2 * _gib;

  /// Less than this is not worth caching.
  static const minimum = 32 * _mib;

  /// The bytes the cache may hold in total. [cached] counts as available,
  /// since the cache can always give it back; otherwise a growing cache would
  /// keep shrinking its own budget. Unknown free space never lets it grow.
  static int limit({
    required int quota,
    required int? free,
    required int cached,
  }) {
    if (quota == 0) return 0;
    final wanted = quota < 0 ? autoMaximum : quota;
    if (free == null) return min(wanted, cached);
    final available = free + cached;
    var budget = min(wanted, max(0, available - reserve));
    if (quota < 0) budget = min(budget, (available * autoShare).floor());
    return budget >= min(wanted, minimum) ? budget : 0;
  }
}
