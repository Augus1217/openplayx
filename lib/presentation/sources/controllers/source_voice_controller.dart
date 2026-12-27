import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../assistant/voice/source_voice_service.dart';
import '../../../assistant/voice/voice_service.dart';
import '../../../data/analytics/voice_analytics.dart';

/// The recorder and the recognizer behind "fill in by voice".
class SourceVoice {
  const SourceVoice({
    this.recorder = DeviceVoiceRecorder.new,
    this.recognizer = CloudSourceVoiceRecognizer.new,
  });
  final VoiceRecorder Function() recorder;
  final SourceVoiceRecognizer Function() recognizer;
}

/// [notice] explains what happens to the recording; nothing is recorded or
/// sent before the user confirms it.
enum SourceVoiceStep { notice, starting, recording, recognizing, failed, done }

/// One "fill in by voice" attempt: notice, recording, recognition. The result
/// only fills the form; the user checks it and connects.
class SourceVoiceController extends ChangeNotifier {
  SourceVoiceController({
    required SourceVoice voice,
    required this.language,
    this.current,
  }) : recorder = voice.recorder(),
       recognizer = voice.recognizer();
  final VoiceRecorder recorder;
  final SourceVoiceRecognizer recognizer;

  /// Two-letter code of the App language.
  final String language;

  /// Values from an earlier recording, which this one may correct.
  final SourceVoiceDraft? current;

  static const levelHistory = 64;
  final levels = ValueNotifier<List<double>>(const []);
  final elapsed = Stopwatch();

  SourceVoiceStep _step = SourceVoiceStep.notice;
  SourceVoiceStep get step => _step;

  /// [VoiceFailure.code] of the last attempt.
  String? error;

  /// Null when done means the user prefers to fill the form in by hand.
  SourceVoiceDraft? result;

  bool _disposed = false;

  /// Runs from the end of the recording.
  Stopwatch? _recognition;
  Future<void>? _starting;
  Timer? _limit;
  StreamSubscription<double>? _levelSub;

  void _move(SourceVoiceStep step) {
    if (_disposed) return;
    _step = step;
    notifyListeners();
  }

  /// Starts recording, after the notice or again after a failure.
  Future<void> start() {
    if (_step != SourceVoiceStep.notice && _step != SourceVoiceStep.failed) {
      return Future.value();
    }
    error = null;
    _recognition = null;
    _move(SourceVoiceStep.starting);
    return _starting = _start();
  }

  Future<void> _start() async {
    try {
      levels.value = const [];
      _levelSub = recorder.levels.listen((level) {
        final next = [...levels.value, level];
        levels.value = next.length > levelHistory
            ? next.sublist(next.length - levelHistory)
            : next;
      });
      await recorder.start();
      if (_disposed) return;
      elapsed
        ..reset()
        ..start();
      _limit = Timer(maxVoiceRecordingDuration, () => unawaited(finish()));
      _move(SourceVoiceStep.recording);
    } catch (e) {
      await _fail(e, 'recording');
    }
  }

  /// Stops recording and recognizes what was said.
  Future<void> finish() async {
    if (_step != SourceVoiceStep.recording) return;
    _endRecording();
    _move(SourceVoiceStep.recognizing);
    final Uint8List audio;
    try {
      audio = await recorder.stop();
    } catch (e) {
      return _fail(e, 'recording');
    }
    if (_disposed) return;
    try {
      _recognition = Stopwatch()..start();
      result = await recognizer.recognize(audio, language, current: current);
      if (_disposed) return;
      reportVoiceInput('source_form', recognition: _recognition!.elapsed);
      _move(SourceVoiceStep.done);
    } catch (e) {
      await _fail(e, 'recognition');
    }
  }

  Future<void> _fail(Object cause, String fallback) async {
    if (_disposed) return;
    _endRecording();
    try {
      await recorder.cancel();
    } catch (_) {}
    if (_disposed) return;
    error = cause is VoiceFailure ? cause.code : fallback;
    reportVoiceInput(
      'source_form',
      errorCode: error,
      recognition: _recognition?.elapsed,
    );
    _move(SourceVoiceStep.failed);
  }

  void _endRecording() {
    _limit?.cancel();
    elapsed.stop();
    unawaited(_levelSub?.cancel());
    _levelSub = null;
  }

  @override
  void dispose() {
    if (_step == SourceVoiceStep.starting ||
        _step == SourceVoiceStep.recording ||
        _step == SourceVoiceStep.recognizing) {
      reportVoiceInput('source_form', cancelled: true);
    }
    _disposed = true;
    _endRecording();
    recognizer.cancel();
    levels.dispose();
    unawaited(() async {
      // A recorder that is still starting must be stopped once it runs.
      await _starting;
      try {
        await recorder.dispose();
      } catch (_) {}
    }());
    super.dispose();
  }
}
