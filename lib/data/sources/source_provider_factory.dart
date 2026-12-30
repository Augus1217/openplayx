import '../../core/capabilities/source_capability.dart';
import 'cloud_oauth.dart';
import 'dlna_source.dart';
import 'dropbox_source.dart';
import 'file_sources.dart';
import 'google_drive_source.dart';
import 'media_server_sources.dart';
import 'network_file_sources.dart';
import 'onedrive_source.dart';
import 'source_config.dart';
import 'video_cache_pool.dart';

/// Builds the provider for one configuration snapshot and its secret.
SourceCapability createSourceProvider(
  SourceConfig config,
  String secret, {
  CloudTokenSession? cloudSession,
  bool ownsCloudSession = true,
  String cacheNamespace = 'local',
  VideoCachePool? videoCache,
}) => switch (config.kind) {
  SourceKind.onedrive => OneDriveSource(
    config,
    cloudSession ??
        CloudTokenSession(
          config.kind,
          CloudTokens.decode(secret),
          persist: (_) async {},
        ),
    ownsSession: ownsCloudSession,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.dropbox => DropboxSource(
    config,
    cloudSession ??
        CloudTokenSession(
          config.kind,
          CloudTokens.decode(secret),
          persist: (_) async {},
        ),
    ownsSession: ownsCloudSession,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.googledrive => GoogleDriveSource(
    config,
    cloudSession ??
        CloudTokenSession(
          config.kind,
          CloudTokens.decode(secret),
          persist: (_) async {},
        ),
    ownsSession: ownsCloudSession,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.local => LocalFolderPlugin(config, background: true),
  SourceKind.smb => SmbPlugin(
    config,
    secret,
    background: true,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.webdav => WebDavPlugin(
    config,
    secret,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.ftp => FtpPlugin(
    config,
    secret,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.sftp => SftpPlugin(
    config,
    secret,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.s3 => S3Plugin(
    config,
    secret,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
  SourceKind.plex => PlexPlugin(
    config,
    SourceHttp(
      config,
      secret,
      cacheNamespace: cacheNamespace,
      cachePool: videoCache,
    ),
  ),
  SourceKind.jellyfin || SourceKind.emby => JellyfinPlugin(
    config,
    SourceHttp(
      config,
      secret,
      cacheNamespace: cacheNamespace,
      cachePool: videoCache,
    ),
  ),
  SourceKind.dlna => DlnaPlugin(
    config,
    cacheNamespace: cacheNamespace,
    cachePool: videoCache,
  ),
};
