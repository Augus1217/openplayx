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
      path: pathOf(uri),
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

  /// Reads what the user typed or pasted as an address; null when it is none.
  /// Only a complete URL is percent-encoded. A Windows path (`\\\\nas\\My #1`)
  /// means every character literally, and smb, ftp and sftp have no query or
  /// fragment, so `#` and `?` belong to a folder name there.
  static Uri? parse(SourceKind kind, String input, {bool https = false}) {
    var text = input.trim().replaceFirstMapped(
      RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*://)\s+'),
      (m) => m[1]!,
    );
    if (kind == SourceKind.smb) {
      text = text.replaceFirst(
        RegExp(r'^cifs://', caseSensitive: false),
        'smb://',
      );
      final windowsPath =
          !text.contains('://') &&
          (text.contains('\\') || text.startsWith('//'));
      text = text.replaceAll('\\', '/');
      if (!text.contains('://')) {
        text = text.replaceFirst(RegExp(r'^/+'), '');
      }
      if (windowsPath) text = text.replaceAll('%', '%25');
    }
    if (!kind.isHttp) {
      text = text.replaceAll('#', '%23').replaceAll('?', '%3F');
    }
    final uri = Uri.tryParse(
      text.contains('://')
          ? text
          : '${kind.isHttp
                ? https
                      ? 'https'
                      : 'http'
                : kind.scheme}://$text',
    );
    try {
      uri?.pathSegments; // Throws when the encoded bytes are not text.
    } on FormatException {
      return null;
    }
    return uri;
  }

  /// The decoded path of [uri], as shown and edited in the form.
  static String pathOf(Uri uri) =>
      uri.pathSegments.where((s) => s.isNotEmpty).join('/');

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
    final pasted = raw.contains('://');
    final uri = parse(kind, raw, https: https);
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
    // A typed path is plain text: `100% #1` is a folder name, not an encoding.
    final segments =
        (path.trim().isEmpty
                ? uri.pathSegments
                : (kind == SourceKind.smb
                          ? path.trim().replaceAll('\\', '/')
                          : path.trim())
                      .split('/'))
            .where((s) => s.isNotEmpty)
            .toList();
    if (segments.any((s) => s == '..' || s == '.')) {
      throw FormatException(appStrings.errPathDots);
    }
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
