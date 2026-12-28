import '../../data/metadata/metadata_repository.dart';

/// How OpenPlayX resolves metadata for media server sources
/// (Jellyfin, Emby, Plex).
enum ServerMetadataPriority {
  /// Reuse metadata and artwork scraped by the media server first (default).
  server,

  /// Prefer OpenPlayX's built-in recognition and TMDB/Bangumi scraping.
  app,
}

const serverMetadataPriorityKey = 'serverMetadataPriority';
const serverMetadataFallbackKey = 'serverMetadataFallback';

/// Reads and writes media server metadata scraping preferences stored in
/// [MetadataRepository] settings.
abstract final class ServerMetadataPrefs {
  static ServerMetadataPriority priorityOf(MetadataRepository metadata) {
    final raw = metadata.setting(serverMetadataPriorityKey);
    return raw == ServerMetadataPriority.app.name
        ? ServerMetadataPriority.app
        : ServerMetadataPriority.server;
  }

  static bool fallbackOf(MetadataRepository metadata) {
    final raw = metadata.setting(serverMetadataFallbackKey);
    return raw != 'false';
  }

  static void setPriority(
    MetadataRepository metadata,
    ServerMetadataPriority value,
  ) {
    metadata.setSettings({serverMetadataPriorityKey: value.name});
  }

  static void setFallback(MetadataRepository metadata, bool enabled) {
    metadata.setSettings({serverMetadataFallbackKey: enabled ? 'true' : 'false'});
  }
}
