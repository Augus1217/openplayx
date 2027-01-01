import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/core/capabilities/source_capability.dart';
import 'package:openplayx/data/sources/android_saf_access.dart';
import 'package:openplayx/data/sources/file_sources.dart';
import 'package:openplayx/data/sources/source_config.dart';

class _FakeSafAccess extends AndroidSafAccess {
  _FakeSafAccess({
    required this.childrenByParent,
    required this.filesByUri,
    this.throwDenied = false,
  });

  final Map<String, List<AndroidSafEntry>> childrenByParent;
  final Map<String, (String name, Uint8List bytes)> filesByUri;
  final bool throwDenied;

  @override
  Future<List<AndroidSafEntry>> listChildren(
    String treeUri, {
    String? documentUri,
  }) async {
    if (throwDenied) {
      throw PluginException('permissionDenied', 'denied');
    }
    return childrenByParent[documentUri ?? treeUri] ?? const [];
  }

  @override
  Future<AndroidSafStat> statDocument(String uri) async {
    if (throwDenied) {
      throw PluginException('permissionDenied', 'denied');
    }
    final file = filesByUri[uri];
    if (file == null) {
      throw PluginException('notFound', 'missing');
    }
    return AndroidSafStat(
      name: file.$1,
      isFolder: false,
      size: file.$2.length,
    );
  }

  @override
  Future<Uint8List> readRange(String uri, int offset, int length) async {
    if (throwDenied) {
      throw PluginException('permissionDenied', 'denied');
    }
    final file = filesByUri[uri];
    if (file == null) return Uint8List(0);
    final bytes = file.$2;
    if (offset >= bytes.length) return Uint8List(0);
    final end = (offset + length).clamp(offset, bytes.length);
    return Uint8List.sublistView(bytes, offset, end);
  }
}

void main() {
  const treeUri =
      'content://com.android.externalstorage.documents/tree/primary%3AMovies';
  const subDirUri =
      'content://com.android.externalstorage.documents/tree/primary%3AMovies/document/primary%3AMovies%2FAnime';
  const videoUri =
      'content://com.android.externalstorage.documents/tree/primary%3AMovies/document/primary%3AMovies%2FAnime%2Fep01.mp4';
  const nfoUri =
      'content://com.android.externalstorage.documents/tree/primary%3AMovies/document/primary%3AMovies%2FAnime%2Fep01.nfo';

  tearDown(() {
    AndroidSafAccess.override = null;
  });

  group('Android SAF URI helpers', () {
    test('detects content:// URIs and formats display name/path', () {
      expect(isAndroidContentUri(treeUri), isTrue);
      expect(isAndroidContentUri('/storage/emulated/0/Movies'), isFalse);
      expect(androidSafDisplayPath(treeUri), 'Movies');
      expect(androidSafDisplayName(treeUri), 'Movies');
      expect(androidSafDisplayPath(subDirUri), 'Movies/Anime');
      expect(androidSafDisplayName(subDirUri), 'Anime');
    });

    test('computes relative paths and parent URIs from tree and document URIs', () {
      expect(androidSafRelativePath(treeUri, subDirUri), 'Anime');
      expect(androidSafRelativePath(treeUri, videoUri), 'Anime/ep01.mp4');
      expect(androidSafParentUri(treeUri, videoUri), subDirUri);
      expect(androidSafParentUri(treeUri, subDirUri), treeUri);
      expect(androidSafParentUri(treeUri, treeUri), isNull);
    });

    test('a percent sign in a folder name is kept as it is', () {
      for (final name in ['100% Wolf', '50%20 Off', 'A+B', '100% 电影']) {
        final folder =
            '$treeUri/document/${Uri.encodeComponent('primary:Movies/$name')}';
        final video =
            '$treeUri/document/'
            '${Uri.encodeComponent('primary:Movies/$name/a.mp4')}';
        expect(androidSafRelativePath(treeUri, video), '$name/a.mp4');
        expect(androidSafDisplayPath(folder), 'Movies/$name');
        expect(androidSafDisplayName(folder), name);
        expect(androidSafParentUri(treeUri, video), folder);
      }
    });

    test('SourceConfig.validate accepts content:// URIs and formats displayName', () {
      final config = SourceConfig(
        id: 'local-saf-1',
        kind: SourceKind.local,
        name: '',
        address: treeUri,
      );
      expect(() => config.validate(), returnsNormally);
      expect(config.displayName, 'Local folder · Movies');
    });
  });

  group('LocalFolderPlugin with Android SAF', () {
    test('browses directories, streams ranged playback, and reads attachments', () async {
      final videoBytes = Uint8List.fromList(List.generate(64, (i) => i));
      final nfoBytes = Uint8List.fromList('<movie><title>Ep01</title></movie>'.codeUnits);

      AndroidSafAccess.override = _FakeSafAccess(
        childrenByParent: {
          treeUri: const [
            AndroidSafEntry(id: subDirUri, name: 'Anime', isFolder: true),
            AndroidSafEntry(
              id: 'content://com.android.externalstorage.documents/tree/primary%3AMovies/document/primary%3AMovies%2FPrivate',
              name: 'Private',
              isFolder: true,
            ),
          ],
          subDirUri: [
            AndroidSafEntry(
              id: videoUri,
              name: 'ep01.mp4',
              isFolder: false,
              size: videoBytes.length,
            ),
            AndroidSafEntry(
              id: nfoUri,
              name: 'ep01.nfo',
              isFolder: false,
              size: nfoBytes.length,
            ),
          ],
        },
        filesByUri: {
          videoUri: ('ep01.mp4', videoBytes),
          nfoUri: ('ep01.nfo', nfoBytes),
        },
      );

      final config = SourceConfig(
        id: 'local-saf-1',
        kind: SourceKind.local,
        name: 'Movies',
        address: treeUri,
        allowedPaths: const ['Anime'],
      );
      final plugin = LocalFolderPlugin(config, background: true);
      final ctx = CallContext.forInstance(config.id);

      // Root browse respects exclusions
      final rootPage = await plugin.browse(const BrowseRequest(), ctx);
      expect(rootPage.entries.map((e) => e.name).toList(), ['Anime']);
      expect(rootPage.entries.first.isFolder, isTrue);

      // Subdirectory browse returns files with sizes
      final subPage = await plugin.browse(
        BrowseRequest(node: rootPage.entries.first.ref),
        ctx,
      );
      expect(subPage.entries.map((e) => e.name).toList(), ['ep01.mp4', 'ep01.nfo']);

      // Playback resolve streams via loopback HTTP with Range support
      final stream = await plugin.resolve(
        ResolveRequest(ResourceRef(config.id, videoUri)),
        ctx,
      );
      try {
        expect(stream.uri.scheme, 'http');
        final client = HttpClient();
        try {
          final req = await client.getUrl(stream.uri);
          req.headers.set('Range', 'bytes=10-19');
          final resp = await req.close();
          expect(resp.statusCode, HttpStatus.partialContent);
          final body = await resp.fold<List<int>>([], (a, b) => a..addAll(b));
          expect(body, videoBytes.sublist(10, 20));
        } finally {
          client.close(force: true);
        }
      } finally {
        await stream.release();
      }

      // Attachment read returns sidecar NFO
      final nfo = await plugin.readAttachment(
        ResourceRef(config.id, nfoUri),
        ctx,
        maxBytes: 1024,
      );
      expect(nfo, nfoBytes);

      // Oversized attachment throws quotaExceeded
      await expectLater(
        plugin.readAttachment(
          ResourceRef(config.id, nfoUri),
          ctx,
          maxBytes: 4,
        ),
        throwsA(
          isA<PluginException>().having((e) => e.code, 'code', 'quotaExceeded'),
        ),
      );
      await plugin.dispose();
    });

    test('surfaces permissionDenied when SAF grant is revoked', () async {
      AndroidSafAccess.override = _FakeSafAccess(
        childrenByParent: const {},
        filesByUri: const {},
        throwDenied: true,
      );
      final config = SourceConfig(
        id: 'local-saf-revoked',
        kind: SourceKind.local,
        name: 'Movies',
        address: treeUri,
      );
      final plugin = LocalFolderPlugin(config);
      await expectLater(
        plugin.browse(
          const BrowseRequest(),
          CallContext.forInstance(config.id),
        ),
        throwsA(
          isA<PluginException>()
              .having((e) => e.code, 'code', 'permissionDenied'),
        ),
      );
    });
  });
}
