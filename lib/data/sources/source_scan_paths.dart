import 'dart:io';

import 'android_saf_access.dart';
import 'source_config.dart';

/// Scan paths use native filesystem identity only for local filesystem sources.
extension SourceScanPaths on SourceConfig {
  String? nativeScanPath(String itemId) =>
      kind == SourceKind.local && !isAndroidContentUri(itemId) ? itemId : null;

  Future<String> resolveScanRoot() async {
    final root = rootPath;
    final path = nativeScanPath(root);
    if (path != null) {
      try {
        return await Directory(path).resolveSymbolicLinks();
      } catch (_) {
        // Preserve the configured root when it cannot be resolved.
      }
    }
    return root;
  }
}
