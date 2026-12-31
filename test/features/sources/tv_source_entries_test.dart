import 'dart:async';
import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/capabilities/speech/asr_backend_config.dart';
import 'package:openplayx/capabilities/speech/asr_model_store.dart';
import 'package:openplayx/core/app_platform.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/cloud_oauth.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/l10n/l10n.dart';
import 'package:openplayx/presentation/settings/asr_settings_section.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/components/settings/settings_section.dart';
import 'package:openplayx/presentation/sources/add_video_page.dart';
import 'package:openplayx/presentation/sources/source_instance_form.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../app_test_host.dart';
import '../../data/sources/cloud_sources_test.dart' show Client, Response;
import 'source_flow_test.dart' show MemorySources;

const _smartTvs = ['tizen', 'webos', 'vega'];

class _PostClient extends Client {
  _PostClient(super.handler);
  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);
}

class _Picker extends FileSelectorPlatform {
  _Picker({this.directory});
  final String? directory;
  @override
  Future<String?> getDirectoryPath({
    String? initialDirectory,
    String? confirmButtonText,
  }) async => directory;
  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) => throw MissingPluginException();
}

Response _code() => Response(200, {
  'device_code': 'secret-device-code',
  'user_code': 'ABCD1234',
  'verification_uri': 'https://www.microsoft.com/link',
  'expires_in': 20,
  'interval': 5,
});
Response _error(String error) => Response(400, {'error': error});

Matcher _failure(String message) => throwsA(
  isA<PluginException>().having((e) => e.message, 'message', message),
);

void main() {
  tearDown(() => AppPlatform.debugOperatingSystem = null);

  SettingsRow row(WidgetTester tester, String key) =>
      tester.widget<SettingsRow>(find.byKey(ValueKey(key)));

  void usePicker(FileSelectorPlatform picker) {
    final previous = FileSelectorPlatform.instance;
    FileSelectorPlatform.instance = picker;
    addTearDown(() => FileSelectorPlatform.instance = previous);
  }

  /// Runs a device sign-in against [answers] of the token endpoint.
  Future<(CloudTokens?, List<Duration>)> deviceSignIn(
    List<FutureOr<Response> Function()> answers, {
    Future<void>? cancelled,
  }) async {
    final waits = <Duration>[];
    final tokens = await HttpOverrides.runZoned(
      () => CloudOAuth.signInWithDeviceCode(
        CloudOAuthApp(SourceKind.onedrive),
        onCode: (code) {
          expect(code.userCode, 'ABCD1234');
          expect('${code.verificationUri}', 'https://www.microsoft.com/link');
        },
        cancelled: cancelled,
        wait: (time) async => waits.add(time),
      ),
      createHttpClient: (_) => _PostClient(
        (request) => request.uri.path.endsWith('/devicecode')
            ? _code()
            : answers.removeAt(0)(),
      ),
    );
    return (tokens, waits);
  }

  group('a TV without a browser', () {
    test('offers the drive that accepts a code and explains the others', () {
      for (final tv in _smartTvs) {
        AppPlatform.debugOperatingSystem = tv;
        expect(CloudOAuth.available(SourceKind.onedrive), isTrue, reason: tv);
        for (final kind in [SourceKind.googledrive, SourceKind.dropbox]) {
          expect(CloudOAuth.available(kind), isFalse, reason: tv);
          expect(
            CloudOAuth.unavailableMessage(kind),
            appStrings.cloudUnsupportedOnTv,
          );
        }
      }
      AppPlatform.debugOperatingSystem = null;
      expect(
        CloudOAuth.unavailableMessage(SourceKind.dropbox),
        appStrings.cloudNotConfigured,
      );
    });

    test('waits for the code, slower when asked, and through a drop', () async {
      final (tokens, waits) = await deviceSignIn([
        () => _error('authorization_pending'),
        () => throw const SocketException('offline'),
        () => _error('slow_down'),
        () => Response(200, {
          'access_token': 'access',
          'refresh_token': 'refresh',
          'expires_in': 3600,
        }),
      ]);
      expect(tokens?.accessToken, 'access');
      expect(tokens?.refreshToken, 'refresh');
      expect(waits.map((wait) => wait.inSeconds), [5, 5, 5, 10]);
    });

    test('ends when declined, cancelled, expired or refused', () async {
      expect(
        (await deviceSignIn([() => _error('authorization_declined')])).$1,
        isNull,
      );
      expect(
        (await deviceSignIn([], cancelled: Future<void>.value())).$1,
        isNull,
      );
      await expectLater(
        deviceSignIn([() => _error('expired_token')]),
        _failure(appStrings.cloudSignInTimedOut),
      );
      await expectLater(
        deviceSignIn(
          List.generate(
            4,
            (_) =>
                () => _error('authorization_pending'),
          ),
        ),
        _failure(appStrings.cloudSignInTimedOut),
      );
      await expectLater(
        deviceSignIn([() => _error('invalid_client')]),
        _failure(appStrings.cloudSignInFailed),
      );
    });

    testWidgets('Android says a browser is missing or shows a code', (
      tester,
    ) async {
      AppPlatform.debugOperatingSystem = 'android';
      const channel = MethodChannel('flutter_web_auth_2');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'authenticate') {
          throw PlatformException(code: 'NO_BROWSER');
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      Object? failure;
      try {
        await CloudOAuth.signIn(SourceKind.dropbox, onDeviceCode: (_) {});
      } catch (error) {
        failure = error;
      }
      expect((failure! as PluginException).message, appStrings.cloudNoBrowser);

      CloudDeviceCode? shown;
      final cancel = Completer<void>();
      final tokens = await HttpOverrides.runZoned(
        () => CloudOAuth.signIn(
          SourceKind.onedrive,
          cancelled: cancel.future,
          onDeviceCode: (code) {
            shown = code;
            cancel.complete();
          },
        ),
        createHttpClient: (_) => _PostClient((_) => _code()),
      );
      expect(tokens, isNull);
      expect(shown?.userCode, 'ABCD1234');
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('the form shows the code and the remote can cancel', (
      tester,
    ) async {
      AppPlatform.debugOperatingSystem = 'webos';
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sources = MemorySources();
      addTearDown(sources.dispose);
      await HttpOverrides.runZoned(
        () async {
          await tester.pumpWidget(
            AppExperience(
              television: true,
              child: TestApp(
                home: SourceInstanceForm(
                  manager: sources,
                  initialKind: SourceKind.onedrive,
                  providerSelected: true,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            row(tester, 'cloud-auth-action').title,
            appStrings.syncSpaceEmailLoginAction,
          );
          await tester.tap(find.byKey(const ValueKey('cloud-auth-action')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('ABCD1234'), findsOneWidget);
          expect(
            find.text(appStrings.cloudDeviceCodeHint('www.microsoft.com/link')),
            findsOneWidget,
          );
          final cancel = find.byKey(const ValueKey('cloud-auth-cancel'));
          bool focused() {
            final context = FocusManager.instance.primaryFocus?.context;
            return context != null &&
                find
                    .descendant(
                      of: cancel,
                      matching: find.byElementPredicate((e) => e == context),
                    )
                    .evaluate()
                    .isNotEmpty;
          }

          for (var i = 0; i < 6 && !focused(); i++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(focused(), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.select);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('ABCD1234'), findsNothing);
          expect(row(tester, 'cloud-auth-action').onTap, isNotNull);
          await tester.pump(const Duration(seconds: 6));
          await tester.pumpWidget(const SizedBox());
        },
        createHttpClient: (_) => _PostClient(
          (request) => request.uri.path.endsWith('/devicecode')
              ? _code()
              : _error('authorization_pending'),
        ),
      );
    });
  });

  group('local files', () {
    test('Apple TV picks a folder without the iOS channel', () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      const channel = MethodChannel('openplayx/source_access');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => '/ios',
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      usePicker(_Picker(directory: '/tvos'));
      AppPlatform.debugOperatingSystem = 'tvos';
      expect(AppPlatform.hasFilePicker, isTrue);
      expect(await SourceManager.pickLocalFolder(), '/tvos');
      AppPlatform.debugOperatingSystem = 'ios';
      expect(await SourceManager.pickLocalFolder(), '/ios');
    });

    testWidgets('a TV without a picker does not offer a local folder', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sources = MemorySources();
      addTearDown(sources.dispose);
      for (final tv in [null, ..._smartTvs]) {
        AppPlatform.debugOperatingSystem = tv;
        await tester.pumpWidget(
          TestApp(
            home: AddVideoPage(key: ValueKey(tv), sources: sources),
          ),
        );
        await tester.pumpAndSettle();
        final offered = tv == null ? findsOneWidget : findsNothing;
        expect(find.byKey(const ValueKey('add-video-local')), offered);
        expect(find.byKey(const ValueKey('source-category-local')), offered);
        expect(find.byKey(const ValueKey('add-video-smb')), findsOneWidget);
        if (tv == null) continue;
        expect(row(tester, 'add-video-onedrive').onTap, isNotNull);
        expect(row(tester, 'add-video-dropbox').onTap, isNull);
        expect(
          row(tester, 'add-video-dropbox').description,
          appStrings.cloudUnsupportedOnTv,
        );
      }
    });

    testWidgets('speech models are imported only where files can be picked', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final directory = Directory.systemTemp.createTempSync('opx_asr_tv_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final db = sqlite3.openInMemory();
      addTearDown(db.close);
      final registry = AsrBackendRegistry(
        db: db,
        models: AsrModelStore(Future.value(directory)),
      );
      usePicker(_Picker());
      Future<void> show(String? system) async {
        AppPlatform.debugOperatingSystem = system;
        await tester.pumpWidget(
          TestApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: AsrSettingsSection.models(
                  key: ValueKey(system),
                  registry: registry,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      await show('tizen');
      expect(find.text(appStrings.asrModelImport), findsNothing);
      await show(null);
      await tester.tap(find.text(appStrings.asrModelImport));
      await tester.pump();
      expect(find.text(appStrings.openFileFailed), findsOneWidget);
    });
  });

  test('Apple TV declares and answers the same LAN searches as iOS', () {
    List<String?> services(String platform) {
      final plist = File('$platform/Runner/Info.plist').readAsStringSync();
      final list = RegExp(
        r'<key>NSBonjourServices</key>\s*<array>(.*?)</array>',
        dotAll: true,
      ).firstMatch(plist)![1]!;
      return [
        for (final m in RegExp(r'<string>(.+?)</string>').allMatches(list))
          m[1],
      ];
    }

    expect(services('tvos'), contains('_webdav._tcp'));
    expect(services('tvos'), services('ios'));
    final plugin = File(
      'packages/tvos_services/tvos/Classes/TVServicesPlugin.swift',
    ).readAsStringSync();
    expect(plugin, contains('"openplayx/local_network"'));
    expect(plugin, contains('case "discoverBonjour"'));
  });
}
