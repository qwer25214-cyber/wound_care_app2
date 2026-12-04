import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';

import 'wound_upload.dart';

abstract class WoundUploadRepository {
  Future<void> uploadRecord({
    required String uid,
    required String patientDocId,
    required String uploadId,
    required WoundUploadRecord record,
  });
}

class FirebaseWoundUploadRepository implements WoundUploadRepository {
  const FirebaseWoundUploadRepository();

  @override
  Future<void> uploadRecord({
    required String uid,
    required String patientDocId,
    required String uploadId,
    required WoundUploadRecord record,
  }) async {
    final storageDirectory = patientImageStorageDirectory(
      uid: uid,
      patientDocId: patientDocId,
      uploadId: uploadId,
    );
    final rgbReference = FirebaseStorage.instance.ref().child(
      '$storageDirectory/rgb.jpg',
    );
    final thermalReference = FirebaseStorage.instance.ref().child(
      '$storageDirectory/thermal.jpg',
    );
    final uploadedReferences = <Reference>[];

    try {
      await rgbReference.putData(
        record.rgbBytes,
        SettableMetadata(
          contentType: 'image/jpeg',
          customMetadata: {'bodySite': record.bodySite, 'imageType': 'rgb'},
        ),
      );
      uploadedReferences.add(rgbReference);
      await thermalReference.putData(
        record.thermalBytes,
        SettableMetadata(
          contentType: 'image/jpeg',
          customMetadata: {
            'bodySite': record.bodySite,
            'imageType': 'thermal',
          },
        ),
      );
      uploadedReferences.add(thermalReference);
      final imageUrls = await Future.wait([
        rgbReference.getDownloadURL(),
        thermalReference.getDownloadURL(),
      ]);

      await FirebaseFirestore.instance
          .collection('patients')
          .doc(patientDocId)
          .collection('observations')
          .add(
            record.buildBundle(rgbUrl: imageUrls[0], thermalUrl: imageUrls[1]),
          )
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      for (final reference in uploadedReferences) {
        try {
          await reference.delete();
        } on FirebaseException catch (cleanupError) {
          if (cleanupError.code != 'object-not-found') {
            debugPrint('無法清理未完成上傳的影像: $cleanupError');
          }
        }
      }
      rethrow;
    }
  }
}
