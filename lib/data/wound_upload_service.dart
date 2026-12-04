import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:http/http.dart' show ClientException;

import 'wound_upload.dart';
import 'wound_upload_repository.dart';

typedef WoundUploadProgress = FutureOr<void> Function(String bodySite);

bool defaultShouldRetryWoundUpload(Object error) {
  if (error is TimeoutException || error is ClientException) return true;
  if (error is FirebaseException) {
    return const {
      'unavailable',
      'deadline-exceeded',
      'retry-limit-exceeded',
      'network-request-failed',
      'unknown',
    }.contains(error.code);
  }
  final message = error.toString().toLowerCase();
  return message.contains('socketexception') ||
      message.contains('connection closed') ||
      message.contains('network');
}

class WoundUploadService {
  final WoundUploadRepository repository;
  final int maxRetries;
  final Duration Function(int attempt)? retryDelay;
  final bool Function(Object error) shouldRetry;

  const WoundUploadService({
    required this.repository,
    this.maxRetries = 2,
    this.retryDelay,
    this.shouldRetry = defaultShouldRetryWoundUpload,
  });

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
      final uploadId = uploadTimestamp.toString();

      var attempt = 0;
      while (true) {
        try {
          await repository.uploadRecord(
            uid: uid,
            patientDocId: patientDocId,
            uploadId: uploadId,
            record: record,
          );
          break;
        } catch (error) {
          attempt++;
          if (attempt > maxRetries || !shouldRetry(error)) {
            rethrow;
          }
          final delay =
              retryDelay?.call(attempt) ?? Duration(seconds: 2 * attempt);
          if (delay > Duration.zero) {
            await Future<void>.delayed(delay);
          }
        }
      }
      await onRecordUploaded(record.bodySite);
    }
  }
}
