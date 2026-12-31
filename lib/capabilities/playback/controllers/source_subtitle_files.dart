import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:openplayx_playback/playback.dart';

import '../../../core/capabilities/source_subtitle.dart';
import '../adapters/video_decoding.dart' show mpvProperties;
import '../models/source_subtitle_file.dart';
import '../models/subtitle_choice.dart';
import '../models/subtitle_language.dart';
import '../models/subtitle_state.dart';

/// Subtitle files beside a local video that the player loaded by itself, as
/// path and track id. Null when the player does not tell: libVLC finds such
/// files too, but names no file.
Future<Map<String, int>?> loadedSubtitleFiles(PlayerBackend backend) async {
  final property = mpvProperties(backend);
  if (property == null) return null;
  final tracks = jsonDecode(await property('track-list'));
  return {
    if (tracks is List)
      for (final track in tracks.whereType<Map<String, dynamic>>())
        if (track case {
          'type': 'sub',
          'external-filename': final String file,
          'id': final int id,
        })
          _path(file): id,
  };
}

String _path(String file) {
  final uri = file.startsWith('file:') ? Uri.tryParse(file) : null;
  final path = uri?.toFilePath() ?? file;
  return Platform.isWindows ? path.replaceAll('\\', '/').toLowerCase() : path;
}

/// The subtitles that the source keeps beside the current media, and the
/// copies made of them for the player.
class SourceSubtitleFiles {
  SourceSubtitleFiles(this.source, this.loaded);

  /// Lists those of the current media; null when its source has none.
  final SourceSubtitleList? Function() source;

  /// See [loadedSubtitleFiles].
  final Future<Map<String, int>?> Function() loaded;

  List<SourceSubtitleFile> files = const [];

  /// Tracks of the player that are one of the source's files, by its key.
  Map<String, int> playerTracks = const {};
  Future<bool>? _listing;
  bool _listed = false;
  int _media = 0;
  Future<Directory>? _copies;
  int _copy = 0;

  static final _folder = Directory(
    '${Directory.systemTemp.path}/openplayx-source-subtitles',
  );

  /// Lists once per media, again after a failure. False when it failed or
  /// the media changed meanwhile.
  Future<bool> list() {
    if (_listed) return Future.value(true);
    if (_listing case final listing?) return listing;
    late final Future<bool> listing;
    return _listing = listing = _list().whenComplete(() {
      if (identical(_listing, listing)) _listing = null;
    });
  }

  /// Ends the unfinished requests of the media, see [_request].
  var _cancelled = Completer<void>();

  /// Runs a request to the source until it answers, takes too long or the
  /// media is left. Whichever comes first, neither the request nor a timer
  /// goes on for it.
  Future<T> _request<T>(Future<T> Function(Future<void> cancelled) send) {
    final result = Completer<T>(), stop = Completer<void>();
    void end(Object error) {
      if (!stop.isCompleted) stop.complete();
      if (!result.isCompleted) result.completeError(error);
    }

    final limit = Timer(
      const Duration(seconds: 60),
      () => end(TimeoutException('Source subtitles')),
    );
    unawaited(
      _cancelled.future.then((_) {
        limit.cancel();
        end(StateError('Media changed'));
      }),
    );
    unawaited(
      Future.sync(() => send(stop.future)).then<void>(
        (value) {
          limit.cancel();
          if (!result.isCompleted) result.complete(value);
        },
        onError: (Object error, StackTrace trace) {
          limit.cancel();
          if (!result.isCompleted) result.completeError(error, trace);
        },
      ),
    );
    return result.future;
  }

  Future<bool> _list() async {
    final list = source(), media = _media;
    if (list == null) return false;
    try {
      final found = await _request(list);
      final loaded = found.any((s) => s.file != null)
          ? await this.loaded()
          : const <String, int>{};
      if (media != _media) return false;
      final result = <SourceSubtitleFile>[];
      final tracks = <String, int>{};
      for (final subtitle in found) {
        if (subtitle.file case final file?) {
          if (loaded == null) continue;
          final track = loaded[_path(file.toFilePath())];
          if (track != null) {
            tracks[SourceSubtitleFile.keyOf(subtitle)] = track;
          }
        }
        result.add(SourceSubtitleFile(subtitle));
      }
      files = result;
      playerTracks = tracks;
      return _listed = true;
    } catch (_) {
      // Playback goes on without them; the next listing tries again.
      return false;
    }
  }

  /// Makes [entry] a file that the player can read.
  Future<void> fetch(SourceSubtitleFile entry) async {
    final subtitle = entry.subtitle, media = _media;
    if (entry.local != null) return;
    if (subtitle.file case final file?) {
      entry.local = file;
      return;
    }
    final suffix = sourceSubtitleSuffix(subtitle.name) ?? 'srt';
    final contents = {suffix: await _read(subtitle)};
    if (subtitle.companion case final companion?) {
      contents['sub'] = await _read(companion);
    }
    if (media != _media) throw StateError('Media changed');
    final folder = await (_copies ??= _createFolder());
    final name = '${folder.path}/${_copy++}';
    for (final MapEntry(key: suffix, value: bytes) in contents.entries) {
      await File('$name.$suffix').writeAsBytes(bytes);
    }
    // [reset] deleted the folder, or will.
    if (media != _media) throw StateError('Media changed');
    entry.local = Uri.file('$name.$suffix');
  }

  static Future<Directory> _createFolder() async {
    await _folder.create(recursive: true);
    await _sweep();
    return _folder.createTemp('media-');
  }

  Future<List<int>> _read(SourceSubtitle subtitle) async {
    final bytes = await _request(subtitle.read!);
    if (bytes.isEmpty || bytes.length > maxSourceSubtitleBytes) {
      throw const FormatException('Unusable subtitle size');
    }
    return bytes;
  }

  /// Copies that a crash or a file still in use left behind.
  static Future<void> _sweep() async {
    final old = DateTime.now().subtract(const Duration(days: 1));
    await for (final entry in _folder.list(followLinks: false)) {
      try {
        if ((await entry.stat()).modified.isBefore(old)) {
          await entry.delete(recursive: true);
        }
      } catch (_) {
        // Next time.
      }
    }
  }

  static Future<void> _delete(Future<Directory> folder) async {
    try {
      await (await folder).delete(recursive: true);
    } catch (_) {
      // [_sweep] finds it later.
    }
  }

  /// Forgets the media and deletes its copies.
  void reset() {
    _media++;
    _cancelled.complete();
    _cancelled = Completer<void>();
    files = const [];
    playerTracks = const {};
    _listed = false;
    _listing = null;
    if (_copies case final copies?) unawaited(_delete(copies));
    _copies = null;
  }

  /// What to show in place of [state]'s automatic pick, null to keep it: the
  /// remembered [choice], a better match for [languages] (most preferred
  /// first; the media's own tracks win a tie), or else, when nothing matched
  /// a language, the file named exactly like the media. With [onlyChoice]
  /// just the first of these.
  String? pick(
    SubtitleState state, {
    required SubtitleChoice? choice,
    required List<String> languages,
    bool onlyChoice = false,
  }) {
    String key(SourceSubtitleFile file) {
      final key = SourceSubtitleFile.keyOf(file.subtitle);
      final track = playerTracks[key];
      return track == null ? key : SubtitleOption.embeddedKey(track);
    }

    if (choice is SourceSubtitleChoice) {
      final match =
          files.where((f) => f.subtitle.id == choice.id).firstOrNull ??
          files.where((f) => f.subtitle.name == choice.name).firstOrNull;
      if (match != null) return key(match);
    }
    if (onlyChoice) return null;
    final shown = subtitleLanguageBase(state.selected?.language);
    for (final language in languages) {
      final base = subtitleLanguageBase(language);
      if (base == null) continue;
      if (base == shown) return null;
      final match = files
          .where(
            (f) =>
                !f.subtitle.isForced &&
                subtitleLanguageBase(f.subtitle.language) == base,
          )
          .firstOrNull;
      if (match != null) return key(match);
    }
    if (state.selected?.isForced == true) return null;
    final named = files
        .where(
          (f) =>
              f.subtitle.language == null &&
              (f.subtitle.matchesTitle || f.subtitle.isDefault),
        )
        .firstOrNull;
    return named == null ? null : key(named);
  }
}
