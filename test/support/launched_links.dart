import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Records the addresses handed to the system browser. [accept] decides per
/// address; throwing stands for a platform without a launcher.
List<String> recordLaunchedLinks({bool Function(String url)? accept}) {
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  final launched = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    final url = (call.arguments as Map)['url'] as String;
    launched.add(url);
    return accept?.call(url) ?? true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return launched;
}
