import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/lan_service_discovery.dart';
import 'package:openplayx/data/sources/source_config.dart';

void main() {
  test('supports LAN discovery for local network protocols only', () {
    for (final kind in [
      SourceKind.smb,
      SourceKind.jellyfin,
      SourceKind.emby,
      SourceKind.plex,
      SourceKind.webdav,
      SourceKind.ftp,
      SourceKind.sftp,
    ]) {
      expect(LanServiceDiscovery.supports(kind), isTrue);
    }
    for (final kind in [
      SourceKind.local,
      SourceKind.s3,
      SourceKind.onedrive,
      SourceKind.dropbox,
      SourceKind.googledrive,
      SourceKind.dlna,
    ]) {
      expect(LanServiceDiscovery.supports(kind), isFalse);
    }
  });

  test('parses Jellyfin and Emby UDP discovery JSON responses', () {
    final jf = LanServiceDiscovery.parseMediaBrowserResponse(
      SourceKind.jellyfin,
      utf8.encode(
        jsonEncode({
          'Address': 'http://192.168.1.50:8096',
          'Name': 'Living Room Jellyfin',
          'Id': 'abc123',
        }),
      ),
      fallbackHost: '192.168.1.50',
    );
    expect(jf, isNotNull);
    expect(jf!.name, 'Living Room Jellyfin');
    expect(jf.address, 'http://192.168.1.50:8096');
    expect(jf.host, '192.168.1.50');
    expect(jf.port, 8096);
    expect(jf.https, isFalse);

    final embyFallback = LanServiceDiscovery.parseMediaBrowserResponse(
      SourceKind.emby,
      utf8.encode(jsonEncode({'Name': 'Home Emby'})),
      fallbackHost: '192.168.1.60',
    );
    expect(embyFallback, isNotNull);
    expect(embyFallback!.address, 'http://192.168.1.60:8096');
    expect(embyFallback.name, 'Home Emby');
  });

  test('parses Plex GDM response headers', () {
    final plex = LanServiceDiscovery.parsePlexGdmResponse(
      utf8.encode(
        'HTTP/1.0 200 OK\r\n'
        'Content-Type: plex/media-server\r\n'
        'Name: Studio Plex\r\n'
        'Port: 32400\r\n'
        'Resource-Identifier: xyz\r\n\r\n',
      ),
      fallbackHost: '192.168.1.80',
    );
    expect(plex, isNotNull);
    expect(plex!.name, 'Studio Plex');
    expect(plex.address, 'http://192.168.1.80:32400');
    expect(plex.port, 32400);
  });

  test('builds and parses mDNS PTR, SRV, TXT, and A records with compression', () {
    final query = LanServiceDiscovery.buildMdnsQuery('_smb._tcp.local', 12);
    expect(query.length, greaterThan(16));
    // QU unicast-response bit (0x8001) at end of question.
    expect(query.sublist(query.length - 2), [0x80, 0x01]);

    // Build a synthetic mDNS response with PTR -> SRV -> A + TXT records.
    final pkt = BytesBuilder(copy: false);
    // Header: ID=0, Flags=0x8400 (response), QD=0, AN=4, NS=0, AR=0
    pkt.add(const [0, 0, 0x84, 0x00, 0, 0, 0, 4, 0, 0, 0, 0]);

    // Record 1 (offset 12): _smb._tcp.local PTR MyNAS._smb._tcp.local
    void writeLabels(List<String> labels) {
      for (final l in labels) {
        final b = utf8.encode(l);
        pkt.addByte(b.length);
        pkt.add(b);
      }
      pkt.addByte(0);
    }

    final serviceOffset = pkt.length; // 12
    writeLabels(['_smb', '_tcp', 'local']);
    pkt.add(const [0, 12, 0, 1, 0, 0, 0, 120]); // PTR, IN, TTL=120
    final ptrTarget = BytesBuilder(copy: false)
      ..addByte(5)
      ..add(utf8.encode('MyNAS'))
      ..add([0xC0, serviceOffset]); // compressed pointer to _smb._tcp.local
    final ptrBytes = ptrTarget.toBytes();
    pkt.add([0, ptrBytes.length]);
    final instanceOffset = pkt.length;
    pkt.add(ptrBytes);

    // Record 2: MyNAS._smb._tcp.local SRV port 445 -> mynas.local
    pkt.add([0xC0, instanceOffset]);
    pkt.add(const [0, 33, 0, 1, 0, 0, 0, 120]); // SRV
    final srvData = BytesBuilder(copy: false)
      ..add(const [0, 0, 0, 0, 0x01, 0xBD]) // priority=0, weight=0, port=445
      ..addByte(5)
      ..add(utf8.encode('mynas'))
      ..addByte(5)
      ..add(utf8.encode('local'))
      ..addByte(0);
    final srvBytes = srvData.toBytes();
    pkt.add([0, srvBytes.length]);
    final hostOffset = pkt.length + 6;
    pkt.add(srvBytes);

    // Record 3: mynas.local A 192.168.1.211
    pkt.add([0xC0, hostOffset]);
    pkt.add(const [0, 1, 0, 1, 0, 0, 0, 120, 0, 4, 192, 168, 1, 211]);

    // Record 4: MyNAS._smb._tcp.local TXT path=/media
    pkt.add([0xC0, instanceOffset]);
    pkt.add(const [0, 16, 0, 1, 0, 0, 0, 120]);
    const txtEntry = 'path=/media';
    pkt.add([0, txtEntry.length + 1, txtEntry.length, ...utf8.encode(txtEntry)]);

    final records = LanServiceDiscovery.parseMdnsPacket(pkt.toBytes());
    expect(records, hasLength(4));
    expect(records[0].name, '_smb._tcp.local');
    expect(records[0].target, 'MyNAS._smb._tcp.local');
    expect(records[1].name, 'MyNAS._smb._tcp.local');
    expect(records[1].port, 445);
    expect(records[1].target, 'mynas.local');
    expect(records[2].name, 'mynas.local');
    expect(records[2].ip, '192.168.1.211');
    expect(records[3].txt, {'path': '/media'});
  });

  test('extracts hostname from WS-Discovery ProbeMatches XML', () {
    const xml =
        '<soap:Envelope><soap:Body><wsd:ProbeMatches><wsd:ProbeMatch>'
        '<wsd:XAddrs>http://192.168.1.99:5357/abc http://WIN-NAS:5357/abc</wsd:XAddrs>'
        '</wsd:ProbeMatch></wsd:ProbeMatches></soap:Body></soap:Envelope>';
    expect(LanServiceDiscovery.parseWsDiscoveryHostName(xml), 'win-nas');
  });

  test('identifies RFC 1918 private LAN IPv4 addresses only', () {
    expect(LanServiceDiscovery.isPrivateLanIpv4('192.168.1.115'), isTrue);
    expect(LanServiceDiscovery.isPrivateLanIpv4('10.0.0.5'), isTrue);
    expect(LanServiceDiscovery.isPrivateLanIpv4('172.16.0.1'), isTrue);
    expect(LanServiceDiscovery.isPrivateLanIpv4('172.31.255.254'), isTrue);
    expect(LanServiceDiscovery.isPrivateLanIpv4('172.32.0.1'), isFalse);
    expect(LanServiceDiscovery.isPrivateLanIpv4('100.66.122.5'), isFalse);
    expect(LanServiceDiscovery.isPrivateLanIpv4('169.254.233.154'), isFalse);
    expect(LanServiceDiscovery.isPrivateLanIpv4('8.8.8.8'), isFalse);
  });

  test('formats subtitle with both address and hostname when available', () {
    const withHost = DiscoveredLanService(
      kind: SourceKind.smb,
      name: 'ZYL-LINUX',
      address: 'smb://192.168.1.211',
      host: '192.168.1.211',
      hostName: 'ZYL-LINUX.local',
      port: 445,
    );
    expect(withHost.subtitle, 'smb://192.168.1.211 · ZYL-LINUX.local');

    const ipOnly = DiscoveredLanService(
      kind: SourceKind.smb,
      name: '192.168.1.107',
      address: 'smb://192.168.1.107',
      host: '192.168.1.107',
      port: 445,
    );
    expect(ipOnly.subtitle, 'smb://192.168.1.107');
  });

  test('extracts computer name from SMB2 NTLM Type 2 TargetInfo', () {
    // Minimal NTLMSSP Type 2 message with TargetInfo AvId=1 ("ZYL-LINUX").
    final nameBytes = <int>[];
    for (final code in 'ZYL-LINUX'.codeUnits) {
      nameBytes.add(code & 0xFF);
      nameBytes.add((code >> 8) & 0xFF);
    }
    final ti = BytesBuilder(copy: false)
      ..add([1, 0, nameBytes.length, 0]) // AvId=1 (MsvAvNbComputerName)
      ..add(nameBytes)
      ..add([0, 0, 0, 0]); // AvId=0 (MsvAvEOL)
    final tiBytes = ti.toBytes();
    final ntlm = Uint8List(48 + tiBytes.length);
    ntlm.setRange(0, 8, utf8.encode('NTLMSSP\x00'));
    final bd = ByteData.sublistView(ntlm);
    bd.setUint32(8, 2, Endian.little); // Type 2
    bd.setUint16(40, tiBytes.length, Endian.little);
    bd.setUint32(44, 48, Endian.little);
    ntlm.setRange(48, 48 + tiBytes.length, tiBytes);

    expect(LanServiceDiscovery.parseNtlmTargetInfoName(ntlm), 'ZYL-LINUX');
  });

  test('filters 12-char hex Docker container IDs from friendly display names', () {
    expect(LanServiceDiscovery.friendlyDisplayName('ed16eca70530'), isNull);
    expect(LanServiceDiscovery.friendlyDisplayName('40983D05C9C6'), isNull);
    expect(LanServiceDiscovery.friendlyDisplayName('ZYL-LINUX'), 'ZYL-LINUX');
    expect(LanServiceDiscovery.friendlyDisplayName('WIN'), 'WIN');
  });
}
