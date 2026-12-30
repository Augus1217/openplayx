import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Gives Apple platforms an opportunity to show their LAN privacy prompt
/// before the user saves a connection. Completion is not an authorization result.
abstract final class LocalNetworkAccess {
  static const channel = MethodChannel('openplayx/local_network');

  static Future<void> request() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.macOS)) {
      return;
    }
    try {
      await channel.invokeMethod<void>('request');
    } on PlatformException {
      // Best effort: the actual connection still reports connection failures.
    } on MissingPluginException {
      // Older native runners may not yet expose this channel.
    }
  }

  /// Discovers Bonjour/mDNS services via Apple's native `NetServiceBrowser`
  /// on iOS and macOS, which works without the restricted multicast entitlement.
  static Future<List<Map<String, Object?>>> discoverBonjour(
    List<String> serviceTypes, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.iOS &&
            defaultTargetPlatform != TargetPlatform.macOS)) {
      return const [];
    }
    try {
      final raw = await channel.invokeMethod<List<Object?>>('discoverBonjour', {
        'types': serviceTypes,
        'timeoutMs': timeout.inMilliseconds,
      });
      if (raw == null) return const [];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(
            (entry) => {
              for (final e in entry.entries)
                if (e.key is String) e.key! as String: e.value,
            },
          )
          .toList();
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }
}
