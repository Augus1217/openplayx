import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Reads through file handles that die with their connection (SMB). A read
/// that breaks off is repeated at the same position on a handle opened anew.
/// Byte streams (FTP, SFTP, HTTP) do the same in `StreamRangeRandomAccessFile`.
class ResumingReader implements RandomAccessFile {
  ResumingReader._(this._open, this._lost, this._handle, this._discard);

  /// [open] returns a handle and what drops the connection it was opened on.
  static Future<ResumingReader> open(
    Future<(RandomAccessFile, void Function())> Function() open, {
    required bool Function(Object error) lost,
  }) async {
    final (handle, discard) = await open();
    return ResumingReader._(open, lost, handle, discard);
  }

  /// Waits before opening again. Received bytes start the list over; without
  /// any progress the last error reaches the player.
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(milliseconds: 200),
    Duration(milliseconds: 800),
    Duration(seconds: 2),
  ];

  final Future<(RandomAccessFile, void Function())> Function() _open;
  final bool Function(Object error) _lost;
  RandomAccessFile _handle;
  void Function() _discard;
  RandomAccessFile Function(RandomAccessFile)? _wrap;
  int _position = 0, _failures = 0;
  bool _closed = false, _broken = false;

  /// Applies to the current handle and to every one opened later.
  void wrap(RandomAccessFile Function(RandomAccessFile) wrap) {
    _wrap = wrap;
    _handle = wrap(_handle);
  }

  void _check() {
    if (_closed) throw const FileSystemException('Reader is closed');
  }

  /// Closing a handle of a dead connection may wait for an answer.
  void _dropHandle() {
    _broken = true;
    unawaited(_handle.close().then<void>((_) {}, onError: (Object _) {}));
    _discard();
  }

  Future<void> _reopen() async {
    final (handle, discard) = await _open();
    if (_closed) {
      unawaited(handle.close().then<void>((_) {}, onError: (Object _) {}));
      _check();
    }
    _handle = _wrap?.call(handle) ?? handle;
    _discard = discard;
    _broken = false;
  }

  @override
  Future<Uint8List> read(int count) async {
    while (true) {
      _check();
      try {
        if (_broken) await _reopen();
        if (await _handle.position() != _position) {
          await _handle.setPosition(_position);
        }
        final bytes = await _handle.read(count);
        _position += bytes.length;
        if (bytes.isNotEmpty) _failures = 0;
        return bytes;
      } catch (error) {
        if (_closed || !_lost(error)) rethrow;
        if (!_broken) _dropHandle();
        if (_failures >= retryDelays.length) rethrow;
        await Future<void>.delayed(retryDelays[_failures++]);
      }
    }
  }

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    final bytes = await read((end ?? buffer.length) - start);
    buffer.setRange(start, start + bytes.length, bytes);
    return bytes.length;
  }

  @override
  Future<int> position() async {
    _check();
    return _position;
  }

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    _check();
    _position = position;
    return this;
  }

  @override
  Future<int> length() => _handle.length();

  @override
  String get path => _handle.path;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_broken) await _handle.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Read-only resuming reader');
}
