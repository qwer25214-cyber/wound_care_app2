import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../../data/patient_repository.dart';
import '../../models/braden_scale_result.dart';
import '../../models/patient.dart';
import '../../models/wound_assessment.dart';
import '../../models/wound_image_asset.dart';

typedef FhirJson = Map<String, Object?>;

class FhirBundleBuilder {
  /// Replace with the approved TW Core profile canonical before deployment.
  static const String twCorePatientProfilePlaceholder =
      'https://twcore.mohw.gov.tw/ig/twcore/StructureDefinition/Patient-twcore';

  final String patientIdentifierSystem;
  final String researchIdentifierSystem;
  final String twCorePatientProfileUrl;

  const FhirBundleBuilder({
    required this.patientIdentifierSystem,
    required this.researchIdentifierSystem,
    this.twCorePatientProfileUrl = twCorePatientProfilePlaceholder,
  });

  FhirJson buildTransactionBundle({
    required PatientRecord patientRecord,
    required BradenScaleResult bradenScaleResult,
    required WoundAssessment woundAssessment,
    required List<WoundImageAsset> woundImageAssets,

    /// Replaces the Patient identifier and omits the Patient name.
    ///
    /// This does not scrub image metadata or sanitize remote image URLs.
    bool deIdentifyForResearch = false,
    String? studyIdentifier,
    bool embedBase64ForOfflineDemo = false,
  }) {
    _validateInputs(
      patientRecord: patientRecord,
      bradenScaleResult: bradenScaleResult,
      woundAssessment: woundAssessment,
      woundImageAssets: woundImageAssets,
      deIdentifyForResearch: deIdentifyForResearch,
      studyIdentifier: studyIdentifier,
    );

    final patientFullUrl = _urnUuidV4();
    final conditionFullUrl = _urnUuidV4();
    final bradenObservationFullUrl = _urnUuidV4();
    final woundObservationFullUrl = _urnUuidV4();
    final imageFullUrls = [
      for (var i = 0; i < woundImageAssets.length; i++) _urnUuidV4(),
    ];

    final patient = _patientResource(
      patientRecord.patient,
      deIdentifyForResearch: deIdentifyForResearch,
      studyIdentifier: studyIdentifier,
    );
    final condition = _conditionResource(woundAssessment, patientFullUrl);
    final bradenObservation = _bradenObservationResource(
      bradenScaleResult,
      woundAssessment.effectiveDateTime,
      patientFullUrl,
    );
    final documentReferences = [
      for (var i = 0; i < woundImageAssets.length; i++)
        _documentReferenceResource(
          woundImageAssets[i],
          patientFullUrl,
          conditionFullUrl,
          embedBase64ForOfflineDemo: embedBase64ForOfflineDemo,
        ),
    ];
    final woundObservation = _woundObservationResource(
      woundAssessment,
      patientFullUrl,
      conditionFullUrl,
      imageFullUrls,
    );

    final resources = <({String fullUrl, FhirJson resource})>[
      (fullUrl: patientFullUrl, resource: patient),
      (fullUrl: conditionFullUrl, resource: condition),
      (fullUrl: bradenObservationFullUrl, resource: bradenObservation),
      (fullUrl: woundObservationFullUrl, resource: woundObservation),
      for (var i = 0; i < documentReferences.length; i++)
        (fullUrl: imageFullUrls[i], resource: documentReferences[i]),
    ];

    return {
      'resourceType': 'Bundle',
      'type': 'transaction',
      'entry': [
        for (final entry in resources)
          {
            'fullUrl': entry.fullUrl,
            'resource': entry.resource,
            'request': {
              'method': 'POST',
              'url': entry.resource['resourceType'],
            },
          },
      ],
    };
  }

  void _validateInputs({
    required PatientRecord patientRecord,
    required BradenScaleResult bradenScaleResult,
    required WoundAssessment woundAssessment,
    required List<WoundImageAsset> woundImageAssets,
    required bool deIdentifyForResearch,
    required String? studyIdentifier,
  }) {
    final patient = patientRecord.patient;
    if (deIdentifyForResearch) {
      if (studyIdentifier == null || studyIdentifier.trim().isEmpty) {
        throw ArgumentError.value(
          studyIdentifier,
          'studyIdentifier',
          'A study identifier is required for research de-identification.',
        );
      }
    } else if (patient.id.trim().isEmpty) {
      throw ArgumentError.value(
        patient.id,
        'patientRecord.patient.id',
        'A patient identifier is required.',
      );
    }

    if (!_isAbsoluteUri(patientIdentifierSystem) ||
        !_isAbsoluteUri(researchIdentifierSystem) ||
        !_isAbsoluteUri(twCorePatientProfileUrl)) {
      throw ArgumentError(
        'FHIR identifier systems and profile URL are required.',
      );
    }
    if (!_isValidIsoDate(patient.birthDate)) {
      throw ArgumentError.value(
        patient.birthDate,
        'patientRecord.patient.birthDate',
        'TW Core Patient requires a valid YYYY-MM-DD birthDate.',
      );
    }

    if (!RegExp(
      r'^L89\.[A-Z0-9]{2,3}$',
    ).hasMatch(woundAssessment.icd10CmCode)) {
      throw ArgumentError.value(
        woundAssessment.icd10CmCode,
        'woundAssessment.icd10CmCode',
        'Supply a clinically verified ICD-10-CM L89 subcategory code.',
      );
    }

    if (woundAssessment.bodySite.system.trim().isEmpty ||
        woundAssessment.bodySite.code.trim().isEmpty ||
        woundAssessment.bodySite.display.trim().isEmpty) {
      throw ArgumentError('A coded body site is required.');
    }
    if (!_isPositiveFinite(woundAssessment.lengthCm) ||
        !_isPositiveFinite(woundAssessment.widthCm) ||
        !_isPositiveFinite(woundAssessment.depthCm)) {
      throw ArgumentError(
        'Wound dimensions must be finite values greater than zero.',
      );
    }
    final deltaT = woundAssessment.deltaTCelsius;
    if (deltaT != null && !deltaT.isFinite) {
      throw ArgumentError.value(deltaT, 'deltaTCelsius');
    }
    if (woundImageAssets.isEmpty) {
      throw ArgumentError('At least one wound image asset is required.');
    }
    for (final image in woundImageAssets) {
      final uri = Uri.tryParse(image.url);
      if (uri == null ||
          !uri.hasScheme ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty) {
        throw ArgumentError.value(
          image.url,
          'image.url',
          'An absolute HTTP(S) URL is required.',
        );
      }
      if (image.bytes.isEmpty || image.bytes.length > 2147483647) {
        throw ArgumentError.value(
          image.bytes.length,
          'image.bytes',
          'The image must have a valid FHIR unsignedInt size.',
        );
      }
    }

    _validateBradenResult(bradenScaleResult);
  }

  void _validateBradenResult(BradenScaleResult result) {
    if (result.totalScore < 6 || result.totalScore > 23) {
      throw ArgumentError.value(
        result.totalScore,
        'bradenScaleResult.totalScore',
      );
    }
    const subscaleRanges = <String, (int, int)>{
      'sensory': (1, 4),
      'moisture': (1, 4),
      'activity': (1, 4),
      'mobility': (1, 4),
      'nutrition': (1, 4),
      'friction': (1, 3),
    };
    final scores = result.subscaleScores;
    if (scores == null || scores.length != subscaleRanges.length) {
      throw ArgumentError(
        'All six Braden subscale scores are required for the LOINC panel.',
      );
    }
    for (final entry in subscaleRanges.entries) {
      final score = scores[entry.key];
      if (score == null || score < entry.value.$1 || score > entry.value.$2) {
        throw ArgumentError.value(
          score,
          'bradenScaleResult.subscaleScores.${entry.key}',
        );
      }
    }
    if (scores.values.fold<int>(0, (sum, score) => sum + score) !=
        result.totalScore) {
      throw ArgumentError(
        'Braden total score must equal the sum of its subscale scores.',
      );
    }
  }

  FhirJson _patientResource(
    Patient patient, {
    required bool deIdentifyForResearch,
    required String? studyIdentifier,
  }) {
    final gender = switch (patient.gender) {
      '男' => 'male',
      '女' => 'female',
      _ => 'unknown',
    };
    return {
      'resourceType': 'Patient',
      'meta': {
        'profile': [twCorePatientProfileUrl],
      },
      'identifier': [
        {
          'use': deIdentifyForResearch ? 'secondary' : 'usual',
          'type': {
            'coding': [
              {
                'system': 'http://terminology.hl7.org/CodeSystem/v2-0203',
                'code': deIdentifyForResearch ? 'RI' : 'MR',
                'display': deIdentifyForResearch
                    ? 'Resource identifier'
                    : 'Medical record number',
              },
            ],
          },
          'system': deIdentifyForResearch
              ? researchIdentifierSystem
              : patientIdentifierSystem,
          'value': deIdentifyForResearch ? studyIdentifier!.trim() : patient.id,
        },
      ],
      if (!deIdentifyForResearch && patient.name.isNotEmpty)
        'name': [
          {'text': patient.name},
        ],
      'gender': gender,
      'birthDate': patient.birthDate,
    };
  }

  FhirJson _conditionResource(
    WoundAssessment assessment,
    String patientReference,
  ) => {
    'resourceType': 'Condition',
    'clinicalStatus': {
      'coding': [
        {
          'system': 'http://terminology.hl7.org/CodeSystem/condition-clinical',
          'code': 'active',
          'display': 'Active',
        },
      ],
    },
    'verificationStatus': {
      'coding': [
        {
          'system':
              'http://terminology.hl7.org/CodeSystem/condition-ver-status',
          'code': 'confirmed',
          'display': 'Confirmed',
        },
      ],
    },
    'category': [
      {
        'coding': [
          {
            'system':
                'http://terminology.hl7.org/CodeSystem/condition-category',
            'code': 'problem-list-item',
            'display': 'Problem List Item',
          },
        ],
      },
    ],
    'code': {
      'coding': [
        {
          'system': 'http://snomed.info/sct',
          'code': '399912005',
          'display': 'Pressure ulcer',
        },
        {
          'system': 'http://hl7.org/fhir/sid/icd-10-cm',
          'code': assessment.icd10CmCode,
        },
      ],
      'text': 'Pressure injury',
    },
    'subject': {'reference': patientReference},
    'recordedDate': _fhirDateTime(assessment.effectiveDateTime),
    'bodySite': [
      {
        'coding': [
          {
            'system': assessment.bodySite.system,
            'code': assessment.bodySite.code,
            'display': assessment.bodySite.display,
          },
        ],
        'text': assessment.bodySite.display,
      },
    ],
    'stage': [
      {
        'summary': {'text': assessment.stage.display},
      },
    ],
  };

  FhirJson _bradenObservationResource(
    BradenScaleResult result,
    DateTime effectiveDateTime,
    String patientReference,
  ) {
    const loincCodes = <String, (String, String)>{
      'sensory': ('38222-6', 'Sensory perception'),
      'moisture': ('38229-1', 'Moisture'),
      'activity': ('38223-4', 'Activity'),
      'mobility': ('38224-2', 'Mobility'),
      'nutrition': ('38225-9', 'Nutrition'),
      'friction': ('38226-7', 'Friction and shear'),
    };
    final scores = result.subscaleScores!;
    return {
      'resourceType': 'Observation',
      'status': 'final',
      'category': [
        {
          'coding': [
            {
              'system':
                  'http://terminology.hl7.org/CodeSystem/observation-category',
              'code': 'survey',
              'display': 'Survey',
            },
          ],
        },
      ],
      'code': {
        'coding': [
          {
            'system': 'http://loinc.org',
            'code': '38228-3',
            'display': 'Braden scale panel',
          },
        ],
      },
      'subject': {'reference': patientReference},
      'effectiveDateTime': _fhirDateTime(effectiveDateTime),
      'component': [
        {
          'code': {
            'coding': [
              {
                'system': 'http://loinc.org',
                'code': '38227-5',
                'display': 'Braden scale total score',
              },
            ],
          },
          'valueInteger': result.totalScore,
        },
        for (final entry in loincCodes.entries)
          {
            'code': {
              'coding': [
                {
                  'system': 'http://loinc.org',
                  'code': entry.value.$1,
                  'display': entry.value.$2,
                },
              ],
            },
            'valueInteger': scores[entry.key],
          },
      ],
    };
  }

  FhirJson _woundObservationResource(
    WoundAssessment assessment,
    String patientReference,
    String conditionReference,
    List<String> imageReferences,
  ) => {
    'resourceType': 'Observation',
    'status': 'final',
    'category': [
      {
        'coding': [
          {
            'system':
                'http://terminology.hl7.org/CodeSystem/observation-category',
            'code': 'exam',
            'display': 'Exam',
          },
        ],
      },
    ],
    'code': {
      'coding': [
        {
          'system': 'http://loinc.org',
          'code': '39135-9',
          'display': 'Wound assessment',
        },
      ],
    },
    'subject': {'reference': patientReference},
    'effectiveDateTime': _fhirDateTime(assessment.effectiveDateTime),
    'focus': [
      {'reference': conditionReference},
    ],
    'derivedFrom': [
      for (final reference in imageReferences) {'reference': reference},
    ],
    'component': [
      _quantityComponent('39126-8', 'Wound length', assessment.lengthCm, 'cm'),
      _quantityComponent('39125-0', 'Wound width', assessment.widthCm, 'cm'),
      _quantityComponent('39127-6', 'Wound depth', assessment.depthCm, 'cm'),
      if (assessment.deltaTCelsius case final deltaT?)
        {
          'code': {'text': 'delta_t_celsius'},
          'valueQuantity': _quantity(deltaT, 'Cel', 'Cel'),
        },
    ],
  };

  FhirJson _documentReferenceResource(
    WoundImageAsset image,
    String patientReference,
    String conditionReference, {
    required bool embedBase64ForOfflineDemo,
  }) {
    final modality = switch (image.modality) {
      WoundImageModality.rgb => 'RGB',
      WoundImageModality.thermal => 'THERMAL',
    };
    final attachment = <String, Object?>{
      'contentType': 'image/jpeg',
      'url': image.url,
      'size': image.bytes.length,
      'creation': _fhirDateTime(image.creation),
      'hash': base64Encode(sha1.convert(image.bytes).bytes),
      if (embedBase64ForOfflineDemo) 'data': base64Encode(image.bytes),
    };
    return {
      'resourceType': 'DocumentReference',
      'status': 'current',
      'docStatus': 'final',
      'type': {'text': '$modality wound image'},
      'subject': {'reference': patientReference},
      'date': _fhirDateTime(image.creation),
      'description': '$modality pressure injury image',
      'content': [
        {'attachment': attachment},
      ],
      'context': {
        'related': [
          {'reference': conditionReference},
        ],
      },
    };
  }

  FhirJson _quantityComponent(
    String loincCode,
    String display,
    double value,
    String unit,
  ) => {
    'code': {
      'coding': [
        {'system': 'http://loinc.org', 'code': loincCode, 'display': display},
      ],
    },
    'valueQuantity': _quantity(value, unit, unit),
  };

  FhirJson _quantity(double value, String unit, String code) => {
    'value': value,
    'unit': unit,
    'system': 'http://unitsofmeasure.org',
    'code': code,
  };

  String _fhirDateTime(DateTime value) => value.toUtc().toIso8601String();

  bool _isPositiveFinite(double value) => value.isFinite && value > 0;

  bool _isValidIsoDate(String? value) {
    if (value == null || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
      return false;
    }
    final parsed = DateTime.tryParse(value);
    if (parsed == null) return false;
    final parts = value.split('-');
    return parsed.year == int.parse(parts[0]) &&
        parsed.month == int.parse(parts[1]) &&
        parsed.day == int.parse(parts[2]);
  }

  bool _isAbsoluteUri(String value) {
    final uri = Uri.tryParse(value);
    return uri != null && uri.hasScheme;
  }

  String _urnUuidV4() {
    final bytes = List<int>.generate(16, (_) => Random.secure().nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    final uuid =
        '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
    return 'urn:uuid:$uuid';
  }
}
