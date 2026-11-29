import 'dart:typed_data';

typedef WoundBundleBuilder =
    Map<String, dynamic> Function({
      required String rgbUrl,
      required String thermalUrl,
    });

class WoundUploadRecord {
  final String bodySite;
  final Uint8List rgbBytes;
  final Uint8List thermalBytes;
  final WoundBundleBuilder buildBundle;

  const WoundUploadRecord({
    required this.bodySite,
    required this.rgbBytes,
    required this.thermalBytes,
    required this.buildBundle,
  });
}

String patientImageStorageDirectory({
  required String uid,
  required String patientDocId,
  required String uploadId,
}) => 'patient_images/$uid/$patientDocId/$uploadId';
