import '../../core/capabilities/source_capability.dart';

/// Orders names the way people number them: `E2` before `E10`, regardless of
/// case. Names that only differ in case or leading zeros keep a fixed order.
int compareNatural(String a, String b) {
  final result = _compareFolded(a.toLowerCase(), b.toLowerCase());
  return result != 0 ? result : a.compareTo(b);
}

/// The order of every directory listing: folders first, then by name.
int compareEntries(SourceEntry a, SourceEntry b) => a.isFolder != b.isFolder
    ? (a.isFolder ? -1 : 1)
    : compareNatural(a.name, b.name);

bool _digit(int unit) => unit >= 0x30 && unit <= 0x39;

int _compareFolded(String a, String b) {
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    final x = a.codeUnitAt(i), y = b.codeUnitAt(j);
    if (!_digit(x) || !_digit(y)) {
      if (x != y) return x - y;
      i++;
      j++;
      continue;
    }
    // Compared by length and digits, so that any number of them fits.
    while (i < a.length && a.codeUnitAt(i) == 0x30) {
      i++;
    }
    while (j < b.length && b.codeUnitAt(j) == 0x30) {
      j++;
    }
    final startA = i, startB = j;
    while (i < a.length && _digit(a.codeUnitAt(i))) {
      i++;
    }
    while (j < b.length && _digit(b.codeUnitAt(j))) {
      j++;
    }
    final length = (i - startA) - (j - startB);
    if (length != 0) return length;
    for (var k = 0; k < i - startA; k++) {
      final digit = a.codeUnitAt(startA + k) - b.codeUnitAt(startB + k);
      if (digit != 0) return digit;
    }
  }
  return (a.length - i) - (b.length - j);
}
