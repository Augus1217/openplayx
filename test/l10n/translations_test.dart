import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/l10n/language_rules.dart';
import '../../tool/l10n/translations.dart';

void main() {
  final texts = readTexts();

  test('all languages have the same messages and placeholders', () {
    expect(alignmentProblems(texts), isEmpty);
  });

  test('no text is left in another language', () {
    expect(languageProblems(texts), isEmpty);
  });

  test(
    'the recognizer of macOS agrees with the language of each text',
    () async {
      final process = await Process.start('swift', [
        'tool/l10n/detect_language.swift',
      ]);
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.transform(utf8.decoder).join();
      process.stdin.add(utf8.encode(jsonEncode(recognizableTexts(texts))));
      await process.stdin.close();
      expect(await process.exitCode, 0, reason: await errors);
      final guesses = jsonDecode(await output) as Map<String, dynamic>;
      expect(guesses.keys.toSet(), {
        ...sourceLanguages,
        ...translatedLanguages,
      });
      expect(recognizedProblems(texts, guesses), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.isMacOS ? false : 'needs the NaturalLanguage framework',
  );

  test('every translation is recorded for its current source', () {
    final ledger = Ledger.parse(File(ledgerPath).readAsStringSync());
    expect(
      ledgerProblems(texts, ledger),
      isEmpty,
      reason:
          'Write translations with `dart tool/l10n.dart set`, or confirm texts '
          'that were edited directly with `dart tool/l10n.dart record`. '
          'Changing an existing text is not allowed to machine translation.',
    );
  });

  group('rules', () {
    Texts sample([Map<String, String> japanese = const {'open': '開く'}]) => {
      for (final language in ['zh', 'zh_Hans'])
        language: {'open': '打开', 'count': '{count} 项'},
      'en': {'open': 'Open', 'count': '{count} items'},
      'ja': {...japanese},
    };

    test('machine translation adds texts but does not change them', () {
      final texts = sample();
      final ledger = Ledger({});
      List<String> problems(String key, String text, Translator by) =>
          writeProblems(texts, ledger, 'ja', {key: text}, by);

      expect(problems('count', '{count} 件', Translator.machine), isEmpty);
      expect(
        problems('open', 'オープン', Translator.machine).single,
        contains('coding agent'),
      );
      expect(problems('open', 'オープン', Translator.agent), isEmpty);
      expect(
        writeProblems(
          texts,
          ledger,
          'ja',
          {'open': 'オープン'},
          Translator.machine,
          allowMachineOverwrite: true,
        ),
        isEmpty,
      );
      // Deleting a text first does not turn it into a new one.
      ledger.record(texts, 'ja', 'open', Translator.agent);
      texts['ja']!.remove('open');
      expect(problems('open', 'オープン', Translator.machine), hasLength(1));
    });

    test('a changed text or source has to be recorded again', () {
      final texts = sample();
      final ledger = Ledger({});
      bool matches() => ledger.matches(texts, 'ja', 'open');
      expect(matches(), isFalse);
      ledger.record(texts, 'ja', 'open', Translator.machine);
      expect(matches(), isTrue);

      for (final language in ['ja', 'en', 'zh_Hans']) {
        final before = texts[language]!['open']!;
        texts[language]!['open'] = 'other';
        expect(matches(), isFalse, reason: language);
        texts[language]!['open'] = before;
      }

      final copy = Ledger.parse(ledger.format(texts['en']!.keys));
      expect(copy.matches(texts, 'ja', 'open'), isTrue);
      expect(copy.isMachine('ja', 'open'), isTrue);
      expect(copy.knows('ja', 'count'), isFalse);
    });

    test('missing messages and placeholders are reported', () {
      final texts = sample({'open': '開く'});
      expect(alignmentProblems(texts), ['ja count: missing']);
      texts['ja']!['count'] = '{number} 件';
      expect(alignmentProblems(texts).single, contains('{number}'));
      expect(placeholders('{n, plural, one{{n} file} other{{n} files}}'), {
        'n',
      });
    });

    test('writing a message keeps the other lines of the file', () {
      const arb =
          '{\n  "@@locale": "ja",\n  "a": "1",\n  "@a": {\n'
          '    "description": "x"\n  },\n  "d": "4"\n}\n';
      const order = ['a', 'b', 'd', 'e'];
      final changed = withMessage(
        withMessage(withMessage(arb, 'b', '"2"', order), 'e', '5', order),
        'a',
        'one',
        order,
      );
      expect(changed, contains('  },\n  "b": "\\"2\\"",\n  "d": "4",\n'));
      expect(changed, endsWith('  "e": "5"\n}\n'));
      expect((jsonDecode(changed) as Map)['a'], 'one');
    });

    test('leftovers of other languages are found', () {
      List<String> problems(String language, String text) => languageProblems({
        'zh_Hans': {'key': '编辑媒体源'},
        'en': {'key': 'Edit media source'},
        language: {'key': text},
      });
      for (final (language, text) in [
        ('ja', 'Edit メディアソース'),
        ('ja', '编辑媒体源'),
        ('ja', '図書館'),
        ('hi', 'Edit मीडिया स्रोत'),
        ('ar', 'Edit الاسم'),
        ('ru', 'Edit источник'),
        ('de', 'Edit Media Quelle'),
        ('fr', 'Titre Edit'),
        ('es', 'Título Edit'),
        ('pt', 'Título Edit'),
        ('fr', 'Изменить'),
        ('zh_Hant', '编辑媒体源'),
      ]) {
        expect(problems(language, text), isNotEmpty, reason: text);
      }
      for (final (language, text) in [
        ('ja', 'メディアソースを編集'),
        ('ru', 'Адрес API и URL'),
        ('de', 'Medienquelle bearbeiten'),
        ('zh_Hant', '編輯媒體來源'),
      ]) {
        expect(problems(language, text), isEmpty, reason: text);
      }
    });
  });
}
