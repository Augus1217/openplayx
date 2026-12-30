import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:smb_connect/smb_connect.dart';
import 'package:xml/xml.dart';

import '../../core/capabilities/source_capability.dart';
import '../../l10n/l10n.dart';
import '../remote_access/remote_transport.dart';
import 'source_config.dart';

/// Checks the selected endpoint without sending the source's credentials.
Future<void> probeSourceAddress(SourceConfig config) async {
  final timeout = Duration(seconds: config.requestTimeoutSeconds.clamp(1, 8));
  final kind = config.kind;
  RemotePathLease? route;
  try {
    if (config.remoteAccess != null) {
      route = await _acquireRoute(config, timeout);
    }
    final address = route?.address ?? Uri.parse(config.address);
    final port = address.hasPort
        ? address.port
        : kind.standardPort ?? address.port;
    if (kind.scheme == null ||
        !kind.schemes.contains(address.scheme) ||
        address.host.isEmpty ||
        address.userInfo.isNotEmpty ||
        port < 1 ||
        port > 65535) {
      throw FormatException(appStrings.errInvalidHost);
    }
    if (kind.isHttp) {
      final client = HttpClient()..connectionTimeout = timeout;
      try {
        route?.configure(client);
        await _probeHttp(client, address, kind).timeout(timeout);
      } finally {
        client.close(force: true);
      }
    } else if (route?.loopbackPort != null) {
      await route!.runWithTcp(
        () => _probeTcp(kind, address.host, port, timeout),
        logicalHost: address.host,
        logicalPort: port,
      );
    } else {
      await _probeTcp(kind, address.host, port, timeout);
    }
  } on TimeoutException {
    throw PluginException('timeout', appStrings.errExtTimeout);
  } on TlsException {
    throw PluginException('networkUnavailable', appStrings.errExtTls);
  } on SocketException catch (error) {
    final message = error.message.toLowerCase();
    if (message.contains('timed out') || message.contains('timeout')) {
      throw PluginException('timeout', appStrings.errExtTimeout);
    }
    throw PluginException(
      'networkUnavailable',
      message.contains('host lookup')
          ? appStrings.sourceAddressDnsFailed
          : appStrings.errExtUnreachable,
    );
  } on HttpException {
    throw _protocolMismatch();
  } finally {
    route?.close();
  }
}

Future<RemotePathLease> _acquireRoute(SourceConfig config, Duration timeout) {
  var expired = false;
  return RemoteTransport.acquire(config)
      .then((lease) {
        if (expired) lease.close();
        return lease;
      })
      .timeout(
        timeout,
        onTimeout: () {
          expired = true;
          throw TimeoutException('Source route');
        },
      );
}

PluginException _protocolMismatch() =>
    PluginException('unsupported', appStrings.sourceAddressProtocolMismatch);

Future<void> _probeHttp(HttpClient client, Uri address, SourceKind kind) async {
  final basePath = address.path.replaceFirst(RegExp(r'/+$'), '');
  final bucket = address.pathSegments.firstOrNull;
  final url = switch (kind) {
    SourceKind.jellyfin ||
    SourceKind.emby => address.replace(path: '$basePath/System/Info/Public'),
    SourceKind.plex => address.replace(path: '$basePath/identity'),
    SourceKind.webdav => address.replace(path: '$basePath/'),
    // Prefixes are virtual folders and generally fail a HEAD request.
    SourceKind.s3 when bucket != null && bucket.isNotEmpty => address.replace(
      pathSegments: [bucket],
    ),
    _ => address,
  };
  final method = switch (kind) {
    SourceKind.webdav => 'PROPFIND',
    SourceKind.s3 => 'HEAD',
    _ => 'GET',
  };
  final request = await client.openUrl(method, url);
  request.followRedirects = false;
  if (kind == SourceKind.webdav) {
    request.headers.set('Depth', '0');
    request.headers.contentType = ContentType('application', 'xml');
    request.write(
      '<d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:resourcetype/></d:prop></d:propfind>',
    );
  } else if (kind.mediaBrowser) {
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
  } else if (kind == SourceKind.plex) {
    request.headers.set(HttpHeaders.acceptHeader, 'application/xml');
  }
  final response = await request.close();
  final status = response.statusCode;
  if (status == 401 || status == 403) return;
  if (status >= 500) {
    throw PluginException('networkUnavailable', appStrings.errExtUnreachable);
  }

  final matches = switch (kind) {
    SourceKind.webdav => status == 207 || response.headers.value('dav') != null,
    SourceKind.s3 =>
      response.headers.value('x-amz-request-id') != null ||
          response.headers.value('x-amz-bucket-region') != null ||
          response.headers.value('server')?.toLowerCase() == 'amazons3',
    SourceKind.plex || SourceKind.jellyfin || SourceKind.emby =>
      status == 200 && await _matchesMediaServer(response, kind),
    _ => false,
  };
  if (!matches) throw _protocolMismatch();
}

Future<bool> _matchesMediaServer(
  HttpClientResponse response,
  SourceKind kind,
) async {
  try {
    final body = await _boundedText(response, 64 * 1024).join();
    if (kind == SourceKind.plex) {
      final root = XmlDocument.parse(body).childElements.firstOrNull;
      return root?.name.local == 'MediaContainer' &&
          root?.getAttribute('machineIdentifier')?.isNotEmpty == true;
    }
    final info = jsonDecode(body);
    if (info is! Map<String, dynamic> ||
        info['Id'] is! String ||
        info['Version'] is! String) {
      return false;
    }
    final product = info['ProductName']?.toString().toLowerCase() ?? '';
    if (product.startsWith('jellyfin')) return kind == SourceKind.jellyfin;
    if (product.startsWith('emby')) return kind == SourceKind.emby;
    return true;
  } on FormatException {
    return false;
  } on XmlException {
    return false;
  }
}

Stream<String> _boundedText(Stream<List<int>> bytes, int limit) {
  var received = 0;
  return bytes
      .map((chunk) {
        received += chunk.length;
        if (received > limit) throw _protocolMismatch();
        return chunk;
      })
      .transform(const Utf8Decoder(allowMalformed: true));
}

Future<void> _probeTcp(
  SourceKind kind,
  String host,
  int port,
  Duration timeout,
) async {
  Socket? socket;
  var finished = false;
  Future<void> connect() async {
    final opened = await Socket.connect(host, port, timeout: timeout);
    if (finished) {
      // DNS or Relay setup may complete after the UI's deadline.
      opened.destroy();
      return;
    }
    socket = opened;
    if (kind == SourceKind.smb) {
      if (!await _negotiateSmb(opened, host, port)) throw _protocolMismatch();
      return;
    }
    final lines = _boundedText(
      opened.cast<List<int>>(),
      8 * 1024,
    ).transform(const LineSplitter());
    if (kind == SourceKind.sftp) {
      // SSH servers may send informational lines ahead of identification.
      await for (final line in lines) {
        if (line.startsWith('SSH-2.0-') || line.startsWith('SSH-1.99-')) return;
        if (line.startsWith('SSH-')) break;
      }
    } else {
      await for (final line in lines) {
        if (line.startsWith('220 ') || line.startsWith('220-')) return;
        if (!line.startsWith('120 ')) break;
      }
    }
    throw _protocolMismatch();
  }

  try {
    await connect().timeout(timeout);
  } finally {
    finished = true;
    socket?.destroy();
  }
}

Future<bool> _negotiateSmb(Socket socket, String host, int port) async {
  // Reuse the bounded socket, including its Relay path, for SMB negotiation.
  // The library's ping stops after negotiating and never starts a session.
  try {
    return await IOOverrides.runZoned(
      () => SmbConnect.pingConnection(
        host: host,
        port: port,
        username: '',
        password: '',
        domain: '',
      ),
      socketConnect:
          (target, targetPort, {sourceAddress, sourcePort = 0, timeout}) async {
            if (target != host || targetPort != port) throw _protocolMismatch();
            return socket;
          },
    );
  } on Error {
    // The SMB client can close an uninitialized transport when negotiation
    // fails before taking ownership of the socket (for example on port 139).
    return false;
  }
}
