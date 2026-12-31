import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/configuration/configuration_database.dart';
import 'package:openplayx/data/configuration/source_configuration_service.dart';
import 'package:openplayx/data/remote_access/api_contract.dart';
import 'package:openplayx/data/remote_access/discovered_source.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sync/space_crypto.dart';
import 'package:openplayx/data/sync/sync_service.dart';

import '../data/sync/account_sync_test.dart' show setup;

/// The sync API's source and config documents, shared by several devices.
class SpaceServer {
  final sources = <String, Map<String, dynamic>>{};
  final configs = <String, Map<String, dynamic>>{};
  final changes = <Map<String, dynamic>>[];
  final wire = <String>[];

  /// Sources the server refuses to register.
  final refused = <String>{};

  Map<dynamic, dynamic> values(String uid) =>
      configs['source:$uid']!['values'] as Map;

  http.Response _refused(String code) => http.Response(
    jsonEncode({
      'error': {'code': code},
    }),
    400,
  );

  http.Response _json(Object value, String path) => http.Response.bytes(
    utf8.encode(
      jsonEncode(
        ApiContract.request(Map<String, dynamic>.from(value as Map), path),
      ),
    ),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  void _changed(String kind, String id, Map<String, dynamic> data) => changes
      .add({'seq': changes.length + 1, 'kind': kind, 'id': id, 'data': data});

  Future<http.Response> handle(http.Request req) async {
    wire.add(req.body);
    final path = req.url.path;
    final body = req.body.isEmpty
        ? <String, dynamic>{}
        : ApiContract.response(
            jsonDecode(req.body) as Map<String, dynamic>,
            path,
          );
    if (path == '/v1/data/sources/register') {
      final uid = body['source_uid'] as String;
      if (refused.contains(uid)) return _refused('invalid_source');
      final source = sources[uid] ??= {
        'source_uid': uid,
        'name': body['name'],
        'protocol': body['protocol'],
        'namespace': body['namespace'],
        'version': 1,
      };
      _changed('source', uid, source);
      return _json(source, path);
    }
    if (path.startsWith('/v1/data/configs/')) {
      final id = Uri.decodeComponent(
        path.substring('/v1/data/configs/'.length),
      );
      final old =
          configs[id] ??
          {'id': id, 'version': 0, 'values': <String, dynamic>{}};
      if (req.method == 'GET') return _json(old, path);
      // Like the server: a field only takes a write with a newer clock.
      for (final key in ['scan_roots', 'scan_exclusions']) {
        // Like the server: only relative folders.
        final folders = (body['patch'] as Map)[key] as List?;
        if (folders?.any((f) => (f as String).startsWith('/')) == true) {
          return _refused('relative_scan_path_required');
        }
      }
      final values = Map<String, dynamic>.from(old['values'] as Map);
      final clocks = Map<String, dynamic>.from(
        old['field_clocks'] as Map? ?? {},
      );
      final stamp = body['write_clock'] as Map;
      var changed = false;
      for (final MapEntry(:key, :value) in (body['patch'] as Map).entries) {
        final last = clocks[key] as Map?;
        if (last != null) {
          final order = (stamp['time'] as int).compareTo(last['time'] as int);
          if (order < 0 ||
              order == 0 &&
                  (stamp['id'] as String).compareTo(last['id'] as String) <=
                      0) {
            continue;
          }
        }
        values[key as String] = value;
        clocks[key] = stamp;
        changed = true;
      }
      if (!changed) return _json(old, path);
      final next = configs[id] = {
        'id': id,
        'version': (old['version'] as int) + 1,
        'values': values,
        'field_clocks': clocks,
      };
      _changed('config', id, next);
      return _json(next, path);
    }
    if (path == '/v1/data/changes') {
      final cursor = int.parse(req.url.queryParameters['cursor'] ?? '0');
      final items = changes.where((c) => (c['seq'] as int) > cursor).toList();
      return _json({
        'items': items,
        'cursor': changes.length,
        'until': changes.length,
        'has_more': false,
      }, path);
    }
    return http.Response('{}', 200);
  }
}

/// The real source manager, with the Connector directory given by the test.
class DeviceSources extends SourceManager {
  DeviceSources(SourceConfigurationService configuration)
    : super(configuration: configuration);
  final directory = <DiscoveredSource>[];
  @override
  List<DiscoveredSource> get discoveredSources => directory;
  @override
  bool sourceHidden(DiscoveredSource source) => false;
  @override
  bool sourceVisibleToAccount(String id) => true;
  // The space account is not signed in to the manager's own Relay here.
  @override
  List<SourceConfig> get configs => configuration!.load();
  @override
  Future<String?> storedSecret(String id) async =>
      configuration!.readSecret(id);
  @override
  SourceConfig withRemoteRoute(SourceConfig config) => config;
}

typedef SpaceDevice = ({AccountSyncService sync, DeviceSources sources});

SpaceDevice spaceDevice(SpaceServer space, SpaceKey? key) {
  final h = setup(space.handle);
  if (key != null) giveSpaceKey(h.sync, key);
  return (
    sync: h.sync,
    sources: DeviceSources(SourceConfigurationService(h.configuration)),
  );
}

void giveSpaceKey(AccountSyncService sync, SpaceKey key) =>
    ConfigurationDatabase.writeSetting(
      sync.configuration,
      'sync_space_keys',
      'a',
      key.toJson(),
    );
