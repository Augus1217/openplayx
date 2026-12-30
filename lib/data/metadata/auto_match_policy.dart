import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'metadata_repository.dart';

const autoMatchGlobalKey = 'autoMatchGlobal';
const autoMatchDisabledSourcesKey = 'autoMatchDisabledSources';
const autoMatchDisabledFileSourcesKey = 'autoMatchDisabledFileSources';
const autoMatchPolicyRevisionKey = 'autoMatchPolicyRevision';

/// Unified automatic metadata matching policy:
/// `Global AND Server AND FileSource` (all default to enabled).
///
/// Stored in `metadata_settings` (inside `configuration.sqlite3`) so foreground
/// UI, background worker isolates, Android WorkManager, and tvOS background
/// tasks all evaluate the exact same durable policy.
abstract final class AutoMatchPolicy {
  /// Global automatic metadata fetch switch (defaults to `true`).
  static bool globalEnabled(MetadataRepository metadata) =>
      metadata.setting(autoMatchGlobalKey) != 'false';

  /// Server / connection IDs that explicitly disabled automatic matching.
  static Set<String> disabledSources(MetadataRepository metadata) =>
      _decodeIdSet(metadata.setting(autoMatchDisabledSourcesKey));

  /// File-source (`file_sources.id`) IDs that explicitly disabled automatic matching.
  static Set<String> disabledFileSources(MetadataRepository metadata) =>
      _decodeIdSet(metadata.setting(autoMatchDisabledFileSourcesKey));

  /// Local server preference (independent of global switch).
  static bool sourceEnabled(MetadataRepository metadata, String sourceId) =>
      !disabledSources(metadata).contains(sourceId);

  /// Local file-source preference (independent of global and server switches).
  static bool fileSourceEnabled(
    MetadataRepository metadata,
    String fileSourceId,
  ) => !disabledFileSources(metadata).contains(fileSourceId);

  /// Effective policy for a server (`Global AND Server`).
  static bool effectiveForSource(
    MetadataRepository metadata,
    String sourceId,
  ) => globalEnabled(metadata) && sourceEnabled(metadata, sourceId);

  /// Effective policy for a file source (`Global AND Server AND FileSource`).
  static bool effectiveForFileSource(
    MetadataRepository metadata,
    String sourceId,
    String fileSourceId,
  ) =>
      effectiveForSource(metadata, sourceId) &&
      fileSourceEnabled(metadata, fileSourceId);

  /// Monotonic revision string bumped whenever any policy toggle changes.
  static String revisionOf(MetadataRepository metadata) =>
      metadata.setting(autoMatchPolicyRevisionKey, fallback: '0');

  /// Persists the global switch without overwriting server or file-source prefs.
  static void setGlobalEnabled(MetadataRepository metadata, bool enabled) {
    final nextRev = (int.tryParse(revisionOf(metadata)) ?? 0) + 1;
    metadata.setSettings({
      autoMatchGlobalKey: enabled ? 'true' : 'false',
      autoMatchPolicyRevisionKey: '$nextRev',
    });
  }

  /// Persists a server-level preference without overwriting file-source prefs.
  static void setSourceEnabled(
    MetadataRepository metadata,
    String sourceId,
    bool enabled,
  ) {
    final disabled = disabledSources(metadata);
    final changed = enabled ? disabled.remove(sourceId) : disabled.add(sourceId);
    if (!changed) return;
    final nextRev = (int.tryParse(revisionOf(metadata)) ?? 0) + 1;
    metadata.setSettings({
      autoMatchDisabledSourcesKey: jsonEncode(disabled.toList()..sort()),
      autoMatchPolicyRevisionKey: '$nextRev',
    });
  }

  /// Persists a file-source-level preference using its stable `file_sources.id`.
  static void setFileSourceEnabled(
    MetadataRepository metadata,
    String fileSourceId,
    bool enabled,
  ) {
    final disabled = disabledFileSources(metadata);
    final changed = enabled
        ? disabled.remove(fileSourceId)
        : disabled.add(fileSourceId);
    if (!changed) return;
    final nextRev = (int.tryParse(revisionOf(metadata)) ?? 0) + 1;
    metadata.setSettings({
      autoMatchDisabledFileSourcesKey: jsonEncode(disabled.toList()..sort()),
      autoMatchPolicyRevisionKey: '$nextRev',
    });
  }

  /// Evaluates whether automatic matching is allowed for [mediaId] under the
  /// current `Global AND Server AND FileSource` policy.
  ///
  /// When [mediaId] belongs to multiple file sources, it is allowed if at least
  /// one attached file source is effectively allowed.
  static bool isMediaAllowed(
    Database db,
    Database config,
    String mediaId, {
    bool? global,
    Set<String>? disabledSourceIds,
    Set<String>? disabledFileSourceIds,
  }) {
    final metadata = (global == null ||
            disabledSourceIds == null ||
            disabledFileSourceIds == null)
        ? MetadataRepository(db, configuration: config)
        : null;
    final isGlobalOn = global ?? globalEnabled(metadata!);
    if (!isGlobalOn) return false;
    final offSources = disabledSourceIds ?? disabledSources(metadata!);
    final offFileSources =
        disabledFileSourceIds ?? disabledFileSources(metadata!);
    if (offSources.isEmpty && offFileSources.isEmpty) return true;

    final evidenceRows = db.select(
      'SELECT DISTINCT file_source_id FROM media_evidence WHERE media_id=?',
      [mediaId],
    );
    if (evidenceRows.isNotEmpty) {
      final fsIds = [
        for (final row in evidenceRows) row['file_source_id'] as String,
      ];
      final sourceRows = config.select(
        'SELECT id, source_id FROM file_sources WHERE id IN (SELECT value FROM json_each(?))',
        [jsonEncode(fsIds)],
      );
      final sourceByFs = {
        for (final row in sourceRows)
          row['id'] as String: row['source_id'] as String,
      };
      for (final fsId in fsIds) {
        if (offFileSources.contains(fsId)) continue;
        final srcId = sourceByFs[fsId];
        if (srcId != null && offSources.contains(srcId)) continue;
        return true;
      }
      return false;
    }

    // Fallback for media without media_evidence rows (e.g. legacy or test rows).
    final resRows = db.select(
      'SELECT DISTINCT source FROM resources WHERE media_id=?',
      [mediaId],
    );
    if (resRows.isEmpty) return true;
    for (final row in resRows) {
      final srcId = row['source'] as String;
      if (!offSources.contains(srcId)) return true;
    }
    return false;
  }

  static Set<String> _decodeIdSet(String? raw) {
    if (raw == null || raw.isEmpty) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return {for (final item in decoded) if (item is String) item};
      }
    } catch (_) {}
    return <String>{};
  }
}
