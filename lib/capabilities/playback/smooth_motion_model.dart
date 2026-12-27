import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../data/storage/app_directories.dart';

/// The weights that frame interpolation needs (RIFE v4.6, MIT). They are not
/// part of the app: [download] gets them once, after the user agreed.
class SmoothMotionModel extends ChangeNotifier {
  SmoothMotionModel({
    Future<Directory?>? root,
    HttpClient Function()? client,
    this.bytes = 10614320,
    this.checksum =
        'f334ed2260149ce0188a6dcf049844e8b0cdd912e01cbcfb63553157d2508958',
  }) : _root = root ?? _defaultRoot(),
       _client = client ?? HttpClient.new {
    ready = _find();
  }

  static SmoothMotionModel? _instance;
  static SmoothMotionModel get instance => _instance ??= SmoothMotionModel();
  @visibleForTesting
  static set instance(SmoothMotionModel value) => _instance = value;

  static const _file = 'rife-v4.6.bin';
  final Future<Directory?> _root;
  final HttpClient Function() _client;
  final int bytes;
  final String checksum;

  /// Completes when [path] is known.
  late final Future<void> ready;

  Uri get url =>
      Uri.parse('https://dl.openplayx.com/models/rife/$checksum/$_file');

  /// The verified file, or null while it is not installed.
  String? get path => _path;
  String? _path;

  /// 0..1 during a download.
  double? get progress => _progress;
  double? _progress;

  Future<void>? _download;
  bool _cancelled = false;
  HttpClientRequest? _request;

  static Future<Directory?> _defaultRoot() async {
    try {
      return Directory('${(await appSupportDirectory()).path}/smooth_motion');
    } catch (_) {
      return null; // Tests.
    }
  }

  Future<void> _find() async {
    final root = await _root;
    if (root == null) return;
    // Only complete and verified downloads get this name.
    final file = File('${root.path}/$_file');
    if (await file.exists() && await file.length() == bytes) {
      _path = file.path;
      notifyListeners();
    }
  }

  /// Throws [SmoothMotionCancelled] after [cancel].
  Future<void> download() =>
      _download ??= _run().whenComplete(() => _download = null);

  void cancel() {
    if (_download == null) return;
    _cancelled = true;
    _request?.abort();
  }

  Future<void> _run() async {
    await ready;
    if (_path != null) return;
    _cancelled = false;
    _setProgress(0);
    final client = _client();
    File? part;
    try {
      final root = await _root;
      if (root == null) throw const FileSystemException('unavailable');
      await root.create(recursive: true);
      part = File('${root.path}/$_file.part');
      final request = _request = await client.getUrl(url);
      if (_cancelled) throw const SmoothMotionCancelled();
      final response = await request.close();
      if (response.statusCode != 200) {
        throw HttpException('status ${response.statusCode}', uri: url);
      }
      var received = 0;
      final sink = part.openWrite();
      try {
        await for (final chunk in response) {
          if (_cancelled) throw const SmoothMotionCancelled();
          sink.add(chunk);
          received += chunk.length;
          if (received > bytes) throw const FormatException('size');
          _setProgress(received / bytes);
        }
      } finally {
        await sink.close();
      }
      if (_cancelled) throw const SmoothMotionCancelled();
      if (received != bytes ||
          '${await sha256.bind(part.openRead()).first}' != checksum) {
        throw const FormatException('checksum');
      }
      _path = (await part.rename('${root.path}/$_file')).path;
    } catch (error) {
      try {
        if (part != null && await part.exists()) await part.delete();
      } catch (_) {}
      if (_cancelled) throw const SmoothMotionCancelled();
      rethrow;
    } finally {
      _request = null;
      client.close(force: true);
      _setProgress(null);
    }
  }

  /// Listeners hear of whole percents only.
  void _setProgress(double? value) {
    final before = _progress;
    _progress = value;
    if (before == null ||
        value == null ||
        (before * 100).floor() != (value * 100).floor()) {
      notifyListeners();
    }
  }

  Future<void> remove() async {
    final path = _path;
    if (path == null) return;
    // First: players let go of the file.
    _path = null;
    notifyListeners();
    final file = File(path);
    if (await file.exists()) await file.delete();
  }
}

class SmoothMotionCancelled implements Exception {
  const SmoothMotionCancelled();
}
