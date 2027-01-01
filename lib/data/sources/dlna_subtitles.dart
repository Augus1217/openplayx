import 'package:xml/xml.dart';

import '../../core/capabilities/source_subtitle.dart';
import 'network_file_sources.dart' show xmlElements, xmlText;
import 'sibling_subtitles.dart';

/// The subtitles that a UPnP server lists with [item], read from [host] only:
/// resources of their own, as MiniDLNA has them, or the additions of Samsung
/// (`CaptionInfoEx`) and PacketVideo (`subtitleFileUri`).
List<SourceSubtitle> dlnaSubtitles(
  XmlElement item, {
  required String host,
  required Future<List<int>> Function(Uri uri, Future<void> cancelled) read,
}) {
  final found = <Uri, String>{};
  void add(String? address, String? suffix) {
    final uri = Uri.tryParse(address?.trim() ?? '');
    // An index is of no use without its pictures.
    if (uri == null || uri.host != host || suffix == null || suffix == 'idx') {
      return;
    }
    if (uri.isScheme('http') || uri.isScheme('https')) {
      found.putIfAbsent(uri, () => suffix);
    }
  }

  for (final res in xmlElements(item, 'res')) {
    add(res.innerText, dlnaSubtitleSuffix(res));
    final beside = _attribute(res, 'subtitleFileUri');
    add(
      beside,
      _suffixOf(_attribute(res, 'subtitleFileType')) ?? _addressSuffix(beside),
    );
  }
  for (final name in const ['CaptionInfoEx', 'CaptionInfo']) {
    for (final caption in xmlElements(item, name)) {
      add(
        caption.innerText,
        _suffixOf(_attribute(caption, 'type')) ??
            _addressSuffix(caption.innerText),
      );
    }
  }

  final title = xmlText(item, 'title') ?? '';
  final names = <String>{};
  return [
    for (final MapEntry(key: uri, value: suffix) in found.entries)
      () {
        final file = _fileName(uri);
        final dot = file.lastIndexOf('.');
        final stem = dot < 0 ? file : file.substring(0, dot);
        // Most servers number their files. Only what follows the title says
        // something about the subtitle: a film may be called "It".
        final named =
            title.isNotEmpty &&
            stem.toLowerCase().startsWith(title.toLowerCase());
        final rest = named ? stem.substring(title.length) : '';
        final tags = parseSubtitleTags(rest);
        final base = named ? stem : title;
        var name = '$base.$suffix';
        for (var i = 2; !names.add(name); i++) {
          name = '$base ($i).$suffix';
        }
        return SourceSubtitle(
          id: '${item.getAttribute('id')}:${names.length}',
          name: name,
          language: tags.language,
          isForced: tags.isForced,
          isDefault: tags.isDefault,
          matchesTitle: rest.isEmpty,
          read: (cancelled) => read(uri, cancelled),
        );
      }(),
  ];
}

/// The suffix of the subtitle that [res] leads to; null for other resources.
String? dlnaSubtitleSuffix(XmlElement res) {
  final parts = (res.getAttribute('protocolInfo') ?? '').toLowerCase().split(
    ':',
  );
  final type = parts.length > 2 ? parts[2] : '';
  if (RegExp('^(video|audio|image)/').hasMatch(type)) return null;
  return _suffixOf(type) ?? _addressSuffix(res.innerText);
}

String? _addressSuffix(String? address) {
  final uri = Uri.tryParse(address?.trim() ?? '');
  return uri == null ? null : sourceSubtitleSuffix(_fileName(uri));
}

/// Empty when the address has none or is not encoded properly.
String _fileName(Uri uri) {
  try {
    return uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ?? '';
  } on FormatException {
    return '';
  }
}

/// Of a type such as `srt`, `text/x-ssa` or `smi/caption`.
String? _suffixOf(String? type) {
  for (final word in (type ?? '').toLowerCase().split(RegExp('[^a-z]+'))) {
    if (word == 'subrip') return 'srt';
    if (word == 'webvtt') return 'vtt';
    if (sourceSubtitleSuffixes.contains(word)) return word;
  }
  return null;
}

String? _attribute(XmlElement element, String local) =>
    element.attributes.where((a) => a.name.local == local).firstOrNull?.value;
