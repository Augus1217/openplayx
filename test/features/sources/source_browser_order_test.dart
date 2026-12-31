import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/presentation/sources/file_source_browser_page.dart';

import '../../app_test_host.dart';
import 'source_flow_test.dart' show MemorySources;

class _Server extends MemorySources {
  @override
  Future<BrowseResult> browse(String id, BrowseRequest request) async =>
      BrowseResult([
        for (final name in ['Special', 'Season 2', 'Season 10'])
          SourceEntry(ResourceRef(id, name), name, isFolder: true),
      ]);
}

void main() {
  testWidgets('a computer keeps the order that the source gives', (
    tester,
  ) async {
    final sources = _Server();
    addTearDown(sources.dispose);
    await tester.pumpWidget(
      TestApp(
        home: FileSourceBrowserPage(
          manager: sources,
          sourceId: 's1',
          title: 'Server',
        ),
      ),
    );
    await tester.pumpAndSettle();
    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    expect(top('Special'), lessThan(top('Season 2')));
    expect(top('Season 2'), lessThan(top('Season 10')));
  }, variant: TargetPlatformVariant.desktop());
}
