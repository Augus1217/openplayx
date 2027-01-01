import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/models/subtitle_language.dart';
import 'package:openplayx/capabilities/playback/models/subtitle_state.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/files/local_media_picker.dart';
import 'package:openplayx/presentation/player/player_page.dart';
import 'package:openplayx/presentation/player/widgets/player_widgets.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/capabilities/speech/recognized_subtitles.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_action.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx_playback/playback.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../../support/player_harness.dart';
import '../../support/series_library.dart';
import 'player_page_test.dart' show FakeBackend;
import '../../support/shown_controls.dart';

/// Fake player that accepts external subtitle files like libVLC: the added
/// file becomes a new selectable track.
class _ExternalBackend extends FakeBackend {
  final added = <Uri>[];
  @override
  bool get supportsExternalSubtitles => true;
  @override
  Future<void> addExternalSubtitle(Uri file) async => added.add(file);
  @override
  Future<List<PlayerSubtitleTrack>> getSubtitleTracks() async => [
    ...await super.getSubtitleTracks(),
    for (var i = 0; i < added.length; i++)
      PlayerSubtitleTrack(id: 20 + i, name: 'Track ${20 + i}'),
  ];
}

void _schema(Database db) {
  db.execute('''CREATE TABLE IF NOT EXISTS media_artifacts (
    id TEXT PRIMARY KEY, task_id TEXT NOT NULL, kind TEXT NOT NULL,
    path TEXT NOT NULL, name TEXT NOT NULL, bytes INTEGER NOT NULL,
    created INTEGER NOT NULL)''');
  db.execute('''CREATE TABLE IF NOT EXISTS subtitle_bindings (
    id TEXT PRIMARY KEY, task_id TEXT NOT NULL, subtitle_artifact_id TEXT NOT NULL,
    transcript_artifact_id TEXT, resource_source TEXT NOT NULL,
    resource_item TEXT NOT NULL, fingerprint TEXT, track_index INTEGER,
    range_start_ms INTEGER NOT NULL, range_end_ms INTEGER NOT NULL,
    partial INTEGER NOT NULL, language TEXT, backend TEXT, model_id TEXT,
    model_revision TEXT, preset_revision INTEGER, format TEXT NOT NULL,
    created INTEGER NOT NULL)''');
}

void _bind(
  Database db,
  String id,
  String path,
  String item, {
  bool partial = true,
}) {
  db.execute('INSERT INTO media_artifacts VALUES (?,?,?,?,?,?,?)', [
    'a-$id',
    't',
    'subtitle',
    path,
    'x.srt',
    10,
    0,
  ]);
  db.execute(
    '''INSERT INTO subtitle_bindings (id,task_id,subtitle_artifact_id,resource_source,
       resource_item,range_start_ms,range_end_ms,partial,language,backend,model_id,format,created)
       VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)''',
    [
      id,
      't',
      'a-$id',
      '@local',
      item,
      0,
      60000,
      partial ? 1 : 0,
      'en',
      'embedded',
      'whisper-base-multilingual',
      'srt',
      1700000000000,
    ],
  );
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('opx_rec_sub'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test(
    'lists saved subtitles of exactly this resource; missing files skipped',
    () {
      final db = sqlite3.openInMemory();
      expect(
        recognizedSubtitles(db, const ResourceRef('@local', '/a.mkv')),
        isEmpty,
      );
      _schema(db);
      final file = File('${tmp.path}/a.srt')
        ..writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nhi\n');
      _bind(db, 'b1', file.path, '/a.mkv');
      _bind(db, 'b2', '${tmp.path}/gone.srt', '/a.mkv');
      _bind(db, 'b3', file.path, '/other.mkv');
      final list = recognizedSubtitles(
        db,
        const ResourceRef('@local', '/a.mkv'),
      );
      expect(list.map((s) => s.bindingId), ['b1']);
      expect(list.single.partial, isTrue);
      db.close();
    },
  );

  testWidgets('television rows tell languages and sources', (tester) async {
    final library = SeriesLibrary.season(1);
    addTearDown(library.service.close);
    final db = library.service.db;
    _schema(db);
    final srt = File('${tmp.path}/rec.srt')
      ..writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nhi\n');
    final item = SeriesLibrary.ref(1).id;
    _bind(db, 'part', srt.path, item);
    _bind(db, 'loaded', srt.path, item, partial: false);
    db
      ..execute("UPDATE subtitle_bindings SET resource_source='test'")
      ..execute(
        "UPDATE subtitle_bindings SET backend='opensubtitles', model_id=NULL "
        "WHERE id='loaded'",
      );
    final h = await PlayerHarness.open(
      tester,
      AppInteraction.tv,
      library: library.service,
    );
    h.backend
      ..externalSubtitles = true
      ..audioTracks = const [
        PlayerAudioTrack(id: 1, name: 'Commentary', language: 'jpn'),
        PlayerAudioTrack(id: 2, name: 'Plain'),
      ]
      ..subtitleTracks = [
        const PlayerSubtitleTrack(id: 1, name: 'SDH', language: 'eng'),
        for (var i = 2; i < 12; i++) PlayerSubtitleTrack(id: i, name: 'S$i'),
      ];
    await h.page.playSelectionShown(
      SourceSelection(
        's1e1.mkv',
        PlayableStream(Uri.https('media.example.test', '/e1')),
        ref: SeriesLibrary.ref(1),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
    final l = h.page.l;
    List<String?> texts(String id) => [
      for (final text in tester.widgetList<Text>(
        find.descendant(
          of: find.byKey(ValueKey('tv-option-$id')),
          matching: find.byType(Text),
        ),
      ))
        text.data,
    ];

    await h.focusTv('audio');
    await h.press(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(texts('audio-1'), [
      'Commentary',
      languageDisplayName('jpn', l.localeName),
    ]);
    expect(texts('audio-2'), ['Plain']);
    await h.press(LogicalKeyboardKey.goBack);
    await tester.pumpAndSettle();

    await h.focusTv('subtitles');
    await h.press(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
    expect(texts('subtitle-embedded:1'), [
      'SDH',
      languageDisplayName('eng', l.localeName),
    ]);
    String key(String id) => 'subtitle-${SubtitleOption.recognizedKey(id)}';
    expect(
      texts(key('part')).last,
      contains(l.recognizedSubtitlePartial('00:00', '01:00')),
    );
    expect(texts(key('loaded')).last, contains(l.onlineSubtitles));

    // The remote still reaches the last row, which is then in view.
    final last = find.byKey(ValueKey('tv-option-${key('loaded')}'));
    bool focused() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<TvAction>()
            ?.key ==
        tester.widget(last).key;
    for (var i = 0; i < 16 && !focused(); i++) {
      await h.press(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
    }
    expect(focused(), isTrue);
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'subtitle sheet shows recognised entries after embedded ones; selecting loads once',
    (tester) async {
      final library = LibraryService(sqlite3.openInMemory());
      addTearDown(library.close);
      _schema(library.db);
      final srt = File('${tmp.path}/rec.srt')
        ..writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nhi\n');
      _bind(library.db, 'b1', srt.path, '/demo.mp4');
      final backend = _ExternalBackend();
      await tester.pumpWidget(
        TestApp(
          home: PlayerPage(
            backend: backend,
            libraryService: library,
            pickMedia: () async =>
                LocalMedia(Uri.file('/demo.mp4'), 'demo.mp4'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester
          .state<PlayerPageState>(find.byType(PlayerPage))
          .openFileShown();
      // Tracking resolves the local path with real file IO.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('更多播放设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('字幕'));
      await tester.pumpAndSettle();
      expect(find.text('简体中文'), findsOneWidget); // embedded tracks stay
      expect(find.text('识别字幕'), findsOneWidget);
      expect(find.textContaining('识别 · '), findsOneWidget); // badge
      expect(find.textContaining('部分 00:00–01:00'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('recognized-b1')));
      await tester.pumpAndSettle();
      expect(backend.added, [Uri.file(srt.path)]);

      // Re-opening: the loaded copy is not listed again as an embedded track,
      // and selecting the recognised entry again switches without re-adding.
      await tester.tapAt(const Offset(10, 300)); // outside the sheet
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('更多播放设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('字幕'));
      await tester.pumpAndSettle();
      expect(find.text('Track 20'), findsNothing);
      await tester.tap(find.text('简体中文'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('recognized-b1')));
      await tester.pumpAndSettle();
      expect(backend.added, hasLength(1));
      // 5: English, picked automatically for the test's en system locale.
      expect(backend.subtitleSelections, [5, 2, 20]);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('players without external subtitle support do not list them', (
    tester,
  ) async {
    final library = LibraryService(sqlite3.openInMemory());
    addTearDown(library.close);
    _schema(library.db);
    final srt = File('${tmp.path}/rec.srt')..writeAsStringSync('x');
    _bind(library.db, 'b1', srt.path, '/demo.mp4');
    await tester.pumpWidget(
      TestApp(
        home: PlayerPage(
          backend: FakeBackend(),
          libraryService: library,
          pickMedia: () async => LocalMedia(Uri.file('/demo.mp4'), 'demo.mp4'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester
        .state<PlayerPageState>(find.byType(PlayerPage))
        .openFileShown();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更多播放设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('字幕'));
    await tester.pumpAndSettle();
    expect(find.text('识别字幕'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('assistant shows the newest saved subtitle, a named one, or '
      'none', (tester) async {
    final library = LibraryService(sqlite3.openInMemory());
    addTearDown(library.close);
    _schema(library.db);
    final srt = File('${tmp.path}/rec.srt')
      ..writeAsStringSync('1\n00:00:01,000 --> 00:00:02,000\nhi\n');
    _bind(library.db, 'b1', srt.path, '/demo.mp4');
    final backend = _ExternalBackend();
    await tester.pumpWidget(
      TestApp(
        home: PlayerPage(
          backend: backend,
          libraryService: library,
          pickMedia: () async => LocalMedia(Uri.file('/demo.mp4'), 'demo.mp4'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PlayerPageState>(find.byType(PlayerPage));
    await state.openFileShown();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    final session = state.assistantSnapshot()['session_id'];

    Future<Map<String, dynamic>> control(Map<String, dynamic> args) async {
      late Map<String, dynamic> result;
      await tester.runAsync(() async {
        result = await state.assistantControl('set_subtitle', {
          'session_id': session,
          ...args,
        });
      });
      await tester.pumpAndSettle();
      return result;
    }

    expect((await control({}))['subtitle'], {
      'kind': 'recognized',
      'binding_id': 'b1',
    });
    expect(backend.added, [Uri.file(srt.path)]);
    expect((await control({'off': true}))['subtitle'], {'kind': 'off'});
    await control({'binding_id': 'b1'});
    expect(backend.added, hasLength(1)); // switched back without re-adding
    Object? error;
    await tester.runAsync(() async {
      try {
        await state.assistantControl('set_subtitle', {
          'session_id': session,
          'binding_id': 'other',
        });
      } catch (e) {
        error = e;
      }
    });
    expect(error, isA<StateError>());
    expect((error as StateError).message, 'subtitleNotFound');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the chosen subtitle comes back when the file plays again', (
    tester,
  ) async {
    final library = LibraryService(sqlite3.openInMemory());
    addTearDown(library.close);
    final backend = _ExternalBackend();
    await tester.pumpWidget(
      TestApp(
        home: PlayerPage(
          backend: backend,
          libraryService: library,
          pickMedia: () async => LocalMedia(Uri.file('/demo.mp4'), 'demo.mp4'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PlayerPageState>(find.byType(PlayerPage));
    Future<void> open() async {
      await state.openFileShown();
      // Tracking resolves the local path with real file IO.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pumpAndSettle();
    }

    await open();
    // Nothing remembered yet: English, for the test's en system locale.
    expect(backend.subtitleSelections, [5]);
    await tester.tap(find.byTooltip('更多播放设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('字幕'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('简体中文').last);
    await tester.pumpAndSettle();
    expect(backend.subtitleSelections, [5, 2]);
    await tester.tapAt(const Offset(10, 300)); // close the sheet
    await tester.pumpAndSettle();

    // The remembered choice wins over the automatic pick.
    await open();
    expect(backend.subtitleSelections, [5, 2, 2]);
    await tester.tap(find.byTooltip('更多播放设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('字幕'));
    await tester.pumpAndSettle();
    final row = tester.widget<PlayerMenuRow>(
      find.byKey(const ValueKey('subtitle-embedded:2')),
    );
    expect(row.selected, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
}
