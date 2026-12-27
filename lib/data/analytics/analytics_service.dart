import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/posthog_flutter_dart.dart';

import '../../core/app_platform.dart';
import '../configuration/configuration_database.dart';

/// Only the main engine owns the SDK. Other engines forward bounded events.
class AnalyticsService with WidgetsBindingObserver {
  AnalyticsService._();
  static final instance = AnalyticsService._();
  static const token = String.fromEnvironment(
    'POSTHOG_PROJECT_TOKEN',
    defaultValue: kReleaseMode
        ? 'phc_zduHr5ANVHceCeoTiMsp5EfWcFEjeDtTMhzDEvjrpCNc'
        : '',
  );
  static const host = String.fromEnvironment(
    'POSTHOG_INGEST_HOST',
    defaultValue: 'https://us.i.posthog.com',
  );
  static const _builtEnvironment = String.fromEnvironment(
    'ANALYTICS_ENVIRONMENT',
    defaultValue: kReleaseMode ? 'production' : 'development',
  );

  /// Set to 1 to keep a test of a released package out of production data.
  static const testRunVariable = 'OPENPLAYX_TEST_RUN';
  static final environment = resolveEnvironment(
    _builtEnvironment,
    automated:
        const bool.hasEnvironment('OPENPLAYX_SNAPSHOT_TOUR') ||
        const bool.hasEnvironment('OPENPLAYX_DEBUG_SEED'),
    variables: kIsWeb ? const {} : Platform.environment,
  );

  @visibleForTesting
  static String resolveEnvironment(
    String built, {
    required bool automated,
    required Map<String, String> variables,
  }) =>
      built == 'production' && (automated || variables[testRunVariable] == '1')
      ? 'validation'
      : built;
  static const events = {
    'pricing_viewed',
    'plan_selected',
    'checkout_failed',
    'checkout_cancelled',
    'app_first_observed',
    'app_session_started',
    'app_usage',
    'screen_usage',
    'ui_interaction',
    'playback_progress',
    'playback_finished',
    'playback_video_decoding',
    'player_fullscreen_changed',
    r'$screen',
    r'$exception',
    'welcome_choice',
    'sign_in_completed',
    'source_picker_closed',
    'source_form_opened',
    'source_connect_attempted',
    'source_form_closed',
    'source_connection_completed',
    'source_added',
    'space_pairing_completed',
    'connector_binding_approved',
    'library_scan_completed',
    'playback_requested',
    'playback_started',
    'playback_startup_completed',
    'playback_failed',
    'ai_request_submitted',
    'ai_task_completed',
    'mcp_configured',
    'mcp_first_call_succeeded',
    'mcp_probe_completed',
    'mcp_call_completed',
    'builtin_plugin_enabled',
    'builtin_plugin_first_use_succeeded',
    'subtitle_generation_completed',
  };
  static const _sourceTypes = {
    'local',
    'smb',
    'webdav',
    'ftp',
    'sftp',
    's3',
    'plex',
    'jellyfin',
    'emby',
    'dlna',
    'onedrive',
    'dropbox',
    'googledrive',
    'unknown',
  };
  static const values = <String, Set<String>>{
    'provider': {'stripe', 'apple', 'google'},
    'plan_id': {'family6', 'family12', 'relay30', 'relay100', 'relay500'},
    'source_type': _sourceTypes,
    'focused_source_type': _sourceTypes,
    'status': {'success', 'failed', 'cancelled', 'timeout'},
    'welcome_choice': {'apple', 'google', 'email', 'join', 'skip'},
    'sign_in_method': {'apple', 'google', 'email', 'register'},
    'usage_end': {'interval', 'navigation', 'background', 'closed'},
    'form_step': {
      'opened',
      'input',
      'sign_in',
      'connect_failed',
      'connected',
      'added',
    },
    'media_kind': {'video', 'audio', 'unknown'},
    'playback_method': {'direct_play', 'remux', 'transcode'},
    'disc_content': {'menu', 'title', 'unknown'},
    'failure_reason': {
      'file_missing',
      'source_missing',
      'access_denied',
      'sign_in_required',
      'storage_error',
      'server_error',
      'request_rejected',
      'invalid_response',
      'host_lookup',
      'connection_refused',
      'unreachable',
      'tls',
      'timeout',
      'other',
    },
    'route': {'local', 'direct', 'relay', 'unknown'},
    'startup_stage': {
      'source_resolution',
      'route_selection',
      'relay_session',
      'source_connection',
      'player_open',
      'first_output',
    },
    'playback_engine': {'vlc', 'mpv', 'unknown'},
    'decode_mode': {'hardware', 'software', 'unknown'},
    'software_reason': {
      'disabled',
      'codec_not_allowed',
      'no_decoder',
      'no_usable_decoder',
      'device_unavailable',
      'format_unsupported',
      'init_failed',
      'decode_failed',
      'unknown',
    },
    'dynamic_range': {
      'sdr',
      'hdr10',
      'hdr10_plus',
      'hlg',
      'dolby_vision',
      'unknown',
    },
    'cache_status': {'hit', 'miss', 'disabled', 'unknown'},
    'startup_boundary': {
      'displayed_frame',
      'estimated_frame',
      'disc_menu',
      'audio_output',
      'playing_state',
    },
    'backend': {'local', 'http', 'platform', 'unknown'},
    'task_type': {'agent', 'subtitle'},
    'ai_failure_stage': {'model_configuration', 'response', 'history'},
    'builtin_plugin_kind': {'source', 'embedded_whisper'},
    'error_category': {
      'network',
      'authentication',
      'timeout',
      'playback',
      'configuration',
      'policy',
      'protocol',
      'budget',
      'provider',
      'storage',
      'not_found',
      'unsupported',
      'invalid_input',
      'cancelled',
      'unknown',
    },
  };
  static const numericKeys = {
    'duration_ms',
    'startup_ms',
    'startup_metric_version',
    'resolve_ms',
    'open_started_ms',
    'ready_ms',
    'first_byte_ms',
    'first_source_byte_ms',
    'first_source_read_ms',
    'connection_ms',
    'sample_interval_ms',
    'cache_read_bytes',
    'source_read_bytes',
    'playing_ms',
    'buffering_ms',
    'buffering_count',
    'position_ms',
    'media_duration_ms',
    'progress_percent',
    'screen_width',
    'screen_height',
    'viewport_width',
    'viewport_height',
    'x',
    'y',
    'timezone_offset_minutes',
    'item_count',
    'attempt_count',
    'key_count',
    'scroll_percent',
    'source_count',
    'expected_media_ms',
    'advanced_media_ms',
    'playback_speed_percent',
    'shown_frames',
    'dropped_frames',
    'disc_menu_ms',
    'viewport_display_percent',
    'error_line',
    'video_width',
    'video_height',
    'video_fps',
    'video_bit_depth',
    'video_level',
    'video_bitrate_kbps',
    'dolby_vision_profile',
  };
  static const labelKeys = {
    'screen_name',
    r'$screen_name',
    'playback_id',
    'engine_role',
    'error_type',
    'error_code',
    'error_module',
    'error_function',
    'locale',
    'hardware_decoder',
    'video_codec',
    'pixel_format',
    'container',
  };

  /// Hardware and codec profile names, which contain spaces.
  static const descriptionKeys = {
    'video_profile',
    'device_model',
    'device_identifier',
    'device_chip',
    'gpu_model',
    'gpu_driver',
    'os_version',
  };
  static bool _safeValue(String key, Object value) =>
      values[key]?.contains(value) == true ||
      (key == 'activation_id' &&
          value is String &&
          RegExp(r'^[a-f0-9]{32}$').hasMatch(value)) ||
      ({
            'success',
            'completed',
            'bookmark_retry',
            'connector_source',
            'remote_source',
            'physical_device',
            'input_started',
            'selected',
            'ai_configured',
            'fullscreen',
            'handled',
          }.contains(key) &&
          value is bool) ||
      (numericKeys.contains(key) &&
          value is num &&
          value.isFinite &&
          value.abs() <= 2592000000) ||
      (labelKeys.contains(key) &&
          value is String &&
          RegExp(r'^[a-zA-Z0-9_.:-]{1,100}$').hasMatch(value)) ||
      (descriptionKeys.contains(key) &&
          value is String &&
          RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9 _.,:()+-]{0,99}$').hasMatch(value));

  /// Reported names for screens whose internal route name would mislead: the
  /// `plugins` tab is the AI chat, shown as "Ask". Data from before the rename
  /// keeps `plugins`.
  static const _screenNames = {'plugins': 'ask'};
  static Map<String, Object> sanitize(Map<String, Object> properties) => {
    for (final entry in properties.entries)
      if (_safeValue(entry.key, entry.value))
        entry.key: switch (entry.key) {
          'screen_name' ||
          r'$screen_name' => _screenNames[entry.value] ?? entry.value,
          _ => entry.value,
        },
  };
  bool _television = false;

  /// Called once the device is identified, before the first event.
  void configure({required bool television}) {
    if (_television == television) return;
    _television = television;
    final keyboard = HardwareKeyboard.instance;
    television
        ? keyboard.addHandler(_countKey)
        : keyboard.removeHandler(_countKey);
  }

  /// Android TV runs the Android app, which would report it as a phone.
  @visibleForTesting
  String get platform {
    final system = AppPlatform.operatingSystem;
    return system == 'android' && _television ? 'android_tv' : system;
  }

  /// Remote presses on the current screen; which keys is never kept.
  int _keys = 0;
  bool _countKey(KeyEvent event) {
    if (event is KeyDownEvent) _keys++;
    return false;
  }

  bool _ready = false;
  bool get enabled => _ready;
  bool get configured => token.isNotEmpty;
  String _version = 'unknown';
  final _foreground = Stopwatch();
  final _screenTime = Stopwatch();
  String _screen = 'home';
  String tabScreen = 'home';
  DateTime? _backgroundAt;
  Timer? _usageTimer;
  bool get forwarding => _forward != null;
  bool get ownsSdk => _ready && _forward == null;

  Map<String, Object> get _context {
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    return {
      'origin': 'app',
      'environment': environment,
      'schema_version': 2,
      'app_version': _version,
      'platform': platform,
      'locale': WidgetsBinding.instance.platformDispatcher.locale
          .toLanguageTag(),
      'timezone_offset_minutes': DateTime.now().timeZoneOffset.inMinutes,
      if (view != null) ...{
        'screen_width': view.display.size.width / view.display.devicePixelRatio,
        'screen_height':
            view.display.size.height / view.display.devicePixelRatio,
        'viewport_width': view.physicalSize.width / view.devicePixelRatio,
        'viewport_height': view.physicalSize.height / view.devicePixelRatio,
      },
    };
  }

  /// [end] says why this stretch of use ended.
  Future<void> _flushUsage(String end) async {
    final sends = <Future<void>>[];
    if (_foreground.isRunning && _foreground.elapsedMilliseconds > 0) {
      sends.add(
        capture('app_usage', {'duration_ms': _foreground.elapsedMilliseconds}),
      );
      _foreground.reset();
    }
    if (_screenTime.isRunning && _screenTime.elapsedMilliseconds > 0) {
      sends.add(
        capture('screen_usage', {
          'screen_name': _screen,
          'duration_ms': _screenTime.elapsedMilliseconds,
          'usage_end': end,
          if (_television) 'key_count': _keys,
        }),
      );
      _screenTime.reset();
      _keys = 0;
    }
    await Future.wait(sends);
  }

  Future<void> screen(String name) async {
    if (!_safeValue('screen_name', name) ||
        name == _screen && _screenTime.isRunning) {
      return;
    }
    unawaited(_flushUsage('navigation'));
    _screen = name;
    if (_foreground.isRunning) _screenTime.start();
    await _captureScreen();
  }

  /// Setup state sent with each screen, so a visit that did nothing can be
  /// told apart from one that had nothing to do.
  Map<String, Object> Function()? screenState;

  Future<void> _captureScreen() {
    var state = const <String, Object>{};
    try {
      state = screenState?.call() ?? state;
    } catch (_) {
      // Unavailable while the library is opening or closing.
    }
    return capture(r'$screen', {...state, r'$screen_name': _screen});
  }

  void interaction(Offset position) {
    unawaited(
      capture('ui_interaction', {
        'screen_name': _screen,
        'x': position.dx,
        'y': position.dy,
      }),
    );
  }

  Future<void>? _initialization;
  bool _tvAdapterRegistered = false;
  Future<void> Function(String, Map<String, Object>)? _forward;

  void forwardTo(Future<void> Function(String, Map<String, Object>) callback) {
    _forward = callback;
  }

  /// Configured builds start analytics automatically; there is no user setting.
  Future<void> load() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (!configured) return;
    try {
      _version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      // Version metadata is optional and must not prevent initialization.
    }
    try {
      // Tizen, webOS and Vega have no native PostHog plugin.
      if (AppPlatform.isSmartTv && !_tvAdapterRegistered) {
        PosthogFlutterDart.registerWith();
        _tvAdapterRegistered = true;
      }
      final config = PostHogConfig(token)
        ..host = host
        ..captureApplicationLifecycleEvents = false
        ..sessionReplay = !AppPlatform.isSmartTv
        ..surveys = false
        ..personProfiles = PostHogPersonProfiles.always
        ..preloadFeatureFlags = false
        ..sendFeatureFlagEvent = false
        ..capturePushNotificationOpened = false
        ..capturePushNotificationSubscriptions = false
        ..disableGeoIp = false
        ..maxQueueSize = 100
        ..debug = false;
      config.sessionReplayConfig
        ..maskAllTexts = true
        ..maskAllImages = true
        ..maskAllPlatformViews = true
        ..maskCustomPaint = true
        ..sampleRate = 1;
      config.beforeSend = [
        (event) {
          if (!_ready || !events.contains(event.event)) return null;
          event.properties = {...?event.properties, ..._context};
          event.userProperties = {
            'app_version': _version,
            'platform': platform,
          };
          event.userPropertiesSetOnce = null;
          return event;
        },
      ];
      await Posthog().setup(config).timeout(const Duration(seconds: 4));
      // Clear any SDK opt-out persisted by earlier builds. The obsolete
      // analytics/enabled preference no longer controls collection.
      await Posthog().optIn();
      _ready = true;
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {
      // Local playback never depends on analytics initialization.
      return;
    }
    await _captureFirstObserved();
    await capture('app_session_started');
    _foreground.start();
    _screenTime.start();
    await _captureScreen();
    _usageTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _flushUsage('interval'),
    );
  }

  /// Link server-verified purchase events to this installation, without account data.
  Future<Map<String, Object>?> billingContext() async {
    if (!ownsSdk) return null;
    try {
      final distinctId = await Posthog().getDistinctId().timeout(
        const Duration(milliseconds: 250),
      );
      if (!RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(distinctId)) return null;
      return {
        'distinctId': distinctId,
        'origin': 'app',
        'environment': environment,
      };
    } catch (_) {
      return null;
    }
  }

  Future<void> _captureFirstObserved() async {
    try {
      final db = await ConfigurationDatabase.open();
      try {
        if (ConfigurationDatabase.readSetting(
              db,
              'analytics',
              'observed:$environment',
            ) !=
            true) {
          await capture('app_first_observed');
          ConfigurationDatabase.writeSetting(
            db,
            'analytics',
            'observed:$environment',
            true,
          );
        }
      } finally {
        db.close();
      }
    } catch (_) {
      // A local marker failure must not stop session or business events.
    }
  }

  /// Sends what is left before the App quits.
  Future<void> close() async {
    if (!_ready) return;
    await _flushUsage('closed');
    await Future.wait(_sending.toList());
    _foreground.stop();
    _screenTime.stop();
    _usageTimer?.cancel();
    _usageTimer = null;
    WidgetsBinding.instance.removeObserver(this);
    await Posthog().flush();
    _ready = false;
    _initialization = null;
  }

  /// Reports still on their way, which [close] waits for.
  final _sending = <Future<void>>{};

  Future<void> capture(
    String event, [
    Map<String, Object> properties = const {},
  ]) {
    final sending = _capture(event, properties);
    _sending.add(sending);
    return sending.whenComplete(() => _sending.remove(sending));
  }

  Future<void> _capture(String event, Map<String, Object> properties) async {
    if (!events.contains(event)) return;
    try {
      final safe = sanitize(properties);
      if (_forward != null) {
        await _forward!(event, safe).timeout(const Duration(seconds: 1));
        return;
      }
      if (!_ready) return;
      await Posthog()
          .capture(
            eventName: event,
            properties: {
              ...safe,
              if (event == r'$exception')
                r'$exception_list': [
                  {
                    'type': safe['error_type'] ?? 'Exception',
                    // Groups by place; the message itself is never sent.
                    'value': [
                      safe['error_type'] ?? 'Exception',
                      ?safe['error_code'],
                      ?safe['error_module'],
                      ?safe['error_function'],
                    ].join(' '),
                    'mechanism': {
                      'type': 'generic',
                      'handled': safe['handled'] ?? true,
                    },
                  },
                ],
              ..._context,
            },
          )
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      /* Never log event payloads or interrupt the caller. */
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_ready) return;
    if (state == AppLifecycleState.resumed) {
      if (_backgroundAt != null &&
          DateTime.now().difference(_backgroundAt!) >=
              const Duration(minutes: 30)) {
        unawaited(capture('app_session_started'));
      }
      _backgroundAt = null;
      _foreground.start();
      _screenTime.start();
      _usageTimer ??= Timer.periodic(
        const Duration(minutes: 1),
        (_) => _flushUsage('interval'),
      );
    } else if ({
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.detached,
    }.contains(state)) {
      unawaited(_flushUsage('background'));
      _foreground.stop();
      _screenTime.stop();
      _backgroundAt ??= DateTime.now();
      _usageTimer?.cancel();
      _usageTimer = null;
      unawaited(Posthog().flush());
    }
  }
}
