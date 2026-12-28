import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Rules for the App texts in `lib/l10n/arb`, shared by `tool/l10n.dart` and
/// `test/l10n/translations_test.dart`.
///
/// Simplified Chinese and English are the source texts. The ledger keeps, for
/// every other text, who translated it and a fingerprint of the translation
/// together with its source. A text that was changed without the tool, or
/// whose source changed since, no longer matches its fingerprint.

const arbDirectory = 'lib/l10n/arb';
const ledgerPath = 'tool/l10n/ledger.tsv';

/// Languages as they are named in the ARB files.
const sourceLanguages = ['zh_Hans', 'en'];
const translatedLanguages = [
  'zh_Hant',
  'ja',
  'de',
  'fr',
  'es',
  'pt',
  'ru',
  'ar',
  'hi',
];

enum Translator {
  /// A coding agent or a person, who knows where the text is used.
  agent('a'),

  /// A machine translation service or model; allowed for new texts only.
  machine('m');

  const Translator(this.mark);
  final String mark;
}

/// Text by language, then by message key.
typedef Texts = Map<String, Map<String, String>>;

File arbFile(String language, [String directory = arbDirectory]) =>
    File('$directory/app_$language.arb');

Map<String, String> readArb(File file) {
  final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  return {
    for (final entry in json.entries)
      if (!entry.key.startsWith('@')) entry.key: entry.value as String,
  };
}

Texts readTexts([String directory = arbDirectory]) => {
  for (final language in ['zh', ...sourceLanguages, ...translatedLanguages])
    language: readArb(arbFile(language, directory)),
};

/// A copy of [arb] with [key] set to [value], keeping every other line. A new
/// key goes after the message that precedes it in [order].
String withMessage(String arb, String key, String value, List<String> order) {
  final lines = arb.split('\n');
  int lineOf(String name) =>
      lines.indexWhere((line) => line.startsWith('  ${jsonEncode(name)}: "'));
  final text = '  ${jsonEncode(key)}: ${jsonEncode(value)}';
  final existing = lineOf(key);
  if (existing >= 0) {
    lines[existing] = lines[existing].endsWith(',') ? '$text,' : text;
    return lines.join('\n');
  }
  var previous = 1; // The "@@locale" line.
  for (final name in order.take(order.indexOf(key)).toList().reversed) {
    final line = lineOf(name);
    if (line < 0) continue;
    previous = line;
    // Skip the metadata object of that message.
    if (lines[line + 1].startsWith('  ${jsonEncode('@$name')}:')) {
      previous = lines.indexWhere(
        (line) => line == '  }' || line == '  },',
        line + 1,
      );
    }
    break;
  }
  final last = !lines[previous].endsWith(',');
  if (last) lines[previous] = '${lines[previous]},';
  lines.insert(previous + 1, last ? text : '$text,');
  return lines.join('\n');
}

String fingerprint(Texts texts, String language, String key) => sha256
    .convert(
      utf8.encode(
        [
          for (final name in [...sourceLanguages, language]) texts[name]![key],
        ].join('\u0000'),
      ),
    )
    .toString()
    .substring(0, 8);

/// Who translated which text: `ledger[key][language]` is the mark of the
/// [Translator] followed by the fingerprint.
class Ledger {
  Ledger(this.rows);

  factory Ledger.parse(String content) {
    final lines = const LineSplitter().convert(content);
    if (lines.isEmpty) return Ledger({});
    final languages = lines.first.split('\t').skip(1).toList();
    return Ledger({
      for (final line in lines.skip(1))
        if (line.split('\t') case [final key, ...final cells])
          key: {
            for (final (index, cell) in cells.indexed)
              if (cell.isNotEmpty) languages[index]: cell,
          },
    });
  }

  final Map<String, Map<String, String>> rows;

  bool knows(String language, String key) =>
      rows[key]?.containsKey(language) ?? false;

  bool isMachine(String language, String key) =>
      rows[key]?[language]?.startsWith(Translator.machine.mark) ?? false;

  bool matches(Texts texts, String language, String key) =>
      rows[key]?[language]?.substring(1) == fingerprint(texts, language, key);

  void record(Texts texts, String language, String key, Translator by) =>
      (rows[key] ??= {})[language] =
          '${by.mark}${fingerprint(texts, language, key)}';

  /// In the order of the English texts, without messages that are gone.
  String format(Iterable<String> keys) => [
    ['key', ...translatedLanguages].join('\t'),
    for (final key in keys)
      [
        key,
        for (final language in translatedLanguages) rows[key]?[language] ?? '',
      ].join('\t'),
    '',
  ].join('\n');
}

/// Why [by] may not write these texts; empty when they can be written.
List<String> writeProblems(
  Texts texts,
  Ledger ledger,
  String language,
  Map<String, String> changes,
  Translator by, {
  bool allowMachineOverwrite = false,
}) => [
  for (final MapEntry(:key, :value) in changes.entries)
    if (!texts['en']!.containsKey(key) || !texts['zh_Hans']!.containsKey(key))
      '$key: add the Simplified Chinese and English texts first'
    else ...[
      if (by == Translator.machine &&
          !allowMachineOverwrite &&
          (texts[language]!.containsKey(key) || ledger.knows(language, key)))
        '$key: $language already has this text; machine translation may only '
            'add new texts, so a coding agent has to translate this one',
      ...messageProblems(texts['en']![key]!, value).map((e) => '$key: $e'),
    ],
];

/// Texts whose translation was not recorded, or no longer fits its source.
List<String> ledgerProblems(Texts texts, Ledger ledger) => [
  for (final key in texts['en']!.keys)
    for (final language in translatedLanguages)
      if (texts[language]!.containsKey(key) &&
          !ledger.matches(texts, language, key))
        ledger.knows(language, key)
            ? '$language $key: the text or its Chinese/English source changed'
            : '$language $key: new text, translator not recorded',
];

/// Every language has the same messages with the same placeholders.
List<String> alignmentProblems(Texts texts) {
  final english = texts['en']!;
  return [
    for (final MapEntry(key: language, value: messages) in texts.entries) ...[
      for (final key in english.keys)
        if (!messages.containsKey(key)) '$language $key: missing',
      for (final MapEntry(:key, :value) in messages.entries)
        if (english[key] case final source?)
          ...messageProblems(source, value).map((e) => '$language $key: $e')
        else
          '$language $key: not in English',
    ],
    for (final key in english.keys)
      if (texts['zh']![key] != texts['zh_Hans']![key])
        'zh $key: differs from zh_Hans',
  ];
}

List<String> messageProblems(String source, String text) {
  final expected = placeholders(source);
  final actual = placeholders(text);
  return [
    if (text.trim().isEmpty) 'empty',
    if (expected.difference(actual).isNotEmpty ||
        actual.difference(expected).isNotEmpty)
      'placeholders $actual instead of $expected',
  ];
}

Set<String> placeholders(String text) => {
  for (final match in RegExp(
    r'\{([A-Za-z]\w*)\s*(?:\}|,\s*(?:plural|select)\b)',
  ).allMatches(text))
    match[1]!,
};

/// The text people read: without placeholders, plural syntax, addresses,
/// paths and file names.
String proseOf(String text) => text
    .replaceAll(RegExp(r'\{[A-Za-z]\w*,\s*(plural|select),'), ' ')
    .replaceAll(RegExp(r'(=\d+|\b(zero|one|two|few|many|other))\s*\{'), ' ')
    .replaceAll(RegExp(r'\{[A-Za-z]\w*\}'), ' ')
    .replaceAll(RegExp(r'\w+://[^\s，。、）)]*'), ' ')
    .replaceAll(RegExp(r'[\w.-]*/[a-z][\w./-]*'), ' ')
    .replaceAll(RegExp(r'[{}]'), ' ');

/// Words written in plain Latin letters, in lower case. "notées" is not one.
Set<String> latinWords(String text) => {
  for (final match in _latinWord.allMatches(proseOf(text)))
    match[0]!.toLowerCase(),
};

final _latinWord = RegExp(
  r'(?<![\p{Script=Latin}\d])[A-Za-z][A-Za-z0-9]+(?!\p{Script=Latin})',
  unicode: true,
);
