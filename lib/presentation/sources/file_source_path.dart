import '../../capabilities/library/file_source.dart';
import '../../data/sources/android_saf_access.dart';
import '../../data/sources/source_config.dart';

/// Readable path of the folder [root] on [connection]. Cloud drives, media
/// servers and Android folders identify it by an ID or `content://` URI: they
/// show the names in [trail]. Null when nothing readable is known.
String? readableScopePath(
  String root,
  List<ScopeStep> trail,
  SourceConfig? connection,
) {
  final names = trail.isEmpty ? null : trail.map((s) => s.name).join('/');
  if (isAndroidContentUri(root)) {
    final path = androidSafDisplayPath(root);
    // Only the system storage provider puts the path in its document IDs.
    return root.startsWith('content://com.android.externalstorage.documents/')
        ? path
        : names;
  }
  final opaque = connection == null
      ? !root.contains(RegExp(r'[/\\]'))
      : connection.kind.oauth ||
            !connection.isFileSource && !root.startsWith('/');
  return opaque ? names : root;
}
