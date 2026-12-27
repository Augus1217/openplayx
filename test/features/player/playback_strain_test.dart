import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/library/media_models.dart';
import 'package:openplayx/capabilities/playback/controllers/playback_strain.dart';
import 'package:openplayx/capabilities/playback/models/lighter_version.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';

/// Plays for [seconds], sampled once a second; returns when the device was
/// found too slow. [fps] counts all pictures the media had.
int? _play(
  PlaybackStrainDetector detector, {
  int from = 0,
  int seconds = 60,
  double pace = 1,
  double fps = 24,
  double lost = 0,
  double speed = 1,
  double refreshRate = 0,
  bool exactPosition = true,
  bool? hardwareDecoding,
}) {
  for (var i = from; i <= from + seconds; i++) {
    if (detector.add(
      PlaybackSample(
        at: Duration(seconds: i),
        position: Duration(milliseconds: (i * 1000 * pace).round()),
        frames: (i * fps * pace).round(),
        lost: (i * lost).round(),
      ),
      speed: speed,
      refreshRate: refreshRate,
      exactPosition: exactPosition,
      hardwareDecoding: hardwareDecoding,
    )) {
      return i - from;
    }
  }
  return null;
}

void main() {
  group('strain', () {
    late PlaybackStrainDetector detector;
    setUp(() => detector = PlaybackStrainDetector());

    test('a picture that falls behind the sound is found in 14 seconds', () {
      // 4K60 decoded too slowly on an Apple TV 4K, and the reported 63 %.
      expect(_play(detector, pace: .8, fps: 60), 14);
      detector.reset();
      expect(_play(detector, pace: .63), 14);
    });

    test('lost pictures are found although the position keeps up', () {
      expect(_play(detector, fps: 60, lost: 19), 14);
    });

    test('smooth playback and a few lost pictures are fine', () {
      expect(_play(detector), isNull);
      detector.reset();
      expect(_play(detector, fps: 60, lost: 5), isNull);
      detector.reset();
      expect(_play(detector, pace: .97), isNull);
    });

    test('a slower display is not a slow device', () {
      expect(_play(detector, fps: 60, lost: 30, refreshRate: 30), isNull);
      detector.reset();
      expect(_play(detector, fps: 60, lost: 40, refreshRate: 30), 14);
    });

    test('slow playback on purpose is not a slow device', () {
      expect(_play(detector, pace: .5, speed: .5), isNull);
    });

    test('a coarse position proves nothing, lost pictures still do', () {
      expect(_play(detector, pace: .8, exactPosition: false), isNull);
      detector.reset();
      expect(_play(detector, fps: 60, lost: 19, exactPosition: false), 14);
    });

    test('hardware decoding with zero lost pictures ignores slow pace', () {
      // E.g. 1080p VideoToolbox over slow SMB: 0 dropped frames is I/O jitter,
      // not a device that cannot decode the video.
      expect(_play(detector, pace: .8, lost: 0, hardwareDecoding: true), isNull);
      detector.reset();
      // Real hardware overload still reports dropped frames.
      expect(_play(detector, fps: 60, lost: 19, hardwareDecoding: true), 14);
      detector.reset();
      // Software decoding falling behind without drops is still caught.
      expect(_play(detector, pace: .8, lost: 0, hardwareDecoding: false), 14);
    });

    test('one bad window alone is not enough', () {
      var position = 0;
      for (var i = 0; i <= 60; i++) {
        expect(
          detector.add(
            PlaybackSample(
              at: Duration(seconds: i),
              position: Duration(milliseconds: position),
            ),
          ),
          isFalse,
        );
        position += i >= 9 && i < 14 ? 700 : 1000;
      }
    });

    test('a jump, a stop and a suspended app start over', () {
      PlaybackSample at(int second, int position) => PlaybackSample(
        at: Duration(seconds: second),
        position: Duration(milliseconds: position),
      );
      for (final (after, position) in [(1, 90000), (1, 0), (1, 10400), (60, 20000)]) {
        final detector = PlaybackStrainDetector();
        expect(_play(detector, seconds: 13, pace: .8), isNull);
        expect(detector.add(at(13 + after, position)), isFalse);
        for (var i = 1; i < 14; i++) {
          expect(
            detector.add(at(13 + after + i, position + i * 800)),
            isFalse,
            reason: '$after s to $position ms, second $i',
          );
        }
        expect(detector.add(at(27 + after, position + 14 * 800)), isTrue);
      }
    });
  });

  group('lighter version', () {
    MediaVersion version(String name, [int? size]) => MediaVersion(
      id: name,
      name: name,
      ref: ResourceRef('nas', '/$name'),
      size: size,
    );
    ({String name, int? lines})? pick(
      List<MediaVersion> versions,
      String current, [
      int lines = 2160,
    ]) {
      final found = lighterVersion(
        versions,
        ResourceRef('nas', '/$current'),
        lines,
      );
      return found == null
          ? null
          : (name: found.version.name, lines: found.lines);
    }

    test('names tell the lines', () {
      expect(namedVideoHeight('Film.2024.2160p.HDR.mkv'), 2160);
      expect(namedVideoHeight('Film [4K].mkv'), 2160);
      expect(namedVideoHeight('Film.8K.mkv'), 4320);
      expect(namedVideoHeight('Film_1080P.mkv'), 1080);
      expect(namedVideoHeight('Film.1080i.ts'), 1080);
      expect(namedVideoHeight('Film 1080.mkv'), isNull);
      expect(namedVideoHeight('Room 1408k.mkv'), isNull);
    });

    test('cropped pictures count as their format', () {
      expect(videoLines(3840, 1600), 2160);
      expect(videoLines(1920, 800), 1080);
      expect(videoLines(1440, 1080), 1080);
      expect(videoLines(2160, 3840), 2160);
      expect(videoLines(7680, 4320), 4320);
      expect(videoLines(720, 576), 576);
    });

    test('the sharpest version up to 1080p comes first', () {
      final versions = [
        version('a.2160p.mkv'),
        version('a.720p.mkv'),
        version('a.1080p.mkv'),
        version('a.1440p.mkv'),
      ];
      expect(pick(versions, 'a.2160p.mkv'), (name: 'a.1080p.mkv', lines: 1080));
      expect(pick(versions, 'a.1080p.mkv', 1080), (
        name: 'a.720p.mkv',
        lines: 720,
      ));
    });

    test('an 8K film goes to 4K when there is nothing smaller', () {
      expect(
        pick([version('a.8k.mkv'), version('a.4k.mkv')], 'a.8k.mkv', 4320),
        (name: 'a.4k.mkv', lines: 2160),
      );
    });

    test('without names a much smaller file will do', () {
      final versions = [
        version('big.mkv', 60000),
        version('same.mkv', 50000),
        version('small.mkv', 9000),
      ];
      expect(pick(versions, 'big.mkv'), (name: 'small.mkv', lines: null));
      expect(pick(versions, 'small.mkv'), isNull);
    });

    test('the playing file and sharper ones are never offered', () {
      expect(pick([version('a.2160p.mkv', 1)], 'a.2160p.mkv'), isNull);
      expect(
        pick(
          [version('a.1080p.mkv', 9000), version('a.2160p.mkv', 100)],
          'a.1080p.mkv',
          1080,
        ),
        isNull,
      );
    });
  });
}
