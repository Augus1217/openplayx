import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/library_service.dart';
import 'package:openplayx/presentation/assistant/widgets/ai_text_message.dart';
import 'package:openplayx/presentation/settings/connector_download.dart';
import 'package:openplayx/presentation/settings/opensubtitles_settings_section.dart';
import 'package:openplayx/presentation/settings/tmdb_settings_section.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_action.dart';
import 'package:openplayx/presentation/shared/adaptive/app_experience.dart';
import 'package:openplayx/presentation/shared/components/external_link.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:sqlite3/sqlite3.dart';

import '../app_test_host.dart';
import '../support/launched_links.dart';

void main() {
  final code = find.byKey(const ValueKey('external-link-code'));
  final uri = Uri.parse('https://openplayx.com/help/');

  Future<void> show(
    WidgetTester tester,
    Widget page, {
    required bool television,
  }) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      AppExperience(
        television: television,
        child: TestApp(home: Scaffold(body: page)),
      ),
    );
    await tester.pumpAndSettle();
  }

  Widget button(void Function(BuildContext) onPressed) => Builder(
    builder: (context) => TextButton(
      autofocus: true,
      onPressed: () => onPressed(context),
      child: const Text('open'),
    ),
  );

  void expectCode(String address) {
    expect(
      find.descendant(of: code, matching: find.byType(QrImageView)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: code, matching: find.text(address)),
      findsOneWidget,
    );
  }

  testWidgets('a television shows a code that the remote closes', (
    tester,
  ) async {
    final launched = recordLaunchedLinks();
    await show(
      tester,
      button((context) => openExternalLink(context, uri, title: 'Help')),
      television: true,
    );
    for (final close in [
      () => tester.sendKeyEvent(LogicalKeyboardKey.select),
      () => tester.binding.handlePopRoute(),
    ]) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Help'), findsOneWidget);
      expectCode('$uri');
      // Without a text style, Flutter draws huge underlined letters.
      final label = tester
          .widget<RichText>(
            find.descendant(
              of: find.byKey(const ValueKey('tv-notice-close')),
              matching: find.byType(RichText),
            ),
          )
          .text
          .style!;
      expect(label.decoration, isNot(TextDecoration.underline));
      expect(label.fontSize, lessThan(30));
      await close();
      await tester.pumpAndSettle();
      expect(code, findsNothing);
    }
    expect(launched, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a very long address still fits the television', (tester) async {
    await show(
      tester,
      button(
        (context) => openExternalLink(
          context,
          uri.replace(query: 'q=${'long' * 900}'),
          title: 'Help',
        ),
      ),
      television: true,
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(code, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final (name, accept) in [
    ('rejected', (String _) => false),
    ('throwing', (String _) => throw PlatformException(code: 'no_browser')),
  ]) {
    testWidgets('elsewhere a $name browser is reported', (tester) async {
      final launched = recordLaunchedLinks(accept: accept);
      var failed = 0;
      await show(
        tester,
        Column(
          children: [
            button((context) => openExternalLink(context, uri, title: 'Help')),
            TextButton(
              onPressed: () => openExternalLink(
                tester.element(find.text('own')),
                uri,
                title: 'Help',
                onFailed: () => failed++,
              ),
              child: const Text('own'),
            ),
          ],
        ),
        television: false,
      );
      await tester.tap(find.text('own'));
      await tester.pumpAndSettle();
      expect(failed, 1);
      expect(find.text('操作失败，请重试。'), findsNothing);
      await tester.tap(find.text('open'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('操作失败，请重试。'), findsOneWidget);
      expect(launched, ['$uri', '$uri']);
      expect(code, findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the remote reaches every link in an answer', (tester) async {
    const answer =
        '- [One](https://a.test/1)\n- [Again](https://a.test/1)\n\n'
        '| Page |\n| --- |\n| [Two](https://a.test/2) |\n\n'
        '[Bad](file:///etc/hosts) `https://a.test/code`';
    final links = find.byWidgetPredicate(
      (w) => w is TvAction && '${w.key}'.contains('ai-link-'),
    );
    Widget message({bool streaming = false}) =>
        AiTextMessage(text: answer, isUser: false, streaming: streaming);
    await show(tester, message(streaming: true), television: true);
    expect(links, findsNothing);
    await show(tester, message(), television: false);
    expect(links, findsNothing);

    await show(tester, message(), television: true);
    expect(links, findsNWidgets(2));
    final opened = <String>{};
    // Down to the end of the answer first, then up through its links.
    for (var step = 0; step < 12 && opened.length < 2; step++) {
      await tester.sendKeyEvent(
        step < 4 ? LogicalKeyboardKey.arrowDown : LogicalKeyboardKey.arrowUp,
      );
      await tester.pumpAndSettle();
      for (final address in ['https://a.test/1', 'https://a.test/2']) {
        final focused = FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<TvAction>();
        if (focused?.key != ValueKey('ai-link-$address')) continue;
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();
        expectCode(address);
        opened.add(address);
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
        await tester.pumpAndSettle();
      }
    }
    expect(opened, hasLength(2));
    expect(tester.takeException(), isNull);
  });

  for (final television in [true, false]) {
    final device = television ? 'television' : 'computer';

    testWidgets('Connector download on a $device', (tester) async {
      final launched = recordLaunchedLinks();
      await show(tester, button(openConnectorDownload), television: television);
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      const address = 'https://openplayx.com/zh/download/connector/';
      television ? expectCode(address) : expect(launched, [address]);
    });

    testWidgets('links in an answer on a $device', (tester) async {
      // Also covers a failed launch, which used to be an unhandled error.
      final launched = recordLaunchedLinks(
        accept: (_) => throw PlatformException(code: 'no_browser'),
      );
      await show(
        tester,
        const AiTextMessage(
          text: 'See [site](https://a.test/b)',
          isUser: false,
        ),
        television: television,
      );
      tester.widget<MarkdownBody>(find.byType(MarkdownBody)).onTapLink!(
        'site',
        'https://a.test/b',
        '',
      );
      await tester.pumpAndSettle();
      if (television) {
        expectCode('https://a.test/b');
        expect(launched, isEmpty);
      } else {
        await tester.tap(find.text('打开链接'));
        await tester.pump(const Duration(milliseconds: 500));
        expect(launched, ['https://a.test/b']);
        expect(find.text('操作失败，请重试。'), findsOneWidget);
        await tester.pumpAndSettle(const Duration(seconds: 1));
      }
      expect(tester.takeException(), isNull);
    });

    for (final (name, section, configure, link, address) in [
      (
        'TMDB',
        (LibraryService library) => TmdbSettingsSection(library: library),
        'tmdb-configure',
        'tmdb-request-token',
        'https://www.themoviedb.org/settings/api',
      ),
      (
        'OpenSubtitles',
        (LibraryService library) =>
            OpenSubtitlesSettingsSection(library: library),
        'opensubtitles-configure',
        'opensubtitles-request-key',
        'https://www.opensubtitles.com/en/consumers',
      ),
    ]) {
      testWidgets('$name key page on a $device', (tester) async {
        final launched = recordLaunchedLinks();
        final library = LibraryService(sqlite3.openInMemory());
        addTearDown(library.close);
        await show(
          tester,
          SingleChildScrollView(child: section(library)),
          television: television,
        );
        await tester.tap(find.byKey(ValueKey(configure)));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(ValueKey(link)));
        await tester.tap(find.byKey(ValueKey(link)));
        await tester.pumpAndSettle();
        if (television) {
          expectCode(address);
          expect(launched, isEmpty);
        } else {
          expect(launched, [address]);
        }
        expect(tester.takeException(), isNull);
      });
    }
  }
}
