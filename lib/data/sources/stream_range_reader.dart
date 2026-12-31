import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart'
    show SSHSocketError, SSHStateError, SftpAbortError;

import '../../core/capabilities/source_capability.dart';
import '../../core/diagnostics/playback_startup.dart';
import '../remote_access/remote_transport.dart';
import 'source_config.dart';
import 'stream_gateway.dart';
import 'video_cache_pool.dart';
import 'video_cache_session.dart';
import 'video_read_ahead.dart';

/// Streaming [RandomAccessFile] adapter backed by an arbitrary byte-range
/// stream opener (FTP, SFTP, HTTP). Sequential reads reuse a single persistent
/// stream; seeks reopen only when jumping outside the currently buffered chunk.
///
/// A transfer that breaks off (peer reset, early end, dropped session) is
/// reopened at the current position, so the player only sees a short wait.
class StreamRangeRandomAccessFile implements RandomAccessFile {
  StreamRangeRandomAccessFile({
    required int length,
    required String path,
    required Stream<List<int>> Function(int start, int end) openStream,
  }) : _length = length,
       _path = path,
       _openStream = openStream;

  /// Waits before reopening a broken transfer. Received bytes start the list
  /// over; without any progress the last error reaches the player.
  static const _retryDelays = [
    Duration(milliseconds: 200),
    Duration(milliseconds: 800),
    Duration(seconds: 2),
  ];

  final int _length;
  final String _path;
  final Stream<List<int>> Function(int start, int end) _openStream;

  int _position = 0;
  StreamIterator<List<int>>? _iterator;
  Uint8List _buffered = Uint8List(0);
  int _bufferedOffset = 0;
  bool _closed = false;
  int _failures = 0;

  void _check() {
    if (_closed) {
      throw const FileSystemException('Stream range reader is closed');
    }
  }

  Future<void> _dropStream() async {
    final it = _iterator;
    _iterator = null;
    _buffered = Uint8List(0);
    _bufferedOffset = 0;
    if (it != null) {
      try {
        await it.cancel();
      } catch (_) {}
    }
  }

  StreamIterator<List<int>> _ensureStream() {
    final existing = _iterator;
    if (existing != null) return existing;
    return _iterator = StreamIterator<List<int>>(
      _openStream(_position, _length - 1),
    );
  }

  /// False when the retries are used up or the reader was closed.
  Future<bool> _waitToRetry() async {
    if (_closed || _failures >= _retryDelays.length) return false;
    await Future<void>.delayed(_retryDelays[_failures++]);
    return !_closed;
  }

  /// Refusals (missing file, denied access, HTTP status) are final.
  static bool _connectionLost(Object error) =>
      error is! RangeStatusException &&
      (error is IOException ||
          error is TimeoutException ||
          error is SftpAbortError ||
          error is SSHStateError ||
          error is SSHSocketError);

  @override
  Future<Uint8List> read(int count) async {
    _check();
    RangeError.checkNotNegative(count, 'count');
    if (count == 0 || _position >= _length) return Uint8List(0);
    final wanted = min(count, _length - _position);
    final builder = BytesBuilder(copy: false);
    var collected = 0;

    while (collected < wanted) {
      _check();
      final available = _buffered.length - _bufferedOffset;
      if (available > 0) {
        final take = min(available, wanted - collected);
        builder.add(
          Uint8List.sublistView(
            _buffered,
            _bufferedOffset,
            _bufferedOffset + take,
          ),
        );
        _bufferedOffset += take;
        _position += take;
        collected += take;
        if (_bufferedOffset >= _buffered.length) {
          _buffered = Uint8List(0);
          _bufferedOffset = 0;
        }
        continue;
      }
      final it = _ensureStream();
      final bool more;
      try {
        more = await it.moveNext();
      } catch (error) {
        await _dropStream();
        if (!_connectionLost(error) || !await _waitToRetry()) rethrow;
        continue;
      }
      if (!more) {
        await _dropStream();
        if (!await _waitToRetry()) break;
        continue;
      }
      final chunk = it.current;
      if (chunk.isEmpty) continue;
      _failures = 0;
      _buffered = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      _bufferedOffset = 0;
    }
    return builder.takeBytes();
  }

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    _check();
    if (position == _position) return this;
    final available = _buffered.length - _bufferedOffset;
    if (position > _position && position <= _position + available) {
      _bufferedOffset += position - _position;
      _position = position;
      if (_bufferedOffset >= _buffered.length) {
        _buffered = Uint8List(0);
        _bufferedOffset = 0;
      }
      return this;
    }
    await _dropStream();
    _position = position;
    return this;
  }

  @override
  Future<int> position() async {
    _check();
    return _position;
  }

  @override
  Future<int> length() async => _length;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _dropStream();
  }

  @override
  String get path => _path;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Read-only stream range reader');
}

/// The server answered a range request with a status that carries no media.
class RangeStatusException extends HttpException {
  const RangeStatusException(super.message, {super.uri});
}

/// Convenience factory for HTTP/HTTPS byte-range streams (DLNA, WebDAV, etc.).
StreamRangeRandomAccessFile httpRangeRandomAccessFile({
  required HttpClient client,
  required Uri uri,
  required int length,
  required Duration timeout,
  Map<String, String> headers = const {},
}) => StreamRangeRandomAccessFile(
  length: length,
  path: uri.toString(),
  openStream: (start, end) async* {
    final req = await client.getUrl(uri).timeout(timeout);
    for (final entry in headers.entries) {
      req.headers.set(entry.key, entry.value);
    }
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final res = await req.close().timeout(timeout);
    if (res.statusCode != HttpStatus.partialContent &&
        !(res.statusCode == HttpStatus.ok && start == 0)) {
      await res.drain<void>().catchError((Object _) {});
      throw RangeStatusException(
        'Unexpected HTTP ${res.statusCode} for range at $start',
        uri: uri,
      );
    }
    yield* res;
  },
);

/// Resolves the live network route (LAN, internet, or Relay) for [config].
VideoSourceRoute videoRouteForConfig(SourceConfig config) {
  final selected = RemoteTransport.selectedPaths[config.id];
  if (selected != null) {
    return selected.$1 ? VideoSourceRoute.lan : VideoSourceRoute.relay;
  }
  if (config.remoteAccess != null) return VideoSourceRoute.relay;
  final host = Uri.tryParse(config.address)?.host ?? '';
  return host.isNotEmpty && isLanHost(host)
      ? VideoSourceRoute.lan
      : VideoSourceRoute.internet;
}

/// Wraps a versioned [VideoCacheFile] with [VideoCacheSession] active
/// read-ahead and [StreamGateway.randomAccess], matching SMB's full cache
/// lifecycle (playhead-driven adaptive prefetch, low-space protection, and
/// clean teardown on release).
Future<PlayableStream> openCachedVideoStream({
  required VideoCacheFile cacheFile,
  required SourceConfig config,
  required int length,
  required String? filename,
  required Future<RandomAccessFile> Function() openSource,
  PlaybackStartup? startup,
}) async {
  final session = VideoCacheSession(
    cacheFile,
    open: ([_]) => openSource(),
    kind: config.kind,
    route: () => videoRouteForConfig(config),
    startup: startup,
  );
  final stream = await StreamGateway.randomAccess(
    length: length,
    filename: filename,
    startup: startup,
    observesSourceReads: true,
    open: session.reader,
  );
  return PlayableStream(
    stream.uri,
    playhead: session.playhead,
    release: () async {
      await session.close();
      await stream.release();
    },
  );
}
