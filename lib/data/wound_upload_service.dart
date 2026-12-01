import 'wound_upload.dart';
import 'wound_upload_repository.dart';

typedef WoundUploadProgress = void Function(String bodySite);

class WoundUploadService {
  final WoundUploadRepository repository;

  const WoundUploadService({required this.repository});

  Future<void> uploadRecords({
    required String uid,
    required String patientDocId,
    required List<WoundUploadRecord> records,
    required WoundUploadProgress onRecordUploaded,
  }) async {
    var lastUploadTimestamp = 0;
    for (final record in records) {
      final now = DateTime.now().microsecondsSinceEpoch;
      final uploadTimestamp = now > lastUploadTimestamp
          ? now
          : lastUploadTimestamp + 1;
      lastUploadTimestamp = uploadTimestamp;
      await repository.uploadRecord(
        uid: uid,
        patientDocId: patientDocId,
        uploadId: uploadTimestamp.toString(),
        record: record,
      );
      onRecordUploaded(record.bodySite);
    }
  }
}
