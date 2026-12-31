import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/natural_compare.dart';

void main() {
  test('names are ordered by the numbers in them, regardless of case', () {
    final names = [
      'e10.mkv',
      'E2.mkv',
      'e1.mkv',
      'E02 extra.mkv',
      'a99999999999999999999999.mkv',
      'a100000000000000000000000.mkv',
      '第10集',
      '第2集',
      'S1E1',
      'S1',
    ]..sort(compareNatural);
    expect(names, [
      'a99999999999999999999999.mkv',
      'a100000000000000000000000.mkv',
      'e1.mkv',
      'E02 extra.mkv',
      'E2.mkv',
      'e10.mkv',
      'S1',
      'S1E1',
      '第2集',
      '第10集',
    ]);
  });

  test('different names never compare as equal', () {
    for (final (a, b) in [('A', 'a'), ('01', '1'), ('a0', 'a00')]) {
      expect(compareNatural(a, b), isNot(0));
      expect(compareNatural(a, b).sign, -compareNatural(b, a).sign);
    }
    expect(compareNatural('a', 'a'), 0);
  });

  test('folders come first', () {
    SourceEntry entry(String name, bool folder) =>
        SourceEntry(ResourceRef('s', name), name, isFolder: folder);
    final entries = [entry('1', false), entry('10', true), entry('2', true)]
      ..sort(compareEntries);
    expect(entries.map((e) => e.name), ['2', '10', '1']);
  });
}
