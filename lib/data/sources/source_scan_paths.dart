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

/// The folder of a Windows path (`C:\Films\a.mkv`, `\\nas\share\a.mkv`),
/// null for a drive, a share or another kind of path.
String? windowsParentPath(String path) {
  final root = RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+[\\/]?)')
      .firstMatch(path)?[0];
  if (root == null) return null;
  final trimmed = path.replaceFirst(RegExp(r'[\\/]+$'), '');
  if (trimmed.length <= root.length) return null;
  final slash = trimmed.lastIndexOf(RegExp(r'[\\/]'));
  return slash < root.length ? root : trimmed.substring(0, slash);
}

/// Path of the Android document [uri] below the folder [folder], empty for the
/// folder itself; null when it lies elsewhere or either is no such address.
String? androidPathBelow(String folder, String uri) {
  if (!isAndroidContentUri(folder) || !isAndroidContentUri(uri)) return null;
  const apart = '\u0000';
  final path = androidSafRelativePath(folder, uri, fallbackName: apart);
  return path == apart ? null : path;
}

/// Folder names of the Android folder [uri], empty for a whole volume or a
/// provider whose IDs say nothing.
String androidFolderPath(String uri) {
  if (uri.trim().toLowerCase().endsWith('%3a') || uri.trim().endsWith(':')) {
    return '';
  }
  final path = androidSafDisplayPath(uri);
  return RegExp(r'^\d+$').hasMatch(path) ? '' : path;
}

/// Whether [config] names its files by ID, so a scan has to remember the
/// folder names itself.
bool usesOpaqueIds(SourceConfig config) =>
    config.kind.oauth ||
    config.kind == SourceKind.dlna ||
    config.kind == SourceKind.local && isAndroidContentUri(config.address);

/// Folder and file names an [item] ID holds, `/`-separated; null when it is
/// opaque. [name] is the file's own name.
String? itemPath(String item, String name) {
  if (isAndroidContentUri(item)) return androidSafDisplayPath(item);
  final known = item == name || item.contains(RegExp(r'[/\\]'));
  return known ? item.replaceAll('\\', '/') : null;
}
