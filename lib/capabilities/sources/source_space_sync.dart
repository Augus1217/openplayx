import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../core/capabilities/source_capability.dart';
import '../../data/library/source_visibility.dart';
import '../../data/remote_access/relay_subscription.dart';
import '../../data/sources/source_config.dart';
import '../../data/sources/source_sign_in.dart';
import '../../data/sync/space_crypto.dart';
import '../../data/sync/sync_service.dart';
import '../../data/configuration/configuration_database.dart';
import 'source_manager.dart';

/// Keeps this device's network source connections and the space in step.
///
/// * Every eligible local connection joins the space automatically; one that
///   reaches the same server and account as a space source reuses it.
/// * Space sources this device lacks are created locally.
/// * Passwords and media-server tokens travel only sealed with the space key.
///   Without the key the connection still syncs and the device signs in.
/// * Cloud drive sign-ins rotate their refresh tokens, so only the account and
///   root folder are shared; every device signs in to that account itself.
/// * Each side's last agreed state decides direction: a local edit is
///   uploaded, a remote edit is applied, and concurrent edits use their operation timestamps.
/// * Deleting a synced connection on a device keeps it off that device; it is
///   never deleted from the space or from other devices.
/// * Every source is handled on its own: one that fails is retried by the next
///   sync and never holds back the others.
class SourceSpaceSync {
  SourceSpaceSync(
    this.sync,
    this.sources, {
    Future<JellyfinSession> Function(SourceConfig config, String password)?
    signIn,
    this.signInTimeout = const Duration(seconds: 20),
  }) : _signIn = signIn ?? _mediaServerSignIn;
  final AccountSyncService sync;
  final SourceManager sources;
  final Future<JellyfinSession> Function(SourceConfig config, String password)
  _signIn;

  /// A server that does not answer must not hold up the rest of the sync.
  final Duration signInTimeout;

  /// When to try a server again that did not answer a sign-in, by source.
  final _signInRetry = <String, DateTime>{};

  static Future<JellyfinSession> _mediaServerSignIn(
    SourceConfig config,
    String password,
  ) async {
    final client = SourceSignIn();
    try {
      return await client.jellyfin(config, password);
    } finally {
      client.close();
    }
  }

  /// Local folder grants exist only on their device, and DLNA servers are
  /// discovered on the local network, so neither connection is shared.
  static const kinds = {
    SourceKind.smb,
    SourceKind.webdav,
    SourceKind.ftp,
    SourceKind.sftp,
    SourceKind.s3,
    SourceKind.plex,
    SourceKind.jellyfin,
    SourceKind.emby,
    SourceKind.onedrive,
    SourceKind.dropbox,
    SourceKind.googledrive,
  };

  static bool eligible(SourceConfig c) =>
      kinds.contains(c.kind) && c.remote == null;

  /// Whether the stored secret may be sealed into the space. OAuth refresh
  /// tokens rotate on use, so devices sharing one would invalidate each other.
  static bool sharesSecret(SourceKind kind) => !kind.oauth;

  static Map<String, dynamic> connectionOf(SourceConfig c) => {
    'kind': c.kind.name,
    'address': c.address.trim(),
    'username': c.username,
    'domain': c.domain,
    if (c.browseMode != null) 'browse_mode': c.browseMode,
    if (c.presetId != null) 'preset_id': c.presetId,
    if (c.kind.mediaBrowser && c.userId.isNotEmpty) 'user_id': c.userId,
    if (c.kind.oauth && c.cloudDriveId.isNotEmpty)
      'cloud_drive_id': c.cloudDriveId,
    if (c.kind.oauth && c.cloudRootId.isNotEmpty)
      'cloud_root_id': c.cloudRootId,
  };

  static SourceConfig _withConnection(
    SourceConfig config,
    Map<dynamic, dynamic> connection,
  ) => config.copyWith(
    address: connection['address'] as String,
    username: connection['username'] as String? ?? '',
    domain: connection['domain'] as String? ?? '',
    browseMode: connection['browse_mode'] as String?,
    presetId: connection['preset_id'] as String?,
    userId: connection['user_id'] as String?,
    cloudDriveId: connection['cloud_drive_id'] as String? ?? '',
    cloudRootId: connection['cloud_root_id'] as String? ?? '',
  );

  static String _canonical(Map<String, dynamic> value) => jsonEncode({
    for (final key in value.keys.toList()..sort()) key: value[key],
  });

  /// Same server and account, whatever the spelling of the address. A cloud
  /// drive also needs the same folder: two folders of one account are two
  /// sources, and matching them would replace one with the other.
  static String _identity(Map<dynamic, dynamic> connection) {
    var address = (connection['address'] as String? ?? '').trim().toLowerCase();
    while (address.endsWith('/')) {
      address = address.substring(0, address.length - 1);
    }
    return '${connection['kind']}|$address|${connection['username'] ?? ''}'
        '|${connection['cloud_drive_id'] ?? ''}'
        '|${connection['cloud_root_id'] ?? ''}';
  }

  Map<String, dynamic> _values(String uid) =>
      Map<String, dynamic>.from(sync.config('source:$uid')['values'] as Map);

  Map<String, dynamic>? _connection(String uid) {
    final value = _values(uid)['connection'];
    return value is Map ? Map<String, dynamic>.from(value) : null;
  }

  /// Runs one source's step. Its failure is left to the next sync, unless it
  /// is the Space itself that does not answer: then every source would fail.
  Future<void> _isolated(String owner, Future<void> Function() step) async {
    try {
      await step();
    } on Object catch (e) {
      sync.checkAccount(owner);
      if (e is SocketException ||
          e is TimeoutException ||
          e is http.ClientException ||
          e is RelayApiException &&
              (e.status == 401 || e.status == 429 || e.status >= 500)) {
        rethrow;
      }
    }
  }

  /// Saves a source, keeping one without a password on this device marked as
  /// waiting for sign-in instead of storing an empty password for it.
  Future<void> _save(SourceConfig config, String secret) async =>
      secret.isEmpty && await sources.storedSecret(config.id) == null
      ? sources.saveAwaitingSignIn(config)
      : sources.save(config, secret);

  /// Returns whether any binding changed.
  Future<bool> run(String owner) async {
    await sources.load();
    final store = sync.store, key = await sync.spaces.spaceKey(owner);
    var changed = false;
    final bindings = {
      for (final b in store.all(owner, 'source_binding'))
        b['local_id'] as String: b,
    };
    final locals = {for (final c in sources.configs) c.id: c};
    final dismissed = {
      for (final d in store.all(owner, 'source_dismissed'))
        d['source_uid'] as String,
    };

    for (final binding in bindings.values.toList()) {
      final local = binding['local_id'] as String;
      if (locals.containsKey(local)) continue;
      final uid = binding['source_uid'] as String;
      store.transaction(() {
        store.remove(owner, 'source_binding', local);
        store.remove(owner, 'source_sync', local);
        store.remove(owner, 'source_visibility', local);
        store.put(owner, 'source_dismissed', uid, {'source_uid': uid});
      });
      bindings.remove(local);
      dismissed.add(uid);
      changed = true;
    }

    final shared = [
      for (final s in store.all(owner, 'source'))
        if (s['deleted'] != true) s,
    ];
    // Connector discovery already supplies a space-scoped, stable service
    // identity. Bind its catalog without publishing a synthetic .invalid
    // address or copying this device's login into a direct connection.
    for (final config in locals.values) {
      final remote = config.remote;
      if (!kinds.contains(config.kind) ||
          remote == null ||
          remote.accountId != owner ||
          remote.connectorId?.isNotEmpty != true) {
        continue;
      }
      final match = RegExp(
        r'^service_([a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12})$',
        caseSensitive: false,
      ).firstMatch(remote.proxy);
      if (match == null) continue;
      final uid = match[1]!.toLowerCase();
      if (bindings[config.id]?['source_uid'] == uid) continue;
      await _isolated(owner, () async {
        await sync.registerSource(
          config.id,
          name: config.configuredName.isNotEmpty
              ? config.configuredName
              : remote.serviceName ?? config.kind.label,
          protocol: config.kind.name,
          namespace: 'connector:${remote.connectorId}:${remote.proxy}',
          sourceUid: uid,
        );
        bindings[config.id] = {'local_id': config.id, 'source_uid': uid};
        changed = true;
      });
    }
    for (final config in locals.values.where(eligible)) {
      await _isolated(owner, () async {
        var uid = bindings[config.id]?['source_uid'] as String?;
        if (uid == null) {
          final bound = {for (final b in bindings.values) b['source_uid']};
          final identity = _identity(connectionOf(config));
          final match = shared.where((s) {
            final connection = _connection(s['source_uid'] as String);
            return !bound.contains(s['source_uid']) &&
                s['protocol'] == config.kind.name &&
                connection != null &&
                _identity(connection) == identity;
          }).firstOrNull;
          uid = await sync.registerSource(
            config.id,
            name: match?['name'] as String? ?? config.displayName,
            protocol: config.kind.name,
            namespace: match?['namespace'] as String? ?? 'connection',
            sourceUid: match?['source_uid'] as String?,
          );
          store.remove(owner, 'source_dismissed', uid);
          bindings[config.id] = {'local_id': config.id, 'source_uid': uid};
          changed = true;
        }
        await _reconcile(owner, config, uid, key);
      });
    }

    final bound = {for (final b in bindings.values) b['source_uid']};
    for (final source in shared) {
      final uid = source['source_uid'] as String;
      if (bound.contains(uid) || dismissed.contains(uid)) continue;
      await _isolated(owner, () async {
        if (await _adopt(owner, source, key, locals.keys.toSet())) {
          changed = true;
        }
      });
    }
    for (final binding in store.all(owner, 'source_binding')) {
      final config = sources.configs
          .where((c) => c.id == binding['local_id'])
          .firstOrNull;
      if (config == null) continue;
      await _isolated(owner, () => _visibility(owner, config, binding));
    }
    return changed;
  }

  /// Reconcile switches separately from connection/password edits. A remote
  /// change wins a simultaneous edit; first adoption uses the Space policy.
  Future<void> _visibility(
    String owner,
    SourceConfig config,
    Map<String, dynamic> binding,
  ) async {
    final uid = binding['source_uid'] as String;
    final document = 'source:$uid', values = _values(uid);
    final previous = sync.store.get(owner, 'source_visibility', config.id);
    final remoteEnabled = values['scan_enabled'] as bool? ?? true;
    final oldEnabled = previous?['enabled'] as bool? ?? remoteEnabled;
    final enabled =
        (previous == null && values['scan_enabled'] != null) ||
            remoteEnabled != oldEnabled
        ? remoteEnabled
        : config.enabled;
    final patch = <String, dynamic>{};
    await _shareFolders(config, binding, values);
    if (enabled != remoteEnabled) {
      patch['scan_enabled'] = enabled;
    }
    Set<String> excluded() => (values['scan_exclusions'] as List? ?? [])
        .cast<String>()
        .map(SourceVisibility.folderPath)
        .toSet();
    final exclusions = excluded();
    final oldFolders = previous?['folders'] as Map? ?? {};
    final folders = <String, bool>{};
    for (final row in sync.configuration.select(
      "SELECT id,root,enabled FROM file_sources WHERE source_id=? AND id NOT LIKE 'sync:%'",
      [config.id],
    )) {
      final raw = row['root'] as String? ?? '';
      String path;
      try {
        path = raw.isEmpty ? '' : sync.sharedFolder(binding, raw);
      } on StateError {
        continue; // A folder outside this binding has no shared identity.
      }
      final local = row['enabled'] == 1;
      final old = oldFolders[path] as bool?;
      final remote = !exclusions.any(
        (r) => r.isEmpty || path == r || path.startsWith('$r/'),
      );
      // Only an actual switch edit modifies the shared exclusion list.
      // New enabled scopes must never erase a remote exclusion.
      if ((old != null && local != old && remote == old) ||
          (old == null && !local && remote)) {
        if (local) {
          exclusions.remove(path);
        } else {
          exclusions.add(path);
        }
      }
      final next = !exclusions.any(
        (r) => r.isEmpty || path == r || path.startsWith('$r/'),
      );
      folders[path] = next;
      if (next != local) {
        sync.configuration.execute(
          'UPDATE file_sources SET enabled=? WHERE id=?',
          [next ? 1 : 0, row['id']],
        );
      }
    }
    final original = excluded();
    if (original.length != exclusions.length ||
        !original.containsAll(exclusions)) {
      patch['scan_exclusions'] = exclusions.toList()..sort();
    }
    if (patch.isNotEmpty) {
      final localClock = ConfigurationDatabase.readSetting(
        sync.configuration,
        'source_edit_clocks',
        config.id,
      );
      await sync.patchConfig(
        document,
        patch,
        occurredAt: localClock is Map ? localClock['time'] as int? : null,
        clockId: localClock is Map ? localClock['id'] as String? : null,
      );
    }
    if (config.enabled != enabled) {
      await _save(config.copyWith(enabled: enabled), '');
    }
    sync.store.put(owner, 'source_visibility', config.id, {
      'enabled': enabled,
      'folders': folders,
    });
  }

  /// An administrator's explicit folder selection is the shared scope.
  /// Projected folders on other devices must never become a new selection.
  ///
  /// Folder edits are shared as they are made (`shareFolder`). This publishes
  /// the first selection, and adds folders chosen after the shared scope last
  /// changed but missing from it: chosen before the source was bound, or by
  /// versions that sent them with an outdated clock. Older ones stay out, as
  /// the later shared edit dropped them.
  Future<void> _shareFolders(
    SourceConfig config,
    Map<String, dynamic> binding,
    Map<String, dynamic> values,
  ) async {
    if (config.remote?.connectorId == null || !sync.spaceAdmin) return;
    final document = 'source:${binding['source_uid']}';
    final shared = (values['scan_roots'] as List?)?.cast<String>();
    final current = sync.config(document);
    final clock = (current['field_clocks'] as Map?)?['scan_roots'] as Map?;
    final changedAt =
        clock?['time'] as int? ??
        DateTime.tryParse(current['updated_at'] as String? ?? '')
            ?.millisecondsSinceEpoch ??
        0;
    final roots = {...?shared?.map(SourceVisibility.folderPath)};
    for (final row in sync.configuration.select(
      "SELECT root,created FROM file_sources WHERE source_id=? AND id NOT LIKE 'sync:%' AND id NOT LIKE 'sync-folder:%'",
      [config.id],
    )) {
      // `created` is in microseconds.
      if (shared != null && (row['created'] as int) ~/ 1000 <= changedAt) {
        continue;
      }
      try {
        roots.add(sync.sharedFolder(binding, row['root'] as String?));
      } on StateError {
        continue; // A folder outside this binding has no shared identity.
      }
    }
    // Also rewrites a folder listed twice or spelled with a slash.
    if (roots.length == (shared?.length ?? 0) &&
        roots.containsAll(shared ?? const [])) {
      return;
    }
    await sync.patchConfig(document, {'scan_roots': roots.toList()..sort()});
  }

  Future<String?> _openSecret(
    String owner,
    String uid,
    Object? sealed,
    SpaceKey? key,
  ) async {
    if (key == null || sealed is! Map) return null;
    try {
      return await SpaceCrypto.openSecret(
        key,
        Map<String, dynamic>.from(sealed),
        owner,
        uid,
      );
    } on Object {
      return null;
    }
  }

  /// Signs in to a Connector's Jellyfin or Emby with the account it publishes:
  /// these servers want a token of this device, not the password. Null leaves
  /// the source among the discovered ones, which offer to sign in.
  Future<({SourceConfig config, String token})?> _mediaServer(
    String owner,
    SourceConfig config,
    SpaceKey? key,
    String? password,
  ) async {
    if (config.username.trim().isEmpty || key == null || password == null) {
      return null;
    }
    final retryAt = _signInRetry[config.id];
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return null;
    // A refused account is tried again only after the Connector changes it:
    // repeating it, also after a restart, would make the server lock it.
    final account = await SpaceCrypto.digest(
      key,
      jsonEncode([config.username, password]),
    );
    if (sync.store.get(
          owner,
          'source_sign_in_refused',
          config.id,
        )?['account'] ==
        account) {
      return null;
    }
    try {
      final session = await _signIn(
        sources.withRemoteRoute(config),
        password,
      ).timeout(signInTimeout);
      sync.checkAccount(owner);
      return (
        config: config.copyWith(userId: session.userId),
        token: session.token,
      );
    } on Object catch (e) {
      sync.checkAccount(owner);
      if (e is PluginException &&
          const {'authRequired', 'permissionDenied'}.contains(e.code)) {
        sync.store.put(owner, 'source_sign_in_refused', config.id, {
          'account': account,
        });
      } else {
        _signInRetry[config.id] = DateTime.now().add(
          const Duration(minutes: 5),
        );
      }
      return null;
    }
  }

  /// Creates a space source on this device.
  Future<bool> _adopt(
    String owner,
    Map<String, dynamic> source,
    SpaceKey? key,
    Set<String> taken,
  ) async {
    final uid = source['source_uid'] as String, values = _values(uid);
    if ((source['namespace'] as String? ?? '').startsWith('connector:')) {
      // Resolve routes and credentials only through this Space's authenticated
      // service directory. Shared catalog metadata never supplies an endpoint.
      if (values['scan_roots'] is! List ||
          (values['scan_roots'] as List).isEmpty) {
        return false;
      }
      final entry = sources.discoveredSources
          .where(
            (entry) =>
                entry.accountId == owner &&
                entry.enabled &&
                entry.sourceUid == uid &&
                kinds.contains(entry.kind) &&
                entry.type == source['protocol'] &&
                source['namespace'] ==
                    'connector:${entry.connectorId}:${entry.serviceId}' &&
                !sources.sourceHidden(entry),
          )
          .firstOrNull;
      if (entry == null) return false;
      final secret = await entry.openSecret(key);
      if (entry.connection?['secret'] != null && secret == null) return false;
      var config = entry.draft();
      if (taken.contains(config.id)) return false;
      // An SFTP server always needs an account: without one the source stays
      // among the discovered ones until this device signs in.
      if (config.kind == SourceKind.sftp && config.username.trim().isEmpty) {
        return false;
      }
      if (config.kind.mediaBrowser) {
        final session = await _mediaServer(owner, config, key, secret);
        if (session == null) return false;
        config = session.config;
        await sources.save(config, session.token);
      } else if (secret == null &&
          (config.kind.requiresSecret || config.username.isNotEmpty)) {
        await sources.saveAwaitingSignIn(config);
      } else {
        await sources.save(config, secret ?? '');
      }
      await sync.registerSource(
        config.id,
        name: source['name'] as String,
        protocol: source['protocol'] as String,
        namespace: source['namespace'] as String,
        sourceUid: uid,
      );
      return true;
    }
    final connection = values['connection'];
    if (connection is! Map) return false;
    final kind = SourceKind.values.asNameMap()[connection['kind']];
    if (kind == null || !kinds.contains(kind)) return false;
    var stamp = DateTime.now().microsecondsSinceEpoch;
    while (taken.contains('$stamp')) {
      stamp++;
    }
    final config = _withConnection(
      SourceConfig(
        id: '$stamp',
        name: values['name'] as String? ?? '',
        kind: kind,
        address: '',
      ),
      connection,
    );
    final secret = sharesSecret(kind)
        ? await _openSecret(owner, uid, values['secret'], key)
        : null;
    try {
      // A shared account without a password is an account without one; a
      // sealed password this device cannot open, or no key, is a missing one.
      final missing = key == null || values['secret'] != null;
      if (secret == null &&
          (kind.requiresSecret || missing && config.username.isNotEmpty)) {
        // Cloud drives, and any account whose password this device cannot
        // open, appear here and wait for this device to sign in.
        await sources.saveAwaitingSignIn(config);
      } else {
        await sources.save(config, secret ?? '');
      }
    } on Object {
      return false;
    }
    taken.add(config.id);
    await sync.registerSource(
      config.id,
      name: source['name'] as String,
      protocol: source['protocol'] as String,
      namespace: source['namespace'] as String,
      sourceUid: uid,
    );
    sync.store.put(owner, 'source_sync', config.id, {
      'connection': _canonical(connectionOf(config)),
      'secret': key == null || secret == null
          ? null
          : await SpaceCrypto.digest(key, secret),
    });
    return true;
  }

  Future<void> _reconcile(
    String owner,
    SourceConfig config,
    String uid,
    SpaceKey? key,
  ) async {
    final document = 'source:$uid', values = _values(uid);
    final state = sync.store.get(owner, 'source_sync', config.id);
    final patch = <String, dynamic>{};

    final local = connectionOf(config), localText = _canonical(local);
    final remote = values['connection'] is Map
        ? Map<String, dynamic>.from(values['connection'] as Map)
        : null;
    var connectionState = localText;
    Map<String, dynamic>? applyConnection;
    if (remote == null) {
      patch['connection'] = local;
    } else if (_canonical(remote) != localText) {
      final localUnchanged = state == null || state['connection'] == localText;
      if (localUnchanged && remote['kind'] == config.kind.name) {
        applyConnection = remote;
        connectionState = _canonical(remote);
      } else {
        patch['connection'] = local;
      }
    }

    var secretState = state?['secret'] as String?;
    String? applySecret;
    final sealed = values['secret'];
    final remoteSecret = await _openSecret(owner, uid, sealed, key);
    // A secret sealed by another key stays untouched until this device has
    // that key.
    if (sharesSecret(config.kind) &&
        key != null &&
        (sealed == null || remoteSecret != null)) {
      final localSecret = await sources.storedSecret(config.id) ?? '';
      final localDigest = await SpaceCrypto.digest(key, localSecret);
      Future<void> upload() async {
        if (localSecret.isNotEmpty) {
          patch['secret'] = await SpaceCrypto.sealSecret(
            key,
            localSecret,
            owner,
            uid,
          );
        }
        secretState = localDigest;
      }

      if (remoteSecret == null) {
        await upload();
      } else {
        final remoteDigest = await SpaceCrypto.digest(key, remoteSecret);
        if (remoteDigest == localDigest) {
          secretState = localDigest;
        } else if (state == null ||
            state['secret'] == null ||
            state['secret'] == localDigest) {
          applySecret = remoteSecret;
          secretState = remoteDigest;
        } else {
          await upload();
        }
      }
    }

    if (patch.isNotEmpty) {
      final localClock = ConfigurationDatabase.readSetting(
        sync.configuration,
        'source_edit_clocks',
        config.id,
      );
      await sync.patchConfig(
        document,
        patch,
        occurredAt: localClock is Map ? localClock['time'] as int? : null,
        clockId: localClock is Map ? localClock['id'] as String? : null,
      );
    }
    if (applyConnection != null || applySecret != null) {
      final next = applyConnection == null
          ? config
          : _withConnection(config, applyConnection);
      await _save(next, applySecret ?? '');
    }
    sync.store.put(owner, 'source_sync', config.id, {
      'connection': connectionState,
      'secret': secretState,
    });
  }
}
