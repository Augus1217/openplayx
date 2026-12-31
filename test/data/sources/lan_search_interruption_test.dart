import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/lan_service_discovery.dart';

/// iOS shows the Local Network prompt during the first search (OPENP-429).
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<Completer<String>> searches;

  Future<String> search() {
    searches.add(Completer<String>());
    return searches.last.future;
  }

  void state(AppLifecycleState value) =>
      binding.handleAppLifecycleStateChanged(value);

  setUp(() {
    searches = [];
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    state(AppLifecycleState.resumed);
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    state(AppLifecycleState.resumed);
  });

  test('searches again after the prompt is answered', () async {
    final result = searchAgainAfterInterruption(search);
    state(AppLifecycleState.inactive);
    searches.single.complete('blocked');
    await pumpEventQueue();
    expect(searches, hasLength(1), reason: 'the prompt is still open');
    state(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(searches, hasLength(2));
    searches.last.complete('found');
    expect(await result, 'found');
  });

  test(
    'searches again when the prompt closes before the search ends',
    () async {
      final result = searchAgainAfterInterruption(search);
      state(AppLifecycleState.inactive);
      state(AppLifecycleState.resumed);
      searches.single.complete('blocked');
      await pumpEventQueue();
      searches.last.complete('found');
      expect(await result, 'found');
      expect(searches, hasLength(2));
    },
  );

  test('an undisturbed search runs once', () async {
    final result = searchAgainAfterInterruption(search);
    searches.single.complete('found');
    expect(await result, 'found');
    expect(searches, hasLength(1));
  });

  test('an interrupted search that fails still reports its error', () async {
    final result = searchAgainAfterInterruption(search);
    state(AppLifecycleState.inactive);
    searches.single.completeError(StateError('no network'));
    await expectLater(result, throwsStateError);
  });

  test('losing window focus on desktop does not repeat the search', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final result = searchAgainAfterInterruption(search);
    state(AppLifecycleState.inactive);
    searches.single.complete('found');
    expect(await result, 'found');
    expect(searches, hasLength(1));
  });
}
