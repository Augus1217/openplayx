import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:openplayx/app/app.dart';
import 'package:openplayx/assistant/voice/source_voice_service.dart';
import 'package:openplayx/assistant/voice/voice_service.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/l10n/app_locale.dart';
import 'package:openplayx/presentation/settings/app_theme_controller.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/components/forms/secret_input.dart';
import 'package:openplayx/presentation/shared/components/forms/settings_text_input.dart';
import 'package:openplayx/presentation/sources/add_video_page.dart';
import 'package:openplayx/presentation/sources/controllers/source_voice_controller.dart';
import 'package:openplayx/presentation/sources/source_instance_form.dart';

import '../../app_test_host.dart';
import 'source_flow_test.dart' show MemorySources;

class FakeRecorder implements VoiceRecorder {
  FakeRecorder({this.supported = true});
  @override
  final bool supported;
  int starts = 0, stops = 0;
  bool disposed = false;
  String? failure;
  Completer<void>? permission;
  @override
  Stream<double> get levels => const Stream.empty();
  @override
  Future<void> start() async {
    starts++;
    await permission?.future;
    if (failure case final code?) throw VoiceFailure(code);
  }

  @override
  Future<Uint8List> stop() async {
    stops++;
    return Uint8List(100);
  }

  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async => disposed = true;
}

class FakeRecognizer implements SourceVoiceRecognizer {
  SourceVoiceDraft? draft;
  String? failure, language;
  int calls = 0;
  SourceVoiceDraft? current;
  bool cancelled = false;
  Completer<void>? pending;
  @override
  Future<SourceVoiceDraft?> recognize(
    Uint8List audio,
    String language, {
    SourceVoiceDraft? current,
  }) async {
    calls++;
    this.current = current;
    this.language = language;
    await pending?.future;
    if (failure case final code?) throw VoiceFailure(code);
    return draft;
  }

  @override
  void cancel() => cancelled = true;
}

const heard = SourceVoiceDraft(
  kind: SourceKind.jellyfin,
  address: '192.168.1.10',
  port: 8920,
  username: 'admin',
  password: 'K#3',
);

void main() {
  group('cloud recognizer', () {
    Future<SourceVoiceDraft?> ask(
      int status,
      Object body, {
      void Function(http.Request)? check,
      SourceVoiceDraft? current,
    }) => CloudSourceVoiceRecognizer(
      client: () => MockClient((request) async {
        check?.call(request);
        return http.Response.bytes(
          utf8.encode(body is String ? body : jsonEncode(body)),
          status,
        );
      }),
    ).recognize(Uint8List(100), 'zh', current: current);

    Matcher fails(String code) =>
        throwsA(isA<VoiceFailure>().having((e) => e.code, 'code', code));

    test('sends one WAV with the language and reads the fields', () async {
      final draft = await ask(
        200,
        {
          'transcript': '…',
          'intent': 'configure',
          'sourceType': 'smb',
          'address': ' nas.local ',
          'port': null,
          'username': '家',
          'password': '',
        },
        check: (request) {
          expect(request.url.path, '/v1/audio/source-config');
          final body = latin1.decode(request.bodyBytes);
          expect(body, contains('name="language"\r\n\r\nzh\r\n'));
          expect(body, contains('name="file"; filename="voice.wav"'));
          expect(body, isNot(contains('name="current"')));
        },
      );
      expect(draft!.kind, SourceKind.smb);
      expect(draft.address, 'nas.local');
      expect(draft.username, '家');
      expect(draft.port, isNull);
      expect(draft.password, isNull);
    });

    test('sends the values a correction refers to', () async {
      await ask(
        200,
        {'username': 'app-test'},
        current: const SourceVoiceDraft(port: 445, username: 'app_test'),
        check: (request) => expect(
          latin1.decode(request.bodyBytes),
          contains(
            'name="current"\r\n\r\n{"port":"445","username":"app_test"}\r\n',
          ),
        ),
      );
    });

    test('a request for privacy returns no fields', () async {
      expect(
        await ask(200, {'intent': 'enable_privacy', 'password': 'x'}),
        isNull,
      );
    });

    test('maps failures', () async {
      await expectLater(ask(200, {'intent': 'other'}), fails('nothingHeard'));
      await expectLater(
        ask(422, {'error': <String, Object?>{}}),
        fails('empty'),
      );
      await expectLater(ask(413, ''), fails('tooLarge'));
      await expectLater(ask(429, ''), fails('unavailable'));
      await expectLater(
        ask(429, {
          'error': {'code': 'rate_limit_exceeded'},
        }),
        fails('unavailable'),
      );
      await expectLater(
        ask(429, {
          'error': {'code': 'platform_quota_exceeded'},
        }),
        fails('dailyQuotaExceeded'),
      );
      await expectLater(ask(503, ''), fails('unavailable'));
      await expectLater(ask(502, 'error code: 502'), fails('recognition'));
      await expectLater(ask(200, 'not json'), fails('recognition'));
    });
  });

  late FakeRecorder recorder;
  late FakeRecognizer recognizer;
  late SourceVoice voice;
  late MemorySources sources;
  late int recorderLookups;
  setUp(() {
    recorder = FakeRecorder();
    recognizer = FakeRecognizer()..draft = heard;
    recorderLookups = 0;
    voice = SourceVoice(
      recorder: () {
        recorderLookups++;
        return recorder;
      },
      recognizer: () => recognizer,
    );
    sources = MemorySources();
  });

  Finder key(String value) => find.byKey(ValueKey(value));

  Future<void> pump(
    WidgetTester tester,
    Widget page, {
    bool television = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = television
        ? const Size(1280, 720)
        : const Size(390, 1600);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppExperience(
        television: television,
        child: TestApp(home: page),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> pumpForm(
    WidgetTester tester, [
    SourceKind kind = SourceKind.jellyfin,
  ]) => pump(
    tester,
    SourceInstanceForm(
      manager: sources,
      initialKind: kind,
      providerSelected: true,
      voice: voice,
    ),
  );

  Future<void> tap(WidgetTester tester, String value) async {
    await tester.ensureVisible(key(value));
    await tester.tap(key(value));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  String field(WidgetTester tester, String label) => tester
      .widget<SettingsTextInput>(find.widgetWithText(SettingsTextInput, label))
      .controller
      .text;

  testWidgets('records only after the notice is confirmed, then fills', (
    tester,
  ) async {
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    expect(find.textContaining('Microsoft Azure'), findsOneWidget);
    expect(recorder.starts, 0);

    await tap(tester, 'source-voice-confirm');
    expect(recorder.starts, 1);
    expect(recognizer.calls, 0);

    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(recognizer.calls, 1);
    expect(recognizer.language, 'zh');
    expect(key('source-voice-dialog'), findsNothing);
    expect(key('source-voice-filled'), findsOneWidget);
    expect(field(tester, '192.168.1.10'), '192.168.1.10');
    // A port other than the usual one is shown for checking too.
    expect(field(tester, '8920'), '8920');
    await tap(tester, 'source-continue');
    expect(field(tester, 'admin'), 'admin');
    final secret = find.byType(SecretInput);
    expect(tester.widget<SecretInput>(secret).controller.text, 'K#3');
    expect(
      tester
          .widget<EditableText>(
            find.descendant(of: secret, matching: find.byType(EditableText)),
          )
          .obscureText,
      isFalse,
    );
    expect(sources.saved, isEmpty);
    expect(recorder.disposed, isTrue);
  });

  testWidgets('cancelling the notice records nothing', (tester) async {
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-cancel');
    await tester.pumpAndSettle();
    expect(recorder.starts, 0);
    expect(recognizer.calls, 0);
    expect(key('source-voice-filled'), findsNothing);
    expect(key('source-continue'), findsOneWidget);
  });

  testWidgets('cancelling while recording sends nothing', (tester) async {
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-cancel');
    await tester.pumpAndSettle();
    expect(recorder.disposed, isTrue);
    expect(recognizer.calls, 0);
    expect(key('source-voice-filled'), findsNothing);
  });

  testWidgets('cancelling while recognizing leaves the form alone', (
    tester,
  ) async {
    recognizer.pending = Completer();
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tap(tester, 'source-voice-cancel');
    recognizer.pending!.complete();
    await tester.pumpAndSettle();
    expect(recognizer.cancelled, isTrue);
    expect(find.byType(SourceInstanceForm), findsOneWidget);
    expect(key('source-voice-filled'), findsNothing);
  });

  testWidgets('a refused microphone is explained and can be retried', (
    tester,
  ) async {
    recorder.failure = 'permission';
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    expect(find.textContaining('麦克风权限被拒绝'), findsOneWidget);
    recorder.failure = null;
    await tap(tester, 'source-voice-retry');
    expect(key('source-voice-finish'), findsOneWidget);
    expect(recorder.starts, 2);
  });

  testWidgets('a used-up daily quota offers no retry, only closing', (
    tester,
  ) async {
    recognizer.failure = 'dailyQuotaExceeded';
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(find.textContaining('今天的语音识别次数已用完'), findsOneWidget);
    expect(key('source-voice-retry'), findsNothing);
    expect(key('source-voice-cancel'), findsNothing);
    // A remote closes it without moving the focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(key('source-voice-dialog'), findsNothing);
    expect(find.byType(SourceInstanceForm), findsOneWidget);
    expect(recorder.starts, 1);
  });

  testWidgets('a temporary failure can be retried', (tester) async {
    recognizer.failure = 'unavailable';
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(find.textContaining('语音识别暂时不可用'), findsOneWidget);
    expect(key('source-voice-retry'), findsOneWidget);
  });

  testWidgets('stops and recognizes by itself at the time limit', (
    tester,
  ) async {
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tester.pump(maxVoiceRecordingDuration);
    await tester.pumpAndSettle();
    expect(recorder.stops, 1);
    expect(key('source-voice-filled'), findsOneWidget);
  });

  testWidgets('what was not heard keeps the typed value', (tester) async {
    recognizer.draft = const SourceVoiceDraft(username: 'new');
    await pumpForm(tester);
    await tester.enterText(find.byType(EditableText).first, 'typed.local');
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(field(tester, 'typed.local'), 'typed.local');
    await tap(tester, 'source-continue');
    expect(field(tester, 'new'), 'new');
  });

  testWidgets('a second recording corrects the first, without typed values', (
    tester,
  ) async {
    await pump(
      tester,
      SourceInstanceForm(
        manager: sources,
        initialKind: SourceKind.jellyfin,
        providerSelected: true,
        voice: voice,
        voiceDraft: heard,
      ),
    );
    await tap(tester, 'source-continue');
    await tester.enterText(find.byType(SecretInput), 'typed secret');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    recognizer.draft = const SourceVoiceDraft(username: 'admin-2');
    await tap(tester, 'source-voice-fill');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(recognizer.current!.fields, {
      'address': '192.168.1.10',
      'port': '8920',
      'username': 'admin',
    });
    expect(field(tester, '192.168.1.10'), '192.168.1.10');
    await tap(tester, 'source-continue');
    expect(field(tester, 'admin-2'), 'admin-2');
  });

  testWidgets('hidden without a recorder and where it cannot help', (
    tester,
  ) async {
    await pumpForm(tester, SourceKind.dlna);
    expect(key('source-voice-fill'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    recorder = FakeRecorder(supported: false);
    await pumpForm(tester);
    expect(key('source-voice-fill'), findsNothing);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.macOS]) {
    testWidgets('source voice is unavailable on $platform', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      await pump(
        tester,
        AddVideoPage(sources: sources, voice: voice),
        television: false,
      );
      expect(key('add-video-voice'), findsNothing);
      await tap(tester, 'add-video-smb');
      await tester.pumpAndSettle();
      expect(find.byType(SourceInstanceForm), findsOneWidget);
      expect(key('source-voice-fill'), findsNothing);
      expect(recorderLookups, 0);
    });
  }

  testWidgets('the add page opens the heard type, filled in', (tester) async {
    await pump(tester, AddVideoPage(sources: sources, voice: voice));
    await tap(tester, 'add-video-voice');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(find.byType(SourceInstanceForm), findsOneWidget);
    expect(key('source-voice-filled'), findsOneWidget);
    await tap(tester, 'source-continue');
    expect(field(tester, 'admin'), 'admin');
    expect(sources.saved, isEmpty);
  });

  testWidgets('without a type the add page keeps it for the chosen form', (
    tester,
  ) async {
    recognizer.draft = const SourceVoiceDraft(address: 'nas.local');
    await pump(tester, AddVideoPage(sources: sources, voice: voice));
    await tap(tester, 'add-video-voice');
    await tap(tester, 'source-voice-confirm');
    await tap(tester, 'source-voice-finish');
    await tester.pumpAndSettle();
    expect(key('source-voice-choose-type'), findsOneWidget);
    await tap(tester, 'add-video-smb');
    await tester.pumpAndSettle();
    expect(field(tester, 'nas.local'), 'nas.local');
  });

  testWidgets('a remote confirms and finishes without moving the focus', (
    tester,
  ) async {
    await pumpForm(tester);
    await tap(tester, 'source-voice-fill');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 400));
    expect(recorder.starts, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(key('source-voice-filled'), findsOneWidget);
  });

  for (final size in const [Size(360, 640), Size(960, 540)]) {
    testWidgets('the notice fits $size in every language', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        final manifest = jsonDecode(
          await rootBundle.loadString('FontManifest.json'),
        );
        for (final entry in manifest as List) {
          final loader = FontLoader(entry['family'] as String);
          for (final font in entry['fonts'] as List) {
            loader.addFont(
              rootBundle.load(Uri.decodeFull(font['asset'] as String)),
            );
          }
          await loader.load();
        }
      });
      for (final locale in appLanguageNames.keys) {
        final tag = locale.toLanguageTag();
        await tester.pumpWidget(
          AppExperience(
            television: true,
            child: OpenPlayXApp(
              key: UniqueKey(),
              appearance: AppThemeController(initialLanguage: tag),
              home: SourceInstanceForm(
                manager: sources,
                initialKind: SourceKind.jellyfin,
                providerSelected: true,
                voice: voice,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tap(tester, 'source-voice-fill');
        await tester.pumpAndSettle();
        final screen = Offset.zero & size;
        for (final button in ['source-voice-cancel', 'source-voice-confirm']) {
          final rect = tester.getRect(key(button));
          expect(
            screen.contains(rect.topLeft) && screen.contains(rect.bottomRight),
            isTrue,
            reason: '$tag $button $rect',
          );
        }
        // A remote cannot scroll the dialog: all of the notice must show.
        // Scripts missing from the test fonts are drawn wider than real ones.
        if (!const {'hi', 'ar'}.contains(locale.languageCode)) {
          expect(
            tester.getRect(find.textContaining('Microsoft Azure')).bottom,
            lessThanOrEqualTo(tester.getRect(key('source-voice-confirm')).top),
            reason: tag,
          );
        }
        expect(tester.takeException(), isNull, reason: tag);
        await tester.pumpWidget(const SizedBox());
      }
    });
  }
}
