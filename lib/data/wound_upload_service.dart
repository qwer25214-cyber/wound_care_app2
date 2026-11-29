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
    for (final record in records) {
      await repository.uploadRecord(
        uid: uid,
        patientDocId: patientDocId,
        uploadId: DateTime.now().microsecondsSinceEpoch.toString(),
        record: record,
      );
      onRecordUploaded(record.bodySite);
    }
  }
}
