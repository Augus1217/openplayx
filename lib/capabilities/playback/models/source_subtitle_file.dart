import '../../../core/capabilities/source_subtitle.dart';
import 'subtitle_state.dart';

/// A subtitle that the source keeps beside the media, listed with the files
/// the user loaded. Its [file] is only read from the source once it is shown.
class SourceSubtitleFile extends ExternalSubtitle {
  SourceSubtitleFile(this.subtitle)
    : super(subtitle.file ?? Uri(scheme: 'source', path: 'subtitle'));
  final SourceSubtitle subtitle;

  /// The copy on this device that the player reads.
  Uri? local;

  /// Being read from the source.
  bool reading = false;

  @override
  Uri get file => local ?? super.file;

  static String keyOf(SourceSubtitle subtitle) => 'source:${subtitle.id}';

  SubtitleOption option({int? playerId, bool added = false}) => SubtitleOption(
    key: keyOf(subtitle),
    source: this,
    name: subtitle.name,
    language: subtitle.language,
    playerId: playerId,
    loading: reading || (added && playerId == null),
    isDefault: subtitle.isDefault,
    isForced: subtitle.isForced,
  );
}
