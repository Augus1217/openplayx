import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_subtitle.dart';
import 'package:openplayx/data/sources/sibling_subtitles.dart';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('opx_siblings_'));
  tearDown(() => dir.deleteSync(recursive: true));

  void write(List<String> names) {
    for (final name in names) {
      File('${dir.path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync('x');
    }
  }

  Future<Map<String, SourceSubtitle>> find(String film) async => {
    for (final s in await localSubtitles(Uri.file('${dir.path}/$film'))(
      Completer<void>().future,
    ))
      s.name: s,
  };

  test('files named after the film, there and in subtitle folders', () async {
    write([
      'Film.mkv',
      'Film.srt',
      'film.zh-Hans.ass',
      'Film.en.forced.srt',
      'Film [eng].srt',
      'Film 2.srt',
      'Film.2.mkv',
      'Film.2.srt',
      'Other.srt',
      'Film.nfo',
      'Subs/Film.jpn.srt',
      'Subs/French.srt',
      'Subs/Film/3_Spanish.srt',
      'Extras/Film.de.srt',
    ]);
    final found = await find('Film.mkv');
    expect(found.keys, {
      'Film.srt',
      'film.zh-Hans.ass',
      'Film.en.forced.srt',
      'Film [eng].srt',
      'Film.jpn.srt',
      '3_Spanish.srt',
    });
    expect(found['Film.srt']!.matchesTitle, isTrue);
    expect(found['Film.srt']!.language, isNull);
    expect(found['film.zh-Hans.ass']!.language, 'zh-Hans');
    expect(found['Film.en.forced.srt']!.isForced, isTrue);
    expect(found['Film.en.forced.srt']!.language, 'en');
    expect(found['Film.jpn.srt']!.language, 'ja');
    expect(found['3_Spanish.srt']!.language, 'es');
    expect((await find('Film.2.mkv')).keys, {'Film.2.srt'});
  });

  test('language names in a subtitle folder belong to the only film', () async {
    write(['Film.mkv', 'Subs/2_English.srt', 'Subs/简体.srt']);
    final found = await find('Film.mkv');
    expect(found['2_English.srt']!.language, 'en');
    expect(found['简体.srt']!.language, 'zh-Hans');
  });

  test('an index needs its pictures and hides them', () async {
    write(['Film.mkv', 'Film.idx', 'Film.sub', 'Film.en.idx']);
    final found = await find('Film.mkv');
    expect(found.keys, {'Film.idx'});
    expect(found['Film.idx']!.companion!.name, 'Film.sub');
  });

  test('files over the limit are left out', () async {
    write(['Film.mkv', 'Film.srt']);
    File('${dir.path}/Film.sup').openSync(mode: FileMode.write)
      ..truncateSync(maxSourceSubtitleBytes + 1)
      ..closeSync();
    expect((await find('Film.mkv')).keys, {'Film.srt'});
  });

  test('music and unreadable folders have none', () async {
    write(['Song.mp3', 'Song.srt']);
    expect(await find('Song.mp3'), isEmpty);
    expect(
      await localSubtitles(Uri.file('${dir.path}/no/Film.mkv'))(
        Completer<void>().future,
      ),
      isEmpty,
    );
  });
}
