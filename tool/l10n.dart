import 'dart:convert';
import 'dart:io';

import 'l10n/translations.dart';

const _usage = '''
Writes and checks the translated App texts (lib/l10n/arb).

Edit the Simplified Chinese (app_zh.arb, app_zh_Hans.arb) and English
(app_en.arb) texts by hand, then translate them with this tool:

  dart tool/l10n.dart set --by agent|machine LANGUAGE FILE.json
      Writes {"key": "text"} into the language. Machine translation may only
      add texts that the language does not have yet. Changing an existing text
      is the work of a coding agent, which translates it itself.
      --allow-machine-overwrite lifts this; use it only when the user asked
      for it.
  dart tool/l10n.dart record --by agent|machine LANGUAGE|all KEY...|--changed
      Records texts that were edited directly in the ARB files, or that still
      fit after their Chinese or English source changed.
  dart tool/l10n.dart check
      Lists messages that are missing, misaligned or not recorded.
  dart tool/l10n.dart machine
      Lists the machine-translated texts that no agent has reviewed yet.

Languages: zh_Hant ja de fr es pt ru ar hi
''';

void main(List<String> arguments) {
  final flags = arguments.where((e) => e.startsWith('--')).toSet();
  final words = arguments.where((e) => !e.startsWith('--')).toList();
  Translator? by;
  if (flags.remove('--by') && words.length > 1) {
    by = Translator.values.asNameMap()[words.removeAt(1)];
  }
  final texts = readTexts();
  final file = File(ledgerPath);
  final ledger = Ledger.parse(file.existsSync() ? file.readAsStringSync() : '');
  void save() => file.writeAsStringSync(ledger.format(texts['en']!.keys));

  switch (words) {
    case ['set', final language, final path]
        when by != null && translatedLanguages.contains(language):
      final changes = (jsonDecode(File(path).readAsStringSync()) as Map)
          .cast<String, String>();
      _failOn(
        writeProblems(
          texts,
          ledger,
          language,
          changes,
          by,
          allowMachineOverwrite: flags.contains('--allow-machine-overwrite'),
        ),
      );
      final target = arbFile(language);
      final order = texts['en']!.keys.toList();
      var arb = target.readAsStringSync();
      for (final key in order.where(changes.containsKey)) {
        arb = withMessage(arb, key, changes[key]!, order);
        texts[language]![key] = changes[key]!;
        ledger.record(texts, language, key, by);
      }
      target.writeAsStringSync(arb);
      save();
      stdout.writeln(
        '$language: ${changes.length} texts written. '
        'Now run: flutter gen-l10n',
      );
    case ['record', final name, ...final keys]
        when by != null &&
            (name == 'all' || translatedLanguages.contains(name)) &&
            keys.isEmpty == flags.contains('--changed'):
      _failOn([
        for (final key in keys)
          if (!texts['en']!.containsKey(key)) '$key: unknown message',
      ]);
      final problems = <String>[];
      final pending = [
        for (final language in name == 'all' ? translatedLanguages : [name])
          for (final key in keys.isEmpty ? texts['en']!.keys : keys)
            if (texts[language]!.containsKey(key) &&
                (keys.isNotEmpty || !ledger.matches(texts, language, key)))
              (language, key),
      ];
      for (final (language, key) in pending) {
        if (by == Translator.machine && ledger.knows(language, key)) {
          problems.add(
            '$language $key: this text exists already; a coding agent has to '
            'translate or confirm it',
          );
        }
      }
      _failOn(problems);
      for (final (language, key) in pending) {
        ledger.record(texts, language, key, by);
      }
      save();
      stdout.writeln('${pending.length} texts recorded.');
    case ['check']:
      _failOn([...alignmentProblems(texts), ...ledgerProblems(texts, ledger)]);
      stdout.writeln('${texts['en']!.length} messages, all recorded.');
    case ['machine']:
      for (final key in texts['en']!.keys) {
        for (final language in translatedLanguages) {
          if (ledger.isMachine(language, key)) {
            stdout.writeln('$language $key: ${texts[language]![key]}');
          }
        }
      }
    default:
      stderr.write(_usage);
      exitCode = 64;
  }
}

void _failOn(List<String> problems) {
  if (problems.isEmpty) return;
  problems.forEach(stderr.writeln);
  stderr.writeln('${problems.length} problems.');
  exit(1);
}
