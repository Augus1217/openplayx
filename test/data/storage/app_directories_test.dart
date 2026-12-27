import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/configuration/server_environment.dart';
import 'package:openplayx/data/storage/app_directories.dart';
// The platform interface supplies the test replacement for native paths.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

/// Like LG's path plugin, which leaves the cache directory unimplemented.
class _NoCachePaths extends PathProviderPlatform {
  _NoCachePaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

class _CachePaths extends _NoCachePaths {
  _CachePaths(super.root);

  @override
  Future<String?> getApplicationCachePath() async => '$root/caches';
}

void main() {
  late Directory root;
  late PathProviderPlatform original;

  setUp(() async {
    original = PathProviderPlatform.instance;
    root = await Directory.systemTemp.createTemp('opx-directories-');
    ServerEnvironment.resetForTesting();
  });
  tearDown(() async {
    PathProviderPlatform.instance = original;
    ServerEnvironment.resetForTesting();
    await root.delete(recursive: true);
  });

  test('caches stay beside the data where the plugin has none', () async {
    PathProviderPlatform.instance = _NoCachePaths(root.path);
    expect((await appCacheDirectory()).path, '${root.path}/support/cache');
  });

  test('the system cache directory is used where there is one', () async {
    PathProviderPlatform.instance = _CachePaths(root.path);
    expect((await appCacheDirectory()).path, '${root.path}/caches');
  });
}
