import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

/// Space scan rules also govern already indexed files. They are a view policy,
/// never evidence that a file disappeared from its server.
class SourceVisibility {
  static String _quote(String value) => "'${value.replaceAll("'", "''")}'";

  /// A shared folder without the slashes around it. Older versions and hand
  /// edits spell the same folder with or without them.
  static String folderPath(String value) => value
      .replaceAll('\\', '/')
      .replaceFirst(RegExp(r'^/+'), '')
      .replaceFirst(RegExp(r'/+$'), '');

  /// Media servers name items by ID: neither a library's ID nor its address is
  /// a prefix of the items in it. Only the folder whose scan found an item
  /// tells which library it belongs to.
  static bool opaqueItems(Object? protocol) =>
      const {'jellyfin', 'emby', 'plex'}.contains(protocol);

  /// Whether a media server folder is inside the shared [roots]. No roots, or
  /// the server root among them, share everything.
  static bool sharesFolder(Iterable<String> roots, String folder) {
    final shared = roots.map(folderPath).toSet();
    return shared.isEmpty ||
        shared.contains('') ||
        shared.contains(folderPath(folder));
  }

  static String predicate(Database configuration, String? owner, String alias) {
    if (owner == null) return '1';
    final clauses = <String>[];
    for (final row in configuration.select(
      """SELECT b.id,json_extract(b.data,'\$.root') AS root,c.data,
        (SELECT json_extract(s.data,'\$.protocol') FROM account_sync s
          WHERE s.account=b.account AND s.kind='source'
            AND s.id=json_extract(b.data,'\$.source_uid')) AS protocol
      FROM account_sync b JOIN account_sync c ON c.account=b.account
        AND c.kind='config' AND c.id='source:'||json_extract(b.data,'\$.source_uid')
      WHERE b.account=? AND b.kind='source_binding'""",
      [owner],
    )) {
      final values =
          (jsonDecode(row['data'] as String) as Map)['values'] as Map;
      final root = folderPath(row['root'] as String? ?? '');
      final item = "rtrim(ltrim(replace($alias.item,char(92),'/'),'/'),'/')";
      String matches(String rule) {
        final path = [
          root,
          folderPath(rule),
        ].where((v) => v.isNotEmpty).join('/');
        if (path.isEmpty) return '1';
        // substr equality treats %, _ and quotes literally, unlike LIKE.
        return '($item=${_quote(path)} OR substr($item,1,length(${_quote('$path/')}))=${_quote('$path/')})';
      }

      final terms = <String>[];
      if (values['scan_enabled'] == false) terms.add('0');
      final roots = (values['scan_roots'] as List? ?? []).cast<String>();
      final excluded = (values['scan_exclusions'] as List? ?? [])
          .cast<String>();
      if (opaqueItems(row['protocol'])) {
        terms.addAll(
          _scannedBy(
            configuration,
            row['id'] as String,
            roots,
            excluded,
            alias,
          ),
        );
      } else if (roots.isNotEmpty) {
        terms.add('(${roots.map(matches).join(' OR ')})');
      }
      if (excluded.isNotEmpty) {
        terms.add('NOT (${excluded.map(matches).join(' OR ')})');
      }
      if (terms.isNotEmpty) {
        clauses.add(
          '($alias.source<>${_quote(row['id'] as String)} OR (${terms.join(' AND ')}))',
        );
      }
    }
    return clauses.isEmpty ? '1' : clauses.join(' AND ');
  }

  /// Limits a media server to what its shared libraries' scans found. An item
  /// no scan placed in a shared library stays hidden: it may belong to one
  /// that is not shared.
  static List<String> _scannedBy(
    Database configuration,
    String source,
    List<String> roots,
    List<String> excluded,
    String alias,
  ) {
    final hiddenFolders = excluded.map(folderPath).toSet();
    final limited = roots.isNotEmpty && !roots.map(folderPath).contains('');
    if (!limited && hiddenFolders.isEmpty) return const [];
    final shared = <String>[], hidden = <String>[];
    for (final folder in configuration.select(
      'SELECT id,root FROM file_sources WHERE source_id=?',
      [source],
    )) {
      final id = folder['id'] as String;
      final root = folder['root'] as String? ?? '';
      if (hiddenFolders.contains(folderPath(root))) {
        hidden.add(_quote(id));
      } else if (limited
          ? sharesFolder(roots, root)
          // The catalog's own scope covers the whole server and does not know
          // an item's library.
          : !id.startsWith('sync:')) {
        shared.add(_quote(id));
      }
    }
    String found(List<String> folders) =>
        'EXISTS (SELECT 1 FROM evidence v WHERE v.resource_id=$alias.id '
        'AND v.file_source_id IN (${folders.join(',')}))';
    return [
      if (limited)
        found(shared)
      else if (hidden.isNotEmpty)
        '(${found(shared)} OR NOT ${found(hidden)})',
    ];
  }
}
