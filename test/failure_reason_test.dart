import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';
import 'package:openplayx/data/analytics/failure_reason.dart';
import 'package:openplayx/data/sources/file_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';

void main() {
  test('errors keep their kind and nothing of their text', () {
    const os = OSError('No such file: /Users/private/film.mkv', 2);
    final expected = <Object, (String?, String)>{
      const PathNotFoundException('/private', os): (
        'file_missing',
        'not_found',
      ),
      const PathAccessException('/private', os): ('access_denied', 'policy'),
      const FileSystemException('private', '/private', os): (
        'storage_error',
        'storage',
      ),
      TimeoutException('private'): ('timeout', 'timeout'),
      const HandshakeException('private'): ('tls', 'network'),
      const SocketException("Failed host lookup: 'private.example'"): (
        'host_lookup',
        'network',
      ),
      const SocketException('refused', osError: OSError('', 111)): (
        'connection_refused',
        'network',
      ),
      const SocketException('gone'): ('unreachable', 'network'),
      const FormatException('private'): ('invalid_response', 'protocol'),
      StateError('private'): ('other', 'unknown'),
      const PluginException('notFound', 'private'): (
        'file_missing',
        'not_found',
      ),
      const SocketException(
        'Failed to create server socket',
        osError: OSError('Address already in use', 98),
      ): ('port_in_use', 'configuration'),
      const PluginException('networkUnavailable', 'private'): (null, 'network'),
      PluginException(
        'networkUnavailable',
        'private',
        reason: httpFailureReason(502),
      ): ('server_error', 'provider'),
      const PluginException('authRequired', 'private'): (
        'sign_in_required',
        'authentication',
      ),
    };
    for (final MapEntry(key: error, value: (reason, category))
        in expected.entries) {
      expect(failureReason(error), reason, reason: '$error');
      expect(openFailureCategory(error), category, reason: '$error');
      final report = {
        'failure_reason': ?reason,
        'error_category': category,
      };
      expect(AnalyticsService.sanitize(report), report);
    }
  });

  test('a local folder that is gone is told from a missing file', () async {
    final folder = await Directory.systemTemp.createTemp('opx_reason');
    addTearDown(() async {
      if (await folder.exists()) await folder.delete(recursive: true);
    });
    final file = await File('${folder.path}/film.mkv').create();
    final source = LocalFolderPlugin(
      SourceConfig(
        id: 'local',
        kind: SourceKind.local,
        name: 'Local',
        address: folder.path,
      ),
    );
    Future<Object?> open(String path) async {
      try {
        await source.resolve(
          ResolveRequest(ResourceRef('local', path)),
          CallContext.forInstance('local'),
        );
        return null;
      } catch (error) {
        return failureReason(error);
      }
    }

    expect(await open(file.path), isNull);
    expect(await open('${folder.path}/gone.mkv'), 'file_missing');
    await folder.delete(recursive: true);
    expect(await open(file.path), 'source_missing');
  });
}
