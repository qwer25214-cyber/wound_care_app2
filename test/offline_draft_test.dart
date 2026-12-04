import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:wound_care_app2/data/patient_repository.dart';
import 'package:wound_care_app2/data/wound_draft.dart';
import 'package:wound_care_app2/data/wound_draft_store.dart';
import 'package:wound_care_app2/data/wound_draft_store_io.dart';
import 'package:wound_care_app2/data/wound_upload.dart';
import 'package:wound_care_app2/data/wound_upload_repository.dart';
import 'package:wound_care_app2/data/wound_upload_service.dart';
import 'package:wound_care_app2/main.dart';
import 'package:wound_care_app2/models/patient.dart';

final _samplePng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/lS8AAAAASUVORK5CYII=',
);

class _FakeThermalFrame implements ThermalFrame {
  const _FakeThermalFrame(this.previewBytes);

  @override
  final Uint8List previewBytes;

  @override
  double temperatureAt(Offset normalizedPosition) => 36.8;
}

class _FakeCameraService implements WoundCameraService {
  @override
  Future<WoundCameraCapture?> capturePair() async => WoundCameraCapture(
    rgbBytes: _samplePng,
    thermalFrame: _FakeThermalFrame(_samplePng),
    captureTime: DateTime(2026, 12, 4, 15, 0),
  );
}

class _SinglePatientRepository implements PatientRepository {
  const _SinglePatientRepository(this.records);

  final List<PatientRecord> records;

  @override
  Stream<List<PatientRecord>> watchPatients() => Stream.value(records);

  @override
  Future<void> addPatient(Patient patient) async {}

  @override
  Future<void> deletePatient(String documentId) async {}
}

class _RetryingUploadRepository implements WoundUploadRepository {
  _RetryingUploadRepository({this.failuresBeforeSuccess = 0});

  int failuresBeforeSuccess;
  int attempts = 0;
  final List<String> uploadedSites = [];

  @override
  Future<void> uploadRecord({
    required String uid,
    required String patientDocId,
    required String uploadId,
    required WoundUploadRecord record,
  }) async {
    attempts++;
    if (attempts <= failuresBeforeSuccess) {
      throw TimeoutException('Weak ward Wi-Fi');
    }
    uploadedSites.add(record.bodySite);
  }
}

WoundDraft _sampleDraft({
  String patientDocId = 'patient-doc-1',
  String bodySite = '薦骨/尾椎 (Sacrum)',
}) => WoundDraft(
  patientDocId: patientDocId,
  bodySite: bodySite,
  rgbBytes: _samplePng,
  thermalBytes: _samplePng,
  woundTemp: 37.8,
  referenceTemp: 36.1,
  captureTime: DateTime.utc(2026, 12, 4, 7, 30),
  stage: '第二期 (Stage 2) - 部分皮層/粉紅傷口/血清水泡',
  exudateAmount: '少量 (Scant)',
  tissueType: '紅色肉芽組織 (Granulation)',
  otherFeatures: '無明顯異常 (None)',
  lengthCm: 2.5,
  widthCm: 1.8,
  depthCm: 0.3,
  icd10CmCode: 'L89.152',
  bodySiteSnomedCode: '54735007',
);

void main() {
  test('FileWoundDraftStore persists, reloads, and cleans up drafts on disk', () async {
    final tempDir = await Directory.systemTemp.createTemp('wound_draft_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final store = FileWoundDraftStore(rootDirectoryProvider: () async => tempDir);
    final draft = _sampleDraft();

    await store.saveDraft(draft);
    final loaded = await store.loadDraftsForPatient(draft.patientDocId);
    expect(loaded, hasLength(1));
    expect(loaded.single.bodySite, '薦骨/尾椎 (Sacrum)');
    expect(loaded.single.rgbBytes, _samplePng);
    expect(loaded.single.thermalBytes, _samplePng);
    expect(loaded.single.lengthCm, 2.5);
    expect(loaded.single.icd10CmCode, 'L89.152');
    expect(loaded.single.bodySiteSnomedCode, '54735007');

    final all = await store.loadAllDrafts();
    expect(all, hasLength(1));

    await store.deleteDraft(
      patientDocId: draft.patientDocId,
      bodySite: draft.bodySite,
    );
    expect(await store.loadAllDrafts(), isEmpty);
  });

  test('WoundUploadService retries transient timeouts up to maxRetries', () async {
    final repo = _RetryingUploadRepository(failuresBeforeSuccess: 2);
    final completed = <String>[];
    final service = WoundUploadService(
      repository: repo,
      maxRetries: 2,
      retryDelay: (_) => Duration.zero,
    );

    await service.uploadRecords(
      uid: 'uid-1',
      patientDocId: 'patient-1',
      records: [
        WoundUploadRecord(
          bodySite: '足跟',
          rgbBytes: _samplePng,
          thermalBytes: _samplePng,
          buildBundle: ({required rgbUrl, required thermalUrl}) => const {},
        ),
      ],
      onRecordUploaded: completed.add,
    );

    expect(repo.attempts, 3);
    expect(repo.uploadedSites, ['足跟']);
    expect(completed, ['足跟']);
  });

  testWidgets('WoundCaptureWizardPage asks confirmation before discarding capture', (
    WidgetTester tester,
  ) async {
    const patient = Patient(
      bedNumber: '301-A',
      name: '測試病患',
      id: 'MRN-1',
      gender: '女',
      age: 70,
      bradenScore: 15,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => WoundCaptureWizardPage(
                    patient: patient,
                    partName: '足跟',
                    cameraService: _FakeCameraService(),
                    resolveUserUid: () async => 'uid-1',
                  ),
                ),
              ),
              child: const Text('開啟精靈'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('開啟精靈'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('擷取 RGB + Thermal'));
    await tester.tap(find.text('擷取 RGB + Thermal'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('放棄目前拍攝？'), findsOneWidget);

    await tester.tap(find.text('留下繼續'));
    await tester.pumpAndSettle();
    expect(find.text('標記部位：足跟'), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('放棄離開'));
    await tester.pumpAndSettle();
    expect(find.text('開啟精靈'), findsOneWidget);
  });

  testWidgets(
    'BodyPartSelectionPage restores drafts, guards back navigation, and allows deleting a draft',
    (WidgetTester tester) async {
      const patient = Patient(
        bedNumber: '301-A',
        name: '測試病患',
        id: 'MRN-2',
        gender: '女',
        age: 70,
        bradenScore: 15,
      );
      final draftStore = InMemoryWoundDraftStore();
      await draftStore.saveDraft(
        _sampleDraft(
          patientDocId: 'patient-doc-2',
          bodySite: '後腦勺 (Back of Head)',
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => BodyPartSelectionPage(
                      patient: patient,
                      patientDocId: 'patient-doc-2',
                      draftStore: draftStore,
                      existingWoundsStream: Stream.value(const <String>{}),
                    ),
                  ),
                ),
                child: const Text('進入部位選擇'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('進入部位選擇'));
      await tester.pumpAndSettle();

      expect(find.text('後腦勺 (Back of Head)'), findsOneWidget);

      // PopScope confirmation dialog when leaving with unsynced draft
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('尚有未上傳的傷口草稿'), findsOneWidget);
      await tester.tap(find.text('留在此頁'));
      await tester.pumpAndSettle();

      // Tap green dot -> action sheet -> remove draft
      final headDot = find.bySemanticsLabel('後腦勺 (Back of Head)，本次已暫存');
      await tester.ensureVisible(headDot);
      await tester.pumpAndSettle();
      await tester.tap(headDot);
      await tester.pumpAndSettle();

      expect(find.text('重新拍攝此部位'), findsOneWidget);
      expect(find.text('移除此暫存草稿'), findsOneWidget);

      await tester.tap(find.text('移除此暫存草稿'));
      await tester.pumpAndSettle();

      expect(await draftStore.loadAllDrafts(), isEmpty);
      expect(find.text('後腦勺 (Back of Head)'), findsNothing);
    },
  );

  testWidgets(
    'PatientListPage shows pending drafts banner and uploads via one-tap retry',
    (WidgetTester tester) async {
      const patient = Patient(
        bedNumber: '301-A',
        name: '王小明',
        id: 'MRN-3',
        gender: '男',
        age: 68,
        birthDate: '1958-01-01',
        bradenScore: 14,
      );
      final draftStore = InMemoryWoundDraftStore();
      await draftStore.saveDraft(
        _sampleDraft(
          patientDocId: 'patient-doc-3',
          bodySite: '左側足跟 (L Heel)',
        ),
      );
      final uploadRepo = _RetryingUploadRepository();

      await tester.pumpWidget(
        WoundCareApp(
          patientRepository: const _SinglePatientRepository([
            PatientRecord(documentId: 'patient-doc-3', patient: patient),
          ]),
          draftStore: draftStore,
          uploadRepository: uploadRepo,
          resolveUserUid: () async => 'uid-test',
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('尚有 1 筆離線草稿待上傳（1 位病患）'), findsOneWidget);
      expect(find.text('待上傳: 1'), findsOneWidget);

      await tester.tap(find.text('一鍵補傳'));
      await tester.pumpAndSettle();

      expect(uploadRepo.uploadedSites, ['左側足跟 (L Heel)']);
      expect(await draftStore.loadAllDrafts(), isEmpty);
      expect(find.text('尚有 1 筆離線草稿待上傳（1 位病患）'), findsNothing);
      expect(find.text('待上傳: 1'), findsNothing);
    },
  );
}
