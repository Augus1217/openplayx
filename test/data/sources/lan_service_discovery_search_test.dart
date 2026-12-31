import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/data/sources/lan_service_discovery.dart';
import 'package:openplayx/data/sources/source_config.dart';

/// A LAN in memory. TCP servers are real loopback servers reached through a
/// private address; everything else on the subnet refuses the connection.
class _FakeLan extends LanNetwork {
  final servers = <String, int>{}; // 'ip:port' -> loopback port
  final hostNames = <String, String>{};
  final sockets = <_FakeUdpSocket>[];
  List<({String name, List<String> addresses})> nics = [
    (name: 'en0', addresses: ['127.0.0.2', '192.168.7.10']),
  ];
  bool udpDenied = false;

  /// Answers to a datagram sent to `port`, as (sender IP, payload).
  List<(String, List<int>)> Function(List<int> data, int port) answer = (
    _,
    _,
  ) => const [];

  @override
  Future<RawDatagramSocket> bindUdp() async {
    if (udpDenied) throw const SocketException('Permission denied');
    final socket = _FakeUdpSocket(this);
    sockets.add(socket);
    return socket;
  }

  @override
  Future<List<({String name, List<String> addresses})>> interfaces() async =>
      nics;

  @override
  Future<String> reverse(String ip) async =>
      hostNames[ip] ?? (throw const SocketException('No PTR record'));

  Future<void> serveHttp(
    String ip,
    int port,
    void Function(HttpRequest request) handle,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen(handle);
    servers['$ip:$port'] = server.port;
  }

  Future<void> serveTcp(
    String ip,
    int port, [
    void Function(Socket client)? handle,
  ]) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((client) {
      unawaited(client.done.catchError((Object _) {}));
      if (handle == null) {
        client.destroy();
      } else {
        handle(client);
      }
    });
    servers['$ip:$port'] = server.port;
  }

  Future<List<DiscoveredLanService>> search(SourceKind kind) =>
      IOOverrides.runWithIOOverrides(
        () => HttpOverrides.runWithHttpOverrides(
          () => LanServiceDiscovery.search(
            kind,
            timeout: const Duration(milliseconds: 200),
          ),
          _RealHttp(),
        ),
        _LanOverrides(this),
      );
}

class _RealHttp extends HttpOverrides {}

final class _LanOverrides extends IOOverrides {
  _LanOverrides(this.lan);
  final _FakeLan lan;

  int _port(Object? host, int port) {
    final ip = host is InternetAddress ? host.address : '$host';
    return lan.servers['$ip:$port'] ??
        (throw const SocketException('Connection refused'));
  }

  @override
  Future<Socket> socketConnect(
    host,
    int port, {
    sourceAddress,
    int sourcePort = 0,
    Duration? timeout,
  }) async => super.socketConnect(
    InternetAddress.loopbackIPv4,
    _port(host, port),
    timeout: timeout,
  );

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(
    host,
    int port, {
    sourceAddress,
    int sourcePort = 0,
  }) async =>
      super.socketStartConnect(InternetAddress.loopbackIPv4, _port(host, port));
}

class _FakeUdpSocket extends Stream<RawSocketEvent>
    implements RawDatagramSocket {
  _FakeUdpSocket(this.lan);
  final _FakeLan lan;
  final sent = <(List<int>, String, int)>[];
  final _events = StreamController<RawSocketEvent>();
  final _inbox = <Datagram>[];
  bool closed = false;

  @override
  bool broadcastEnabled = false;

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _events.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  int send(List<int> buffer, InternetAddress address, int port) {
    sent.add((buffer, address.address, port));
    for (final (ip, data) in lan.answer(buffer, port)) {
      _inbox.add(Datagram(Uint8List.fromList(data), InternetAddress(ip), port));
    }
    _events.add(RawSocketEvent.write);
    if (_inbox.isNotEmpty) _events.add(RawSocketEvent.read);
    return buffer.length;
  }

  @override
  Datagram? receive() => _inbox.isEmpty ? null : _inbox.removeAt(0);

  @override
  void close() {
    closed = true;
    unawaited(_events.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<int> _name(String name) => [
  for (final label in name.split('.')) ...[
    utf8.encode(label).length,
    ...utf8.encode(label),
  ],
  0,
];

List<int> _record(String name, int type, List<int> data) => [
  ..._name(name),
  0, type, 0, 1, 0, 0, 0, 120, 0, data.length, //
  ...data,
];

List<int> _mdns(List<List<int>> records) => [
  0, 0, 0x84, 0, 0, 0, 0, records.length, 0, 0, 0, 0, //
  for (final record in records) ...record,
];

const _a = 1, _ptr = 12, _txt = 16, _srv = 33;

List<int> _srvData(int port, String host) => [
  0, 0, 0, 0, port >> 8, port & 0xFF, ..._name(host), //
];

/// The type a query asks for: QTYPE is followed only by the two QCLASS bytes.
int _queryType(List<int> query) => query[query.length - 3];

List<int> _netbios(List<int> payload) => [
  0,
  payload.length >> 16,
  (payload.length >> 8) & 0xFF,
  payload.length & 0xFF, //
  ...payload,
];

List<int> _ntlmChallenge(String computerName) {
  final name = [
    for (final code in computerName.codeUnits) ...[code & 0xFF, code >> 8],
  ];
  final info = [1, 0, name.length, 0, ...name, 0, 0, 0, 0];
  final message = Uint8List(48 + info.length)
    ..setAll(0, utf8.encode('NTLMSSP\x00'))
    ..setAll(48, info);
  ByteData.sublistView(message)
    ..setUint32(8, 2, Endian.little)
    ..setUint16(40, info.length, Endian.little)
    ..setUint32(44, 48, Endian.little);
  return [...List.filled(72, 0), ...message];
}

/// Answers the SMB2 negotiate and session setup requests like a file server.
void Function(Socket) _smbServer(String computerName) => (client) {
  var requests = 0;
  client.listen((data) {
    // Every request must be a framed SMB2 packet.
    expect(data.sublist(4, 8), [0xFE, 0x53, 0x4D, 0x42]);
    if (requests++ == 0) {
      client.add(_netbios(List.filled(80, 0)));
    } else {
      expect(latin1.decode(data), contains('NTLMSSP'));
      final reply = _netbios(_ntlmChallenge(computerName));
      // TCP may split a frame anywhere, even inside its length prefix.
      client.add(reply.sublist(0, 3));
      unawaited(client.flush().then((_) => client.add(reply.sublist(3))));
    }
  }, onError: (Object _) {});
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _FakeLan lan;
  setUp(() => LanServiceDiscovery.debugNetwork = lan = _FakeLan());
  tearDown(() {
    LanServiceDiscovery.debugNetwork = null;
    for (final socket in lan.sockets) {
      expect(socket.closed, isTrue, reason: 'UDP socket leaked');
    }
  });

  void json(HttpRequest request, Object body, {int status = 200}) {
    request.response
      ..statusCode = status
      ..write(body is String ? body : jsonEncode(body));
    unawaited(request.response.close());
  }

  test('without a simulated LAN tests never scan the network', () async {
    LanServiceDiscovery.debugNetwork = null;
    expect(await lan.search(SourceKind.smb), isEmpty);
    expect(lan.sockets, isEmpty);
  });

  for (final (name, first) in [
    ('mobile data on an iPhone', 'pdp_ip0'),
    ('mobile data on Android', 'rmnet_data0'),
    ('a VPN', 'utun4'),
    ('a virtual machine network on Windows', 'vEthernet (WSL)'),
  ]) {
    test('scanning uses Wi-Fi although $name is listed first', () async {
      lan
        ..udpDenied = true
        ..nics = [
          (name: first, addresses: ['10.23.4.5']),
          (name: 'en0', addresses: ['192.168.7.10']),
        ];
      await lan.serveHttp(
        '192.168.7.20',
        8096,
        (request) => json(request, {'ServerName': 'Home'}),
      );
      final found = await lan.search(SourceKind.jellyfin);
      expect(found.map((s) => s.host), ['192.168.7.20']);
    });
  }

  test('only a VPN is scanned when nothing else is there, never mobile data', () {
    expect(
      LanServiceDiscovery.lanAddresses([
        (name: 'pdp_ip0', addresses: ['10.23.4.5']),
        (name: 'utun4', addresses: ['10.8.0.2']),
      ]),
      ['10.8.0.2'],
    );
    expect(
      LanServiceDiscovery.lanAddresses([
        (name: 'wlan0', addresses: ['192.168.1.5']),
        (name: 'eth0', addresses: ['192.168.2.5']),
        (name: 'WLAN', addresses: ['192.168.3.5']),
      ]),
      ['192.168.1.5', '192.168.2.5', '192.168.3.5'],
    );
  });

  test(
    'Jellyfin merges broadcast answers with servers found by scanning',
    () async {
      lan.answer = (data, port) => [
        (
          '192.168.7.20',
          utf8.encode(
            jsonEncode({
              'Address': 'http://192.168.7.20:8096',
              'Name': 'Living Room',
            }),
          ),
        ),
        ('192.168.7.66', utf8.encode('not json')),
      ];
      final paths = <String>[];
      await lan.serveHttp('192.168.7.20', 8096, (r) {
        json(r, {'ProductName': 'Jellyfin Server', 'ServerName': 'Duplicate'});
      });
      await lan.serveHttp('192.168.7.30', 8096, (r) {
        paths.add(r.uri.path);
        json(r, {'ProductName': 'Jellyfin Server', 'ServerName': 'Attic'});
      });
      // A container ID is not a readable name; the address is shown instead.
      await lan.serveHttp('192.168.7.31', 8096, (r) {
        json(r, {
          'ProductName': 'Jellyfin Server',
          'ServerName': 'ed16eca70530',
        });
      });
      await lan.serveHttp('192.168.7.32', 8096, (r) {
        json(r, {'ProductName': 'Emby Server', 'ServerName': 'Other product'});
      });
      await lan.serveHttp(
        '192.168.7.33',
        8096,
        (r) => json(r, 'no', status: 404),
      );
      await lan.serveHttp('192.168.7.34', 8096, (r) => json(r, '<html>'));
      await lan.serveHttp('192.168.7.35', 8096, (r) => json(r, ['list']));

      final found = await lan.search(SourceKind.jellyfin);

      expect(found.map((s) => (s.name, s.address)), [
        ('192.168.7.31', 'http://192.168.7.31:8096'),
        ('Attic', 'http://192.168.7.30:8096'),
        ('Living Room', 'http://192.168.7.20:8096'),
      ]);
      expect(paths, ['/System/Info/Public']);
      final socket = lan.sockets.single;
      expect(socket.broadcastEnabled, isTrue);
      expect(utf8.decode(socket.sent.first.$1), 'who is JellyfinServer?');
      expect(socket.sent.first.$2, '255.255.255.255');
      expect(socket.sent, hasLength(2), reason: 'UDP is lossy: asked twice');
    },
  );

  test('Emby asks for Emby and ignores Jellyfin servers', () async {
    await lan.serveHttp('192.168.7.40', 8096, (r) {
      json(r, {'ProductName': 'Jellyfin Server', 'ServerName': 'JF'});
    });
    await lan.serveHttp('192.168.7.41', 8096, (r) {
      json(r, {'ServerName': 'Home Emby'});
    });
    final found = await lan.search(SourceKind.emby);
    expect(found.single.name, 'Home Emby');
    expect(found.single.kind, SourceKind.emby);
    expect(utf8.decode(lan.sockets.single.sent.first.$1), 'who is EmbyServer?');
  });

  test('Plex combines GDM answers with scanned servers', () async {
    lan.answer = (data, port) => [
      (
        '192.168.7.50',
        utf8.encode(
          'HTTP/1.0 200 OK\r\nName: Studio\r\nPort: 32400\r\nbroken line\r\n\r\n',
        ),
      ),
      ('192.168.7.51', utf8.encode('NOTIFY * HTTP/1.1\r\n\r\n')),
    ];
    await lan.serveHttp('192.168.7.52', 32400, (r) {
      expect(r.uri.path, '/identity');
      json(r, '<MediaContainer size="0"/>');
    });
    await lan.serveHttp('192.168.7.53', 32400, (r) => json(r, '<other/>'));
    await lan.serveHttp('192.168.7.54', 32400, (r) => json(r, '', status: 401));

    final found = await lan.search(SourceKind.plex);

    expect(found.map((s) => (s.name, s.address)), [
      ('Plex (192.168.7.52)', 'http://192.168.7.52:32400'),
      ('Studio', 'http://192.168.7.50:32400'),
    ]);
    expect(lan.sockets.single.sent.map((s) => s.$2).toSet(), {
      '239.0.0.250',
      '255.255.255.255',
    });
  });

  test(
    'SMB names hosts by Bonjour, NTLM, reverse DNS and WS-Discovery',
    () async {
      lan.answer = (data, port) {
        if (port == 3702) {
          String matches(String address) =>
              '<s:ProbeMatches><d:XAddrs>$address</d:XAddrs></s:ProbeMatches>';
          return [
            ('192.168.7.63', utf8.encode(matches('http://win-pc:5357/x'))),
            (
              '192.168.7.64',
              utf8.encode(matches('http://192.168.7.64:5357/x')),
            ),
            ('192.168.7.65', utf8.encode('<s:Hello/>')),
          ];
        }
        return [
          (
            '192.168.7.60',
            _mdns([
              _record('_smb._tcp.local', _ptr, _name('NAS._smb._tcp.local')),
              _record('NAS._smb._tcp.local', _srv, _srvData(445, 'nas.local')),
              _record('nas.local', _a, [192, 168, 7, 60]),
            ]),
          ),
        ];
      };
      await lan.serveTcp('192.168.7.60', 445);
      await lan.serveTcp('192.168.7.61', 445, _smbServer('ZYL-LINUX'));
      await lan.serveTcp('192.168.7.62', 445);
      lan.hostNames['192.168.7.62'] = 'printer.lan.';
      await lan.serveTcp('192.168.7.63', 445);
      await lan.serveTcp('192.168.7.64', 445);

      final found = await lan.search(SourceKind.smb);

      expect(found.map((s) => (s.name, s.address, s.hostName)), [
        ('192.168.7.64', 'smb://192.168.7.64', null),
        ('NAS', 'smb://192.168.7.60', 'nas.local'),
        ('printer.lan', 'smb://192.168.7.62', 'printer.lan'),
        ('win-pc', 'smb://192.168.7.63', 'win-pc'),
        ('ZYL-LINUX', 'smb://192.168.7.61', 'ZYL-LINUX'),
      ]);
    },
  );

  test('WebDAV asks for missing records and keeps path and HTTPS', () async {
    lan.answer = (data, port) {
      final text = latin1.decode(data);
      final secure = text.contains('_webdavs');
      final type = _queryType(data);
      if (type == _ptr) {
        final service = secure ? '_webdavs._tcp.local' : '_webdav._tcp.local';
        final instance = secure ? 'Safe.$service' : 'Files.$service';
        return [
          (
            '192.168.7.70',
            _mdns([
              _record(service, _ptr, _name(instance)),
              // Another service type on the same host is not a WebDAV server.
              _record('_http._tcp.local', _ptr, _name('Web._http._tcp.local')),
              if (!secure)
                _record(instance, _txt, [9, ...utf8.encode('path=/dav')]),
            ]),
          ),
        ];
      }
      if (type == _srv && !secure) {
        return [
          (
            '192.168.7.70',
            _mdns([
              _record(
                'Files._webdav._tcp.local',
                _srv,
                _srvData(8080, 'files.local'),
              ),
            ]),
          ),
        ];
      }
      if (type == _a) {
        return [
          (
            '192.168.7.70',
            _mdns([
              _record('files.local', _a, [192, 168, 7, 71]),
            ]),
          ),
        ];
      }
      return const [];
    };

    final found = await lan.search(SourceKind.webdav);

    expect(found.map((s) => (s.name, s.address, s.https, s.port)), [
      ('Files', 'http://192.168.7.71:8080/dav', false, 8080),
      // No SRV record: the answering host and the default port are used.
      ('Safe', 'https://192.168.7.70', true, 443),
    ]);
    expect(found.first.path, 'dav');
    expect(found.first.hostName, 'files.local');
  });

  test('FTP and SFTP list scanned hosts that do not advertise', () async {
    lan.hostNames['192.168.7.80'] = 'box.lan';
    for (final (kind, port) in [(SourceKind.ftp, 21), (SourceKind.sftp, 22)]) {
      await lan.serveTcp('192.168.7.80', port);
      await lan.serveTcp('192.168.7.81', port);
      final found = await lan.search(kind);
      expect(found.map((s) => (s.name, s.address, s.port)), [
        ('192.168.7.81', '${kind.name}://192.168.7.81', port),
        ('box.lan', '${kind.name}://192.168.7.80', port),
      ]);
    }
  });

  test('scanning needs a private subnet and skips this device', () async {
    await lan.serveTcp('192.168.7.10', 21); // this device
    await lan.serveTcp('192.168.7.90', 21);
    expect((await lan.search(SourceKind.ftp)).single.host, '192.168.7.90');
    lan.nics = [
      (name: 'en0', addresses: ['100.66.1.2', '8.8.8.8']),
    ];
    expect(await lan.search(SourceKind.ftp), isEmpty);
  });

  test('denied UDP access still finds servers by scanning', () async {
    lan.udpDenied = true;
    await lan.serveTcp('192.168.7.91', 21);
    expect((await lan.search(SourceKind.ftp)).single.host, '192.168.7.91');
  });

  test('kinds without LAN discovery return nothing', () async {
    expect(await lan.search(SourceKind.s3), isEmpty);
    expect(lan.sockets, isEmpty);
  });
}
