import 'package:flutter/services.dart';

import '../../core/capabilities/source_capability.dart';
import '../../l10n/l10n.dart';

/// Whether [value] is an Android Storage Access Framework `content://` URI.
bool isAndroidContentUri(String value) => value.trim().startsWith('content://');

/// Extracts the decoded SAF document ID segment from a `content://` tree or
/// document URI (e.g. `primary:Movies/Anime`), or null if unrecognized.
String? _extractDocumentId(String uri) {
  final parsed = Uri.tryParse(uri.trim());
  if (parsed == null || parsed.scheme != 'content') return null;
  // Already decoded. Once more would fail on a folder named `100% Wolf`.
  final segments = parsed.pathSegments;
  // Standard SAF document URI: /tree/<treeId>/document/<docId>
  final docIdx = segments.lastIndexOf('document');
  if (docIdx >= 0 && docIdx + 1 < segments.length) {
    return segments[docIdx + 1];
  }
  // Standard SAF tree URI: /tree/<treeId>
  final treeIdx = segments.lastIndexOf('tree');
  if (treeIdx >= 0 && treeIdx + 1 < segments.length) {
    return segments[treeIdx + 1];
  }
  return null;
}

/// Human-friendly relative path for displaying an Android SAF URI in the UI
/// (e.g. `content://.../tree/primary%3AMovies%2FAnime` -> `Movies/Anime`).
String androidSafDisplayPath(String uri) {
  final docId = _extractDocumentId(uri);
  if (docId == null || docId.isEmpty) return uri.trim();
  final colon = docId.indexOf(':');
  final path = colon >= 0 ? docId.substring(colon + 1) : docId;
  final trimmed = path.replaceAll(RegExp(r'^/+|/+$'), '');
  if (trimmed.isNotEmpty) return trimmed;
  return colon > 0 ? docId.substring(0, colon) : docId;
}

/// Human-friendly folder/file basename for an Android SAF URI
/// (e.g. `content://.../tree/primary%3AMovies%2FAnime` -> `Anime`).
String androidSafDisplayName(String uri) {
  final path = androidSafDisplayPath(uri);
  final parts = path.split('/').where((s) => s.isNotEmpty).toList();
  return parts.isEmpty ? path : parts.last;
}

/// Computes the parent SAF document URI (or [treeUri] when [docUri] is a direct
/// child of the tree root), or null when [docUri] is already the tree root or
/// cannot be parsed.
String? androidSafParentUri(String treeUri, String docUri) {
  final rootId = _extractDocumentId(treeUri);
  final childId = _extractDocumentId(docUri);
  if (rootId == null || childId == null || childId == rootId) return null;
  final prefix = rootId.endsWith('/') || rootId.endsWith(':')
      ? rootId
      : '$rootId/';
  if (!childId.startsWith(prefix)) return null;
  final relative = childId.substring(prefix.length);
  final slash = relative.lastIndexOf('/');
  if (slash < 0) return treeUri.trim();
  final parentDocId = '$prefix${relative.substring(0, slash)}';
  final parsedTree = Uri.tryParse(treeUri.trim());
  if (parsedTree == null) return treeUri.trim();
  final encodedTree = Uri.encodeComponent(rootId);
  final encodedParent = Uri.encodeComponent(parentDocId);
  return '${parsedTree.scheme}://${parsedTree.authority}/tree/$encodedTree/document/$encodedParent';
}

/// Computes the slash-separated path of [docUri] relative to [treeUri], used for
/// `SourceConfig.allows` and `SourceConfig.excludedFromScan`.
String androidSafRelativePath(
  String treeUri,
  String docUri, {
  String fallbackName = '',
}) {
  final rootId = _extractDocumentId(treeUri);
  final childId = _extractDocumentId(docUri);
  if (rootId != null && childId != null) {
    if (childId == rootId) return '';
    final prefix = rootId.endsWith('/') || rootId.endsWith(':')
        ? rootId
        : '$rootId/';
    if (childId.startsWith(prefix)) {
      return childId.substring(prefix.length).replaceAll('\\', '/');
    }
  }
  return fallbackName;
}

/// One entry returned by Android SAF `listChildren`.
class AndroidSafEntry {
  const AndroidSafEntry({
    required this.id,
    required this.name,
    required this.isFolder,
    this.size,
  });

  final String id;
  final String name;
  final bool isFolder;
  final int? size;
}

/// Metadata returned by Android SAF `statDocument`.
class AndroidSafStat {
  const AndroidSafStat({
    required this.name,
    required this.isFolder,
    this.size,
  });

  final String name;
  final bool isFolder;
  final int? size;
}

/// Bridge to the Android `openplayx/source_access` SAF channel.
///
/// Replaceable via [override] for pure Dart unit tests.
class AndroidSafAccess {
  AndroidSafAccess({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('openplayx/source_access');

  static AndroidSafAccess _instance = AndroidSafAccess();
  static AndroidSafAccess get instance => _instance;

  static set override(AndroidSafAccess? value) {
    _instance = value ?? AndroidSafAccess();
  }

  final MethodChannel _channel;

  Future<bool> verifyTree(String treeUri) async {
    try {
      return await _channel.invokeMethod<bool>('verifyTree', treeUri) ?? false;
    } on PlatformException catch (e) {
      throw _translateError(e);
    }
  }

  Future<List<AndroidSafEntry>> listChildren(
    String treeUri, {
    String? documentUri,
  }) async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>('listChildren', {
        'treeUri': treeUri,
        if (documentUri != null && documentUri.isNotEmpty)
          'documentUri': documentUri,
      });
      if (raw == null) return const [];
      return [
        for (final item in raw)
          if (item is Map)
            AndroidSafEntry(
              id: '${item['id'] ?? ''}',
              name: '${item['name'] ?? ''}',
              isFolder: item['isFolder'] == true,
              size: item['size'] is int
                  ? item['size'] as int
                  : (item['size'] as num?)?.toInt(),
            ),
      ];
    } on PlatformException catch (e) {
      throw _translateError(e);
    }
  }

  Future<AndroidSafStat> statDocument(String uri) async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'statDocument',
        uri,
      );
      if (raw == null) {
        throw PluginException('notFound', appStrings.errFileNotFound);
      }
      return AndroidSafStat(
        name: '${raw['name'] ?? 'media'}',
        isFolder: raw['isFolder'] == true,
        size: raw['size'] is int
            ? raw['size'] as int
            : (raw['size'] as num?)?.toInt(),
      );
    } on PlatformException catch (e) {
      throw _translateError(e);
    }
  }

  Future<Uint8List> readRange(String uri, int offset, int length) async {
    try {
      final bytes = await _channel.invokeMethod<Uint8List>('readRange', {
        'uri': uri,
        'offset': offset,
        'length': length,
      });
      return bytes ?? Uint8List(0);
    } on PlatformException catch (e) {
      throw _translateError(e);
    }
  }

  PluginException _translateError(PlatformException e) {
    if (e.code == 'permissionDenied') {
      return PluginException(
        'permissionDenied',
        appStrings.localFolderPermissionDenied,
      );
    }
    if (e.code == 'notFound') {
      return PluginException('notFound', appStrings.errFileNotFound);
    }
    return PluginException(
      'ioError',
      e.message ?? appStrings.errSourceUnreachable,
      retryable: true,
    );
  }
}
