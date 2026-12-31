/// The most a subtitle from a source may take; larger ones are not offered.
const maxSourceSubtitleBytes = 20 * 1024 * 1024;

/// Suffixes of the subtitle files that sources offer, all of which a player
/// can load.
const sourceSubtitleSuffixes = {
  'srt', 'ass', 'ssa', 'vtt', 'smi', 'sami', 'sub', 'idx', 'sup', 'ttml', //
  'dfxp',
};

/// The suffix of [name] when it is a subtitle file, in lower case.
String? sourceSubtitleSuffix(String name) {
  final dot = name.lastIndexOf('.');
  final suffix = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  return sourceSubtitleSuffixes.contains(suffix) ? suffix : null;
}

/// Lists the subtitles beside a media, asked for once the media plays. Must
/// not be used after the release of the stream it came with. Completing
/// [cancelled] says that nobody waits for the answer any more.
typedef SourceSubtitleList = Future<List<SourceSubtitle>> Function(
  Future<void> cancelled,
);

/// A subtitle that a source keeps beside the media: a file next to a video,
/// or an external subtitle of a media server.
class SourceSubtitle {
  const SourceSubtitle({
    required this.id,
    required this.name,
    this.language,
    this.isDefault = false,
    this.isForced = false,
    this.matchesTitle = false,
    this.file,
    this.read,
    this.companion,
  }) : assert(file != null || read != null);

  /// Finds this subtitle again when the media is played another time. Has no
  /// address or credential of the source.
  final String id;

  /// With the suffix that tells its format.
  final String name;

  /// As the file name or the server tells it.
  final String? language;
  final bool isDefault;
  final bool isForced;

  /// Named exactly like the media, so it is meant to be shown with it.
  final bool matchesTitle;

  /// Where it is on this device; null when it has to be [read].
  final Uri? file;

  /// Reads it from the source, at most [maxSourceSubtitleBytes]. Completing
  /// `cancelled` ends it early, as with [SourceSubtitleList].
  final Future<List<int>> Function(Future<void> cancelled)? read;

  /// The pictures (`.sub`) of an `.idx` file, which must lie next to it.
  final SourceSubtitle? companion;
}
