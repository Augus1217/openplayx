import 'dart:async';
import 'dart:io';

import '../../core/capabilities/source_capability.dart';
import '../../core/capabilities/source_subtitle.dart';
import 'source_config.dart' show scanExtensionAudioPresets;

/// A file or folder beside a video.
typedef SiblingFile = ({String id, String name, bool isFolder, int? size});

/// Folders beside a video that hold its subtitles.
const _subtitleFolders = {
  'sub', 'subs', 'subtitle', 'subtitles', 'vobsub', 'vobsubs', //
  '字幕', '字幕文件', '外挂字幕',
};

/// More than anybody would choose from.
const _maxSubtitles = 60;

/// The subtitles of the video [filmName] whose folder has [siblings]: files
/// named after it, there or in a subtitle folder. [children] lists a folder.
Future<List<SourceSubtitle>> findSiblingSubtitles({
  required String filmName,
  required List<SiblingFile> siblings,
  required Future<List<SiblingFile>> Function(SiblingFile folder) children,
  required SourceSubtitle Function(SiblingFile file, SiblingSubtitleName name)
  create,
}) async {
  final film = _stem(filmName);
  final videos = {
    for (final file in siblings)
      if (!file.isFolder &&
          sourceSubtitleSuffix(file.name) == null &&
          _videoSuffix.hasMatch(file.name))
        _stem(file.name),
  };
  final result = <SourceSubtitle>[];

  void add(List<SiblingFile> files, {bool named = true}) {
    final subtitles = [
      for (final file in files)
        if (!file.isFolder &&
            sourceSubtitleSuffix(file.name) != null &&
            (file.size ?? 0) <= maxSourceSubtitleBytes)
          file,
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final pictures = {
      for (final file in subtitles)
        if (sourceSubtitleSuffix(file.name) == 'sub') _stem(file.name): file,
    };
    final indexes = {
      for (final file in subtitles)
        if (sourceSubtitleSuffix(file.name) == 'idx') _stem(file.name),
    };
    for (final file in subtitles) {
      if (result.length >= _maxSubtitles) return;
      final stem = _stem(file.name), suffix = sourceSubtitleSuffix(file.name);
      // The pictures of an index are not a subtitle on their own.
      if (suffix == 'sub' && indexes.contains(stem)) continue;
      if (suffix == 'idx' && !pictures.containsKey(stem)) continue;
      final rest = _restOf(stem, film, videos);
      if (named && rest == null) continue;
      final name = parseSubtitleTags(rest ?? stem);
      final subtitle = create(file, (
        language: name.language,
        isForced: name.isForced,
        isDefault: name.isDefault,
        matchesTitle: rest == '',
      ));
      result.add(
        suffix != 'idx'
            ? subtitle
            : SourceSubtitle(
                id: subtitle.id,
                name: subtitle.name,
                language: subtitle.language,
                isDefault: subtitle.isDefault,
                isForced: subtitle.isForced,
                matchesTitle: subtitle.matchesTitle,
                file: subtitle.file,
                read: subtitle.read,
                companion: create(pictures[stem]!, (
                  language: null,
                  isForced: false,
                  isDefault: false,
                  matchesTitle: false,
                )),
              ),
      );
    }
  }

  add(siblings);
  final folders = siblings
      .where(
        (f) => f.isFolder && _subtitleFolders.contains(f.name.toLowerCase()),
      )
      .take(3);
  for (final folder in folders) {
    final List<SiblingFile> files;
    try {
      files = await children(folder);
    } catch (_) {
      // The others can still be read.
      continue;
    }
    // Names such as `English.srt` can only belong to the only video.
    final only = videos.length <= 1;
    add(files, named: !only);
    final own = files
        .where((f) => f.isFolder && f.name.toLowerCase() == film)
        .firstOrNull;
    if (own != null) {
      try {
        add(await children(own), named: false);
      } catch (_) {
        // See above.
      }
    }
  }
  return result;
}

typedef SiblingSubtitleName = ({
  String? language,
  bool isForced,
  bool isDefault,
  bool matchesTitle,
});

final _videoSuffix = RegExp(
  r'\.(mp4|mkv|avi|mov|webm|m4v|ts|m2ts|mts|wmv|flv|f4v|rm|rmvb|mpg|mpeg|3gp|'
  r'vob|iso|ogv|ogm|divx|asf|m2v|mxf|strm)$',
  caseSensitive: false,
);

/// Music has no subtitles to look for.
bool isAudioFileName(String name) => scanExtensionAudioPresets.contains(
  name.substring(name.lastIndexOf('.') + 1).toLowerCase(),
);

String _stem(String name) {
  final dot = name.lastIndexOf('.');
  return (dot <= 0 ? name : name.substring(0, dot)).toLowerCase();
}

/// What [stem] adds to the name of the film; null when it is of another one.
String? _restOf(String stem, String film, Set<String> videos) {
  if (stem == film) return '';
  if (!stem.startsWith(film)) return null;
  // `Film.2.srt` belongs to `Film.2.mkv` rather than to `Film.mkv`.
  if (videos.any(
    (v) => v.length > film.length && (stem == v || stem.startsWith('$v.')),
  )) {
    return null;
  }
  final rest = stem.substring(film.length);
  if (rest.startsWith('.')) return rest;
  // Other separators also continue a title: `Film 2.srt`.
  if (!RegExp(r'^[-_ (\[]').hasMatch(rest)) return null;
  final tags = parseSubtitleTags(rest);
  return tags.onlyTags ? rest : null;
}

/// Reads the language and the flags out of the end of a subtitle's name,
/// such as `.zh-Hans.forced`.
({String? language, bool isForced, bool isDefault, bool onlyTags})
parseSubtitleTags(String text) {
  var isForced = false, isDefault = false, other = false;
  String? language;
  var hindi = false;
  final lower = text.toLowerCase();
  final regional = RegExp(
    r'(?:^|[^a-z])(zh|pt|es|en|fr)[-_]([a-z]{2,4})(?![a-z])',
  ).firstMatch(lower);
  if (regional != null) {
    final region = regional[2]!;
    language = switch ((regional[1]!, region)) {
      ('zh', 'hans' || 'cn' || 'sg' || 'chs') => 'zh-Hans',
      ('zh', 'hant' || 'tw' || 'hk' || 'mo' || 'cht') => 'zh-Hant',
      (final base, _) when region.length == 2 =>
        '$base-${region.toUpperCase()}',
      _ => null,
    };
  }
  for (final token in lower.split(RegExp(r'[\s.\-_,&+()\[\]]+'))) {
    if (token.isEmpty) continue;
    if (token == 'forced' || token == 'foreign') {
      isForced = true;
    } else if (token == 'default') {
      isDefault = true;
    } else if (const {'sdh', 'cc', 'full', 'signs', 'songs'}.contains(token)) {
      // Says nothing about the language.
    } else if (token == 'hi') {
      // Hindi, or for the hearing impaired after another language.
      hindi = true;
    } else if (_languages[token] case final found?) {
      // Two languages in one file: the first is the one to look for.
      language ??= found;
    } else if (language == null || !_regions.contains(token)) {
      other = true;
    }
  }
  return (
    language: language ?? (hindi ? 'hi' : null),
    isForced: isForced,
    isDefault: isDefault,
    onlyTags: !other,
  );
}

const _regions = {
  'hans', 'hant', 'cn', 'sg', 'tw', 'hk', 'mo', 'us', 'gb', 'br', //
  'pt', 'mx', 'ca', '419',
};

const _languages = {
  'zh': 'zh', 'chi': 'zh', 'zho': 'zh', 'cmn': 'zh', 'chinese': 'zh', //
  '中文': 'zh', '中字': 'zh', '中英': 'zh', '双语': 'zh', '雙語': 'zh',
  'chs': 'zh-Hans', 'sc': 'zh-Hans', 'gb': 'zh-Hans', '简体': 'zh-Hans',
  '简中': 'zh-Hans', '简': 'zh-Hans', '简体中文': 'zh-Hans', '简英': 'zh-Hans',
  'cht': 'zh-Hant', 'tc': 'zh-Hant', 'big5': 'zh-Hant', '繁体': 'zh-Hant',
  '繁體': 'zh-Hant', '繁中': 'zh-Hant', '繁': 'zh-Hant',
  '繁體中文': 'zh-Hant', '繁体中文': 'zh-Hant', '繁英': 'zh-Hant',
  'yue': 'yue', 'cantonese': 'yue',
  'en': 'en', 'eng': 'en', 'english': 'en', '英文': 'en', '英语': 'en',
  'ja': 'ja', 'jp': 'ja', 'jpn': 'ja', 'japanese': 'ja', '日文': 'ja',
  '日语': 'ja', '日本語': 'ja',
  'ko': 'ko', 'kr': 'ko', 'kor': 'ko', 'korean': 'ko', '韩语': 'ko',
  '한국어': 'ko',
  'fr': 'fr', 'fre': 'fr', 'fra': 'fr', 'french': 'fr',
  'de': 'de', 'ger': 'de', 'deu': 'de', 'german': 'de',
  'es': 'es', 'spa': 'es', 'spanish': 'es',
  'pt': 'pt', 'por': 'pt', 'portuguese': 'pt',
  'it': 'it', 'ita': 'it', 'italian': 'it',
  'ru': 'ru', 'rus': 'ru', 'russian': 'ru',
  'ar': 'ar', 'ara': 'ar', 'arabic': 'ar', 'hin': 'hi', 'hindi': 'hi',
  'th': 'th', 'tha': 'th', 'thai': 'th',
  'vi': 'vi', 'vie': 'vi', 'vietnamese': 'vi',
  'id': 'id', 'ind': 'id', 'indonesian': 'id',
  'ms': 'ms', 'may': 'ms', 'msa': 'ms', 'malay': 'ms',
  'nl': 'nl', 'dut': 'nl', 'nld': 'nl', 'dutch': 'nl',
  'pl': 'pl', 'pol': 'pl', 'polish': 'pl',
  'tr': 'tr', 'tur': 'tr', 'turkish': 'tr',
  'uk': 'uk', 'ukr': 'uk', 'ukrainian': 'uk',
  'sv': 'sv', 'swe': 'sv', 'swedish': 'sv',
  'no': 'no', 'nor': 'no', 'nb': 'no', 'norwegian': 'no',
  'da': 'da', 'dan': 'da', 'danish': 'da',
  'fi': 'fi', 'fin': 'fi', 'finnish': 'fi',
  'el': 'el', 'gre': 'el', 'ell': 'el', 'greek': 'el',
  'he': 'he', 'heb': 'he', 'hebrew': 'he',
  'cs': 'cs', 'cze': 'cs', 'ces': 'cs', 'czech': 'cs',
  'hu': 'hu', 'hun': 'hu', 'hungarian': 'hu',
  'ro': 'ro', 'rum': 'ro', 'ron': 'ro', 'romanian': 'ro',
  'fa': 'fa', 'per': 'fa', 'fas': 'fa', 'persian': 'fa',
  'bg': 'bg', 'bul': 'bg', 'bulgarian': 'bg',
  'hr': 'hr', 'hrv': 'hr', 'croatian': 'hr',
  'sr': 'sr', 'srp': 'sr', 'serbian': 'sr',
};

/// The subtitles beside a file on this device; they are used where they are.
SourceSubtitleList localSubtitles(Uri video) => (cancelled) async {
  var stopped = false;
  unawaited(cancelled.then((_) => stopped = true));
  final file = File.fromUri(video);
  if (isAudioFileName(file.path)) return const [];
  Future<List<SiblingFile>> list(String path) async {
    final result = <SiblingFile>[];
    await for (final entry in Directory(path).list(followLinks: false)) {
      if (stopped || result.length >= 10000) break;
      // Links may lead out of the folder.
      if (entry is! File && entry is! Directory) continue;
      final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
      result.add((
        id: entry.path,
        name: name,
        isFolder: entry is Directory,
        size: entry is File && sourceSubtitleSuffix(name) != null
            ? await entry.length()
            : null,
      ));
    }
    return result;
  }

  try {
    return await findSiblingSubtitles(
      filmName: file.uri.pathSegments.last,
      siblings: await list(file.parent.path),
      children: (folder) => list(folder.id),
      create: (entry, name) => SourceSubtitle(
        id: entry.id,
        name: entry.name,
        language: name.language,
        isForced: name.isForced,
        isDefault: name.isDefault,
        matchesTitle: name.matchesTitle,
        file: Uri.file(entry.id),
      ),
    );
  } on FileSystemException {
    // A single file was chosen: its folder may not be readable.
    return const [];
  }
};

/// The subtitles beside [film] in a source, over the calls that the source
/// allows for its folders and small files.
SourceSubtitleList remoteSubtitles(
  ResourceRef film, {
  required Future<ResourceRef?> Function() parent,
  required Future<List<SourceEntry>> Function(
    ResourceRef folder,
    bool Function() wanted,
  )
  browse,
  required Future<List<int>> Function(ResourceRef file) read,
}) => (cancelled) async {
  var stopped = false;
  unawaited(cancelled.then((_) => stopped = true));
  final folder = await parent();
  if (folder == null || stopped) return const [];
  Future<List<SiblingFile>> list(ResourceRef folder) async => [
    for (final entry in await browse(folder, () => !stopped))
      (
        id: entry.ref.id,
        name: entry.name,
        isFolder: entry.isFolder,
        size: entry.size,
      ),
  ];
  final siblings = await list(folder);
  final entry = siblings.where((s) => s.id == film.id).firstOrNull;
  // Ids of cloud drives do not tell the name.
  final name = entry?.name ?? film.id.split('/').last;
  if (isAudioFileName(name)) return const [];
  return findSiblingSubtitles(
    filmName: name,
    siblings: siblings,
    children: (folder) => list(ResourceRef(film.instanceId, folder.id)),
    create: (file, name) => SourceSubtitle(
      id: file.id,
      name: file.name,
      language: name.language,
      isForced: name.isForced,
      isDefault: name.isDefault,
      matchesTitle: name.matchesTitle,
      read: (_) => read(ResourceRef(film.instanceId, file.id)),
    ),
  );
};
