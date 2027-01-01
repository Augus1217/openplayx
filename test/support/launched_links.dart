import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records the addresses handed to the system browser. [accept] decides per
/// address; throwing stands for a platform without a launcher. With [appOpens]
/// false, no installed app claims a link that must not open in the browser.
List<String> recordLaunchedLinks({
  bool Function(String url)? accept,
  bool appOpens = true,
}) {
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final launched = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    final arguments = call.arguments as Map;
    final url = arguments['url'] as String;
    launched.add(url);
    if (!appOpens && arguments['universalLinksOnly'] == true) return false;
    return accept?.call(url) ?? true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return launched;
}
