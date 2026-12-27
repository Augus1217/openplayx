import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  // With an iPhone as the microphone, starting to record blocked the main
  // thread of an Apple TV for five seconds.
  test('Apple TV records off the main thread', () {
    final plugin = File(
      'packages/record_tvos/tvos/Classes/RecordIosPlugin.swift',
    ).readAsStringSync();
    expect(
      plugin,
      matches(RegExp(r'recorderQueue\.async \{\s*self\.perform\(')),
    );
    final handle = plugin.substring(
      plugin.indexOf('public func handle('),
      plugin.indexOf('private func perform('),
    );
    expect(handle, isNot(contains('recorder.')));
    // Flutter takes results on the main thread only.
    expect(
      handle,
      matches(RegExp(r'DispatchQueue\.main\.async \{\s*result\(value\)')),
    );
  });
}
