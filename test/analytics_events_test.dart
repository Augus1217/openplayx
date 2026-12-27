import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/analytics/analytics_events.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';

void main() {
  final sources = [
    for (final file in Directory('lib').listSync(recursive: true))
      if (file is File &&
          file.path.endsWith('.dart') &&
          !file.path.contains('/l10n/'))
        (file.path, file.readAsStringSync()),
  ];

  test('every registered event is sent somewhere, and nothing else is', () {
    final code = [
      for (final (path, text) in sources)
        if (!path.endsWith('analytics_events.dart')) text,
    ].join('\n');
    for (final event in analyticsEvents.keys) {
      expect(code, contains("'$event'"), reason: '$event is never sent');
    }
    for (final (path, text) in sources) {
      final startup = path.endsWith('playback_startup.dart');
      for (final match in RegExp(
        "(?:capture|_track|emit|_emit${startup ? '|_send' : ''})"
        r"""\(\s*r?'(\$?[a-z][a-z_]*)'""",
      ).allMatches(text)) {
        expect(analyticsEvents.keys, contains(match[1]), reason: path);
      }
    }
  });

  test('every declared property has a value rule', () {
    final known = {
      ...AnalyticsService.values.keys,
      ...AnalyticsService.numericKeys,
      ...AnalyticsService.labelKeys,
      ...AnalyticsService.descriptionKeys,
      ...AnalyticsService.flagKeys,
      'activation_id',
    };
    for (final MapEntry(key: event, value: keys) in analyticsEvents.entries) {
      expect(known, containsAll(keys), reason: event);
    }
    // And no rule outlives the properties it was made for.
    final used = analyticsEvents.values.expand((keys) => keys).toSet();
    expect(known.difference(used), isEmpty);
  });

  test('every page has its own registered name', () {
    final names = <String, List<String>>{};
    for (final (path, text) in sources) {
      for (final match in RegExp(
        r"RouteSettings\(\s*name: '([^']+)'",
      ).allMatches(text)) {
        (names[match[1]!] ??= []).add(path);
      }
    }
    expect(names, isNotEmpty);
    for (final MapEntry(key: name, value: paths) in names.entries) {
      expect(
        analyticsScreens.contains(name) ||
            analyticsScreenPrefixes.any(name.startsWith),
        isTrue,
        reason: '$name in $paths is not in analyticsScreens',
      );
    }
    expect(names.keys, isNot(contains('AppPage')));
    expect(names.keys, isNot(contains('settings_page')));
  });

  test('every page route is named', () {
    final unnamed = <String>[];
    for (final (path, text) in sources) {
      for (final match in RegExp(
        r'(MaterialPageRoute|PageRouteBuilder)(<[^(]*>)?\(',
      ).allMatches(text)) {
        final arguments = text.substring(match.end).trimLeft();
        if (!arguments.startsWith('settings:')) {
          final line = '\n'.allMatches(text.substring(0, match.start)).length;
          unnamed.add('$path:${line + 1}');
        }
      }
    }
    expect(unnamed, isEmpty);
  });

  test('a value outside its list is a mistake too', () {
    final service = AnalyticsService.instance;
    expect(
      () => service.capture('source_added', {'source_type': 'floppy'}),
      throwsArgumentError,
    );
    expect(
      () => service.capture('playback_finished', {'playing_ms': 'long'}),
      throwsArgumentError,
    );
  });

  test('an unregistered event or property is a mistake, not silence', () {
    final service = AnalyticsService.instance;
    expect(() => service.capture('unexpected_event'), throwsArgumentError);
    expect(
      () => service.capture('source_added', {'server': 'nas'}),
      throwsArgumentError,
    );
  });
}
