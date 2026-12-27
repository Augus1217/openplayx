import 'dart:async';

import 'package:sqlite3/sqlite3.dart';

import '../configuration/configuration_database.dart';
import 'analytics_service.dart';

/// Reports of an engine without the SDK, such as a WorkManager task, kept on
/// this device until the App itself runs and sends them.
abstract final class BackgroundReports {
  static const _namespace = 'analytics', _key = 'background_reports';

  /// The App may not be opened for weeks; the newest reports are kept.
  static const limit = 50;

  static void add(Database db, String event, Map<String, Object> properties) {
    try {
      _change(db, (reports) {
        reports.add({'event': event, 'properties': properties});
        return reports.length > limit
            ? reports.sublist(reports.length - limit)
            : reports;
      });
    } catch (_) {
      // Analytics must not affect the background work.
    }
  }

  /// Sends and forgets what was kept; called where the SDK runs.
  static void send(Database db) {
    // Still starting: the reports stay until they can be sent.
    final service = AnalyticsService.instance;
    if (!service.ownsSdk && !service.forwarding) return;
    var pending = const <Object?>[];
    try {
      if (_read(db).isEmpty) return;
      _change(db, (reports) {
        pending = reports;
        return const [];
      });
    } catch (_) {
      return; // Locked or closing; the next call sends them.
    }
    for (final report in pending) {
      if (report case {
        'event': final String event,
        'properties': final Map<String, dynamic> properties,
      }) {
        unawaited(
          service.capture(event, {
            for (final MapEntry(:key, :value) in properties.entries)
              if (value != null) key: value as Object,
          }),
        );
      }
    }
  }

  static List<Object?> _read(Database db) =>
      ConfigurationDatabase.readSetting(db, _namespace, _key)
          as List<Object?>? ??
      const [];

  static void _change(
    Database db,
    List<Object?> Function(List<Object?> reports) change,
  ) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final next = change([..._read(db)]);
      ConfigurationDatabase.writeSetting(db, _namespace, _key, next);
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}
