import 'package:flutter/widgets.dart';

import '../../../capabilities/artwork/artwork_service.dart';
import '../../../core/capabilities/metadata_capability.dart';
import '../../../core/capabilities/source_capability.dart';
import '../metadata_artwork.dart';

/// Shared profile identity, decoding and caching. Layouts own the surrounding
/// shape, size and fallback appearance.
class PersonPortrait extends StatelessWidget {
  const PersonPortrait({
    super.key,
    required this.service,
    required this.profile,
    required this.placeholder,
  });

  final ArtworkService service;
  final String? profile;
  final Widget placeholder;

  @override
  Widget build(BuildContext context) {
    final value = profile;
    if (value == null || value.isEmpty) return placeholder;
    ArtworkDescriptor? descriptor;
    if (value.startsWith('source-artwork:')) {
      final rest = value.substring('source-artwork:'.length);
      final sep = rest.indexOf(':');
      if (sep > 0 && sep < rest.length - 1) {
        final sourceId = rest.substring(0, sep);
        final refId = rest.substring(sep + 1);
        descriptor = ArtworkDescriptor(
          id: 'server:$sourceId:profile:$refId',
          type: 'profile',
          source: ResourceRef(sourceId, refId),
        );
      }
    } else {
      final uri = Uri.tryParse(value);
      if (uri != null) {
        descriptor = ArtworkDescriptor(
          id: 'tmdb:profile:${uri.path.split('/').last}',
          type: 'profile',
          remote: uri,
        );
      }
    }
    if (descriptor == null) return placeholder;
    return MetadataArtwork(
      service: service,
      artwork: descriptor,
      alignment: const Alignment(0, -.4),
      cacheWidth: 240,
      placeholder: placeholder,
    );
  }
}
