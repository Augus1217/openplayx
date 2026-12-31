import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/controllers/subtitle_controller.dart';
import 'package:openplayx/capabilities/playback/models/subtitle_choice.dart';
import 'package:openplayx/core/capabilities/source_subtitle.dart';
import 'package:openplayx_playback/playback.dart';

import 'player_page_test.dart' show FakeBackend;

class _Backend extends FakeBackend {
  final files = <Uri>[];

  /// What the player could read of each file when it was added.
  final contents = <String>[];
  List<PlayerSubtitleTrack> tracks = const [];

  @override
  bool get supportsExternalSubtitles => true;

  @override
  Future<void> addExternalSubtitle(Uri file) async {
    contents.add(File.fromUri(file).readAsStringSync());
    files.add(file);
  }

  @override
  Future<List<PlayerSubtitleTrack>> getSubtitleTracks() async => [
    ...tracks,
    for (var i = 0; i < files.length; i++)
      PlayerSubtitleTrack(id: 20 + i, name: 'Track ${20 + i}'),
  ];
}

class _Choices implements SubtitleChoiceStore {
  SubtitleChoice? choice;
  @override
  SubtitleChoice? loadSubtitleChoice() => choice;
  @override
  void saveSubtitleChoice(SubtitleChoice choice) =>
      this.choice = SubtitleChoice.decode(choice.encode());
}

SourceSubtitle _subtitle(
  String name, {
  String? language,
  bool matchesTitle = false,
  SourceSubtitle? companion,
  Future<List<int>> Function(Future<void> cancelled)? read,
}) => SourceSubtitle(
  id: '/films/$name',
  name: name,
  language: language,
  matchesTitle: matchesTitle,
  companion: companion,
  read: read ?? (_) async => utf8.encode('text of $name'),
);

PlayerSubtitleTrack _track(int id, String language, {bool flagged = false}) =>
    PlayerSubtitleTrack(
      id: id,
      name: 'Embedded $id',
      language: language,
      isDefault: flagged,
      isForced: false,
    );

void main() {
  late _Backend backend;
  late _Choices choices;
  late SubtitleController subtitles;
  late List<String> languages;
  late SourceSubtitleList? list;
  Map<String, int>? loaded;
  var asked = 0;

  SubtitleController create() => SubtitleController(
    backend: backend,
    attempt: (action) async {
      try {
        await action();
        return true;
      } catch (_) {
        return false;
      }
    },
    currentRef: () => null,
    choices: choices,
    preferredLanguages: () => languages,
    sourceSubtitles: () {
      final source = list;
      return source == null
          ? null
          : (cancelled) {
              asked++;
              return source(cancelled);
            };
    },
    loadedFiles: () async => loaded,
  );

  setUp(() {
    backend = _Backend();
    choices = _Choices();
    languages = ['zh', 'en'];
    asked = 0;
    loaded = const {};
    list = null;
    subtitles = create();
  });
  var disposed = false;
  setUp(() => disposed = false);
  tearDown(() {
    if (!disposed) subtitles.dispose();
  });

  void offer(List<SourceSubtitle> found) => list = (_) async => found;
  String? shown() => subtitles.state.selected?.name;

  test(
    'a better language beside the media replaces the automatic pick',
    () async {
      backend.tracks = [_track(1, 'eng', flagged: true)];
      offer([_subtitle('Film.zh.srt', language: 'zh')]);
      expect(asked, 0);
      expect(await subtitles.restore(), isTrue);
      expect(shown(), 'Film.zh.srt');
      expect(backend.contents, ['text of Film.zh.srt']);
      expect(subtitles.state.external.single.language, 'zh');
      // Picked by itself, so not remembered.
      expect(choices.choice, isNull);
    },
  );

  test('the media\'s own track wins a tie and is not read over', () async {
    backend.tracks = [_track(1, 'zho')];
    offer([_subtitle('Film.zh.srt', language: 'zh')]);
    await subtitles.restore();
    expect(shown(), 'Embedded 1');
    expect(backend.files, isEmpty);
    expect(subtitles.state.external.single.name, 'Film.zh.srt');
  });

  test('a file named like the film is shown, unless off by default', () async {
    offer([_subtitle('Film.srt', matchesTitle: true)]);
    await subtitles.restore();
    expect(shown(), 'Film.srt');

    subtitles.reset();
    backend.files.clear();
    subtitles.defaultLanguage = 'off';
    await subtitles.restore();
    expect(subtitles.state.isOff, isTrue);
    expect(subtitles.state.external, hasLength(1));
  });

  test('a choice made while the source is read stays', () async {
    backend.tracks = [_track(1, 'eng', flagged: true)];
    final reply = Completer<List<SourceSubtitle>>();
    list = (_) => reply.future;
    final restored = subtitles.restore();
    await pumpEventQueue();
    await subtitles.turnOff();
    reply.complete([_subtitle('Film.zh.srt', language: 'zh')]);
    await restored;
    expect(subtitles.state.isOff, isTrue);
    expect(choices.choice, isA<OffChoice>());
    expect(backend.files, isEmpty);
  });

  test('a chosen one is remembered and read again', () async {
    languages = [];
    backend.tracks = [_track(1, 'eng', flagged: true)];
    offer([_subtitle('Film.fr.srt', language: 'fr'), _subtitle('Film.de.srt')]);
    await subtitles.restore();
    expect(shown(), 'Embedded 1');
    final option = subtitles.state.external.first;
    expect(await subtitles.choose(option.key), isTrue);
    expect(shown(), 'Film.fr.srt');
    expect(choices.choice, isA<SourceSubtitleChoice>());

    subtitles.reset();
    backend.files.clear();
    await subtitles.restore();
    expect(shown(), 'Film.fr.srt');
  });

  test('the copy goes with the media', () async {
    offer([
      _subtitle(
        'Film.idx',
        matchesTitle: true,
        companion: _subtitle('Film.sub'),
      ),
    ]);
    await subtitles.restore();
    final copy = File.fromUri(backend.files.single);
    final pictures = File(copy.path.replaceFirst(RegExp(r'idx$'), 'sub'));
    expect(pictures.readAsStringSync(), 'text of Film.sub');
    subtitles.reset();
    for (var i = 0; i < 50 && copy.parent.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(copy.parent.existsSync(), isFalse);
  });

  test('a failed listing or file is tried again, playback goes on', () async {
    var fail = true;
    list = (_) async => fail
        ? throw const SocketException('gone')
        : [
            _subtitle(
              'Film.srt',
              read: (_) async => fail ? throw StateError('gone') : [65],
            ),
          ];
    expect(await subtitles.restore(), isFalse);
    expect(subtitles.state.external, isEmpty);
    fail = false;
    await subtitles.refresh();
    await pumpEventQueue();
    final key = subtitles.state.external.single.key;
    fail = true;
    expect(await subtitles.choose(key), isFalse);
    expect(subtitles.state.option(key)!.loading, isFalse);
    fail = false;
    expect(await subtitles.choose(key), isTrue);
  });

  for (final (name, leave) in [
    ('another media', () => subtitles.reset()),
    (
      'closing the player',
      () {
        disposed = true;
        subtitles.dispose();
      },
    ),
  ]) {
    testWidgets('$name ends a listing that does not answer', (tester) async {
      // One whose futures are on the clock of the test.
      subtitles.dispose();
      subtitles = create();
      var ended = 0;
      list = (cancelled) {
        unawaited(cancelled.then((_) => ended++));
        return Completer<List<SourceSubtitle>>().future;
      };
      final restored = subtitles.restore();
      await tester.pump();
      expect((asked, ended), (1, 0));
      leave();
      await tester.pump();
      // The test fails as well when a timer is left behind.
      expect(await restored, isFalse);
      expect(ended, 1);
      if (name == 'closing the player') return;
      // The next media is listed on its own.
      offer([_subtitle('Next.srt')]);
      await subtitles.restore();
      expect(subtitles.state.external.single.name, 'Next.srt');
    });

    testWidgets('$name ends a file that does not arrive', (tester) async {
      // One whose futures are on the clock of the test.
      subtitles.dispose();
      subtitles = create();
      var ended = 0;
      languages = [];
      offer([
        _subtitle(
          'Film.fr.srt',
          read: (cancelled) {
            unawaited(cancelled.then((_) => ended++));
            return Completer<List<int>>().future;
          },
        ),
      ]);
      await subtitles.restore();
      final chosen = subtitles.choose(subtitles.state.external.single.key);
      await tester.pump();
      expect(ended, 0);
      leave();
      await tester.pump();
      expect(await chosen, isFalse);
      expect(ended, 1);
      expect(backend.files, isEmpty);
    });
  }

  testWidgets('a source that never answers is given up', (tester) async {
    subtitles.dispose();
    subtitles = create();
    var ended = 0;
    list = (cancelled) {
      unawaited(cancelled.then((_) => ended++));
      return Completer<List<SourceSubtitle>>().future;
    };
    final restored = subtitles.restore();
    await tester.pump(const Duration(seconds: 61));
    expect(await restored, isFalse);
    expect(ended, 1);
  });

  group('a local file', () {
    late Directory dir;
    late SourceSubtitle local;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('opx_local_subtitle_');
      final file = File('${dir.path}/Film.srt')..writeAsStringSync('local');
      local = SourceSubtitle(
        id: file.path,
        name: 'Film.srt',
        matchesTitle: true,
        file: file.uri,
      );
      offer([local]);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('that the player loaded itself is shown but listed once', () async {
      backend.tracks = [
        const PlayerSubtitleTrack(
          id: 3,
          name: 'Film.srt',
          isDefault: false,
          isForced: false,
        ),
      ];
      loaded = {'${dir.path}/Film.srt': 3};
      await subtitles.restore();
      expect(subtitles.state.options, hasLength(1));
      expect(subtitles.state.selected?.playerId, 3);
      expect(backend.files, isEmpty);
    });

    test('is used where it is and never deleted', () async {
      await subtitles.restore();
      expect(backend.files.single.toFilePath(), '${dir.path}/Film.srt');
      subtitles.reset();
      await pumpEventQueue();
      expect(File('${dir.path}/Film.srt').existsSync(), isTrue);
    });

    test('is left to a player that finds it without telling', () async {
      loaded = null;
      await subtitles.restore();
      expect(subtitles.state.options, isEmpty);
    });
  });
}
