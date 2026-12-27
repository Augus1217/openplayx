import '../../../core/capabilities/source_capability.dart';
import '../../library/media_models.dart';

/// Lines of the picture as far as a file name tells, null when it does not.
int? namedVideoHeight(String name) {
  final match = RegExp(
    r'(?<![a-z0-9])(?:(4320|2160|1440|1080|720|576|480)[pi]|(8k|4k|uhd))(?![a-z0-9])',
    caseSensitive: false,
  ).firstMatch(name);
  if (match == null) return null;
  final lines = match[1];
  if (lines != null) return int.parse(lines);
  return match[2]!.toLowerCase() == '8k' ? 4320 : 2160;
}

/// The lines a video counts as: films are often cropped to fewer.
int videoLines(double width, double height) {
  final long = width > height ? width : height;
  final short = width > height ? height : width;
  for (final (lines, wide) in const [
    (4320, 7680),
    (2160, 3840),
    (1440, 2560),
    (1080, 1920),
    (720, 1280),
  ]) {
    if (long >= wide * .95 || short >= lines * .95) return lines;
  }
  return short.round();
}

/// The best of [versions] that is easier to play than [current] with
/// [lines]: the sharpest smaller one, not above 1080 lines when there is a
/// choice, or else a file of clearly lower bit rate.
({MediaVersion version, int? lines})? lighterVersion(
  List<MediaVersion> versions,
  ResourceRef current,
  int lines,
) {
  final others = [
    for (final version in versions)
      if (version.ref.instanceId != current.instanceId ||
          version.ref.id != current.id)
        (version: version, lines: namedVideoHeight(version.name)),
  ];
  final smaller = [
    for (final other in others)
      if (other.lines != null && other.lines! < lines) other,
  ]..sort((a, b) => b.lines!.compareTo(a.lines!));
  final fitting = smaller.where((other) => other.lines! <= 1080);
  if (fitting.isNotEmpty) return fitting.first;
  if (smaller.isNotEmpty) return smaller.last;
  final size = versions
      .where(
        (version) =>
            version.ref.instanceId == current.instanceId &&
            version.ref.id == current.id,
      )
      .firstOrNull
      ?.size;
  if (size == null) return null;
  final light = [
    for (final other in others)
      if ((other.lines ?? 0) <= lines &&
          other.version.size != null &&
          other.version.size! > 0 &&
          other.version.size! < size * .6)
        other,
  ]..sort((a, b) => b.version.size!.compareTo(a.version.size!));
  return light.firstOrNull;
}
