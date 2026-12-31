import '../../core/capabilities/source_capability.dart';
import '../../core/capabilities/source_subtitle.dart';
import '../../data/sources/android_saf_access.dart';
import '../../data/sources/sibling_subtitles.dart';
import '../../data/sources/source_config.dart';
import 'source_manager.dart';

/// Lists the subtitle files beside [film], which [stream] plays from the file
/// source [config]; null for other sources, discs and music.
SourceSubtitleList? subtitlesBeside(
  SourceManager sources,
  SourceConfig config,
  ResourceRef film,
  PlayableStream stream,
) {
  if (!config.isFileSource ||
      const {'dvd', 'bluray'}.contains(stream.uri.scheme) ||
      isAudioFileName(film.id)) {
    return null;
  }
  if (stream.uri.isScheme('file')) return localSubtitles(stream.uri);
  return remoteSubtitles(
    film,
    parent: () async {
      if (isAndroidContentUri(config.address)) {
        final folder = androidSafParentUri(config.address, film.id);
        return folder == null ? null : ResourceRef(film.instanceId, folder);
      }
      return sources.parent(film);
    },
    browse: (folder, wanted) => sources.browseDirectory(folder, active: wanted),
    read: (file) =>
        sources.readAttachment(file, maxBytes: maxSourceSubtitleBytes),
  );
}
