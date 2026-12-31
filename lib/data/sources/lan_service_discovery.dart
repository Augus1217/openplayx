import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'source_config.dart';

/// A media or file server discovered on the local network.
class DiscoveredLanService {
  const DiscoveredLanService({
    required this.kind,
    required this.name,
    required this.address,
    required this.host,
    this.hostName,
    this.port,
    this.path = '',
    this.https = false,
  });

  final SourceKind kind;
  final String name;

  /// Canonical connection address ready to populate the source form.
  final String address;
  final String host;

  /// Optional hostname (e.g. `ZYL-LINUX.local`) shown alongside the IP address.
  final String? hostName;
  final int? port;
  final String path;
  final bool https;

  /// Secondary line showing both address (IP) and hostname when both are known.
  String get subtitle {
    final h = hostName?.trim() ?? '';
    if (h.isEmpty || h.toLowerCase() == host.toLowerCase()) return address;
    return '$address · $h';
  }

  @override
  bool operator ==(Object other) =>
      other is DiscoveredLanService &&
      other.kind == kind &&
      other.address == address;

  @override
  int get hashCode => Object.hash(kind, address);
}

/// The parts of the network that dart:io overrides cannot replace in tests.
class LanNetwork {
  const LanNetwork();

  Future<RawDatagramSocket> bindUdp() =>
      RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);

  /// The network interfaces of this device with their IPv4 addresses, without
  /// loopback, in the order the system lists them.
  Future<List<({String name, List<String> addresses})>> interfaces() async => [
    for (final iface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    ))
      (
        name: iface.name,
        addresses: [for (final address in iface.addresses) address.address],
      ),
  ];

  Future<String> reverse(String ip) async =>
      (await InternetAddress(ip).reverse()).host;
}

/// Runs [search], and once more if iOS interrupted it.
///
/// The first search after installation raises the Local Network prompt, which
/// makes the app inactive. Connections fail until the user answers, which
/// usually takes longer than the search, so its result says nothing.
Future<T> searchAgainAfterInterruption<T>(Future<T> Function() search) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return search();
  bool active(AppLifecycleState? state) =>
      state == null || state == AppLifecycleState.resumed;
  var current = WidgetsBinding.instance.lifecycleState;
  var interrupted = !active(current);
  Completer<void>? resumed;
  final listener = AppLifecycleListener(
    onStateChange: (state) {
      current = state;
      if (active(state)) {
        resumed?.complete();
        resumed = null;
      } else {
        interrupted = true;
      }
    },
  );
  try {
    final result = await search();
    if (!interrupted) return result;
    if (!active(current)) await (resumed = Completer<void>()).future;
  } finally {
    listener.dispose();
  }
  return search();
}

/// Discovers LAN services for Step 1 of the source setup flow.
///
/// Uses pure-Dart UDP sockets (mDNS unicast-response queries, Jellyfin/Emby
/// UDP broadcast, Plex GDM, and WS-Discovery + TCP 445 verification for
/// Windows SMB hosts) so it works across iOS, macOS, Android, Windows, and
/// Linux without native plugin conflicts.
abstract final class LanServiceDiscovery {
  /// Replaced by tests with a simulated LAN; other tests never scan.
  @visibleForTesting
  static LanNetwork? debugNetwork;
  static LanNetwork get _network => debugNetwork ?? const LanNetwork();

  static bool supports(SourceKind kind) => switch (kind) {
    SourceKind.smb ||
    SourceKind.jellyfin ||
    SourceKind.emby ||
    SourceKind.plex ||
    SourceKind.webdav ||
    SourceKind.ftp ||
    SourceKind.sftp => true,
    _ => false,
  };

  static Future<List<DiscoveredLanService>> search(
    SourceKind kind, {
    Duration timeout = const Duration(seconds: 2),
  }) => searchAgainAfterInterruption(() => _searchOnce(kind, timeout));

  static Future<List<DiscoveredLanService>> _searchOnce(
    SourceKind kind,
    Duration timeout,
  ) async {
    if (debugNetwork == null &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return const <DiscoveredLanService>[];
    }
    final results = switch (kind) {
      SourceKind.jellyfin ||
      SourceKind.emby => await _searchMediaBrowser(kind, timeout),
      SourceKind.plex => await _searchPlexGdm(timeout),
      SourceKind.smb => await _searchSmb(timeout),
      SourceKind.webdav => await _searchMdns(
        kind,
        const ['_webdav._tcp.local', '_webdavs._tcp.local'],
        timeout,
      ),
      SourceKind.ftp => await _searchMdnsWithTcpSweep(
        kind,
        const ['_ftp._tcp.local'],
        21,
        timeout,
      ),
      SourceKind.sftp => await _searchMdnsWithTcpSweep(
        kind,
        const ['_sftp-ssh._tcp.local', '_ssh._tcp.local'],
        22,
        timeout,
      ),
      _ => const <DiscoveredLanService>[],
    };
    final deduped = <String, DiscoveredLanService>{};
    for (final service in results) {
      deduped.putIfAbsent(service.address.toLowerCase(), () => service);
    }
    final list = deduped.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  // ---- Jellyfin / Emby UDP broadcast (port 7359) ----------------------------

  static Future<List<DiscoveredLanService>> _searchMediaBrowser(
    SourceKind kind,
    Duration timeout,
  ) async {
    final query = kind == SourceKind.emby
        ? 'who is EmbyServer?'
        : 'who is JellyfinServer?';
    final found = <String, DiscoveredLanService>{};
    final udpFuture = _runUdpDiscovery(
      timeout: timeout,
      enableBroadcast: true,
      send: (socket) {
        final bytes = utf8.encode(query);
        socket.send(bytes, InternetAddress('255.255.255.255'), 7359);
      },
      onDatagram: (datagram) {
        final parsed = parseMediaBrowserResponse(
          kind,
          datagram.data,
          fallbackHost: datagram.address.address,
        );
        if (parsed != null) {
          found[parsed.address.toLowerCase()] = parsed;
        }
      },
    );
    final sweepFuture = sweepSubnetPort(8096).then((hosts) async {
      if (hosts.isEmpty) return const <DiscoveredLanService>[];
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 600);
      try {
        final probed = await Future.wait(
          hosts.map((ip) => _probeMediaBrowserHttp(client, kind, ip, 8096)),
        );
        return probed.whereType<DiscoveredLanService>().toList();
      } finally {
        client.close(force: true);
      }
    });
    await udpFuture;
    final swept = await sweepFuture;
    for (final s in swept) {
      found.putIfAbsent(s.address.toLowerCase(), () => s);
    }
    return found.values.toList();
  }

  static Future<DiscoveredLanService?> _probeMediaBrowserHttp(
    HttpClient client,
    SourceKind kind,
    String ip,
    int port,
  ) async {
    try {
      final uri = Uri(
        scheme: 'http',
        host: ip,
        port: port,
        path: '/System/Info/Public',
      );
      final req = await client.getUrl(uri).timeout(
        const Duration(milliseconds: 600),
      );
      final res = await req.close().timeout(const Duration(milliseconds: 600));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(res).join().timeout(
        const Duration(milliseconds: 600),
      );
      final json = jsonDecode(body);
      if (json is! Map<String, dynamic>) return null;
      final product = (json['ProductName'] as String? ?? '').toLowerCase();
      if (kind == SourceKind.jellyfin && product.contains('emby')) return null;
      if (kind == SourceKind.emby && product.contains('jellyfin')) return null;
      final rawName = (json['ServerName'] as String? ?? '').trim();
      final name = friendlyDisplayName(rawName);
      final canonical = _formatAddress(
        kind: kind,
        host: ip,
        port: port,
        https: false,
      );
      return DiscoveredLanService(
        kind: kind,
        name: name ?? ip,
        address: canonical,
        host: ip,
        port: port,
      );
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static DiscoveredLanService? parseMediaBrowserResponse(
    SourceKind kind,
    List<int> data, {
    required String fallbackHost,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(data, allowMalformed: true));
      if (decoded is! Map<String, dynamic>) return null;
      final rawAddress = (decoded['Address'] as String? ?? '').trim();
      final name = friendlyDisplayName((decoded['Name'] as String? ?? '').trim());
      Uri? uri = rawAddress.isEmpty ? null : Uri.tryParse(rawAddress);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme.toLowerCase()) ||
          uri.host.isEmpty) {
        if (fallbackHost.isEmpty) return null;
        uri = Uri(scheme: 'http', host: fallbackHost, port: 8096);
      }
      final scheme = uri.scheme.toLowerCase();
      final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
      final normalizedPath = uri.path.replaceFirst(RegExp(r'^/+'), '');
      final canonical = _formatAddress(
        kind: kind,
        host: uri.host,
        port: port,
        path: normalizedPath,
        https: scheme == 'https',
      );
      return DiscoveredLanService(
        kind: kind,
        name: name ?? uri.host,
        address: canonical,
        host: uri.host,
        port: port,
        path: normalizedPath,
        https: scheme == 'https',
      );
    } catch (_) {
      return null;
    }
  }

  // ---- Plex GDM (port 32414) ------------------------------------------------

  static Future<List<DiscoveredLanService>> _searchPlexGdm(
    Duration timeout,
  ) async {
    final found = <String, DiscoveredLanService>{};
    final message = utf8.encode('M-SEARCH * HTTP/1.1\r\n\r\n');
    final udpFuture = _runUdpDiscovery(
      timeout: timeout,
      enableBroadcast: true,
      send: (socket) {
        socket.send(message, InternetAddress('239.0.0.250'), 32414);
        socket.send(message, InternetAddress('255.255.255.255'), 32414);
      },
      onDatagram: (datagram) {
        final parsed = parsePlexGdmResponse(
          datagram.data,
          fallbackHost: datagram.address.address,
        );
        if (parsed != null) {
          found[parsed.address.toLowerCase()] = parsed;
        }
      },
    );
    final sweepFuture = sweepSubnetPort(32400).then((hosts) async {
      if (hosts.isEmpty) return const <DiscoveredLanService>[];
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 600);
      try {
        final probed = await Future.wait(
          hosts.map((ip) => _probePlexHttp(client, ip, 32400)),
        );
        return probed.whereType<DiscoveredLanService>().toList();
      } finally {
        client.close(force: true);
      }
    });
    await udpFuture;
    final swept = await sweepFuture;
    for (final s in swept) {
      found.putIfAbsent(s.address.toLowerCase(), () => s);
    }
    return found.values.toList();
  }

  static Future<DiscoveredLanService?> _probePlexHttp(
    HttpClient client,
    String ip,
    int port,
  ) async {
    try {
      final uri = Uri(scheme: 'http', host: ip, port: port, path: '/identity');
      final req = await client.getUrl(uri).timeout(
        const Duration(milliseconds: 600),
      );
      final res = await req.close().timeout(const Duration(milliseconds: 600));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return null;
      }
      final body = await utf8.decoder.bind(res).join().timeout(
        const Duration(milliseconds: 600),
      );
      if (!body.contains('MediaContainer')) return null;
      return DiscoveredLanService(
        kind: SourceKind.plex,
        name: 'Plex ($ip)',
        address: _formatAddress(kind: SourceKind.plex, host: ip, port: port),
        host: ip,
        port: port,
      );
    } catch (_) {
      return null;
    }
  }

  @visibleForTesting
  static DiscoveredLanService? parsePlexGdmResponse(
    List<int> data, {
    required String fallbackHost,
  }) {
    final text = utf8.decode(data, allowMalformed: true);
    final lines = const LineSplitter().convert(text);
    if (lines.isEmpty || !lines.first.startsWith('HTTP/1.')) return null;
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      headers[line.substring(0, colon).trim().toLowerCase()] = line
          .substring(colon + 1)
          .trim();
    }
    final name = headers['name'] ?? '';
    final host = (headers['host']?.isNotEmpty == true)
        ? headers['host']!
        : fallbackHost;
    if (host.isEmpty) return null;
    final port = int.tryParse(headers['port'] ?? '') ?? 32400;
    final canonical = _formatAddress(
      kind: SourceKind.plex,
      host: host,
      port: port,
      https: false,
    );
    return DiscoveredLanService(
      kind: SourceKind.plex,
      name: name.isNotEmpty ? name : host,
      address: canonical,
      host: host,
      port: port,
    );
  }

  // ---- SMB: Bonjour/mDNS + WS-Discovery + /24 TCP 445 sweep -----------------

  static Future<List<DiscoveredLanService>> _searchSmb(Duration timeout) async {
    final mdnsFuture = _searchMdns(
      SourceKind.smb,
      const ['_smb._tcp.local'],
      timeout,
    );
    final wsdFuture = !kIsWeb && Platform.isIOS
        ? Future.value(const <String, String>{})
        : _searchWsDiscoveryHosts(timeout);
    final sweepFuture = sweepSubnetPort(445);

    final mdns = await mdnsFuture;
    final wsdHosts = await wsdFuture;
    final tcpHosts = await sweepFuture;

    // Prefer Bonjour/mDNS entries (they carry friendly names like ZYL-LINUX).
    final byHost = <String, DiscoveredLanService>{
      for (final s in mdns) s.host.toLowerCase(): s,
    };

    final missingIps = tcpHosts
        .where((ip) => !byHost.containsKey(ip.toLowerCase()))
        .toList();
    final smbNames = await _probeSmbServerNames(missingIps);
    final reverseNames = await _reverseLookupHosts(
      missingIps.where((ip) => !smbNames.containsKey(ip)).toList(),
    );

    // Match Bonjour entries that only resolved to a `.local` hostname (e.g.
    // IPv6-only Avahi) against TCP-445 IPv4 hosts with the same SMB computer name.
    final bonjourByLabel = <String, String>{};
    for (final entry in byHost.entries) {
      if (InternetAddress.tryParse(entry.value.host) != null) continue;
      bonjourByLabel[entry.value.name.toLowerCase()] = entry.key;
      final label = (entry.value.hostName ?? entry.value.host)
          .toLowerCase()
          .replaceFirst(RegExp(r'\.local\.?$'), '');
      if (label.isNotEmpty) bonjourByLabel[label] = entry.key;
    }

    for (final ip in missingIps) {
      final key = ip.toLowerCase();
      final smbName = smbNames[ip];
      final wsdName = wsdHosts[ip];
      final revName = reverseNames[ip];
      final resolvedName = (smbName != null && smbName.isNotEmpty)
          ? smbName
          : (revName != null && revName.isNotEmpty)
          ? revName
          : (wsdName != null && wsdName.isNotEmpty && wsdName != ip)
          ? wsdName
          : null;

      // If this IP matches an existing `.local`-only Bonjour entry, merge them.
      final matchedBonjourKey = resolvedName != null
          ? bonjourByLabel[resolvedName.toLowerCase()]
          : null;
      final mergedBonjour = matchedBonjourKey != null
          ? byHost.remove(matchedBonjourKey)
          : null;

      final displayName =
          friendlyDisplayName(mergedBonjour?.name) ??
          friendlyDisplayName(resolvedName) ??
          ip;
      final hostName =
          mergedBonjour?.hostName ??
          (mergedBonjour != null &&
                  InternetAddress.tryParse(mergedBonjour.host) == null
              ? mergedBonjour.host
              : friendlyDisplayName(resolvedName));
      byHost[key] = DiscoveredLanService(
        kind: SourceKind.smb,
        name: displayName,
        address: _formatAddress(kind: SourceKind.smb, host: ip, port: 445),
        host: ip,
        hostName: hostName,
        port: 445,
      );
    }
    return byHost.values.toList();
  }

  static Future<Map<String, String>> _probeSmbServerNames(
    List<String> ips,
  ) async {
    if (ips.isEmpty) return const {};
    final pairs = await Future.wait(
      ips.map((ip) async {
        final name = await _probeSmbServerName(ip);
        return name != null && name.isNotEmpty ? MapEntry(ip, name) : null;
      }),
    );
    return {
      for (final p in pairs.whereType<MapEntry<String, String>>()) p.key: p.value,
    };
  }

  /// Sends an unauthenticated SMB2 NEGOTIATE + NTLMSSP Type 1 packet over TCP
  /// 445 and reads the server's computer name from the NTLM Type 2 TargetInfo.
  static Future<String?> _probeSmbServerName(String ip) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        ip,
        445,
        timeout: const Duration(milliseconds: 400),
      );
      // A host that resets the connection also fails pending writes, which
      // the stream handlers below do not see.
      unawaited(socket.done.catchError((Object _) {}));
      final chunks = BytesBuilder(copy: false);
      final completer = Completer<Uint8List>();
      var stage = 0; // 0 = waiting Negotiate, 1 = waiting SessionSetup
      var expected = -1;

      late final StreamSubscription<Uint8List> sub;
      sub = socket.listen(
        (data) {
          chunks.add(data);
          while (true) {
            final buf = chunks.toBytes();
            if (expected < 0) {
              if (buf.length < 4) return;
              expected =
                  ((buf[1] & 0xFF) << 16) |
                  ((buf[2] & 0xFF) << 8) |
                  (buf[3] & 0xFF);
            }
            if (buf.length < 4 + expected) return;
            final frame = Uint8List.sublistView(buf, 4, 4 + expected);
            final rest = buf.length > 4 + expected
                ? buf.sublist(4 + expected)
                : Uint8List(0);
            chunks.clear();
            if (rest.isNotEmpty) chunks.add(rest);
            expected = -1;
            if (stage == 0) {
              stage = 1;
              socket?.add(_buildSmb2SessionSetupNtlm1());
            } else {
              if (!completer.isCompleted) completer.complete(frame);
              return;
            }
          }
        },
        onError: (_) {
          if (!completer.isCompleted) completer.complete(Uint8List(0));
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete(Uint8List(0));
        },
      );

      socket.add(_buildSmb2Negotiate());
      final response = await completer.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () => Uint8List(0),
      );
      await sub.cancel();
      return parseNtlmTargetInfoName(response);
    } catch (_) {
      return null;
    } finally {
      socket?.destroy();
    }
  }

  static Uint8List _buildSmb2Negotiate() {
    final pkt = Uint8List(64 + 40);
    final bd = ByteData.sublistView(pkt);
    pkt.setRange(0, 4, const [0xFE, 0x53, 0x4D, 0x42]); // \xFESMB
    bd.setUint16(4, 64, Endian.little);
    bd.setUint16(12, 0, Endian.little); // NEGOTIATE
    bd.setUint16(64, 36, Endian.little); // StructureSize
    bd.setUint16(66, 2, Endian.little); // DialectCount
    bd.setUint16(68, 1, Endian.little); // SecurityMode
    bd.setUint16(100, 0x0202, Endian.little);
    bd.setUint16(102, 0x0210, Endian.little);
    return _frameNetbios(pkt);
  }

  static Uint8List _buildSmb2SessionSetupNtlm1() {
    final ntlm1 = Uint8List(32);
    ntlm1.setRange(0, 8, utf8.encode('NTLMSSP\x00'));
    final nbd = ByteData.sublistView(ntlm1);
    nbd.setUint32(8, 1, Endian.little); // Type 1
    nbd.setUint32(12, 0x00088207, Endian.little); // Flags
    Uint8List der(int tag, List<int> data) {
      if (data.length < 128) return Uint8List.fromList([tag, data.length, ...data]);
      return Uint8List.fromList([tag, 0x81, data.length, ...data]);
    }

    const mechNtlm = [
      0x06, 0x0A, 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x02, 0x02, 0x0A,
    ];
    final negInit = der(0x30, [
      ...der(0xA0, der(0x30, mechNtlm)),
      ...der(0xA2, der(0x04, ntlm1)),
    ]);
    final spnego = der(0x60, [
      0x06, 0x06, 0x2B, 0x06, 0x01, 0x05, 0x05, 0x02,
      ...der(0xA0, negInit),
    ]);

    final pkt = Uint8List(64 + 24 + spnego.length);
    final bd = ByteData.sublistView(pkt);
    pkt.setRange(0, 4, const [0xFE, 0x53, 0x4D, 0x42]);
    bd.setUint16(4, 64, Endian.little);
    bd.setUint16(12, 1, Endian.little); // SESSION_SETUP
    bd.setUint64(24, 1, Endian.little); // MessageId 1
    bd.setUint16(64, 25, Endian.little); // StructureSize
    pkt[67] = 1; // SecurityMode
    bd.setUint16(76, 88, Endian.little); // SecurityBufferOffset
    bd.setUint16(78, spnego.length, Endian.little);
    pkt.setRange(88, 88 + spnego.length, spnego);
    return _frameNetbios(pkt);
  }

  static Uint8List _frameNetbios(Uint8List payload) {
    final out = Uint8List(4 + payload.length);
    out[1] = (payload.length >> 16) & 0xFF;
    out[2] = (payload.length >> 8) & 0xFF;
    out[3] = payload.length & 0xFF;
    out.setRange(4, out.length, payload);
    return out;
  }

  @visibleForTesting
  static String? parseNtlmTargetInfoName(Uint8List response) {
    // Locate "NTLMSSP\0" signature inside the SMB2 SESSION_SETUP response.
    var idx = -1;
    for (var i = 0; i <= response.length - 48; i++) {
      if (response[i] == 0x4E &&
          response[i + 1] == 0x54 &&
          response[i + 2] == 0x4C &&
          response[i + 3] == 0x4D &&
          response[i + 4] == 0x53 &&
          response[i + 5] == 0x53 &&
          response[i + 6] == 0x50 &&
          response[i + 7] == 0x00) {
        idx = i;
        break;
      }
    }
    if (idx < 0 || idx + 48 > response.length) return null;
    final ntlm = Uint8List.sublistView(response, idx);
    final bd = ByteData.sublistView(ntlm);
    if (bd.getUint32(8, Endian.little) != 2) return null; // Must be Type 2
    final tiLen = bd.getUint16(40, Endian.little);
    final tiOff = bd.getUint32(44, Endian.little);
    if (tiOff + tiLen > ntlm.length) return null;

    String? nbName;
    String? dnsName;
    var p = tiOff;
    final end = tiOff + tiLen;
    while (p + 4 <= end) {
      final avId = bd.getUint16(p, Endian.little);
      final avLen = bd.getUint16(p + 2, Endian.little);
      p += 4;
      if (avId == 0 || p + avLen > end) break;
      if (avId == 1 || avId == 3) {
        final codes = <int>[];
        for (var j = 0; j + 1 < avLen; j += 2) {
          final ch = bd.getUint16(p + j, Endian.little);
          if (ch != 0) codes.add(ch);
        }
        final value = String.fromCharCodes(codes).trim();
        if (value.isNotEmpty) {
          if (avId == 1) nbName = value;
          if (avId == 3) dnsName = value;
        }
      }
      p += avLen;
    }
    return nbName ?? dnsName;
  }

  static Future<List<DiscoveredLanService>> _searchMdnsWithTcpSweep(
    SourceKind kind,
    List<String> serviceTypes,
    int port,
    Duration timeout,
  ) async {
    final mdnsFuture = _searchMdns(kind, serviceTypes, timeout);
    final sweepFuture = sweepSubnetPort(port);
    final mdns = await mdnsFuture;
    final tcpHosts = await sweepFuture;
    final byHost = <String, DiscoveredLanService>{
      for (final s in mdns) s.host.toLowerCase(): s,
    };
    final missingIps = tcpHosts
        .where((ip) => !byHost.containsKey(ip.toLowerCase()))
        .toList();
    final reverseNames = await _reverseLookupHosts(missingIps);
    for (final ip in missingIps) {
      final hostName = reverseNames[ip];
      byHost.putIfAbsent(
        ip.toLowerCase(),
        () => DiscoveredLanService(
          kind: kind,
          name: hostName ?? ip,
          address: _formatAddress(kind: kind, host: ip, port: port),
          host: ip,
          hostName: hostName,
          port: port,
        ),
      );
    }
    return byHost.values.toList();
  }

  static Future<Map<String, String>> _reverseLookupHosts(
    List<String> ips,
  ) async {
    if (ips.isEmpty) return const {};
    final pairs = await Future.wait(
      ips.map((ip) async {
        try {
          final resolved = await _network
              .reverse(ip)
              .timeout(const Duration(milliseconds: 300));
          final host = resolved.trim().replaceFirst(RegExp(r'\.$'), '');
          if (host.isNotEmpty && host != ip) return MapEntry(ip, host);
        } catch (_) {}
        return null;
      }),
    );
    return {for (final p in pairs.whereType<MapEntry<String, String>>()) p.key: p.value};
  }

  static Future<String?> _resolveIpv4(String hostName) async {
    if (InternetAddress.tryParse(hostName) != null) return hostName;
    try {
      final list = await InternetAddress.lookup(
        hostName,
        type: InternetAddressType.IPv4,
      ).timeout(const Duration(milliseconds: 300));
      return list.firstOrNull?.address;
    } catch (_) {
      return null;
    }
  }

  /// Fast bounded `/24` unicast TCP sweep on the device's local RFC 1918
  /// subnet. Works on iOS without the multicast entitlement and finds VMs /
  /// Windows PCs / NAS devices that do not advertise Bonjour.
  static Future<List<String>> sweepSubnetPort(int port) async {
    final prefixes = await _localPrivatePrefixes();
    if (prefixes.isEmpty) return const [];
    final targets = <String>[];
    for (final entry in prefixes) {
      for (var i = 1; i <= 254; i++) {
        final ip = '${entry.prefix}$i';
        if (ip == entry.selfIp) continue;
        targets.add(ip);
      }
    }
    final hits = <String>[];
    const concurrency = 48;
    var index = 0;

    Future<void> worker() async {
      while (index < targets.length) {
        final ip = targets[index++];
        if (await _canConnectTcp(ip, port, const Duration(milliseconds: 320))) {
          hits.add(ip);
        }
      }
    }

    await Future.wait(List.generate(concurrency, (_) => worker()));
    return hits;
  }

  /// Mobile data. Carriers hand out private addresses as well, and phones list
  /// this interface before Wi-Fi, but no home server is ever on it.
  static final _cellular = RegExp(
    r'^(pdp_ip|rmnet|r_rmnet|v4-rmnet|ccmni|wwan|seth_|clat)',
  );

  /// VPN tunnels, virtual machines, containers and peer-to-peer links.
  static final _virtual = RegExp(
    r'^(utun|tun|tap|ppp|ipsec|wg|zt|tailscale|docker|br-|bridge|veth|virbr|'
    r'vmnet|vmenet|vboxnet|vnic|awdl|llw|p2p)|'
    r'vethernet|virtual|vmware|wireguard|openvpn|zerotier|tap-windows',
    caseSensitive: false,
  );

  /// Addresses of [interfaces] in the order in which their networks are likely
  /// to hold the user's servers: Wi-Fi and cable first, virtual networks last.
  @visibleForTesting
  static List<String> lanAddresses(
    List<({String name, List<String> addresses})> interfaces,
  ) {
    final physical = <String>[], virtual = <String>[];
    for (final (:name, :addresses) in interfaces) {
      if (_cellular.hasMatch(name)) continue;
      (_virtual.hasMatch(name) ? virtual : physical).addAll(addresses);
    }
    return [...physical, ...virtual];
  }

  static Future<List<({String prefix, String selfIp})>>
  _localPrivatePrefixes() async {
    try {
      final seen = <String>{};
      final result = <({String prefix, String selfIp})>[];
      for (final ip in lanAddresses(await _network.interfaces())) {
        if (!isPrivateLanIpv4(ip)) continue;
        final prefix = ip.substring(0, ip.lastIndexOf('.') + 1);
        if (seen.add(prefix)) {
          result.add((prefix: prefix, selfIp: ip));
        }
      }
      // Cap at 1 primary LAN subnet to keep scan under ~1.5s.
      return result.take(1).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Filters out default 12-char hex Docker container IDs (e.g. `ed16eca70530`,
  /// `40983D05C9C6`) so discovered services fall back to their readable IP.
  @visibleForTesting
  static String? friendlyDisplayName(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    if (RegExp(r'^[0-9a-fA-F]{12}$').hasMatch(trimmed)) return null;
    return trimmed;
  }

  @visibleForTesting
  static bool isPrivateLanIpv4(String ip) {
    final parts = ip.split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    if (a == null || b == null) return false;
    if (a == 192 && b == 168) return true;
    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    return false;
  }

  static Future<Map<String, String>> _searchWsDiscoveryHosts(
    Duration timeout,
  ) async {
    final hosts = <String, String>{};
    final probeId = 'urn:uuid:openplayx-${DateTime.now().microsecondsSinceEpoch}';
    final payload = utf8.encode(
      '<?xml version="1.0" encoding="utf-8"?>'
      '<soap:Envelope '
      'xmlns:soap="http://www.w3.org/2003/05/soap-envelope" '
      'xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" '
      'xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" '
      'xmlns:wsdp="http://schemas.xmlsoap.org/ws/2006/02/devprof">'
      '<soap:Header>'
      '<wsa:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</wsa:To>'
      '<wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</wsa:Action>'
      '<wsa:MessageID>$probeId</wsa:MessageID>'
      '</soap:Header>'
      '<soap:Body>'
      '<wsd:Probe><wsd:Types>wsdp:Device</wsd:Types></wsd:Probe>'
      '</soap:Body>'
      '</soap:Envelope>',
    );
    await _runUdpDiscovery(
      timeout: timeout,
      enableBroadcast: false,
      send: (socket) {
        socket.send(payload, InternetAddress('239.255.255.250'), 3702);
      },
      onDatagram: (datagram) {
        final ip = datagram.address.address;
        if (ip.isEmpty) return;
        final text = utf8.decode(datagram.data, allowMalformed: true);
        if (!text.contains('ProbeMatches')) return;
        final hostName = parseWsDiscoveryHostName(text);
        hosts.putIfAbsent(ip, () => hostName ?? ip);
      },
    );
    return hosts;
  }

  @visibleForTesting
  static String? parseWsDiscoveryHostName(String xml) {
    final xAddrs = RegExp(
      r'<[^>]*XAddrs[^>]*>([^<]+)</[^>]*XAddrs>',
      caseSensitive: false,
    ).firstMatch(xml);
    if (xAddrs == null) return null;
    for (final token in xAddrs.group(1)!.split(RegExp(r'\s+'))) {
      final uri = Uri.tryParse(token.trim());
      if (uri != null &&
          uri.host.isNotEmpty &&
          InternetAddress.tryParse(uri.host) == null) {
        return uri.host;
      }
    }
    return null;
  }

  static Future<bool> _canConnectTcp(
    String host,
    int port,
    Duration timeout,
  ) async {
    Socket? socket;
    try {
      socket = await Socket.connect(host, port, timeout: timeout);
      return true;
    } catch (_) {
      return false;
    } finally {
      socket?.destroy();
    }
  }

  // ---- mDNS (RFC 6762 unicast-response queries to 224.0.0.251:5353) ---------

  static Future<List<DiscoveredLanService>> _searchMdns(
    SourceKind kind,
    List<String> serviceTypes,
    Duration timeout,
  ) async {
    if (!kIsWeb && (Platform.isIOS || Platform.isMacOS)) {
      final bonjourTypes = serviceTypes
          .map((t) => t.replaceFirst(RegExp(r'\.local\.?$'), ''))
          .toList();
      final native = await _discoverAppleBonjour(
        bonjourTypes,
        timeout: timeout,
      );
      if (native.isNotEmpty || Platform.isIOS) {
        final resolved = await Future.wait(
          native.map((entry) => _fromBonjourMap(kind, entry)),
        );
        return resolved.whereType<DiscoveredLanService>().toList();
      }
    }
    final normalizedTypes = serviceTypes
        .map((s) => s.toLowerCase().replaceFirst(RegExp(r'\.$'), ''))
        .toList();
    final ptrInstances = <String, String>{}; // instanceLower -> serviceType
    final instanceOriginal = <String, String>{}; // instanceLower -> rawName
    final srvs = <String, _MdnsSrv>{}; // instanceLower -> SRV
    final txts = <String, Map<String, String>>{}; // instanceLower -> TXT
    final addresses = <String, String>{}; // targetHostLower -> IPv4
    final responderIps = <String, String>{}; // instanceLower -> sender IPv4
    final queriedSrv = <String>{};
    final queriedHost = <String>{};

    final mdnsGroup = InternetAddress('224.0.0.251');

    RawDatagramSocket? activeSocket;

    void handlePacket(Uint8List data, String senderIp) {
      final records = parseMdnsPacket(data);
      for (final r in records) {
        final nameLower = r.name.toLowerCase();
        if (r.type == _dnsTypePtr && r.target != null) {
          if (normalizedTypes.contains(nameLower)) {
            final instLower = r.target!.toLowerCase();
            ptrInstances[instLower] = nameLower;
            instanceOriginal[instLower] = r.target!;
            responderIps.putIfAbsent(instLower, () => senderIp);
          }
        } else if (r.type == _dnsTypeSrv && r.target != null && r.port != null) {
          srvs[nameLower] = _MdnsSrv(r.target!, r.port!);
          responderIps.putIfAbsent(nameLower, () => senderIp);
        } else if (r.type == _dnsTypeTxt && r.txt != null) {
          txts[nameLower] = r.txt!;
        } else if (r.type == _dnsTypeA && r.ip != null) {
          addresses[nameLower] = r.ip!;
        }
      }
      // Follow-up unicast queries for instances missing SRV or A records.
      final socket = activeSocket;
      if (socket == null) return;
      for (final instLower in ptrInstances.keys) {
        if (!srvs.containsKey(instLower) && queriedSrv.add(instLower)) {
          final original = instanceOriginal[instLower] ?? instLower;
          socket.send(buildMdnsQuery(original, _dnsTypeSrv), mdnsGroup, 5353);
        }
        final srv = srvs[instLower];
        if (srv != null) {
          final targetLower = srv.target.toLowerCase();
          if (!addresses.containsKey(targetLower) &&
              queriedHost.add(targetLower)) {
            socket.send(buildMdnsQuery(srv.target, _dnsTypeA), mdnsGroup, 5353);
          }
        }
      }
    }

    await _runUdpDiscovery(
      timeout: timeout,
      enableBroadcast: false,
      send: (socket) {
        activeSocket = socket;
        for (final type in normalizedTypes) {
          socket.send(buildMdnsQuery(type, _dnsTypePtr), mdnsGroup, 5353);
        }
      },
      onDatagram: (datagram) =>
          handlePacket(datagram.data, datagram.address.address),
    );

    final results = <DiscoveredLanService>[];
    for (final entry in ptrInstances.entries) {
      final instLower = entry.key;
      final serviceType = entry.value;
      final rawInstance = instanceOriginal[instLower] ?? instLower;
      final srv = srvs[instLower];
      final targetHost = srv?.target;
      final resolvedIp =
          (targetHost != null ? addresses[targetHost.toLowerCase()] : null) ??
          responderIps[instLower];
      final host = resolvedIp ?? targetHost;
      if (host == null || host.isEmpty) continue;

      final https = serviceType.startsWith('_webdavs.');
      final defaultPort = https
          ? 443
          : (kind.standardPort ?? kind.defaultPort ?? 80);
      final port = srv?.port ?? defaultPort;
      final txt = txts[instLower] ?? const <String, String>{};
      final rawPath = kind == SourceKind.webdav
          ? (txt['path'] ?? '').replaceFirst(RegExp(r'^/+'), '')
          : '';
      final displayName = _extractMdnsInstanceLabel(rawInstance, serviceType);
      final canonical = _formatAddress(
        kind: kind,
        host: host,
        port: port,
        path: rawPath,
        https: https,
      );
      results.add(
        DiscoveredLanService(
          kind: kind,
          name: displayName.isNotEmpty ? displayName : host,
          address: canonical,
          host: host,
          hostName: targetHost?.replaceFirst(RegExp(r'\.$'), ''),
          port: port,
          path: rawPath,
          https: https,
        ),
      );
    }
    return results;
  }

  static const _localNetworkChannel = MethodChannel('openplayx/local_network');

  static Future<List<Map<String, Object?>>> _discoverAppleBonjour(
    List<String> serviceTypes, {
    required Duration timeout,
  }) async {
    try {
      final raw = await _localNetworkChannel.invokeMethod<List<Object?>>(
        'discoverBonjour',
        {'types': serviceTypes, 'timeoutMs': timeout.inMilliseconds},
      );
      if (raw == null) return const [];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(
            (entry) => {
              for (final e in entry.entries)
                if (e.key is String) e.key! as String: e.value,
            },
          )
          .toList();
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static Future<DiscoveredLanService?> _fromBonjourMap(
    SourceKind kind,
    Map<String, Object?> entry,
  ) async {
    final rawHost = (entry['host'] as String? ?? '').trim();
    final rawHostName = (entry['hostName'] as String? ?? '')
        .trim()
        .replaceFirst(RegExp(r'\.$'), '');
    if (rawHost.isEmpty && rawHostName.isEmpty) return null;
    final resolvedIp = InternetAddress.tryParse(rawHost) != null
        ? rawHost
        : await _resolveIpv4(rawHostName.isNotEmpty ? rawHostName : rawHost);
    final host = resolvedIp ?? (rawHost.isNotEmpty ? rawHost : rawHostName);
    final hostName = rawHostName.isNotEmpty
        ? rawHostName
        : (InternetAddress.tryParse(rawHost) == null ? rawHost : null);
    final name = (entry['name'] as String? ?? '').trim();
    final type = (entry['type'] as String? ?? '').toLowerCase();
    final https = type.startsWith('_webdavs.');
    final rawPort = entry['port'];
    final parsedPort = rawPort is int ? rawPort : int.tryParse('$rawPort');
    final defaultPort = https
        ? 443
        : (kind.standardPort ?? kind.defaultPort ?? 80);
    final port = (parsedPort != null && parsedPort > 0)
        ? parsedPort
        : defaultPort;
    final rawPath = kind == SourceKind.webdav
        ? ((entry['path'] as String? ?? '').replaceFirst(RegExp(r'^/+'), ''))
        : '';
    return DiscoveredLanService(
      kind: kind,
      name: name.isNotEmpty ? name : (hostName ?? host),
      address: _formatAddress(
        kind: kind,
        host: host,
        port: port,
        path: rawPath,
        https: https,
      ),
      host: host,
      hostName: hostName,
      port: port,
      path: rawPath,
      https: https,
    );
  }

  static String _extractMdnsInstanceLabel(
    String instance,
    String serviceType,
  ) {
    final suffix = '.$serviceType';
    if (instance.toLowerCase().endsWith(suffix)) {
      return instance.substring(0, instance.length - suffix.length).trim();
    }
    final dot = instance.indexOf('._');
    if (dot > 0) return instance.substring(0, dot).trim();
    return instance.trim();
  }

  static String _formatAddress({
    required SourceKind kind,
    required String host,
    int? port,
    String path = '',
    bool https = false,
  }) {
    final formattedHost = host.contains(':') ? '[$host]' : host;
    final cleanPath = path.replaceFirst(RegExp(r'^/+'), '');
    final suffix = cleanPath.isEmpty ? '' : '/$cleanPath';
    if (kind.isHttp) {
      final scheme = https ? 'https' : 'http';
      final defaultPort = https ? 443 : 80;
      final portPart = port != null && port != defaultPort ? ':$port' : '';
      return '$scheme://$formattedHost$portPart$suffix';
    }
    final scheme = kind.scheme ?? kind.name;
    final standardPort = kind.standardPort;
    final portPart = port != null && port != standardPort ? ':$port' : '';
    return '$scheme://$formattedHost$portPart$suffix';
  }

  // ---- Shared UDP runner ----------------------------------------------------

  static Future<void> _runUdpDiscovery({
    required Duration timeout,
    required bool enableBroadcast,
    required void Function(RawDatagramSocket socket) send,
    required void Function(Datagram datagram) onDatagram,
  }) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    try {
      socket = await _network.bindUdp();
      if (enableBroadcast) socket.broadcastEnabled = true;
      subscription = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        while (true) {
          final datagram = socket?.receive();
          if (datagram == null) break;
          onDatagram(datagram);
        }
      }, onError: (Object _) {});
      send(socket);
      final retryDelay = Duration(
        milliseconds: (timeout.inMilliseconds ~/ 4).clamp(150, 400),
      );
      await Future<void>.delayed(retryDelay);
      send(socket);
      final remaining = timeout - retryDelay;
      if (remaining > Duration.zero) {
        await Future<void>.delayed(remaining);
      }
    } catch (_) {
      // Best effort: missing Wi-Fi or denied LAN permission yields empty list.
    } finally {
      await subscription?.cancel();
      socket?.close();
    }
  }

  // ---- Minimal RFC 1035 / RFC 6762 DNS wire encoder & decoder ---------------

  static const int _dnsTypeA = 1;
  static const int _dnsTypePtr = 12;
  static const int _dnsTypeTxt = 16;
  static const int _dnsTypeSrv = 33;

  @visibleForTesting
  static Uint8List buildMdnsQuery(String name, int qType) {
    final out = BytesBuilder(copy: false);
    // Header: ID=0, Flags=0, QDCOUNT=1, ANCOUNT=0, NSCOUNT=0, ARCOUNT=0
    out.add(const [0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]);
    for (final label in name.split('.')) {
      if (label.isEmpty) continue;
      final bytes = utf8.encode(label);
      out.addByte(bytes.length);
      out.add(bytes);
    }
    out.addByte(0); // root label
    // QTYPE (big-endian)
    out.addByte((qType >> 8) & 0xFF);
    out.addByte(qType & 0xFF);
    // QCLASS = IN (0x0001) | QU unicast-response bit (0x8000)
    out.add(const [0x80, 0x01]);
    return out.toBytes();
  }

  @visibleForTesting
  static List<MdnsRecord> parseMdnsPacket(Uint8List data) {
    if (data.length < 12) return const [];
    final bd = ByteData.sublistView(data);
    final qdCount = bd.getUint16(4);
    final anCount = bd.getUint16(6);
    final nsCount = bd.getUint16(8);
    final arCount = bd.getUint16(10);
    var offset = 12;

    // Skip questions.
    for (var i = 0; i < qdCount; i++) {
      final skipped = _readDnsName(data, offset);
      if (skipped == null) return const [];
      offset = skipped.$2 + 4;
      if (offset > data.length) return const [];
    }

    final totalRecords = anCount + nsCount + arCount;
    final records = <MdnsRecord>[];
    for (var i = 0; i < totalRecords; i++) {
      final parsedName = _readDnsName(data, offset);
      if (parsedName == null) break;
      final name = parsedName.$1;
      offset = parsedName.$2;
      if (offset + 10 > data.length) break;
      final type = bd.getUint16(offset);
      final rdLength = bd.getUint16(offset + 8);
      final rdataStart = offset + 10;
      final rdataEnd = rdataStart + rdLength;
      if (rdataEnd > data.length) break;

      if (type == _dnsTypePtr) {
        final target = _readDnsName(data, rdataStart);
        if (target != null) {
          records.add(MdnsRecord(name: name, type: type, target: target.$1));
        }
      } else if (type == _dnsTypeSrv && rdLength >= 6) {
        final port = bd.getUint16(rdataStart + 4);
        final target = _readDnsName(data, rdataStart + 6);
        if (target != null) {
          records.add(
            MdnsRecord(name: name, type: type, target: target.$1, port: port),
          );
        }
      } else if (type == _dnsTypeA && rdLength == 4) {
        final ip =
            '${data[rdataStart]}.${data[rdataStart + 1]}.${data[rdataStart + 2]}.${data[rdataStart + 3]}';
        records.add(MdnsRecord(name: name, type: type, ip: ip));
      } else if (type == _dnsTypeTxt) {
        final txt = <String, String>{};
        var p = rdataStart;
        while (p < rdataEnd) {
          final len = data[p++];
          if (p + len > rdataEnd) break;
          final entry = utf8.decode(
            data.sublist(p, p + len),
            allowMalformed: true,
          );
          p += len;
          final eq = entry.indexOf('=');
          if (eq > 0) {
            txt[entry.substring(0, eq).toLowerCase()] = entry.substring(eq + 1);
          }
        }
        records.add(MdnsRecord(name: name, type: type, txt: txt));
      }
      offset = rdataEnd;
    }
    return records;
  }

  static (String, int)? _readDnsName(Uint8List data, int start) {
    final labels = <String>[];
    var offset = start;
    var jumped = false;
    var nextOffset = start;
    var hops = 0;
    while (offset < data.length) {
      final length = data[offset];
      if (length == 0) {
        if (!jumped) nextOffset = offset + 1;
        return (labels.join('.'), nextOffset);
      }
      if ((length & 0xC0) == 0xC0) {
        if (offset + 1 >= data.length || ++hops > 16) return null;
        final pointer = ((length & 0x3F) << 8) | data[offset + 1];
        if (!jumped) nextOffset = offset + 2;
        offset = pointer;
        jumped = true;
        continue;
      }
      offset++;
      if (offset + length > data.length) return null;
      labels.add(
        utf8.decode(data.sublist(offset, offset + length), allowMalformed: true),
      );
      offset += length;
    }
    return null;
  }
}

class _MdnsSrv {
  const _MdnsSrv(this.target, this.port);
  final String target;
  final int port;
}

@visibleForTesting
class MdnsRecord {
  const MdnsRecord({
    required this.name,
    required this.type,
    this.target,
    this.port,
    this.ip,
    this.txt,
  });

  final String name;
  final int type;
  final String? target;
  final int? port;
  final String? ip;
  final Map<String, String>? txt;
}
