import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/capabilities/sources/source_manager.dart';
import 'package:openplayx/data/remote_access/discovered_source.dart';
import 'package:openplayx/data/remote_access/remote_config.dart';
import 'package:openplayx/data/sources/dlna_source.dart';
import 'package:openplayx/data/sources/source_config.dart';
import 'package:openplayx/data/sources/source_connection.dart';
import 'package:openplayx/data/sources/source_sign_in.dart';
import 'package:openplayx/presentation/sources/controllers/source_form_controller.dart';

class _TestManager extends SourceManager {
  @override
  Future<void> load() async {}
  @override
  Future<String?> storedSecret(String id) async => 'stored-secret';
}

void main() {
  test('SourceFormController handles kinds, normalization, presets, DLNA and edit init', () {
    final failures = <String>[];
    final manager = _TestManager();

    final initial = const SourceConfig(
      id: 'smb-1',
      name: 'NAS',
      kind: SourceKind.smb,
      address: 'smb://192.168.1.5/movies',
      username: 'alice',
      domain: 'WORKGROUP',
      remote: SourceRemote(
        proxy: 'nas-smb',
        mode: RemoteConnectionMode.automatic,
        localAddress: 'https://192.168.1.5:445',
      ),
    );
    final edit = SourceFormController(
      manager: manager,
      initial: initial,
      onFailure: failures.add,
    );
    addTearDown(edit.dispose);

    expect(edit.kind, SourceKind.smb);
    expect(edit.address.text, '192.168.1.5');
    expect(edit.path.text, 'movies');
    expect(edit.username.text, 'alice');
    expect(edit.domain.text, 'WORKGROUP');
    expect(edit.remoteEnabled, isTrue);
    expect(edit.remoteProxy, 'nas-smb');
    expect(edit.connectionMode, RemoteConnectionMode.automatic);

    edit.changeKind(SourceKind.webdav);
    edit.address.text = 'https://dav.example.com:8443/media/videos';
    edit.normalizeAddress();
    expect(edit.https, isTrue);
    expect(edit.address.text, 'dav.example.com');
    expect(edit.port.text, '8443');
    expect(edit.path.text, 'media/videos');

    edit.setHttps(false);
    expect(edit.https, isFalse);
    expect(edit.port.text, isEmpty);

    edit.toggleAdvanced();
    expect(edit.advanced, isTrue);

    final preset = SourcePreset.byId('jianguoyun');
    if (preset != null) {
      edit.changePreset(preset);
      expect(edit.preset, preset);
    }

    edit.changeKind(SourceKind.plex);
    edit.setManualPlex(true);
    expect(edit.manualPlex, isTrue);
    final server = PlexServer(
      id: 'p1',
      name: 'Home Plex',
      token: 'tok',
      connections: [Uri.parse('http://192.168.1.10:32400')],
    );
    edit.selectServer(server);
    expect(edit.server, server);

    edit.changeKind(SourceKind.dlna);
    final dev = DlnaDevice(
      'Living Room',
      Uri.parse('http://192.168.1.20:8200/rootDesc.xml'),
    );
    edit.selectDevice(dev);
    expect(edit.device, dev);
    expect(edit.address.text, dev.location.toString());

    for (final k in [
      SourceKind.ftp,
      SourceKind.sftp,
      SourceKind.s3,
      SourceKind.jellyfin,
      SourceKind.emby,
      SourceKind.local,
    ]) {
      edit.changeKind(k);
      expect(edit.kind, k);
    }

    edit.changeKind(SourceKind.smb);
    edit.address.text = r'\\192.168.1.10\Movies\4K';
    edit.normalizeAddress();
    expect(edit.address.text, '192.168.1.10');
    expect(edit.path.text, 'Movies/4K');
  });

  test('addresses copied from a media server web page lead to the server', () {
    const pages = {
      'http://nas.local:8096/web/index.html': 'http://nas.local:8096',
      'http://nas.local:8096/web/index.html#!/home': 'http://nas.local:8096',
      'http://nas.local:8096/web/#/login.html?url=%2Fhome':
          'http://nas.local:8096',
      'https://media.example.com/emby/web/index.html?a=1#!/item?id=2':
          'https://media.example.com/emby',
      'nas.local:8096/web/index.html#!/home': 'http://nas.local:8096',
      'http://nas.local:8096/web': 'http://nas.local:8096',
      // Only the web client's own page is left out.
      'http://nas.local:8096/webmedia': 'http://nas.local:8096/webmedia',
      'http://nas.local:8096/web/media': 'http://nas.local:8096/web/media',
    };
    for (final kind in [
      SourceKind.emby,
      SourceKind.jellyfin,
      SourceKind.plex,
    ]) {
      for (final MapEntry(key: pasted, value: server) in pages.entries) {
        expect(SourceConnection.address(kind, pasted), server);
        final form = SourceFormController(
          manager: _TestManager(),
          initialKind: kind,
          onFailure: (_) {},
        );
        addTearDown(form.dispose);
        form.address.text = pasted;
        form.normalizeAddress();
        expect(
          SourceConnection.address(
            kind,
            form.address.text,
            port: form.port.text,
            path: form.path.text,
            https: form.https,
          ),
          server,
          reason: '${kind.name} $pasted',
        );
      }
    }
    // A shared folder may really be called web.
    expect(
      SourceConnection.address(SourceKind.webdav, 'http://nas.local/web'),
      'http://nas.local/web',
    );
  });

  test('Connector Plex drafts sign in with the published token', () {
    const entry = DiscoveredSource(
      accountId: 'space_a',
      connectorId: 'connector_a',
      serviceId: 'service_0f0e0d0c-0b0a-4908-8706-050403020100',
      name: 'Plex',
      connectorName: 'NAS',
      type: 'plex',
      status: 'enabled',
    );
    expect(entry.kind, SourceKind.plex);
    final withToken = SourceFormController(
      manager: _TestManager(),
      initial: entry.draft(),
      initialSecret: 'plex-token',
      onFailure: (_) {},
    );
    addTearDown(withToken.dispose);
    expect(withToken.manualPlex, isTrue);
    expect(withToken.manualToken.text, 'plex-token');
    expect(withToken.manualToken.edited, 'plex-token');
    expect(withToken.password.text, isEmpty);
    final withoutToken = SourceFormController(
      manager: _TestManager(),
      initial: entry.draft(),
      onFailure: (_) {},
    );
    addTearDown(withoutToken.dispose);
    expect(withoutToken.manualPlex, isTrue);
  });
}
