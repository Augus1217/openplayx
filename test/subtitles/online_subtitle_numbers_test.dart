import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/subtitles/opensubtitles_service.dart';
import 'package:openplayx/presentation/player/widgets/online_subtitle_panel.dart';
import 'package:openplayx/presentation/player/widgets/player_theme.dart';

import '../app_test_host.dart';

class _Transport implements OpenSubtitlesTransport {
  final searches = <(String?, int?, int?, int?)>[];

  @override
  Future<List<OpenSubtitlesResult>> search({
    String? query,
    int? tmdbId,
    int? parentTmdbId,
    int? imdbId,
    int? seasonNumber,
    int? episodeNumber,
    int? year,
    String? languages,
    String? type,
    int page = 1,
  }) async {
    searches.add((query, parentTmdbId, seasonNumber, episodeNumber));
    return const [];
  }

  @override
  void close() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('the title of a series is searched with the episode', (
    tester,
  ) async {
    final transport = _Transport();
    await tester.pumpWidget(
      TestApp(
        home: PlayerTheme(
          child: Scaffold(
            backgroundColor: Colors.black,
            body: OnlineSubtitlePanel(
              transport: transport,
              initialQuery: 'Show',
              parentTmdbId: 1396,
              seasonNumber: 1,
              episodeNumber: 2,
              onApplySubtitle: (_, _) async => true,
              close: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(transport.searches, [(null, 1396, 1, 2), ('Show', null, 1, 2)]);

    // Another title has other episodes.
    transport.searches.clear();
    await tester.enterText(find.byType(TextField), 'Film');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(transport.searches, [('Film', null, null, null)]);
  });
}
