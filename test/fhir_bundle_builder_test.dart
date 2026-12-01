import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wound_care_app2/data/patient_repository.dart';
import 'package:wound_care_app2/services/fhir/fhir.dart';
import 'package:wound_care_app2/models/braden_scale_result.dart';
import 'package:wound_care_app2/models/patient.dart';
import 'package:wound_care_app2/models/wound_assessment.dart';
import 'package:wound_care_app2/models/wound_image_asset.dart';

final _builder = FhirBundleBuilder(
  patientIdentifierSystem: 'https://hospital.example/identifiers/mrn',
  researchIdentifierSystem: 'https://research.example/identifiers/subject',
);

final _patientRecord = PatientRecord(
  documentId: 'firestore-document-id',
  patient: const Patient(
    bedNumber: '301-A',
    name: 'Research Participant',
    id: 'MRN-123',
    gender: '女',
    age: 70,
    birthDate: '1956-05-12',
    bradenScore: 17,
  ),
);

final _bradenResult = BradenScaleResult.fromScore(
  17,
  subscaleScores: {
    'sensory': 3,
    'moisture': 3,
    'activity': 3,
    'mobility': 3,
    'nutrition': 3,
    'friction': 2,
  },
);

final _assessment = WoundAssessment(
  bodySite: const BodySiteCoding(
    system: 'http://snomed.info/sct',
    code: '72696002',
    display: 'Heel structure',
  ),
  icd10CmCode: 'L89.623',
  stage: PressureInjuryStage.stage2,
  lengthCm: 3.2,
  widthCm: 2.1,
  depthCm: 0.4,
  deltaTCelsius: 1.2,
  effectiveDateTime: DateTime.utc(2026, 11, 29, 8, 30),
);

final _imageBytes = Uint8List.fromList([0xff, 0xd8, 0xff, 0xd9]);

List<WoundImageAsset> _imageAssets() => [
  WoundImageAsset(
    modality: WoundImageModality.rgb,
    bytes: _imageBytes,
    url: 'https://storage.example.test/wounds/rgb.jpg',
    creation: DateTime.utc(2026, 11, 29, 8, 30),
  ),
  WoundImageAsset(
    modality: WoundImageModality.thermal,
    bytes: _imageBytes,
    url: 'https://storage.example.test/wounds/thermal.jpg',
    creation: DateTime.utc(2026, 11, 29, 8, 31),
  ),
];

Map<String, Object?> _buildBundle({
  bool deIdentifyForResearch = false,
  String? studyIdentifier,
  bool embedBase64ForOfflineDemo = false,
  BradenScaleResult? bradenScaleResult,
  WoundAssessment? woundAssessment,
  List<WoundImageAsset>? woundImageAssets,
}) => _builder.buildTransactionBundle(
  patientRecord: _patientRecord,
  bradenScaleResult: bradenScaleResult ?? _bradenResult,
  woundAssessment: woundAssessment ?? _assessment,
  woundImageAssets: woundImageAssets ?? _imageAssets(),
  deIdentifyForResearch: deIdentifyForResearch,
  studyIdentifier: studyIdentifier,
  embedBase64ForOfflineDemo: embedBase64ForOfflineDemo,
);

void main() {
  test('builds a transaction Bundle with resolvable UUIDv4 references', () {
    final bundle = _buildBundle();
    final entries = bundle['entry']! as List;
    final fullUrls = entries
        .map((entry) => (entry as Map)['fullUrl'] as String)
        .toList();
    final uuidPattern = RegExp(
      r'^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );

    expect(bundle['resourceType'], 'Bundle');
    expect(bundle['type'], 'transaction');
    expect(fullUrls, hasLength(6));
    expect(fullUrls.toSet(), hasLength(fullUrls.length));
    expect(fullUrls.every(uuidPattern.hasMatch), isTrue);
    for (final entry in entries.cast<Map>()) {
      expect(entry['request']['method'], 'POST');
      expect(entry['request']['url'], entry['resource']['resourceType']);
    }

    final resources = {
      for (final entry in entries.cast<Map>())
        entry['resource']['resourceType'] as String: entry['resource'] as Map,
    };
    final patientReference = fullUrls.firstWhere(
      (url) =>
          (entries.cast<Map>().firstWhere(
                (entry) => entry['fullUrl'] == url,
              )['resource']
              as Map)['resourceType'] ==
          'Patient',
    );
    final conditionReference = fullUrls.firstWhere(
      (url) =>
          (entries.cast<Map>().firstWhere(
                (entry) => entry['fullUrl'] == url,
              )['resource']
              as Map)['resourceType'] ==
          'Condition',
    );
    final documentReferences = entries
        .cast<Map>()
        .where(
          (entry) => entry['resource']['resourceType'] == 'DocumentReference',
        )
        .toList();
    final imageReferences = documentReferences
        .map((entry) => entry['fullUrl'] as String)
        .toSet();
    final woundObservation =
        entries.cast<Map>().firstWhere(
              (entry) =>
                  entry['resource']['resourceType'] == 'Observation' &&
                  entry['resource']['code']['coding'][0]['code'] == '39135-9',
            )['resource']
            as Map;
    final patient = resources['Patient']!;

    expect(resources['Condition']!['subject']['reference'], patientReference);
    expect(patient['identifier'][0]['type']['coding'][0]['code'], 'MR');
    expect(patient['birthDate'], '1956-05-12');
    expect(woundObservation['subject']['reference'], patientReference);
    expect(woundObservation['focus'][0]['reference'], conditionReference);
    expect(
      (woundObservation['derivedFrom'] as List)
          .map((item) => item['reference'])
          .toSet(),
      imageReferences,
    );
    for (final entry in documentReferences) {
      expect(entry['resource']['subject']['reference'], patientReference);
      expect(
        entry['resource']['context']['related'][0]['reference'],
        conditionReference,
      );
    }
  });

  test('serializes every clinical timestamp as a valid UTC ISO-8601 value', () {
    final entries = _buildBundle()['entry']! as List;

    for (final entry in entries.cast<Map>()) {
      final resource = entry['resource'] as Map;
      final timestamps = <String>[
        if (resource['recordedDate'] is String)
          resource['recordedDate'] as String,
        if (resource['effectiveDateTime'] is String)
          resource['effectiveDateTime'] as String,
        if (resource['date'] is String) resource['date'] as String,
        for (final content in (resource['content'] as List? ?? const []))
          (content['attachment'] as Map)['creation'] as String,
      ];
      for (final timestamp in timestamps) {
        expect(DateTime.tryParse(timestamp), isNotNull);
        expect(timestamp, endsWith('Z'));
      }
    }
  });

  test('serializes the requested condition and Braden clinical codings', () {
    final entries = _buildBundle()['entry']! as List;
    final condition =
        entries.cast<Map>().firstWhere(
              (entry) => entry['resource']['resourceType'] == 'Condition',
            )['resource']
            as Map;
    final observations = entries
        .cast<Map>()
        .where((entry) => entry['resource']['resourceType'] == 'Observation')
        .map((entry) => entry['resource'] as Map)
        .toList();
    final braden = observations.firstWhere(
      (observation) => observation['code']['coding'][0]['code'] == '38228-3',
    );
    final wound = observations.firstWhere(
      (observation) => observation['code']['coding'][0]['code'] == '39135-9',
    );

    expect(condition['code']['coding'][0]['code'], '399912005');
    expect(condition['code']['coding'][0]['system'], 'http://snomed.info/sct');
    expect(condition['code']['coding'][1]['code'], 'L89.623');
    expect(condition['bodySite'][0]['coding'][0]['code'], '72696002');
    expect(condition['stage'][0]['summary']['text'], 'Stage 2');

    final bradenComponents = braden['component'] as List;
    expect(bradenComponents, hasLength(7));
    expect(
      bradenComponents.map((item) => item['code']['coding'][0]['code']),
      containsAll([
        '38227-5',
        '38222-6',
        '38229-1',
        '38223-4',
        '38224-2',
        '38225-9',
        '38226-7',
      ]),
    );

    final woundComponents = wound['component'] as List;
    expect(
      woundComponents.map(
        (item) => item['code']['coding']?[0]['code'] ?? item['code']['text'],
      ),
      containsAll(['39126-8', '39125-0', '39127-6', 'delta_t_celsius']),
    );
    expect(woundComponents[0]['valueQuantity']['code'], 'cm');
    expect(woundComponents[3]['valueQuantity']['code'], 'Cel');
  });

  test(
    'writes attachment URL, size, creation time, SHA-1 and no inline data',
    () {
      final entries = _buildBundle()['entry']! as List;
      final attachments = entries
          .cast<Map>()
          .where(
            (entry) => entry['resource']['resourceType'] == 'DocumentReference',
          )
          .map((entry) => entry['resource']['content'][0]['attachment'] as Map)
          .toList();

      expect(attachments, hasLength(2));
      for (final attachment in attachments) {
        expect(attachment['contentType'], 'image/jpeg');
        expect(attachment['url'], startsWith('https://'));
        expect(attachment['size'], _imageBytes.length);
        expect(DateTime.tryParse(attachment['creation'] as String), isNotNull);
        expect(attachment['creation'], endsWith('Z'));
        expect(
          attachment['hash'],
          base64Encode(sha1.convert(_imageBytes).bytes),
        );
        expect(base64Decode(attachment['hash'] as String), hasLength(20));
        expect(attachment.containsKey('data'), isFalse);
      }
    },
  );

  test(
    'uses the study identifier and omits direct identifiers in research mode',
    () {
      const studyIdentifier = 'STUDY-001';
      final bundle = _buildBundle(
        deIdentifyForResearch: true,
        studyIdentifier: studyIdentifier,
      );
      final patient =
          (bundle['entry']! as List).cast<Map>().firstWhere(
                (entry) => entry['resource']['resourceType'] == 'Patient',
              )['resource']
              as Map;
      final serialized = jsonEncode(bundle);

      expect(patient['meta']['profile'], [
        FhirBundleBuilder.twCorePatientProfilePlaceholder,
      ]);
      expect(patient['identifier'][0]['value'], studyIdentifier);
      expect(
        patient['identifier'][0]['system'],
        _builder.researchIdentifierSystem,
      );
      expect(patient['identifier'][0]['type']['coding'][0]['code'], 'RI');
      expect(patient['birthDate'], '1956-05-12');
      expect(patient.containsKey('name'), isFalse);
      expect(serialized, isNot(contains('MRN-123')));
      expect(serialized, isNot(contains('Research Participant')));
      expect(serialized, isNot(contains('301-A')));
    },
  );

  test('embeds Base64 image data only when explicitly enabled', () {
    final entries =
        _buildBundle(embedBase64ForOfflineDemo: true)['entry']! as List;
    final attachments = entries
        .cast<Map>()
        .where(
          (entry) => entry['resource']['resourceType'] == 'DocumentReference',
        )
        .map((entry) => entry['resource']['content'][0]['attachment'] as Map);

    expect(
      attachments.every(
        (attachment) => attachment['data'] == base64Encode(_imageBytes),
      ),
      isTrue,
    );
  });

  test('omits the optional thermal component when no delta is available', () {
    final entries =
        _buildBundle(
              woundAssessment: WoundAssessment(
                bodySite: _assessment.bodySite,
                icd10CmCode: _assessment.icd10CmCode,
                stage: _assessment.stage,
                lengthCm: _assessment.lengthCm,
                widthCm: _assessment.widthCm,
                depthCm: _assessment.depthCm,
                effectiveDateTime: _assessment.effectiveDateTime,
              ),
            )['entry']!
            as List;
    final woundObservation =
        entries.cast<Map>().firstWhere(
              (entry) =>
                  entry['resource']['resourceType'] == 'Observation' &&
                  entry['resource']['code']['coding'][0]['code'] == '39135-9',
            )['resource']
            as Map;

    expect(woundObservation['component'], hasLength(3));
  });

  test(
    'rejects missing study IDs, unverified ICD codes and incomplete Braden scores',
    () {
      expect(
        () => _buildBundle(deIdentifyForResearch: true),
        throwsArgumentError,
      );
      expect(
        () => _buildBundle(
          woundAssessment: WoundAssessment(
            bodySite: _assessment.bodySite,
            icd10CmCode: 'L89',
            stage: _assessment.stage,
            lengthCm: _assessment.lengthCm,
            widthCm: _assessment.widthCm,
            depthCm: _assessment.depthCm,
            effectiveDateTime: _assessment.effectiveDateTime,
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => _buildBundle(bradenScaleResult: BradenScaleResult.fromScore(17)),
        throwsArgumentError,
      );
      expect(
        () =>
            FhirBundleBuilder(
              patientIdentifierSystem:
                  'https://hospital.example/identifiers/mrn',
              researchIdentifierSystem:
                  'https://research.example/identifiers/subject',
            ).buildTransactionBundle(
              patientRecord: PatientRecord(
                documentId: 'firestore-document-id',
                patient: const Patient(
                  bedNumber: '301-A',
                  name: 'Research Participant',
                  id: 'MRN-123',
                  gender: '女',
                  age: 70,
                  bradenScore: 17,
                ),
              ),
              bradenScaleResult: _bradenResult,
              woundAssessment: _assessment,
              woundImageAssets: _imageAssets(),
            ),
        throwsArgumentError,
      );
      expect(
        () =>
            FhirBundleBuilder(
              patientIdentifierSystem:
                  'https://hospital.example/identifiers/mrn',
              researchIdentifierSystem:
                  'https://research.example/identifiers/subject',
            ).buildTransactionBundle(
              patientRecord: PatientRecord(
                documentId: 'firestore-document-id',
                patient: const Patient(
                  bedNumber: '301-A',
                  name: 'Research Participant',
                  id: 'MRN-123',
                  gender: '女',
                  age: 70,
                  birthDate: '2026-02-30',
                  bradenScore: 17,
                ),
              ),
              bradenScaleResult: _bradenResult,
              woundAssessment: _assessment,
              woundImageAssets: _imageAssets(),
            ),
        throwsArgumentError,
      );
    },
  );
}
