import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../data/library/scan_status.dart';
import '../../data/sources/source_scan_paths.dart';

/// One folder on the way from a connection to a chosen folder. Sources such as
/// cloud drives address folders by opaque IDs, so the name is kept with it.
typedef ScopeStep = ({String id, String name});

String? encodeScopeTrail(List<ScopeStep> trail) => trail.isEmpty
    ? null
    : jsonEncode([
        for (final step in trail) {'id': step.id, 'name': step.name},
      ]);

/// Unreadable or missing data (rows saved by older versions) is no trail.
List<ScopeStep> decodeScopeTrail(String? json) {
  if (json == null) return const [];
  try {
    return [
      for (final step in jsonDecode(json) as List)
        (id: step['id'] as String, name: step['name'] as String),
    ];
  } catch (_) {
    return const [];
  }
}

/// A folder of a connection that feeds the library (a "file source").
@immutable
class FileSource {
  const FileSource({
    required this.id,
    required this.connectionId,
    required this.enabled,
    this.name,
    this.root,
    this.rootTrail = const [],
    this.status = ScanStatus.pending,
    this.error,
  });

  factory FileSource.fromRow(Map<String, Object?> row) => FileSource(
    id: row['id'] as String,
    connectionId: row['source'] as String,
    enabled: row['enabled'] == 1,
    name: row['name'] as String?,
    root: row['root'] as String?,
    rootTrail: decodeScopeTrail(row['root_trail'] as String?),
    status: row['status'] as String? ?? ScanStatus.pending,
    error: row['error'] as String?,
  );

  final String id;

  /// The connection (source instance) the folder belongs to.
  final String connectionId;
  final bool enabled;

  /// User-given name; null shows the connection's name.
  final String? name;

  /// Folder within the connection; null or empty is its root.
  final String? root;

  /// The folders from the connection down to [root], itself included; empty
  /// when unknown.
  final List<ScopeStep> rootTrail;

  /// Stored scan state ([ScanStatus]).
  final String status;
  final String? error;

  bool get isRoot => root == null || root!.isEmpty;
  bool get scanning => enabled && status == ScanStatus.scanning;
}

/// How a candidate folder scope overlaps an existing [FileSource] on the same
/// connection.
enum ScopeOverlapKind {
  /// Same folder scope as an existing file source.
  exact,

  /// Candidate subfolder is already covered by an existing parent folder.
  coveredByExisting,

  /// Candidate parent folder covers one or more existing subfolders.
  coversExisting,
}

/// One detected overlap between a candidate scope and an existing [FileSource].
@immutable
class ScopeOverlap {
  const ScopeOverlap({required this.kind, required this.existing});

  final ScopeOverlapKind kind;
  final FileSource existing;
}

/// Normalizes a file-source root path/id for overlap comparison.
/// Empty string represents the connection root (which covers all subfolders).
String normalizeScopeRoot(String? root) {
  if (root == null) return '';
  final unified = root.trim().replaceAll('\\', '/');
  if (unified.isEmpty) return '';
  var start = 0;
  var end = unified.length;
  while (start < end && unified.codeUnitAt(start) == 47) {
    start++;
  }
  while (end > start && unified.codeUnitAt(end - 1) == 47) {
    end--;
  }
  return unified.substring(start, end);
}

/// Compares a candidate [candidateRoot] against an [existingRoot] on the same
/// connection, returning the overlap kind or `null` when disjoint.
///
/// Cloud drives name folders by opaque IDs: [candidateAncestors] and
/// [existingAncestors] are the known IDs on the way to each root, which may
/// include the root itself.
ScopeOverlapKind? compareScopeRoots(
  String? candidateRoot,
  String? existingRoot, {
  Iterable<String> candidateAncestors = const [],
  Iterable<String> existingAncestors = const [],
}) {
  final candidate = normalizeScopeRoot(candidateRoot);
  final existing = normalizeScopeRoot(existingRoot);
  if (candidate == existing) return ScopeOverlapKind.exact;
  if (candidate.isEmpty) return ScopeOverlapKind.coversExisting;
  if (existing.isEmpty) return ScopeOverlapKind.coveredByExisting;
  // Android encodes the path inside the last segment of the address.
  final below = androidPathBelow(candidate, existing);
  if (below != null) {
    return below.isEmpty
        ? ScopeOverlapKind.exact
        : ScopeOverlapKind.coversExisting;
  }
  if (androidPathBelow(existing, candidate) != null) {
    return ScopeOverlapKind.coveredByExisting;
  }
  if (existingAncestors.map(normalizeScopeRoot).contains(candidate)) {
    return ScopeOverlapKind.coversExisting;
  }
  if (candidateAncestors.map(normalizeScopeRoot).contains(existing)) {
    return ScopeOverlapKind.coveredByExisting;
  }
  if (existing.startsWith('$candidate/')) {
    return ScopeOverlapKind.coversExisting;
  }
  if (candidate.startsWith('$existing/')) {
    return ScopeOverlapKind.coveredByExisting;
  }
  return null;
}
