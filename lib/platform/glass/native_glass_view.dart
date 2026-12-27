import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Whether this Apple system has its own Liquid Glass views (iOS 26 / macOS 26).
bool get systemHasNativeGlass {
  if (kIsWeb || (!Platform.isIOS && !Platform.isMacOS)) return false;
  final major = parseMajorOsVersion(Platform.operatingSystemVersion);
  return major != null && major >= 26;
}

/// Parses the leading major OS version from `Platform.operatingSystemVersion`
/// (e.g. `"Version 26.0 (Build ...)"`, `"版本 27.2.1（版号 ...）"` -> 26 / 27).
@visibleForTesting
int? parseMajorOsVersion(String versionString) {
  final match = RegExp(r'(\d+)\.\d+').firstMatch(versionString);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// The system's Liquid Glass view: UIGlassEffect or NSGlassEffectView.
class NativeGlassView extends StatefulWidget {
  const NativeGlassView({
    super.key,
    required this.capsule,
    required this.cornerRadius,
    required this.clear,
    required this.dark,
    required this.highlighted,
  });
  final bool capsule;
  final double cornerRadius;
  final bool clear;
  final bool dark;
  final bool highlighted;

  @override
  State<NativeGlassView> createState() => _NativeGlassViewState();
}

class _NativeGlassViewState extends State<NativeGlassView> {
  static const _viewType = 'openplayx/native_glass';
  MethodChannel? _channel;
  Map<String, Object?>? _lastSent;

  Map<String, Object?> _params() => {
    'style': widget.clear ? 'clear' : 'regular',
    'capsule': widget.capsule,
    'cornerRadius': widget.cornerRadius,
    'dark': widget.dark,
    'tintArgb': widget.highlighted ? 0x24FFFFFF : null,
  };

  void _onCreated(int id) {
    _channel = MethodChannel('$_viewType/$id');
    final params = _params();
    if (!mapEquals(_lastSent, params)) {
      _sync(params);
    }
  }

  void _sync(Map<String, Object?> params) {
    _lastSent = params;
    final channel = _channel;
    if (channel == null) return;
    unawaited(
      channel
          .invokeMethod<void>('update', params)
          .catchError((Object _) {}, test: (e) => e is MissingPluginException),
    );
  }

  @override
  void didUpdateWidget(NativeGlassView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final params = _params();
    if (!mapEquals(_lastSent, params)) {
      _sync(params);
    }
  }

  @override
  Widget build(BuildContext context) {
    final params = _params();
    _lastSent ??= params;
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return AppKitView(
        viewType: _viewType,
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        creationParams: params,
        creationParamsCodec: const StandardMessageCodec(),
        onPlatformViewCreated: _onCreated,
      );
    }
    return UiKitView(
      viewType: _viewType,
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      creationParams: params,
      creationParamsCodec: const StandardMessageCodec(),
      onPlatformViewCreated: _onCreated,
    );
  }
}
