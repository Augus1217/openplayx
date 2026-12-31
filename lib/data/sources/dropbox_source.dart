import '../../core/capabilities/source_capability.dart';
import '../../l10n/l10n.dart';
import 'cloud_file_source.dart';
import 'file_sources.dart' show checkOwnership;

class DropboxSource extends CloudFileSource {
  DropboxSource(
    super.config,
    super.session, {
    super.client,
    super.ownsSession,
    super.cacheNamespace,
    super.cachePool,
  });
  @override
  String get apiHost => 'api.dropboxapi.com';
  String? _accountName;
  bool _accountNameLoaded = false;

  Future<Map<String, dynamic>> rpc(String route, Map<String, dynamic> body) =>
      api(Uri.https(apiHost, '/2/$route'), body: body, post: true);

  @override
  Future<String?> get accountName async {
    if (_accountNameLoaded) return _accountName;
    _accountNameLoaded = true;
    try {
      final result = await api(
        Uri.https(apiHost, '/2/users/get_current_account'),
        post: true,
      );
      final email = (result['email'] as String?)?.trim();
      final displayName = ((result['name'] as Map?)?['display_name'] as String?)
          ?.trim();
      _accountName = (email != null && email.isNotEmpty)
          ? email
          : (displayName != null && displayName.isNotEmpty
                ? displayName
                : null);
    } catch (_) {
      // Optional metadata: current OAuth scope may omit account_info.read.
      _accountName = null;
    }
    return _accountName;
  }

  @override
  Future<CloudFile> root() async => config.cloudRootId.isEmpty
      ? const CloudFile('', '/', folder: true)
      : item(config.cloudRootId);
  CloudFile _file(Map<String, dynamic> j) => CloudFile(
    j['id'] as String,
    j['name'] as String,
    folder: j['.tag'] == 'folder',
    size: (j['size'] as num?)?.toInt(),
    path: j['path_lower'] as String?,
  );

  @override
  Future<CloudFile> metadata(String id) async {
    if (id.isEmpty) return const CloudFile('', '/', folder: true);
    _checkId(id);
    return _file(await rpc('files/get_metadata', {'path': id}));
  }

  // Parent lookup uses a path only to discover its stable ID. References
  // accepted from callers must always use Dropbox's stable id: form.
  void _checkId(String id) {
    if (!id.startsWith('id:')) {
      throw PluginException('permissionDenied', appStrings.errPathOutsideRoot);
    }
  }

  @override
  Future<CloudFile> checked(String? id, {bool fresh = false}) async {
    if (id != null && id.isNotEmpty) _checkId(id);
    return super.checked(id, fresh: fresh);
  }

  /// A file knows its whole path, so its folders need no requests.
  @override
  Future<CloudFile?> inside(
    CloudFile selected,
    String id, {
    required bool fresh,
  }) async {
    final found = await item(id, fresh: fresh);
    if (selected.id.isEmpty) return found;
    final root = selected.path, path = found.path;
    return root != null && path != null && path.startsWith('$root/')
        ? found
        : null;
  }

  final _folderIds = <String, (DateTime, String)>{};

  @override
  Future<ResourceRef?> parent(ResourceRef ref, CallContext context) async {
    checkOwnership(config.id, ref, context);
    final file = await checked(ref.id);
    final selected = await root();
    final path = file.path;
    if (file.id == selected.id || path == null) return null;
    final folder = path.substring(0, path.lastIndexOf('/'));
    if (folder == (selected.path ?? '')) {
      return ResourceRef(config.id, selected.id);
    }
    // The listing that named the file also named its folder.
    if (file.parent case final parent?) return ResourceRef(config.id, parent);
    final known = _folderIds[folder];
    if (known != null && CloudFileSource.within(known.$1, reuseTime)) {
      return ResourceRef(config.id, known.$2);
    }
    final asked = DateTime.now();
    final found = _file(await rpc('files/get_metadata', {'path': folder}));
    rememberItem(found);
    if (_folderIds.length >= 256) _folderIds.clear();
    _folderIds[folder] = (asked, found.id);
    return ResourceRef(config.id, found.id);
  }

  @override
  PluginException failure(int status, String body) => status != 409
      ? super.failure(status, body)
      : body.contains('no_permission') || body.contains('restricted_content')
      ? super.failure(403, body)
      : super.failure(404, body);

  @override
  Future<(List<CloudFile>, String?)> children(String id, String? cursor) async {
    final result = cursor == null
        ? await rpc('files/list_folder', {
            'path': id,
            'recursive': false,
            'include_deleted': false,
            'limit': 1000,
          })
        : await rpc('files/list_folder/continue', {'cursor': cursor});
    return (
      (result['entries'] as List)
          .cast<Map<String, dynamic>>()
          .where((j) => j['.tag'] == 'folder' || j['.tag'] == 'file')
          .map(_file)
          .toList(),
      result['has_more'] == true ? result['cursor'] as String : null,
    );
  }

  @override
  Future<Uri> download(String id) async => Uri.parse(
    (await rpc('files/get_temporary_link', {'path': id}))['link'] as String,
  );
}
