import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/metadata/providers/bangumi_metadata_plugin.dart';
import 'package:openplayx/core/capabilities/metadata_capability.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';

class _RealHttp extends HttpOverrides {}

void main() {
  test('BangumiTransport maps responses to plugin errors', () async {
    var status = 200;
    var body = '{"id":1}';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((request) async {
      request.response.statusCode = status;
      request.response.headers.set('retry-after', '60');
      request.response.write(body);
      await request.response.close();
    });
    final transport = BangumiTransport(
      baseUri: Uri.parse('http://127.0.0.1:${server.port}'),
      client: HttpOverrides.runWithHttpOverrides(HttpClient.new, _RealHttp()),
    );
    expect(await transport.request('GET', '/v0/subjects/1'), {'id': 1});
    for (final (code, error) in [
      (403, 'authRequired'),
      (404, 'notFound'),
      (429, 'rateLimited'),
      (503, 'networkUnavailable'),
      (418, 'providerError'),
    ]) {
      status = code;
      await expectLater(
        transport.request('GET', '/v0/subjects/1'),
        throwsA(isA<PluginException>().having((e) => e.code, 'code', error)),
        reason: '$code',
      );
    }
    status = 200;
    body = 'not json';
    await expectLater(
      transport.request('GET', '/v0/subjects/1'),
      throwsA(
        isA<PluginException>().having((e) => e.code, 'code', 'invalidMetadata'),
      ),
    );
    transport.close();
  });

  test('sequels of a series become its seasons', () async {
    final plugin = BangumiMetadataPlugin((
      method,
      path, {
      query = const {},
      body,
    }) async => switch (path) {
      '/v0/subjects/1' => {'id': 1, 'type': 2, 'name': 'A', 'name_cn': '甲'},
      '/v0/subjects/1/subjects' => [
        {'id': 3, 'type': 2, 'name': 'A Movie', 'relation': '剧场版'},
        {'id': 2, 'type': 2, 'name': 'A 2', 'relation': '续集'},
      ],
      '/v0/subjects/2/subjects' => <Object?>[],
      _ => throw StateError(path),
    });
    final result = await plugin.lookup(
      MetadataRequest(
        action: MetadataAction.children,
        kind: MediaKind.series,
        ref: const MetadataRef('bangumi', MediaKind.series, '1'),
      ),
      CallContext.forInstance('bangumi'),
    );
    expect(
      [for (final record in result.records) (record.ref.id, record.ref.season)],
      [('1', 1), ('2', 2)],
    );
  });
}
