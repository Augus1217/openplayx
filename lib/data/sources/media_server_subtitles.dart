import '../../core/capabilities/source_subtitle.dart';

/// Reads a path of the server with the headers of the connection.
typedef ServerSubtitleReader = Future<List<int>> Function(
  String path,
  Future<void> cancelled,
);

/// Subtitles of a Jellyfin or Emby media source: its external ones, and with
/// [converted] video, which has none, also the text ones of the file. The
/// address is built here: `DeliveryUrl` may name another host or a key.
List<SourceSubtitle> mediaBrowserSubtitles(
  String itemId,
  Map<String, dynamic> source, {
  required bool converted,
  required ServerSubtitleReader read,
}) {
  final sourceId = source['Id'];
  if (sourceId is! String || sourceId.isEmpty) return const [];
  return [
    for (final stream
        in (source['MediaStreams'] as List? ?? [])
            .whereType<Map<dynamic, dynamic>>())
      if (stream['Type'] == 'Subtitle' &&
          stream['Index'] is int &&
          stream['IsTextSubtitleStream'] != false &&
          !_pictures.contains('${stream['Codec']}'.toLowerCase()) &&
          (stream['IsExternal'] == true || converted))
        _mediaBrowserSubtitle(itemId, sourceId, stream, read),
  ];
}

const _pictures = {
  'pgssub', 'hdmv_pgs_subtitle', 'pgs', 'sup', 'dvdsub', 'dvd_subtitle', //
  'vobsub', 'sub', 'dvbsub', 'dvb_subtitle', 'xsub',
};

SourceSubtitle _mediaBrowserSubtitle(
  String itemId,
  String sourceId,
  Map<dynamic, dynamic> stream,
  ServerSubtitleReader read,
) {
  final index = stream['Index'] as int;
  // The server converts the rest to SubRip.
  final suffix = switch ('${stream['Codec']}'.toLowerCase()) {
    'ass' => 'ass',
    'ssa' => 'ssa',
    'vtt' || 'webvtt' => 'vtt',
    _ => 'srt',
  };
  final language = _language(stream['Language']);
  return SourceSubtitle(
    id: '$sourceId:$index',
    name: _name(
      _text(stream['DisplayTitle']) ?? _text(stream['Title']) ?? language,
      index,
      suffix,
    ),
    language: language,
    isDefault: stream['IsDefault'] == true,
    isForced: stream['IsForced'] == true,
    // The server lists files named after the media; what else the name says
    // would be the language or the title.
    matchesTitle:
        stream['IsExternal'] == true &&
        language == null &&
        _text(stream['Title']) == null,
    read: (cancelled) => read(
      'Videos/$itemId/${Uri.encodeComponent(sourceId)}'
      '/Subtitles/$index/Stream.$suffix',
      cancelled,
    ),
  );
}

/// The external subtitles of one file in a Plex item, from its details.
List<SourceSubtitle> plexSubtitles(
  Object? details, {
  required int mediaIndex,
  required int partIndex,
  required ServerSubtitleReader read,
}) {
  Object? at(Object? list, int index) =>
      list is List && index < list.length ? list[index] : null;
  final container = details is Map ? details['MediaContainer'] : null;
  final item = at(container is Map ? container['Metadata'] : null, 0);
  final media = at(item is Map ? item['Media'] : null, mediaIndex);
  final part = at(media is Map ? media['Part'] : null, partIndex);
  final streams = part is Map ? part['Stream'] : null;
  final result = <SourceSubtitle>[];
  final texts = [
    if (streams is List)
      for (final stream in streams.whereType<Map<dynamic, dynamic>>())
        if (_isPlexText(stream)) stream,
  ];
  String? languageOf(Map<dynamic, dynamic> stream) =>
      _language(stream['languageTag']) ?? _language(stream['languageCode']);
  // Plex lists every file of the folder, without its name.
  final unnamed = texts.where((s) => languageOf(s) == null).length;
  for (final stream in texts) {
    final key = stream['key'] as String;
    final codec = '${stream['codec'] ?? stream['format']}'.toLowerCase();
    final suffix = sourceSubtitleSuffixes.contains(codec) ? codec : 'srt';
    final language = languageOf(stream);
    result.add(
      SourceSubtitle(
        id: key.split('/').last,
        name: _name(
          _text(stream['extendedDisplayTitle']) ??
              _text(stream['displayTitle']) ??
              language,
          result.length + 1,
          suffix,
        ),
        language: language,
        isDefault: stream['default'] == true || stream['default'] == 1,
        isForced: stream['forced'] == true || stream['forced'] == 1,
        matchesTitle: language == null && unnamed == 1,
        read: (cancelled) => read(key, cancelled),
      ),
    );
  }
  return result;
}

/// Whether [stream] is a text subtitle of its own. Tracks inside the file have
/// no address.
bool _isPlexText(Map<dynamic, dynamic> stream) {
  final key = stream['key'];
  return stream['streamType'] == 3 &&
      key is String &&
      RegExp(r'^/library/streams/\d+$').hasMatch(key) &&
      !_pictures.contains(
        '${stream['codec'] ?? stream['format']}'.toLowerCase(),
      );
}

/// Null for the codes that say the language is unknown; Plex uses `xx`.
String? _language(Object? value) {
  final code = _text(value);
  return const {'xx', 'xn', 'und', 'unk', 'zxx', 'mis'}.contains(code)
      ? null
      : code;
}

String? _text(Object? value) =>
    value is String && value.trim().isNotEmpty ? value.trim() : null;

/// Shown as it is, so it names the format like a file.
String _name(String? title, int index, String suffix) =>
    '${title ?? index}.$suffix';
