import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/analytics/analytics_service.dart';
import 'package:openplayx/data/diagnostics/diagnostics_bootstrap.dart';
import 'package:openplayx/data/diagnostics/playback_startup_trace.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Sentry.close);

  test('missing DSN starts normally without initializing Sentry', () async {
    var starts = 0;
    await runWithDiagnostics(DiagnosticRole.main, () async {
      starts++;
    }, dsn: '');
    expect(starts, 1);
    expect(Sentry.isEnabled, false);
  });

  test('application failures propagate without a second startup', () async {
    var starts = 0;
    await expectLater(
      runWithDiagnostics(DiagnosticRole.player, () async {
        starts++;
        throw StateError('startup');
      }, dsn: ''),
      throwsStateError,
    );
    expect(starts, 1);
  });

  test('reports the original exception, message and stack to Sentry', () async {
    SentryEvent? reported;
    await Sentry.init((options) {
      options
        ..dsn = 'https://public@example.invalid/1'
        ..transport = _NoOpTransport()
        ..beforeSend = (event, hint) {
          reported = event;
          return null;
        };
    });
    final error = StateError('Actual playback failure: fixture.mkv');
    final stack = StackTrace.fromString(
      '#0      play (package:openplayx/main.dart:42:7)',
    );

    await reportDiagnostic(error, DiagnosticRole.player, stack);

    expect(reported, isNotNull);
    expect(reported!.throwable, same(error));
    expect(reported!.exceptions!.single.type, 'StateError');
    expect(reported!.exceptions!.single.value, contains(error.message));
    expect(reported!.exceptions!.single.stackTrace!.frames.last.lineNo, 42);
    expect(reported!.tags!['engine_role'], 'player');
  });

  test(
    'an existing client starts the app once without reinitialization',
    () async {
      await Sentry.init((options) {
        options
          ..dsn = 'https://public@example.invalid/1'
          ..transport = _NoOpTransport();
      });
      var starts = 0;
      await runWithDiagnostics(DiagnosticRole.background, () async {
        starts++;
      });
      expect(starts, 1);
      expect(Sentry.isEnabled, isTrue);
    },
  );

  test(
    'lifecycle breadcrumbs attach to the next error without sending one',
    () async {
      SentryEvent? reported;
      await Sentry.init((options) {
        options
          ..dsn = 'https://public@example.invalid/1'
          ..transport = _NoOpTransport()
          ..beforeSend = (event, hint) {
            reported = event;
            return null;
          };
      });
      await runWithDiagnostics(DiagnosticRole.main, () async {});
      await recordDiagnosticBreadcrumb(
        'player_view',
        'app_resumed',
        data: {
          'active': true,
          'status': 'playing',
          'picture_in_picture': false,
        },
      );
      expect(reported, isNull);

      await Sentry.captureException(StateError('later failure'));
      final breadcrumbs = reported!.breadcrumbs!;
      expect(
        breadcrumbs.map((b) => b.message),
        contains('dart_entrypoint_started'),
      );
      final snapshot = breadcrumbs.last;
      expect(snapshot.category, 'openplayx.player_view');
      expect(snapshot.message, 'app_resumed');
      expect(snapshot.data, {
        'engine_role': 'main',
        'active': true,
        'status': 'playing',
        'picture_in_picture': false,
      });
    },
  );

  test('breadcrumb failures do not interrupt application startup', () async {
    await Sentry.init((options) {
      options
        ..dsn = 'https://public@example.invalid/1'
        ..transport = _NoOpTransport()
        ..beforeBreadcrumb = (breadcrumb, hint) {
          throw StateError('diagnostics unavailable');
        };
    });
    var starts = 0;
    await runWithDiagnostics(DiagnosticRole.main, () async {
      starts++;
    });
    await recordDiagnosticBreadcrumb('playback', 'stop_started');
    expect(starts, 1);
  });

  group('statistics', () {
    final counted = <Map<String, Object>>[];
    setUp(() async {
      counted.clear();
      AnalyticsService.instance.forwardTo((event, properties) async {
        if (event == r'$exception') counted.add(properties);
      });
      await Sentry.init((options) {
        options
          ..dsn = 'https://public@example.invalid/1'
          ..transport = _NoOpTransport()
          ..traceLifecycle = SentryTraceLifecycle.static
          ..tracesSampleRate = 1.0;
        countExceptions(options, DiagnosticRole.main);
      });
    });

    test('a playback measurement is not an exception', () async {
      await reportPlaybackStartup(DateTime.now().toUtc(), {
        'playback_id': 'attempt-1',
        'status': 'success',
        'duration_ms': 500,
      });
      await Sentry.captureMessage('note');
      expect(counted, isEmpty);
    });

    test('an exception tells its code and place but not its text', () async {
      await reportDiagnostic(
        const FileSystemException(
          'Cannot open',
          '/Users/private/film.mkv',
          OSError('Access denied', 5),
        ),
        DiagnosticRole.player,
        StackTrace.fromString(
          '#0      _File.open (dart:io/file_impl.dart:10:1)\n'
          '#1      PlayerController.command.<anonymous closure> '
          '(package:openplayx/capabilities/playback/player_controller.dart:42:7)\n'
          '#2      main (package:openplayx/main.dart:9:1)',
        ),
      );
      expect(counted, [
        {
          'error_type': 'FileSystemException',
          'error_code': 'os_5',
          'error_module': 'player_controller',
          'error_function': 'PlayerController.command',
          'error_line': 42,
          'handled': true,
          'engine_role': 'main',
        },
      ]);
    });
  });
}

class _NoOpTransport implements Transport {
  @override
  Future<SentryId?> send(SentryEnvelope envelope) async => null;
}
