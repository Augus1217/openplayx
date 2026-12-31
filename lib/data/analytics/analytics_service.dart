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
import 'analytics_device.dart';
import 'analytics_events.dart';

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
  static Iterable<String> get events => analyticsEvents.keys;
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
    'source_stage': {
      'field_populated',
      'advanced_opened',
      'folder_picker',
      'discovery',
      'authorization',
      'server_selected',
      'submit',
      'blocked_on_exit',
      'validation',
      'connection_test',
      'save',
    },
    'source_field': {
      'name',
      'address',
      'port',
      'path',
      'domain',
      'username',
      'password',
      'token',
      'local_endpoint',
      'local_fingerprint',
      'folder',
      'access_key',
      'secret_key',
      'server',
      'account',
      'remote_proxy',
    },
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
      'no_videos',
      'no_servers',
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
      'port_in_use',
      'email_required',
      'provider_failed',
      'provider_not_handled',
      'provider_not_interactive',
      'provider_unknown',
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
    'playback_engine': {'vlc', 'mpv', 'system', 'unknown'},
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
    'warm_connection': {'ready', 'joined', 'stale', 'none'},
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
    'builtin_plugin_kind': {'embedded_whisper'},
    'voice_purpose': {'assistant', 'source_form'},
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
    'route_ms',
    'relay_session_ms',
    'relay_session_ready_ms',
    'relay_core_ms',
    'sample_interval_ms',
    'cache_read_bytes',
    'source_read_bytes',
    'playing_ms',
    'buffering_ms',
    'buffering_count',
    'seek_count',
    'seek_recovery_ms',
    'prefetched_bytes',
    'unused_prefetch_bytes',
    'read_ahead_seconds',
    'throughput_kbps',
    'cache_used_mb',
    'cache_limit_mb',
    'low_space_count',
    'write_failure_count',
    'process_memory_peak_mb',
    'position_ms',
    'media_duration_ms',
    'progress_percent',
    'item_count',
    'attempt_count',
    'key_count',
    'tap_count',
    'matched_count',
    'unmatched_count',
    'selection_count',
    'failed_count',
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

  /// Yes-or-no properties.
  static const flagKeys = {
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
    'smooth_motion',
  };
  static bool _safeValue(String key, Object value) =>
      values[key]?.contains(value) == true ||
      (key == 'activation_id' &&
          value is String &&
          RegExp(r'^[a-f0-9]{32}$').hasMatch(value)) ||
      (flagKeys.contains(key) && value is bool) ||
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
  bool _foreground = false;

  /// Player windows on screen. They count as use while the main one is hidden.
  final _windows = <String>{};

  /// The page of the player window while that window is used, not the main one.
  String? _windowScreen;
  String _windowPage = 'player';
  bool get _inUse => _foreground || _windows.isNotEmpty;
  String get _shown => _windowScreen ?? _screen;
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
      // 3: one event per fact, and `status` for every outcome.
      'schema_version': 3,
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
    if (_screenTime.isRunning && _screenTime.elapsedMilliseconds > 0) {
      sends.add(
        capture('screen_usage', {
          'screen_name': _shown,
          'duration_ms': _screenTime.elapsedMilliseconds,
          'usage_end': end,
          'tap_count': _taps,
          if (_television) 'key_count': _keys,
        }),
      );
      _screenTime.reset();
      _keys = _taps = 0;
    }
    await Future.wait(sends);
  }

  Future<void> screen(String name) async {
    if (!_safeValue('screen_name', name) ||
        name == _shown && (_screenTime.isRunning || forwarding)) {
      return;
    }
    assert(_registeredScreen(name));
    if (!forwarding) unawaited(_flushUsage('navigation'));
    _screen = name;
    _windowScreen = null;
    if (_foreground) _screenTime.start();
    await _captureScreen();
  }

  /// The user turned to a player window, or to another page in it.
  void windowScreen(String name) {
    if (!_safeValue('screen_name', name)) return;
    _windowPage = name;
    if (_windowScreen == name) return;
    unawaited(_flushUsage('navigation'));
    _windowScreen = name;
    unawaited(_captureScreen());
  }

  /// The user turned back to the main window.
  void _mainScreen() {
    if (_windowScreen == null) return;
    unawaited(_flushUsage('navigation'));
    _windowScreen = null;
    if (_foreground) unawaited(_captureScreen());
  }

  /// A player window appeared, was hidden or closed. It is measured here, as
  /// only this engine knows which of the windows is used.
  void windowVisible(String window, bool visible) {
    if (_forward case final forward?) {
      unawaited(
        forward(windowVisibility, {
          'window': window,
          'visible': visible,
        }).catchError((Object _) {}),
      );
      return;
    }
    final before = _inUse;
    visible ? _windows.add(window) : _windows.remove(window);
    if (!_ready) return;
    _settleWindows();
    if (_inUse == before) return;
    _inUse ? _resumeUsage() : _suspendUsage();
  }

  Timer? _settling;

  /// Turns to the only window that is left on screen. macOS hides and shows
  /// all of them at once, and each engine reports it on its own: waiting for
  /// the others keeps the page that was used before.
  void _settleWindows() {
    if (_windows.isEmpty && _windowScreen == null) return;
    _settling?.cancel();
    _settling = Timer(const Duration(milliseconds: 300), () {
      if (_foreground && _windows.isEmpty) _mainScreen();
      if (!_foreground && _windows.isNotEmpty) windowScreen(_windowPage);
    });
  }

  /// Setup state sent with each screen, so a visit that did nothing can be
  /// told apart from one that had nothing to do.
  Map<String, Object> Function()? screenState;

  /// A page can already be shown while the SDK is being set up.
  bool _screenSent = false;

  Future<void> _captureScreen() {
    _screenSent = _ready;
    var state = const <String, Object>{};
    try {
      state = screenState?.call() ?? state;
    } catch (_) {
      // Unavailable while the library is opening or closing.
    }
    return capture(r'$screen', {...state, r'$screen_name': _shown});
  }

  /// Taps and clicks on the current screen; where they landed is not kept.
  int _taps = 0;
  void interaction() {
    if (_forward case final forward?) {
      unawaited(forward(windowTap, const {}).catchError((Object _) {}));
    } else {
      _mainScreen();
      _taps++;
    }
  }

  /// What a player window sends the main engine for each tap; not an event.
  static const windowTap = 'window_tap';
  void countWindowTap() {
    windowScreen(_windowPage);
    _taps++;
  }

  /// Like [windowTap]: [windowVisible] of a player window.
  static const windowVisibility = 'window_visibility';

  Future<void>? _initialization;
  bool _tvAdapterRegistered = false;
  Future<void> Function(String, Map<String, Object>)? _forward;

  void forwardTo(Future<void> Function(String, Map<String, Object>) callback) {
    _forward = callback;
    // Its first page has no route name of its own.
    tabScreen = 'player';
    _screen = '';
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
    await _captureSession();
    _foreground = true;
    _screenTime.start();
    if (!_screenSent) await _captureScreen();
    _usageTimer?.cancel();
    _usageTimer = Timer.periodic(
      const Duration(minutes: 1),
      (_) => _flushUsage('interval'),
    );
  }

  Future<void> _captureSession() async {
    var device = const <String, Object>{};
    try {
      device = await AnalyticsDevice.properties().timeout(
        const Duration(seconds: 2),
      );
    } catch (_) {
      // The session counts without them.
    }
    await capture('app_session_started', device);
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
    _foreground = false;
    _settling?.cancel();
    _screenSent = false;
    _windows.clear();
    _windowScreen = null;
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
    // Release builds drop what is not registered; here it is a mistake.
    assert(_registered(event, properties));
    final sending = _capture(event, properties);
    _sending.add(sending);
    return sending.whenComplete(() => _sending.remove(sending));
  }

  static bool _registered(String event, Map<String, Object> properties) {
    final allowed = analyticsEvents[event];
    if (allowed == null) {
      throw ArgumentError('$event is not in analyticsEvents');
    }
    final unknown = properties.keys.where((key) => !allowed.contains(key));
    if (unknown.isNotEmpty) {
      throw ArgumentError('$event does not declare ${unknown.join(', ')}');
    }
    for (final MapEntry(:key, :value) in properties.entries) {
      // Names of hardware and formats come from outside the App; anything that
      // is not a plain name is dropped without being a mistake here.
      final known =
          (values[key]?.contains(value) ?? true) &&
          (!numericKeys.contains(key) || value is num) &&
          (!flagKeys.contains(key) || value is bool);
      if (!known) throw ArgumentError('$event: $key does not allow $value');
    }
    return true;
  }

  static bool _registeredScreen(String name) {
    if (!analyticsScreens.contains(name) &&
        !analyticsScreenPrefixes.any(name.startsWith)) {
      throw ArgumentError('$name is not in analyticsScreens');
    }
    return true;
  }

  Future<void> _capture(String event, Map<String, Object> properties) async {
    final allowed = analyticsEvents[event];
    if (allowed == null) return;
    try {
      final safe = sanitize({
        for (final entry in properties.entries)
          if (allowed.contains(entry.key)) entry.key: entry.value,
      });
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
      _foreground = true;
      _settleWindows();
      _resumeUsage();
    } else if ({
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.detached,
    }.contains(state)) {
      _foreground = false;
      _settleWindows();
      // A player window can still be on screen.
      if (_windows.isEmpty) _suspendUsage();
    }
  }

  void _resumeUsage() {
    if (_backgroundAt != null &&
        DateTime.now().difference(_backgroundAt!) >=
            const Duration(minutes: 30)) {
      unawaited(_captureSession());
    }
    _backgroundAt = null;
    _screenTime.start();
    _usageTimer ??= Timer.periodic(
      const Duration(minutes: 1),
      (_) => _flushUsage('interval'),
    );
  }

  void _suspendUsage() {
    unawaited(_flushUsage('background'));
    _screenTime.stop();
    _backgroundAt ??= DateTime.now();
    _usageTimer?.cancel();
    _usageTimer = null;
    unawaited(Posthog().flush());
  }
}
