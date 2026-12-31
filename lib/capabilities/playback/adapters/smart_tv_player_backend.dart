import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:openplayx_media/openplayx_media.dart';
import 'package:video_player/video_player.dart';

import '../../../core/app_platform.dart';
import 'tizen_subtitles.dart';
import 'tizen_video_platform.dart';
import 'webos_video_platform.dart';

/// Adapts the television's media plugin to the app's shared player controls.
class SmartTvPlayerBackend extends PlayerBackend {
  static bool get _webos => AppPlatform.operatingSystem == 'webos';

  VideoPlayerController? _controller;
  TizenSubtitles? _subtitles;
  List<VideoAudioTrack> _audioTracks = const [];
  Future<void>? _closing;
  bool _closed = false;
  int _generation = 0;

  @override
  Future<void> open(Uri uri) async {
    if (_closed) throw StateError('The player is closed.');
    final generation = ++_generation;
    await _releaseController();
    if (generation != _generation) return;

    _webos ? WebosVideoPlatform.install() : TizenVideoPlatform.install();
    final controller = switch (uri.scheme) {
      'file' => VideoPlayerController.file(File.fromUri(uri)),
      'http' || 'https' => VideoPlayerController.networkUrl(uri),
      _ => throw UnsupportedError('Unsupported playback URI: ${uri.scheme}'),
    };
    _controller = controller;
    if (AppPlatform.isSmartTv) {
      _subtitles = TizenSubtitles(uri);
    }
    value = const PlayerSnapshot(status: PlaybackStatus.opening);
    controller.addListener(_update);
    try {
      await controller.initialize();
      if (generation != _generation) return;
      // Like the other engines, opening a video starts it: the player page
      // never asks for that separately.
      await controller.play();
    } catch (_) {
      if (generation != _generation) return;
      await _releaseController();
      if (generation != _generation) return;
      value = const PlayerSnapshot(status: PlaybackStatus.error);
      rethrow;
    }
  }

  void _update() {
    final video = _controller?.value;
    if (video == null) return;
    value = PlayerSnapshot(
      status: switch (video) {
        VideoPlayerValue(hasError: true) => PlaybackStatus.error,
        VideoPlayerValue(isInitialized: false) => PlaybackStatus.opening,
        VideoPlayerValue(isCompleted: true) => PlaybackStatus.ended,
        VideoPlayerValue(isPlaying: true) => PlaybackStatus.playing,
        _ => PlaybackStatus.paused,
      },
      position: video.position,
      duration: video.duration,
      canSeek: video.isInitialized && video.duration > Duration.zero,
      videoSize: video.isInitialized && !video.size.isEmpty ? video.size : null,
      isBuffering: video.isBuffering,
      speed: video.playbackSpeed,
      volume: (video.volume * 100).round(),
    );
  }

  Future<void> _releaseController() async {
    final controller = _controller;
    _controller = null;
    _subtitles?.dispose();
    _subtitles = null;
    _audioTracks = const [];
    if (controller == null) return;
    controller.removeListener(_update);
    await controller.dispose();
  }

  @override
  Future<void> play() async => await _controller?.play();

  @override
  Future<void> pause() async => await _controller?.pause();

  @override
  Future<void> seek(Duration position) async =>
      await _controller?.seekTo(position);

  @override
  Future<void> setSpeed(double speed) async =>
      await _controller?.setPlaybackSpeed(speed);

  @override
  Future<void> setVolume(int volume) async {
    // The remote changes the television's volume; LG's plugin has none.
    if (_webos) throw UnsupportedError('Player volume');
    await _controller?.setVolume(volume.clamp(0, 100) / 100);
  }

  @override
  Future<void> stop() async {
    final generation = ++_generation;
    await _releaseController();
    if (generation == _generation && !_closed) value = const PlayerSnapshot();
  }

  @override
  Future<void> close() {
    dispose();
    return _closing!;
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _generation++;
    _closing = _releaseController();
    unawaited(
      _closing!.catchError((Object error) {
        debugPrint('Could not close TV player (${error.runtimeType}).');
      }),
    );
    super.dispose();
  }

  @override
  Future<List<PlayerAudioTrack>> getAudioTracks() async {
    final controller = _controller;
    if (controller == null ||
        !controller.value.isInitialized ||
        !controller.isAudioTrackSupportAvailable()) {
      return const [];
    }
    final tracks = await controller.getAudioTracks();
    if (_controller != controller) return const [];
    _audioTracks = tracks;
    return [
      for (final (index, track) in tracks.indexed)
        PlayerAudioTrack(
          id: index,
          name: track.label ?? track.language ?? track.id,
          language: track.language,
        ),
    ];
  }

  @override
  Future<void> setAudioTrack(int id) async {
    final controller = _controller;
    if (controller == null || id < 0 || id >= _audioTracks.length) return;
    await controller.selectAudioTrack(_audioTracks[id].id);
  }

  @override
  bool get supportsExternalSubtitles => AppPlatform.isSmartTv;

  @override
  Future<List<PlayerSubtitleTrack>> getSubtitleTracks() async =>
      await _subtitles?.tracks() ?? const [];

  @override
  Future<void> setSubtitleTrack(int id) async {
    final controller = _controller;
    final subtitles = _subtitles;
    if (controller == null || subtitles == null) {
      throw UnsupportedError('Subtitle selection');
    }
    await subtitles.select(id, controller);
  }

  @override
  Future<void> disableSubtitle() async {
    final controller = _controller;
    if (controller != null) await _subtitles?.disable(controller);
  }

  @override
  Future<void> addExternalSubtitle(Uri file) async {
    final controller = _controller;
    final subtitles = _subtitles;
    if (controller == null || subtitles == null) {
      throw UnsupportedError('External subtitles');
    }
    await subtitles.add(file, controller);
  }

  // The app draws the subtitles itself. The plugins cannot shift the sound.
  @override
  bool get supportsSubtitleDelay => true;

  @override
  Future<void> setSubtitleDelay(Duration delay) async {
    final controller = _controller;
    if (controller == null) throw UnsupportedError('Subtitle delay');
    // A positive offset looks up captions of a later time, so it shows them
    // earlier: the opposite of a delay (its documentation has this reversed).
    // The first call picks the caption by the old offset, and while paused no
    // position update would correct that.
    controller
      ..setCaptionOffset(-delay)
      ..setCaptionOffset(-delay);
  }

  /// Kept for later videos too.
  final _subtitleScale = ValueNotifier<double>(1);

  @override
  bool get supportsSubtitleScale => true;

  @override
  Future<void> setSubtitleScale(double scale) async {
    if (!_closed) _subtitleScale.value = scale;
  }

  // LG shows the video on a system layer behind the app, seen through a hole.
  @override
  bool get supportsVideoEffects => !_webos;

  @override
  Widget buildVideo() => ValueListenableBuilder<PlayerSnapshot>(
    valueListenable: this,
    builder: (context, snapshot, child) {
      final controller = _controller;
      if (controller == null || !controller.value.isInitialized) {
        return const SizedBox.expand();
      }
      if (_webos) WebosVideoPlatform.updateScale(context);
      return Stack(
        fit: StackFit.expand,
        children: [
          VideoPlayer(controller, key: ObjectKey(controller)),
          if (_subtitles != null)
            ListenableBuilder(
              listenable: Listenable.merge([controller, _subtitleScale]),
              builder: (context, _) => SubtitleOverlay(
                text: controller.value.caption.text,
                videoSize: snapshot.videoSize,
                scale: _subtitleScale.value,
              ),
            ),
        ],
      );
    },
  );
}
