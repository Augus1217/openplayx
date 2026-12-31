import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/app/app.dart';
import 'package:openplayx/app/desktop_window_chrome.dart';
import 'package:openplayx/presentation/settings/app_theme_controller.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/foundations/theme/app_background.dart';
import 'package:openplayx/presentation/shared/foundations/theme/app_palette.dart';

void main() {
  testWidgets('a television running Linux has no title bar', (tester) async {
    AppExperience.configure(television: true);
    addTearDown(() => AppExperience.configure(television: false));
    final calls = await _pumpApp(
      tester,
      TargetPlatform.linux,
      AppPalette.values.first,
    );
    expect(find.byKey(_home), findsOneWidget);
    expect(find.byKey(const ValueKey('desktop-window-content')), findsNothing);
    expect(calls, isEmpty);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
    testWidgets(
      '$platform caption buttons and drag use the main window channel',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        const channel = MethodChannel('openplayx/window_chrome');
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return call.method == 'isMaximized' ? false : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        const content = Key('content');
        var clicks = 0;

        await tester.pumpWidget(
          WidgetsApp(
            color: Colors.black,
            builder: (context, _) {
              expect(
                Localizations.of<MaterialLocalizations>(
                  context,
                  MaterialLocalizations,
                ),
                isNull,
              );
              return Theme(
                data: ThemeData(),
                child: DesktopWindowChrome.wrap(
                  GestureDetector(
                    key: content,
                    behavior: HitTestBehavior.opaque,
                    onTap: () => clicks++,
                    child: const SizedBox.expand(),
                  ),
                  dark: true,
                ),
              );
            },
          ),
        );
        final initCalls = [
          'isMaximized',
          if (platform == TargetPlatform.windows) 'setDarkFrame',
        ];
        expect(calls, initCalls);
        await tester.tap(find.byIcon(Icons.remove));
        await tester.tap(find.byIcon(Icons.crop_square));
        await tester.dragFrom(const Offset(100, 16), const Offset(80, 0));
        await tester.tap(find.byIcon(Icons.close));
        expect(calls, [
          ...initCalls,
          'minimize',
          'toggleMaximize',
          'startDrag',
          'close',
        ]);

        calls.clear();
        const titleBar = Offset(100, 16);
        await tester.tapAt(titleBar);
        await tester.pump(const Duration(milliseconds: 60));
        await tester.tapAt(titleBar);
        expect(calls, ['toggleMaximize']);

        Future<void> notify(String method, bool value) async {
          await messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall(method, value),
            ),
            (_) {},
          );
          await tester.pumpAndSettle();
        }

        await notify('maximizedChanged', true);
        expect(find.byIcon(Icons.filter_none), findsOneWidget);
        final contentElement = tester.element(find.byKey(content));
        final windowSize = tester.getSize(find.byType(DesktopWindowChrome));
        await notify('fullScreenChanged', true);
        expect(find.byIcon(Icons.close), findsNothing);
        expect(tester.element(find.byKey(content)), same(contentElement));
        expect(tester.getSize(find.byKey(content)), windowSize);

        await notify('fullScreenChanged', false);
        expect(find.byIcon(Icons.filter_none), findsOneWidget);

        // The small window of the player: no title bar, its picture drags.
        calls.clear();
        await tester.dragFrom(const Offset(300, 300), const Offset(80, 0));
        expect(calls, isEmpty);
        await notify('pictureInPictureChanged', true);
        expect(find.byIcon(Icons.close), findsNothing);
        expect(tester.element(find.byKey(content)), same(contentElement));
        expect(tester.getSize(find.byKey(content)), windowSize);
        // A shaky click stays a click.
        await tester.dragFrom(
          const Offset(300, 300),
          const Offset(6, 0),
          kind: PointerDeviceKind.mouse,
        );
        expect(calls, isEmpty);
        expect(clicks, 1);
        await tester.dragFrom(
          const Offset(300, 300),
          const Offset(80, 0),
          kind: PointerDeviceKind.mouse,
        );
        expect(calls, ['startDrag']);
        expect(clicks, 1);
        await notify('pictureInPictureChanged', false);
        expect(find.byIcon(Icons.close), findsOneWidget);
        expect(tester.element(find.byKey(content)), same(contentElement));
        expect(
          tester.getSize(find.byKey(content)).height,
          windowSize.height - 32,
        );
      },
    );
  }

  // The runner reclaims the system caption, so an App without this chrome has
  // no usable window buttons and cannot be dragged.
  for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
    for (final palette in AppPalette.values) {
      testWidgets(
        'the App shows usable window controls on $platform (${palette.name})',
        (tester) async {
          final calls = await _pumpApp(tester, platform, palette);

          final window = tester.getRect(find.byType(OpenPlayXApp));
          final page = tester.getRect(find.byKey(_home));
          expect(page.top, window.top + 32);
          for (final (icon, method) in [
            (Icons.remove, 'minimize'),
            (Icons.crop_square, 'toggleMaximize'),
            (Icons.close, 'close'),
          ]) {
            final button = find.widgetWithIcon(IconButton, icon);
            expect(tester.getSize(button), const Size(46, 32));
            final color = IconTheme.of(tester.element(find.byIcon(icon)))
                .color!;
            final shown = palette == AppPalette.system
                ? AppPalette.light
                : palette;
            for (final behind in shown.backdrop ?? [shown.background]) {
              expect(_contrast(color, behind), greaterThan(4.5));
            }
            calls.clear();
            await tester.tap(button);
            expect(calls, [method]);
          }
          calls.clear();
          await tester.dragFrom(const Offset(100, 16), const Offset(80, 0));
          expect(calls, ['startDrag']);
          // Let the double-tap recognizer's countdown finish.
          await tester.pump(const Duration(milliseconds: 100));
        },
      );
    }
  }

  // Left to the system theme, the outline is light around a dark App.
  testWidgets('the window frame follows the App theme', (tester) async {
    final frames = <Object?>[];
    final appearance = AppThemeController(initialPalette: AppPalette.appletv);
    addTearDown(appearance.dispose);
    await _pumpApp(
      tester,
      TargetPlatform.windows,
      AppPalette.appletv,
      appearance: appearance,
      frames: frames,
    );
    expect(frames, [false]);
    // Saving the choice uses real files, which never finish in fake time.
    unawaited(appearance.setPalette(AppPalette.wmc));
    await tester.pumpAndSettle();
    expect(frames, [false, true]);
    unawaited(appearance.setPalette(AppPalette.light));
    await tester.pumpAndSettle();
    expect(frames, [false, true, false]);
  });

  // Pages paint their own copy of the background. A gradient that started
  // again there would leave an edge below the title bar.
  for (final palette in AppPalette.values) {
    testWidgets('the title bar blends into the page (${palette.name})', (
      tester,
    ) async {
      await _pumpApp(tester, TargetPlatform.windows, palette, side: 200);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_picture),
      );
      final size = boundary.size;
      final bytes = await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData();
        image.dispose();
        return data!;
      });
      List<int> pixel(int x, int y) => [
        for (var i = 0; i < 3; i++)
          bytes!.getUint8((y * size.width.toInt() + x) * 4 + i),
      ];
      void blends(List<int> a, List<int> b, String where) {
        for (var i = 0; i < 3; i++) {
          expect(a[i], closeTo(b[i], 3), reason: where);
        }
      }

      for (final x in [210, 400, 600, size.width.toInt() - 2]) {
        blends(pixel(x, 30), pixel(x, 33), 'below the title bar at x=$x');
      }
      for (final y in [40, 300, size.height.toInt() - 2]) {
        blends(pixel(198, y), pixel(201, y), 'left of the page at y=$y');
      }
    });
  }

  for (final platform in [TargetPlatform.macOS, TargetPlatform.android]) {
    testWidgets('the App adds no window controls on $platform', (tester) async {
      await _pumpApp(tester, platform, AppPalette.light);
      expect(find.byType(DesktopWindowChrome), findsNothing);
      expect(tester.getRect(find.byKey(_home)).top, 0);
    });
  }
}

const _home = Key('home');
const _picture = Key('picture');

double _contrast(Color a, Color b) {
  final (x, y) = (a.computeLuminance(), b.computeLuminance());
  return x > y ? (x + 0.05) / (y + 0.05) : (y + 0.05) / (x + 0.05);
}

Future<List<String>> _pumpApp(
  WidgetTester tester,
  TargetPlatform platform,
  AppPalette palette, {
  AppThemeController? appearance,
  List<Object?>? frames,
  double side = 0,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  const channel = MethodChannel('openplayx/window_chrome');
  final messenger = tester.binding.defaultBinaryMessenger;
  final calls = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call.method);
    if (call.method == 'setDarkFrame') frames?.add(call.arguments);
    return call.method == 'isMaximized' ? false : null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  if (appearance == null) {
    appearance = AppThemeController(initialPalette: palette);
    addTearDown(appearance.dispose);
  }
  await tester.pumpWidget(
    RepaintBoundary(
      key: _picture,
      child: OpenPlayXApp(
        appearance: appearance,
        home: Padding(
          padding: EdgeInsets.only(left: side),
          child: const AppBackground(child: SizedBox.expand(key: _home)),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return calls;
}
