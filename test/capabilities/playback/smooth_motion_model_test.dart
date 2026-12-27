import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/playback/smooth_motion_model.dart';

void main() {
  late Directory root;
  late HttpServer server;
  final weights = List.generate(300000, (i) => i % 251);
  late FutureOr<void> Function(HttpRequest request) answer;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('opx_smooth_');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    answer = (request) => (request.response..add(weights)).close();
    server.listen((request) => answer(request));
  });
  tearDown(() async {
    await server.close(force: true);
    root.deleteSync(recursive: true);
  });

  SmoothMotionModel model({String? checksum, int? bytes}) => _LocalModel(
    root,
    server.port,
    bytes ?? weights.length,
    checksum ?? '${sha256.convert(weights)}',
  );

  test('downloads once, is found again and can be removed', () async {
    final first = model();
    await first.ready;
    expect(first.path, isNull);
    final seen = <double?>[];
    first.addListener(() => seen.add(first.progress));
    await Future.wait([first.download(), first.download()]);
    expect(seen.first, 0);
    expect(seen.last, isNull);
    expect(File(first.path!).readAsBytesSync(), weights);
    expect(root.listSync(), hasLength(1));

    final second = model();
    await second.ready;
    expect(second.path, first.path);
    await second.remove();
    expect(second.path, isNull);
    expect(root.listSync(), isEmpty);
  });

  test('a wrong, short or missing file is not installed', () async {
    for (final broken in [
      model(checksum: '0' * 64),
      model(bytes: weights.length + 1),
      model(bytes: weights.length - 1),
    ]) {
      await expectLater(broken.download(), throwsFormatException);
      expect(broken.path, isNull);
      expect(broken.progress, isNull);
      expect(root.listSync(), isEmpty);
    }
    answer = (request) => (request.response..statusCode = 404).close();
    await expectLater(model().download(), throwsA(isA<HttpException>()));
  });

  test('can be cancelled and started again', () async {
    final started = Completer<void>(), hold = Completer<void>();
    answer = (request) async {
      request.response.bufferOutput = false;
      request.response.add(weights.sublist(0, 200000));
      await request.response.flush();
      started.complete();
      await hold.future;
      await request.response.close().catchError((Object _) {});
    };
    final cancelled = model();
    final download = expectLater(
      cancelled.download(),
      throwsA(isA<SmoothMotionCancelled>()),
    );
    await started.future;
    cancelled.cancel();
    await download;
    hold.complete();
    expect(cancelled.progress, isNull);
    expect(root.listSync(), isEmpty);
    answer = (request) => (request.response..add(weights)).close();
    await cancelled.download();
    expect(cancelled.path, isNotNull);
  });

  test('the address names the checksum', () {
    final real = SmoothMotionModel(root: Future.value(root));
    expect('${real.url}', contains('/models/rife/${real.checksum}/'));
  });
}

class _LocalModel extends SmoothMotionModel {
  _LocalModel(Directory root, this.port, int bytes, String checksum)
    : super(root: Future.value(root), bytes: bytes, checksum: checksum);
  final int port;
  @override
  Uri get url => Uri.parse('http://127.0.0.1:$port/model');
}
