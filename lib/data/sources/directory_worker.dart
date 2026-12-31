import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show Locale;

import '../../core/capabilities/source_capability.dart';
import '../../l10n/l10n.dart';
import '../analytics/failure_reason.dart';
import 'source_config.dart';
import 'file_sources.dart';

/// Keeps complete directory snapshots and protocol parsing outside the UI heap.
/// Only a requested page crosses back; the worker owns its SMB socket.
class DirectoryWorker {
  DirectoryWorker(this.config, this.password);
  final SourceConfig config;
  final String password;
  Future<SendPort>? _starting;
  bool _closed = false;
  Future<SendPort> _start() async {
    final ready = ReceivePort();
    await Isolate.spawn(_serve, [ready.sendPort, config, password]);
    try {
      return await ready.first as SendPort;
    } finally {
      ready.close();
    }
  }

  Future<BrowseResult> browse(BrowseRequest request) async {
    if (_closed) throw StateError('Directory worker closed');
    final port = await (_starting ??= _start());
    if (_closed) throw StateError('Directory worker closed');
    final reply = ReceivePort();
    try {
      port.send([reply.sendPort, request, appStrings.localeName]);
      final result = await reply.first.timeout(const Duration(minutes: 2));
      if (result is BrowseResult) return result;
      if (result is PluginException) throw result;
      throw StateError('$result');
    } finally {
      reply.close();
    }
  }

  Future<void> close() async {
    _closed = true;
    if (_starting != null) (await _starting!).send(null);
  }

  static AppLocalizations _strings(String localeName) {
    final parts = localeName.split('_');
    final script = parts.length > 1 && parts[1].length == 4 ? parts[1] : null;
    return lookupAppLocalizations(
      Locale.fromSubtags(
        languageCode: parts.first,
        scriptCode: script,
        countryCode: script == null && parts.length > 1 ? parts[1] : null,
      ),
    );
  }

  static Future<void> _serve(List<Object> args) async {
    final config = args[1] as SourceConfig;
    final SourceCapability source = config.kind == SourceKind.local
        ? LocalFolderPlugin(config)
        : SmbPlugin(config, args[2] as String);
    final port = ReceivePort();
    (args[0] as SendPort).send(port.sendPort);
    try {
      await for (final dynamic message in port) {
        if (message == null) break;
        final reply = message[0] as SendPort;
        // The strings of this isolate do not follow the App's language.
        setAppStrings(_strings(message[2] as String));
        try {
          reply.send(
            await source.browse(
              message[1] as BrowseRequest,
              CallContext.forInstance(config.id),
            ),
          );
        } on PluginException catch (e) {
          reply.send(e);
        } on TimeoutException {
          reply.send(
            PluginException(
              'timeout',
              appStrings.errConnectTimeout,
              retryable: true,
            ),
          );
        } catch (e) {
          // Only the kind of error crosses back: not every error can be sent.
          reply.send(
            PluginException(
              'networkUnavailable',
              appStrings.errSourceUnreachable,
              retryable: true,
              reason: failureReason(e),
            ),
          );
        }
      }
    } finally {
      port.close();
      await (source as Plugin).dispose();
    }
  }
}
