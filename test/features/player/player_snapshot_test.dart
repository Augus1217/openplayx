import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/files/local_media_picker.dart';
import 'package:openplayx/platform/photos/photo_library.dart';
import 'package:openplayx/presentation/player/player_page.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../app_test_host.dart';
import '../../support/temp_paths.dart';
import 'player_page_test.dart' show FakeBackend;

class _Backend extends FakeBackend {
  @override
  bool get supportsSnapshot => true;
  @override
  Future<Uint8List> takeSnapshot() async => Uint8List.fromList([1, 2, 3]);
}

class _Paths extends TempPaths {
  _Paths(super.path);
  @override
  Future<String> getDownloadsPath() async => '$path/downloads';
  @override
  Future<String> getApplicationDocumentsPath() async => '$path/documents';
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late Directory directory;
  late List<MethodCall> calls;
  PlatformException? failure;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('opx-snapshot-');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(directory.path);
    calls = [];
    failure = null;
    messenger.setMockMethodCallHandler(PhotoLibrary.channel, (call) async {
      calls.add(call);
      if (failure case final error?) throw error;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(PhotoLibrary.channel, null);
      PathProviderPlatform.instance = paths;
      directory.deleteSync(recursive: true);
    });
  });

  Future<void> snapshot(WidgetTester tester, TargetPlatform platform) async {
    debugDefaultTargetPlatformOverride = platform;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(
      TestApp(
        home: PlayerPage(
          backend: _Backend(),
          pickMedia: () async => LocalMedia(Uri.file('/a.mp4'), 'Film.mp4'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.state<PlayerPageState>(find.byType(PlayerPage)).openFile();
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('${platform.name} saves snapshots to the photo library', (
      tester,
    ) async {
      await snapshot(tester, platform);
      expect(calls.single.method, 'addPng');
      final arguments = calls.single.arguments as Map;
      expect(arguments['bytes'], [1, 2, 3]);
      expect(arguments['name'], matches(r'^Film-[\dT-]+\.png$'));
      expect(find.text('截图已保存到相册'), findsOneWidget);
      expect(directory.listSync(), isEmpty);
      await close(tester);
    });
  }

  testWidgets('a refused permission tells the user where to allow it', (
    tester,
  ) async {
    failure = PlatformException(code: 'permission_denied');
    await snapshot(tester, TargetPlatform.iOS);
    expect(find.textContaining('请在系统设置中允许 OpenPlayX 添加照片'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a full phone reports that saving failed', (tester) async {
    failure = PlatformException(code: 'save_failed');
    await snapshot(tester, TargetPlatform.android);
    expect(find.text('截图保存失败'), findsOneWidget);
    await close(tester);
  });

  testWidgets('desktop still saves a file in Downloads', (tester) async {
    await snapshot(tester, TargetPlatform.windows);
    expect(calls, isEmpty);
    final file = Directory('${directory.path}/downloads').listSync().single;
    expect((file as File).readAsBytesSync(), [1, 2, 3]);
    expect(find.textContaining(file.path), findsOneWidget);
    await close(tester);
  });
}
