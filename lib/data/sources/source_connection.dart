import 'source_config.dart';
import '../../l10n/l10n.dart';

/// Connection form values are separate from persisted runtime policies. A pasted
/// complete URL is accepted, but users can enter a host and use sensible defaults.
class SourceConnection {
  const SourceConnection({
    required this.host,
    required this.port,
    required this.path,
    required this.https,
  });
  final String host;
  final int port;
  final String path;
  final bool https;
  factory SourceConnection.fromConfig(SourceConfig config) {
    final uri = Uri.parse(config.address);
    return SourceConnection(
      host: uri.host,
      port: uri.hasPort
          ? uri.port
          : config.kind.standardPort ?? (uri.port == 0 ? 80 : uri.port),
      path: uri.pathSegments.where((s) => s.isNotEmpty).join('/'),
      https: uri.scheme == 'https',
    );
  }

  /// Without the page of the server's own web client, which is what gets
  /// copied from a browser: `http://nas:8096/web/index.html#!/home`.
  static String withoutWebPage(SourceKind kind, String input) =>
      kind.mediaBrowser || kind == SourceKind.plex
      ? input.replaceFirstMapped(_webPage, (m) => m[1]!)
      : input;
  static final _webPage = RegExp(
    r'^((?:[a-z]+://)?[^/?#\s]+(?:/[^?#\s]*?)?)/web(?:/|/index\.html)?(?:[?#].*)?$',
    caseSensitive: false,
  );

  static String address(
    SourceKind kind,
    String input, {
    String port = '',
    String path = '',
    bool https = false,
  }) {
    final raw = withoutWebPage(kind, input.trim());
    if (raw.isEmpty) {
      throw FormatException(appStrings.errServerAddressRequired);
    }
    var text = raw.replaceFirstMapped(
      RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*://)\s+'),
      (m) => m[1]!,
    );
    if (kind == SourceKind.smb) {
      text = text
          .replaceFirst(RegExp(r'^cifs://', caseSensitive: false), 'smb://')
          .replaceAll('\\', '/');
      if (!text.contains('://')) {
        text = text.replaceFirst(RegExp(r'^/+'), '');
      }
    }
    final pasted = text.contains('://');
    final uri = Uri.tryParse(
      pasted
          ? text
          : '${kind.isHttp
                ? https
                      ? 'https'
                      : 'http'
                : kind.scheme}://$text',
    );
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        (uri.hasQuery && kind != SourceKind.dlna) ||
        uri.hasFragment ||
        !kind.schemes.contains(uri.scheme)) {
      throw FormatException(appStrings.errInvalidHost);
    }
    final number = port.trim().isEmpty ? null : int.tryParse(port.trim());
    if (port.trim().isNotEmpty &&
        (number == null || number < 1 || number > 65535)) {
      throw FormatException(appStrings.errPortRange);
    }
    final rawPath = path.trim().isEmpty
        ? uri.path
        : '/${(kind == SourceKind.smb ? path.trim().replaceAll('\\', '/') : path.trim()).replaceFirst(RegExp(r'^/+'), '')}';
    if (rawPath
        .split('/')
        .any(
          (s) =>
              Uri.decodeComponent(s) == '..' || Uri.decodeComponent(s) == '.',
        )) {
      throw FormatException(appStrings.errPathDots);
    }
    final segments = path.trim().isEmpty
        ? uri.pathSegments.where((s) => s.isNotEmpty).toList()
        : (kind == SourceKind.smb
                  ? path.trim().replaceAll('\\', '/')
                  : path.trim())
              .split('/')
              .where((s) => s.isNotEmpty)
              .toList();
    final int? selectedPort;
    if (!kind.isHttp) {
      // smb/ftp/sftp: keep the URL clean when the standard port is used.
      final value = number ?? (uri.hasPort ? uri.port : null);
      selectedPort = value == kind.standardPort ? null : value;
    } else {
      selectedPort =
          number ??
          (uri.hasPort || pasted
              ? uri.port
              : uri.scheme == 'https'
              ? 443
              : kind.defaultPort ?? 80);
    }
    // Built from parts: Uri.replace keeps an existing port when given null.
    final result = Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: selectedPort,
      path: segments.isEmpty
          ? (kind == SourceKind.dlna && uri.path == '/' ? '/' : null)
          : null,
      pathSegments: segments.isEmpty ? null : segments,
      query: uri.hasQuery ? uri.query : null,
    ).toString();
    return kind == SourceKind.dlna
        ? result
        : result.replaceFirst(RegExp(r'/$'), '');
  }
}
