import 'dart:typed_data';

enum WoundImageModality { rgb, thermal }

class WoundImageAsset {
  final WoundImageModality modality;
  final Uint8List bytes;
  final String url;
  final DateTime creation;

  const WoundImageAsset({
    required this.modality,
    required this.bytes,
    required this.url,
    required this.creation,
  });
}
