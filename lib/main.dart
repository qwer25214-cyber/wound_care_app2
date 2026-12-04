import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:http/http.dart' as http;
import 'package:http/http.dart' show ClientException;
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'data/patient_repository.dart';
import 'data/wound_draft.dart';
import 'data/wound_draft_store.dart';
import 'data/wound_image_disk_cache.dart';
import 'data/wound_upload.dart';
import 'data/wound_upload_repository.dart';
import 'data/wound_upload_service.dart';
import 'firebase_options.dart';
import 'models/braden_scale_result.dart';
import 'models/patient.dart';
import 'models/wound_assessment.dart';
import 'models/wound_image_asset.dart';
import 'services/fhir/fhir.dart';
import 'services/patient_handoff_summary.dart';

export 'data/wound_upload.dart' show patientImageStorageDirectory;
export 'models/braden_scale_result.dart';

Future<String>? _initialAnonymousAuth;

Future<String> _signInAnonymouslyAndGetUid() async {
  final auth = FirebaseAuth.instance;
  final currentUser = auth.currentUser;
  if (currentUser != null) return currentUser.uid;

  final credential = await auth.signInAnonymously();
  final uid = credential.user?.uid;
  if (uid == null || uid.isEmpty) {
    throw StateError('Anonymous sign-in completed without a user UID.');
  }
  return uid;
}

Future<String> _ensureAnonymousUid() async {
  final initialAuth = _initialAnonymousAuth;
  if (initialAuth != null) {
    try {
      final uid = await initialAuth.timeout(const Duration(seconds: 20));
      if (FirebaseAuth.instance.currentUser?.uid == uid) return uid;
    } catch (_) {
      if (identical(_initialAnonymousAuth, initialAuth)) {
        _initialAnonymousAuth = null;
      }
    }
  }
  return _signInAnonymouslyAndGetUid().timeout(const Duration(seconds: 20));
}

bool _isAbortError(Object error) =>
    error.toString().contains('AbortError') ||
    (error is PlatformException && error.code == 'AbortError');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  _initialAnonymousAuth = _signInAnonymouslyAndGetUid();
  try {
    await _initialAnonymousAuth!.timeout(const Duration(seconds: 5));
  } catch (error) {
    debugPrint('Anonymous sign-in failed or timed out during startup: $error');
    _initialAnonymousAuth = null;
  }
  runApp(const WoundCareApp());
}

final WoundDraftStore _defaultWoundDraftStore = createDefaultWoundDraftStore();
final WoundImageDiskCache _defaultWoundImageDiskCache =
    createDefaultWoundImageDiskCache();

class WoundCareApp extends StatelessWidget {
  const WoundCareApp({
    super.key,
    this.patientRepository = const FirestorePatientRepository(),
    this.draftStore,
    this.uploadRepository,
    this.resolveUserUid,
  });

  final PatientRepository patientRepository;
  final WoundDraftStore? draftStore;
  final WoundUploadRepository? uploadRepository;
  final Future<String> Function()? resolveUserUid;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '傷口預警系統',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        // Web 端維持系統字體；手機端使用瘦身後的 NotoSansTC 子集字體，罕見字自動退回系統字體
        fontFamily: kIsWeb ? null : 'NotoSansTC',
        fontFamilyFallback: const [
          'Noto Sans CJK TC',
          'PingFang TC',
          'Microsoft JhengHei',
          'Noto Sans TC',
          'sans-serif',
        ],
        scaffoldBackgroundColor: const Color(0xFF121212),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF1E1E1E),
          foregroundColor: Colors.white,
          elevation: 0,
        ),
        cardColor: const Color(0xFF1E1E1E),
        dialogTheme: const DialogThemeData(backgroundColor: Color(0xFF1E1E1E)),
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.blueAccent,
          brightness: Brightness.dark,
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            textStyle: const TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
      home: PatientListPage(
        repository: patientRepository,
        draftStore: draftStore,
        uploadRepository: uploadRepository,
        resolveUserUid: resolveUserUid,
      ),
    );
  }
}

// =======================================================
// === 1. 硬體感測器介接架構 (Dependency Injection) ===
// =======================================================
abstract class ThermalFrame {
  Uint8List get previewBytes;
  double temperatureAt(Offset normalizedPosition);
}

class WoundCameraCapture {
  final Uint8List rgbBytes;
  final ThermalFrame thermalFrame;
  final DateTime captureTime;

  const WoundCameraCapture({
    required this.rgbBytes,
    required this.thermalFrame,
    required this.captureTime,
  });
}

abstract class WoundCameraService {
  Future<WoundCameraCapture?> capturePair();
}

class MockThermalFrame implements ThermalFrame {
  @override
  final Uint8List previewBytes;

  const MockThermalFrame(this.previewBytes);

  @override
  double temperatureAt(Offset normalizedPosition) {
    final temperature =
        34.0 +
        (1.0 - normalizedPosition.dy) * 5.0 +
        normalizedPosition.dx * 0.5;
    return double.parse(temperature.toStringAsFixed(1));
  }
}

class GalleryWoundCameraService implements WoundCameraService {
  final ImagePicker _picker = ImagePicker();

  @override
  Future<WoundCameraCapture?> capturePair() async {
    final photos = await _picker.pickMultiImage(
      imageQuality: 60,
      maxWidth: 600,
      maxHeight: 600,
      limit: 2,
    );
    if (photos.isEmpty) return null;
    if (photos.length != 2) {
      throw const FormatException(
        'Select exactly two images: RGB first, then Thermal.',
      );
    }

    return WoundCameraCapture(
      rgbBytes: await photos[0].readAsBytes(),
      thermalFrame: MockThermalFrame(await photos[1].readAsBytes()),
      captureTime: DateTime.now(),
    );
  }
}

abstract class TemperatureSensorService {
  Future<FhirTemperatureObservation?> captureTemperature({
    required Patient patient,
    required String bodySite,
    required DateTime captureTime,
  });
}

class MockTemperatureSensor implements TemperatureSensorService {
  @override
  Future<FhirTemperatureObservation?> captureTemperature({
    required Patient patient,
    required String bodySite,
    required DateTime captureTime,
  }) async {
    await Future.delayed(const Duration(milliseconds: 600));
    double randomTemp =
        36.0 + (DateTime.now().millisecondsSinceEpoch % 20) / 10.0;
    return FhirTemperatureObservation(
      subject: patient,
      temperature: double.parse(randomTemp.toStringAsFixed(1)),
      bodySite: bodySite,
      captureTime: captureTime,
    );
  }
}

class SensorServiceLocator {
  static final SensorServiceLocator _instance =
      SensorServiceLocator._internal();
  factory SensorServiceLocator() => _instance;
  SensorServiceLocator._internal();
  final WoundCameraService woundCamera = GalleryWoundCameraService();
  final TemperatureSensorService temperatureSensor = MockTemperatureSensor();
}

final sensorLocator = SensorServiceLocator();

// =======================================================
// === 2. 核心資料模型 (符合國際 HL7 FHIR R4 格式) ===
// =======================================================
// 🌟 核心更新：擴充了 WoundFeatureData 以符合 NPUAP 2019 壓傷指引
class WoundFeatureData {
  String stage = '第一期 (Stage 1) - 完整皮膚/指壓不白';
  String exudateAmount = '無 (None)';
  String tissueType = '完整無破損 (Intact skin)';
  String otherFeatures = '無明顯異常 (None)';
  double lengthCm = 1.0;
  double widthCm = 1.0;
  double depthCm = 0.1;
  String icd10CmCode = '';
  String bodySiteSnomedCode = '';
}

class WoundPhotoRecord {
  final Uint8List rgbBytes;
  final Uint8List thermalBytes;
  final WoundFeatureData features;
  final double woundTemp;
  final double referenceTemp;
  final DateTime captureTime;
  double get deltaT => woundTemp - referenceTemp;
  WoundPhotoRecord({
    required this.rgbBytes,
    required this.thermalBytes,
    required this.features,
    required this.woundTemp,
    required this.referenceTemp,
    required this.captureTime,
  });
}

WoundDraft _draftFromPhotoRecord({
  required String patientDocId,
  required String bodySite,
  required WoundPhotoRecord record,
}) => WoundDraft(
  patientDocId: patientDocId,
  bodySite: bodySite,
  rgbBytes: record.rgbBytes,
  thermalBytes: record.thermalBytes,
  woundTemp: record.woundTemp,
  referenceTemp: record.referenceTemp,
  captureTime: record.captureTime,
  stage: record.features.stage,
  exudateAmount: record.features.exudateAmount,
  tissueType: record.features.tissueType,
  otherFeatures: record.features.otherFeatures,
  lengthCm: record.features.lengthCm,
  widthCm: record.features.widthCm,
  depthCm: record.features.depthCm,
  icd10CmCode: record.features.icd10CmCode,
  bodySiteSnomedCode: record.features.bodySiteSnomedCode,
);

WoundPhotoRecord _photoRecordFromDraft(WoundDraft draft) {
  final features = WoundFeatureData()
    ..stage = draft.stage
    ..exudateAmount = draft.exudateAmount
    ..tissueType = draft.tissueType
    ..otherFeatures = draft.otherFeatures
    ..lengthCm = draft.lengthCm
    ..widthCm = draft.widthCm
    ..depthCm = draft.depthCm
    ..icd10CmCode = draft.icd10CmCode
    ..bodySiteSnomedCode = draft.bodySiteSnomedCode;
  return WoundPhotoRecord(
    rgbBytes: draft.rgbBytes,
    thermalBytes: draft.thermalBytes,
    features: features,
    woundTemp: draft.woundTemp,
    referenceTemp: draft.referenceTemp,
    captureTime: draft.captureTime,
  );
}

WoundUploadRecord _buildWoundUploadRecord({
  required Patient patient,
  required double bradenScore,
  required String bodySite,
  required WoundPhotoRecord record,
}) => WoundUploadRecord(
  bodySite: bodySite,
  rgbBytes: record.rgbBytes,
  thermalBytes: record.thermalBytes,
  buildBundle: ({required String rgbUrl, required String thermalUrl}) {
    final fhirObservation = FhirWoundObservation(
      subject: patient,
      bodySite: bodySite,
      bradenScore: bradenScore,
      features: record.features,
      woundTemp: record.woundTemp,
      referenceTemp: record.referenceTemp,
      captureTime: record.captureTime,
    );
    final rgbMedia = FhirMedia(
      subject: patient,
      url: rgbUrl,
      title: 'RGB Optical Image',
      bodySite: bodySite,
      captureTime: record.captureTime,
    );
    final thermalMedia = FhirMedia(
      subject: patient,
      url: thermalUrl,
      title: 'Thermal Infrared Image',
      bodySite: bodySite,
      captureTime: record.captureTime,
    );
    final tempObservation = FhirTemperatureObservation(
      subject: patient,
      temperature: record.woundTemp,
      bodySite: bodySite,
      captureTime: record.captureTime,
    );
    return {
      "resourceType": "Bundle",
      "type": "collection",
      "timestamp": FieldValue.serverTimestamp(),
      "effectiveDateTime": record.captureTime.toUtc().toIso8601String(),
      "bodySite": {"text": bodySite},
      "entry": [
        {"resource": fhirObservation.toJson()},
        {"resource": tempObservation.toJson()},
        {"resource": rgbMedia.toJson()},
        {"resource": thermalMedia.toJson()},
      ],
    };
  },
);

PressureInjuryStage _pressureInjuryStage(String stage) {
  if (stage.startsWith('第一期')) return PressureInjuryStage.stage1;
  if (stage.startsWith('第二期')) return PressureInjuryStage.stage2;
  if (stage.startsWith('第三期')) return PressureInjuryStage.stage3;
  if (stage.startsWith('第四期')) return PressureInjuryStage.stage4;
  if (stage.startsWith('無法分期')) {
    return PressureInjuryStage.unstageable;
  }
  if (stage.startsWith('深部組織損傷')) {
    return PressureInjuryStage.deepTissuePressureInjury;
  }
  throw ArgumentError('Unsupported pressure injury stage: $stage');
}

class FhirMedia {
  final Patient subject;
  final String? base64Data;
  final String? url;
  final String contentType;
  final String title;
  final String bodySite;
  final DateTime captureTime;
  FhirMedia({
    required this.subject,
    this.base64Data,
    this.url,
    this.contentType = 'image/jpeg',
    required this.title,
    required this.bodySite,
    required this.captureTime,
  });
  Map<String, dynamic> toJson() => {
    "resourceType": "Media",
    "status": "completed",
    "subject": {"reference": "Patient/${subject.id}", "display": subject.name},
    "createdDateTime": captureTime.toUtc().toIso8601String(),
    "bodySite": {"text": bodySite},
    "content": {
      "contentType": contentType,
      if (url != null)
        "url": url
      else if (base64Data != null)
        "data": base64Data,
      "title": title,
    },
  };
}

Future<void> _deleteStoredMediaFromBundle(Map<String, dynamic> bundle) async {
  final entries = bundle['entry'];
  if (entries is! List) return;

  final storageUrls = <String>[];
  for (final entry in entries) {
    if (entry is! Map) continue;
    final resource = entry['resource'];
    if (resource is! Map || resource['resourceType'] != 'Media') continue;
    final content = resource['content'];
    final url = content is Map ? content['url'] : null;
    if (url is String &&
        url.startsWith('https://firebasestorage.googleapis.com/')) {
      storageUrls.add(url);
    }
  }
  if (storageUrls.isEmpty) return;

  await _ensureAnonymousUid();
  for (final url in storageUrls) {
    try {
      await FirebaseStorage.instance.refFromURL(url).delete();
      await _defaultWoundImageDiskCache.remove(url);
    } on FirebaseException catch (error) {
      if (error.code != 'object-not-found') rethrow;
      await _defaultWoundImageDiskCache.remove(url);
    }
  }
}

class FhirTemperatureObservation {
  final Patient subject;
  final double temperature;
  final String bodySite;
  final DateTime captureTime;
  FhirTemperatureObservation({
    required this.subject,
    required this.temperature,
    required this.bodySite,
    required this.captureTime,
  });
  Map<String, dynamic> toJson() => {
    "resourceType": "Observation",
    "status": "final",
    "category": [
      {
        "coding": [
          {
            "system":
                "http://terminology.hl7.org/CodeSystem/observation-category",
            "code": "vital-signs",
            "display": "Vital Signs",
          },
        ],
      },
    ],
    "code": {
      "coding": [
        {
          "system": "http://loinc.org",
          "code": "8310-5",
          "display": "Body temperature",
        },
      ],
    },
    "subject": {"reference": "Patient/${subject.id}", "display": subject.name},
    "effectiveDateTime": captureTime.toUtc().toIso8601String(),
    "bodySite": {"text": bodySite},
    "valueQuantity": {
      "value": temperature,
      "unit": "Cel",
      "system": "http://unitsofmeasure.org",
      "code": "Cel",
    },
  };
}

class FhirWoundObservation {
  final Patient subject;
  final String bodySite;
  final double bradenScore;
  final WoundFeatureData features;
  final double woundTemp;
  final double referenceTemp;
  final DateTime captureTime;
  FhirWoundObservation({
    required this.subject,
    required this.bodySite,
    required this.bradenScore,
    required this.features,
    required this.woundTemp,
    required this.referenceTemp,
    required this.captureTime,
  });
  Map<String, dynamic> toJson() {
    double deltaT = woundTemp - referenceTemp;
    String recordIso = captureTime.toUtc().toIso8601String();

    return {
      "resourceType": "Observation",
      "status": "final",
      "category": [
        {
          "coding": [
            {
              "system":
                  "http://terminology.hl7.org/CodeSystem/observation-category",
              "code": "exam",
              "display": "Exam",
            },
          ],
        },
      ],
      "code": {
        "coding": [
          {
            "system": "http://loinc.org",
            "code": "39126-8",
            "display": "Wound assessment panel",
          },
        ],
        "text": "熱影像傷口評估報告",
      },
      "subject": {
        "reference": "Patient/${subject.id}",
        "display": subject.name,
      },
      "effectiveDateTime": recordIso,
      "bodySite": {"text": bodySite},
      "component": [
        {
          "code": {
            "coding": [
              {
                "system": "http://loinc.org",
                "code": "38228-3",
                "display": "Braden scale total score",
              },
            ],
          },
          "valueQuantity": {
            "value": bradenScore,
            "system": "http://unitsofmeasure.org",
            "code": "{score}",
          },
        },
        // 🌟 將新擴充的臨床欄位寫入 FHIR Component 中
        {
          "code": {"text": "Pressure Ulcer Stage"},
          "valueCodeableConcept": {"text": features.stage},
        },
        {
          "code": {
            "coding": [
              {
                "system": "http://loinc.org",
                "code": "72290-0",
                "display": "Exudate amount",
              },
            ],
          },
          "valueCodeableConcept": {"text": features.exudateAmount},
        },
        {
          "code": {
            "coding": [
              {
                "system": "http://loinc.org",
                "code": "72289-2",
                "display": "Tissue type in wound bed",
              },
            ],
          },
          "valueCodeableConcept": {"text": features.tissueType},
        },
        {
          "code": {"text": "Other Features (Undermining/Epibole/etc)"},
          "valueCodeableConcept": {"text": features.otherFeatures},
        },
        {
          "code": {"text": "Periwound Reference Temperature"},
          "valueQuantity": {
            "value": referenceTemp,
            "unit": "Cel",
            "system": "http://unitsofmeasure.org",
            "code": "Cel",
          },
        },
        {
          "code": {"text": "Temperature Difference (Delta T)"},
          "valueQuantity": {
            "value": double.parse(deltaT.toStringAsFixed(1)),
            "unit": "Cel",
            "system": "http://unitsofmeasure.org",
            "code": "Cel",
          },
        },
      ],
    };
  }
}

// =======================================================
// === 第一頁：病患清單 ===
// =======================================================
Color _bradenRiskColorFor(int score) {
  if (score >= 19) return Colors.green;
  if (score >= 15) return Colors.lightGreen;
  if (score >= 13) return Colors.orange;
  if (score >= 10) return Colors.deepOrange;
  return Colors.red;
}

Color _deltaTColorFor(double deltaT) {
  if (deltaT <= -0.1) return Colors.purpleAccent;
  if (deltaT >= 2.0) return Colors.redAccent;
  if (deltaT >= 1.0) return Colors.amberAccent;
  return Colors.greenAccent;
}

String buildOfflineWoundImageUrl({
  required String patientDocId,
  required WoundImageModality modality,
  required DateTime captureTime,
}) {
  final encodedDocId = Uri.encodeComponent(patientDocId);
  return 'https://offline.local/wounds/$encodedDocId/${modality.name}/${captureTime.microsecondsSinceEpoch}';
}

enum _BradenInputMode { detailed, direct }

class _BradenSubscale {
  final String label;
  final int maxScore;
  final String? definition;

  const _BradenSubscale(this.label, this.maxScore, {this.definition});
}

class BradenScaleAssessmentSheet extends StatefulWidget {
  final BradenScaleResult? initialResult;

  const BradenScaleAssessmentSheet({super.key, this.initialResult});

  @override
  State<BradenScaleAssessmentSheet> createState() =>
      _BradenScaleAssessmentSheetState();
}

class _BradenScaleAssessmentSheetState
    extends State<BradenScaleAssessmentSheet> {
  static const Map<String, _BradenSubscale> _subscales = {
    'sensory': _BradenSubscale(
      'Sensory Perception',
      4,
      definition:
          'Ability to respond meaningfully to pressure-related discomfort.',
    ),
    'moisture': _BradenSubscale('Moisture', 4),
    'activity': _BradenSubscale(
      'Activity',
      4,
      definition:
          'Degree of physical activity, from bedfast to frequent walking.',
    ),
    'mobility': _BradenSubscale(
      'Mobility',
      4,
      definition: 'Ability to change and control body position independently.',
    ),
    'nutrition': _BradenSubscale('Nutrition', 4),
    'friction': _BradenSubscale('Friction and Shear', 3),
  };

  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _directScoreController;
  late _BradenInputMode _mode;
  late Map<String, int?> _scores;
  bool _showDetailedError = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialResult;
    _mode = initial != null && initial.subscaleScores == null
        ? _BradenInputMode.direct
        : _BradenInputMode.detailed;
    _scores = {
      for (final key in _subscales.keys) key: initial?.subscaleScores?[key],
    };
    _directScoreController = TextEditingController(
      text: initial?.totalScore.toString() ?? '',
    );
  }

  @override
  void dispose() {
    _directScoreController.dispose();
    super.dispose();
  }

  int? get _detailedTotal {
    if (_scores.values.any((score) => score == null)) return null;
    return _scores.values.fold<int>(0, (total, score) => total + score!);
  }

  int? get _directTotal {
    final score = int.tryParse(_directScoreController.text);
    if (score == null || score < 6 || score > 23) return null;
    return score;
  }

  int? get _currentTotal =>
      _mode == _BradenInputMode.detailed ? _detailedTotal : _directTotal;

  void _saveAssessment() {
    if (_mode == _BradenInputMode.direct) {
      if (!(_formKey.currentState?.validate() ?? false)) return;
      final score = _directTotal;
      if (score == null) return;
      Navigator.of(context).pop(BradenScaleResult.fromScore(score));
      return;
    }

    final score = _detailedTotal;
    if (score == null) {
      setState(() => _showDetailedError = true);
      return;
    }
    Navigator.of(context).pop(
      BradenScaleResult.fromScore(
        score,
        subscaleScores: {
          for (final entry in _scores.entries) entry.key: entry.value!,
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.9,
        child: Material(
          color: Theme.of(context).colorScheme.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
          child: SafeArea(
            top: false,
            child: Column(
              children: [
                const SizedBox(height: 12),
                Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Braden Scale Assessment',
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close assessment',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SegmentedButton<_BradenInputMode>(
                          segments: const [
                            ButtonSegment(
                              value: _BradenInputMode.detailed,
                              label: Text('Detailed Assessment'),
                              icon: Icon(Icons.fact_check_outlined),
                            ),
                            ButtonSegment(
                              value: _BradenInputMode.direct,
                              label: Text('Direct Score'),
                              icon: Icon(Icons.pin_outlined),
                            ),
                          ],
                          selected: {_mode},
                          onSelectionChanged: (selection) {
                            setState(() {
                              if (selection.first == _BradenInputMode.direct &&
                                  _directScoreController.text.isEmpty &&
                                  _detailedTotal != null) {
                                _directScoreController.text = _detailedTotal
                                    .toString();
                              }
                              _mode = selection.first;
                            });
                          },
                        ),
                        const SizedBox(height: 16),
                        if (_mode == _BradenInputMode.detailed)
                          _buildDetailedAssessment()
                        else
                          _buildDirectAssessment(),
                        const SizedBox(height: 16),
                        _buildRiskSummary(),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                  child: SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: FilledButton.icon(
                      onPressed: _saveAssessment,
                      icon: const Icon(Icons.check),
                      label: const Text('Confirm Assessment'),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDetailedAssessment() {
    return Column(
      children: [
        for (final entry in _subscales.entries)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Card(
              margin: EdgeInsets.zero,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      entry.value.label,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    if (entry.value.definition != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        entry.value.definition!,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    DropdownButtonFormField<int>(
                      key: ValueKey('braden-${entry.key}'),
                      initialValue: _scores[entry.key],
                      decoration: const InputDecoration(
                        labelText: 'Score',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (
                          var score = 1;
                          score <= entry.value.maxScore;
                          score++
                        )
                          DropdownMenuItem(value: score, child: Text('$score')),
                      ],
                      onChanged: (score) {
                        setState(() {
                          _scores[entry.key] = score;
                          _showDetailedError = false;
                        });
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        if (_showDetailedError)
          const Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'Complete all six subscales before saving.',
              style: TextStyle(color: Colors.red),
            ),
          ),
      ],
    );
  }

  Widget _buildDirectAssessment() {
    return Form(
      key: _formKey,
      child: TextFormField(
        controller: _directScoreController,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(2),
        ],
        decoration: const InputDecoration(
          labelText: 'Total score (6–23)',
          helperText: 'Enter a whole number from 6 to 23.',
          border: OutlineInputBorder(),
          prefixIcon: Icon(Icons.numbers),
        ),
        validator: (value) {
          final score = int.tryParse(value ?? '');
          if (score == null || score < 6 || score > 23) {
            return 'Enter a score between 6 and 23.';
          }
          return null;
        },
        onChanged: (_) => setState(() {}),
      ),
    );
  }

  Widget _buildRiskSummary() {
    final score = _currentTotal;
    if (score == null) {
      return const Card(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Text('Complete the assessment to calculate the total score.'),
        ),
      );
    }
    final color = _bradenRiskColorFor(score);
    return Card(
      color: color.withValues(alpha: 0.12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Expanded(
              child: Text(
                'Total Score: $score',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                BradenScaleResult.riskLevelFor(score),
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AddPatientDialog extends StatefulWidget {
  const _AddPatientDialog({required this.repository});

  final PatientRepository repository;

  @override
  State<_AddPatientDialog> createState() => _AddPatientDialogState();
}

class _AddPatientDialogState extends State<_AddPatientDialog> {
  final _bedController = TextEditingController();
  final _nameController = TextEditingController();
  final _idController = TextEditingController();
  String _selectedGender = '男';
  DateTime? _birthDate;
  bool _nameRequiredError = false;
  bool _idRequiredError = false;
  bool _birthDateRequiredError = false;
  BradenScaleResult? _bradenResult;
  bool _bradenRequiredError = false;
  bool _isSaving = false;

  @override
  void dispose() {
    _bedController.dispose();
    _nameController.dispose();
    _idController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSaving) return;
    final name = _nameController.text.trim();
    final id = _idController.text.trim();
    if (name.isEmpty || id.isEmpty) {
      setState(() {
        _nameRequiredError = name.isEmpty;
        _idRequiredError = id.isEmpty;
      });
      return;
    }
    if (_birthDate == null) {
      setState(() => _birthDateRequiredError = true);
      return;
    }
    if (_bradenResult == null) {
      setState(() => _bradenRequiredError = true);
      return;
    }
    setState(() => _isSaving = true);
    try {
      final newPatient = Patient(
        bedNumber: _bedController.text.trim(),
        name: name,
        id: id,
        gender: _selectedGender,
        age: calculateAge(_birthDate!),
        birthDate: _birthDate!.toIso8601String().substring(0, 10),
        bradenScore: _bradenResult!.totalScore.toDouble(),
        bradenSubscaleScores: _bradenResult!.subscaleScores,
      );
      await widget.repository.addPatient(newPatient);
      if (mounted) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.person_add, color: Colors.blueAccent, size: 24),
          SizedBox(width: 8),
          Text('登錄新病患', style: TextStyle(fontSize: 18)),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _bedController,
              decoration: const InputDecoration(labelText: '床號 (如 301-A)'),
            ),
            TextField(
              controller: _nameController,
              decoration: InputDecoration(
                labelText: '病患姓名',
                errorText: _nameRequiredError ? '請輸入病患姓名' : null,
              ),
              onChanged: (_) {
                if (_nameRequiredError) {
                  setState(() => _nameRequiredError = false);
                }
              },
            ),
            TextField(
              controller: _idController,
              decoration: InputDecoration(
                labelText: '病歷號',
                errorText: _idRequiredError ? '請輸入病歷號' : null,
              ),
              onChanged: (_) {
                if (_idRequiredError) {
                  setState(() => _idRequiredError = false);
                }
              },
            ),
            const SizedBox(height: 8),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    final selected = await showDatePicker(
                      context: context,
                      initialDate:
                          _birthDate ??
                          DateTime.now().subtract(
                            const Duration(days: 365 * 30),
                          ),
                      firstDate: DateTime(1900),
                      lastDate: DateTime.now(),
                    );
                    if (selected != null && mounted) {
                      setState(() {
                        _birthDate = selected;
                        _birthDateRequiredError = false;
                      });
                    }
                  },
                  icon: const Icon(Icons.calendar_month),
                  label: Text(
                    _birthDate == null
                        ? '選擇出生日期（FHIR 必填）'
                        : '出生日期：${_birthDate!.toIso8601String().substring(0, 10)}',
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 12, bottom: 8),
                  child: Text(
                    _birthDate == null
                        ? '選擇生日後會自動計算年齡'
                        : '目前年齡：${calculateAge(_birthDate!)} 歲',
                    style: const TextStyle(color: Colors.white70),
                  ),
                ),
                if (_birthDateRequiredError)
                  const Padding(
                    padding: EdgeInsets.only(left: 12, bottom: 8),
                    child: Text(
                      '請選擇出生日期，TW Core Patient 要求此欄位。',
                      style: TextStyle(color: Colors.redAccent),
                    ),
                  ),
              ],
            ),
            Row(
              children: [
                DropdownButton<String>(
                  value: _selectedGender,
                  items: ['男', '女']
                      .map((v) => DropdownMenuItem(value: v, child: Text(v)))
                      .toList(),
                  onChanged: (val) => setState(() => _selectedGender = val!),
                ),
              ],
            ),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Pressure Injury Risk (Braden Scale)',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 10),
                    if (_bradenResult == null)
                      Text(
                        'Not yet assessed',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            'Total Score: ${_bradenResult!.totalScore}',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: _bradenRiskColorFor(
                                _bradenResult!.totalScore,
                              ),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              _bradenResult!.riskLevel,
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: FilledButton.tonalIcon(
                        onPressed: () async {
                          final result =
                              await showModalBottomSheet<BradenScaleResult>(
                                context: context,
                                isScrollControlled: true,
                                useSafeArea: true,
                                builder: (_) => BradenScaleAssessmentSheet(
                                  initialResult: _bradenResult,
                                ),
                              );
                          if (result != null && mounted) {
                            setState(() {
                              _bradenResult = result;
                              _bradenRequiredError = false;
                            });
                          }
                        },
                        icon: Icon(
                          _bradenResult == null ? Icons.add : Icons.edit,
                        ),
                        label: Text(
                          _bradenResult == null
                              ? 'Assess Braden Scale'
                              : 'Edit Assessment',
                        ),
                      ),
                    ),
                    if (_bradenRequiredError) ...[
                      const SizedBox(height: 8),
                      const Text(
                        'Complete the Braden assessment before registering.',
                        style: TextStyle(color: Colors.red),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        ElevatedButton(
          onPressed: _isSaving ? null : _submit,
          child: const Text('確認登錄'),
        ),
      ],
    );
  }
}

class PatientListPage extends StatefulWidget {
  const PatientListPage({
    super.key,
    required this.repository,
    this.draftStore,
    this.uploadRepository,
    this.resolveUserUid,
  });

  final PatientRepository repository;
  final WoundDraftStore? draftStore;
  final WoundUploadRepository? uploadRepository;
  final Future<String> Function()? resolveUserUid;

  @override
  State<PatientListPage> createState() => _PatientListPageState();
}

class _PatientListPageState extends State<PatientListPage>
    with WidgetsBindingObserver {
  late Stream<List<PatientRecord>> _patientsStream;
  String _searchQuery = '';
  List<WoundDraft> _pendingDrafts = const [];
  bool _isRetryingPendingDrafts = false;

  WoundDraftStore get _draftStore =>
      widget.draftStore ?? _defaultWoundDraftStore;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _patientsStream = widget.repository.watchPatients();
    _refreshPendingDrafts();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshPendingDrafts();
    }
  }

  Future<void> _refreshPendingDrafts() async {
    try {
      final drafts = await _draftStore.loadAllDrafts();
      if (mounted) {
        setState(() => _pendingDrafts = drafts);
      }
    } catch (error) {
      debugPrint('讀取待上傳草稿失敗: $error');
    }
  }

  Future<void> _retryAllPendingDrafts(List<PatientRecord> patients) async {
    if (_isRetryingPendingDrafts || _pendingDrafts.isEmpty) return;
    setState(() => _isRetryingPendingDrafts = true);
    final messenger = ScaffoldMessenger.of(context);
    final patientsByDocId = {
      for (final record in patients) record.documentId: record.patient,
    };
    final draftsByPatient = <String, List<WoundDraft>>{};
    for (final draft in _pendingDrafts) {
      draftsByPatient.putIfAbsent(draft.patientDocId, () => []).add(draft);
    }

    var uploadedCount = 0;
    var skippedCount = 0;
    Object? lastError;

    try {
      final uid = await (widget.resolveUserUid ?? _ensureAnonymousUid)();
      final uploadService = WoundUploadService(
        repository:
            widget.uploadRepository ?? const FirebaseWoundUploadRepository(),
      );

      for (final entry in draftsByPatient.entries) {
        final patientDocId = entry.key;
        final patient = patientsByDocId[patientDocId];
        if (patient == null || patient.bradenScore == null) {
          skippedCount += entry.value.length;
          continue;
        }
        final records = entry.value.map((draft) {
          return _buildWoundUploadRecord(
            patient: patient,
            bradenScore: patient.bradenScore!,
            bodySite: draft.bodySite,
            record: _photoRecordFromDraft(draft),
          );
        }).toList();

        try {
          await uploadService.uploadRecords(
            uid: uid,
            patientDocId: patientDocId,
            records: records,
            onRecordUploaded: (bodySite) async {
              uploadedCount++;
              await _draftStore.deleteDraft(
                patientDocId: patientDocId,
                bodySite: bodySite,
              );
            },
          );
        } catch (error) {
          lastError = error;
        }
      }
    } catch (error) {
      lastError = error;
    } finally {
      await _refreshPendingDrafts();
      if (mounted) {
        setState(() => _isRetryingPendingDrafts = false);
      }
    }

    if (!mounted) return;
    if (lastError == null && skippedCount == 0 && uploadedCount > 0) {
      messenger.showSnackBar(
        SnackBar(
          content: Text('🎉 已補傳完成 $uploadedCount 筆離線傷口紀錄！'),
          backgroundColor: Colors.green,
        ),
      );
    } else if (lastError != null) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            uploadedCount > 0
                ? '已補傳 $uploadedCount 筆，其餘失敗：$lastError（尚未上傳的草稿仍保留於本機）'
                : '補傳失敗：$lastError（草稿仍保留於本機，恢復連線後可再試）',
          ),
          backgroundColor: Colors.redAccent,
        ),
      );
    } else if (skippedCount > 0) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            uploadedCount > 0
                ? '已補傳 $uploadedCount 筆；另有 $skippedCount 筆因病患未評估 Braden 或已移除而略過。'
                : '有 $skippedCount 筆草稿對應的病患未完成 Braden 評估或已移除，無法自動補傳。',
          ),
          backgroundColor: Colors.orange,
        ),
      );
    }
  }

  void _showAddPatientDialog() {
    showDialog<void>(
      context: context,
      builder: (context) => _AddPatientDialog(repository: widget.repository),
    );
  }

  void _confirmDeletePatient(String docId, String patientName) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('⚠️ 刪除病患', style: TextStyle(fontSize: 18)),
        content: Text(
          '確定刪除「$patientName」？\n(注意：Firestore 預設不會刪除底下的歷史紀錄)',
          style: const TextStyle(fontSize: 15),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () async {
              Navigator.pop(context);
              await widget.repository.deletePatient(docId);
            },
            child: const Text('刪除', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '傷口預警管理系統',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 20),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(60.0),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: TextField(
              onChanged: (value) => setState(() => _searchQuery = value.trim()),
              style: const TextStyle(color: Colors.white, fontSize: 15),
              decoration: InputDecoration(
                hintText: '🔍 搜尋姓名、床號或病歷號...',
                filled: true,
                fillColor: const Color(0xFF2C2C2C),
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 0,
                  horizontal: 16,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(30),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 800),
            width: double.infinity,
            height: double.infinity,
            child: StreamBuilder<List<PatientRecord>>(
              stream: _patientsStream,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  final error = snapshot.error;
                  debugPrint('載入病患清單失敗: $error');
                  final errorDetail = error is FirebaseException
                      ? '（Firebase 錯誤：${error.code}）'
                      : '';
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            '病患資料讀取失敗，請檢查網路後重試。',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 16,
                              color: Colors.redAccent,
                            ),
                          ),
                          if (errorDetail.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(
                              errorDetail,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 13,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: () {
                              setState(() {
                                _patientsStream = widget.repository
                                    .watchPatients();
                              });
                            },
                            icon: const Icon(Icons.refresh),
                            label: const Text('重新載入'),
                          ),
                        ],
                      ),
                    ),
                  );
                }
                if (!snapshot.hasData || snapshot.data!.isEmpty) {
                  return const Center(
                    child: Text(
                      '目前無病患資料',
                      style: TextStyle(fontSize: 16, color: Colors.grey),
                    ),
                  );
                }
                final allPatients = snapshot.data!;
                final pendingCountByPatient = <String, int>{};
                for (final draft in _pendingDrafts) {
                  pendingCountByPatient[draft.patientDocId] =
                      (pendingCountByPatient[draft.patientDocId] ?? 0) + 1;
                }
                var patientList = List<PatientRecord>.of(allPatients);
                patientList.sort(
                  (a, b) => (a.patient.bradenScore ?? double.infinity)
                      .compareTo(b.patient.bradenScore ?? double.infinity),
                );
                if (_searchQuery.isNotEmpty) {
                  final normalizedQuery = _searchQuery.toLowerCase();
                  patientList = patientList.where((item) {
                    final p = item.patient;
                    return p.name.toLowerCase().contains(normalizedQuery) ||
                        p.bedNumber.toLowerCase().contains(normalizedQuery) ||
                        p.id.toLowerCase().contains(normalizedQuery);
                  }).toList();
                }

                return Column(
                  children: [
                    if (_pendingDrafts.isNotEmpty)
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.amberAccent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: Colors.amberAccent.withValues(alpha: 0.55),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.cloud_off,
                              color: Colors.amberAccent,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                '尚有 ${_pendingDrafts.length} 筆離線草稿待上傳（${pendingCountByPatient.length} 位病患）',
                                style: const TextStyle(
                                  color: Colors.amberAccent,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonalIcon(
                              onPressed: _isRetryingPendingDrafts
                                  ? null
                                  : () => _retryAllPendingDrafts(allPatients),
                              icon: _isRetryingPendingDrafts
                                  ? const SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.cloud_upload, size: 16),
                              label: Text(
                                _isRetryingPendingDrafts ? '補傳中...' : '一鍵補傳',
                              ),
                            ),
                          ],
                        ),
                      ),
                    Expanded(
                      child: ListView.builder(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.only(
                          left: 12,
                          right: 12,
                          top: 8,
                          bottom: 100,
                        ),
                        itemCount: patientList.length,
                        itemBuilder: (context, index) {
                          final record = patientList[index];
                          final docId = record.documentId;
                          final p = record.patient;
                          final bradenScore = p.bradenScore;
                          final pendingCount = pendingCountByPatient[docId] ?? 0;
                          final riskColor = bradenScore == null
                              ? Colors.grey
                              : bradenScore <= 12
                              ? Colors.redAccent
                              : bradenScore <= 14
                              ? Colors.orangeAccent
                              : Colors.greenAccent;

                          return Card(
                            elevation: 3,
                            margin: const EdgeInsets.only(bottom: 10),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                              side: BorderSide(
                                color: bradenScore != null && bradenScore <= 12
                                    ? Colors.redAccent.withValues(alpha: 0.6)
                                    : Colors.transparent,
                                width: 1.5,
                              ),
                            ),
                            child: InkWell(
                              onTap: () async {
                                await Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (context) => PatientHistoryPage(
                                      patient: p,
                                      patientDocId: docId,
                                      draftStore: widget.draftStore,
                                      uploadRepository: widget.uploadRepository,
                                      resolveUserUid: widget.resolveUserUid,
                                    ),
                                  ),
                                );
                                await _refreshPendingDrafts();
                              },
                              borderRadius: BorderRadius.circular(14),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 54,
                                      height: 54,
                                      decoration: BoxDecoration(
                                        color: Colors.blueGrey.withValues(
                                          alpha: 0.25,
                                        ),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          const Icon(
                                            Icons.hotel,
                                            color: Colors.blueAccent,
                                            size: 20,
                                          ),
                                          const SizedBox(height: 2),
                                          FittedBox(
                                            fit: BoxFit.scaleDown,
                                            child: Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 2,
                                                  ),
                                              child: Text(
                                                p.bedNumber,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.blueAccent,
                                                ),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  p.name.isEmpty
                                                      ? '未填姓名'
                                                      : p.name,
                                                  style: const TextStyle(
                                                    fontSize: 17,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                '${p.gender} / ${p.displayAge}歲',
                                                style: const TextStyle(
                                                  color: Colors.grey,
                                                  fontSize: 13,
                                                ),
                                              ),
                                            ],
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            '病歷號: ${p.id}',
                                            style: const TextStyle(
                                              color: Colors.white70,
                                              fontSize: 13,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          Text(
                                            '生日: ${p.birthDate ?? '未登錄'}',
                                            style: const TextStyle(
                                              color: Colors.white60,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.end,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: riskColor.withValues(
                                              alpha: 0.15,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            border: Border.all(
                                              color: riskColor.withValues(
                                                alpha: 0.6,
                                              ),
                                            ),
                                          ),
                                          child: Text(
                                            bradenScore == null
                                                ? 'Braden: 未評估'
                                                : 'Braden: ${bradenScore.toInt()}分',
                                            style: TextStyle(
                                              color: riskColor,
                                              fontWeight: FontWeight.bold,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                        if (pendingCount > 0) ...[
                                          const SizedBox(height: 4),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 3,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.amberAccent
                                                  .withValues(alpha: 0.16),
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              border: Border.all(
                                                color: Colors.amberAccent
                                                    .withValues(alpha: 0.6),
                                              ),
                                            ),
                                            child: Text(
                                              '待上傳: $pendingCount',
                                              style: const TextStyle(
                                                color: Colors.amberAccent,
                                                fontWeight: FontWeight.bold,
                                                fontSize: 11,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    IconButton(
                                      padding: const EdgeInsets.only(left: 8),
                                      constraints: const BoxConstraints(),
                                      icon: const Icon(
                                        Icons.delete_outline,
                                        color: Colors.redAccent,
                                        size: 22,
                                      ),
                                      onPressed: () =>
                                          _confirmDeletePatient(docId, p.name),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _showAddPatientDialog,
        icon: const Icon(Icons.person_add, size: 20),
        label: const Text('新增病患', style: TextStyle(fontSize: 15)),
        backgroundColor: Colors.blueAccent,
        foregroundColor: Colors.white,
      ),
    );
  }
}

// =======================================================
// === 歷史疊加紀錄卡 ===
// =======================================================
class _ImageLoadResult {
  final Uint8List? bytes;
  final String? error;

  const _ImageLoadResult(this.bytes, this.error);
}

typedef StorageImageLoader = Future<Uint8List?> Function(String url);

class DualModalOverlayCard extends StatefulWidget {
  final String docId;
  final Map<String, dynamic> data;
  final VoidCallback onDelete;
  final StorageImageLoader? imageLoader;
  final WoundImageDiskCache? diskCache;
  const DualModalOverlayCard({
    super.key,
    required this.docId,
    required this.data,
    required this.onDelete,
    this.imageLoader,
    this.diskCache,
  });
  @override
  State<DualModalOverlayCard> createState() => _DualModalOverlayCardState();
}

class _DualModalOverlayCardState extends State<DualModalOverlayCard> {
  double _thermalOpacity = 0.5;
  Uint8List? _rgbBytes;
  Uint8List? _thermalBytes;
  String? _rgbLoadError;
  String? _thermalLoadError;
  bool _isParsing = true;
  int _parseRequestId = 0;

  @override
  void initState() {
    super.initState();
    _parseImagesAsync();
  }

  @override
  void didUpdateWidget(covariant DualModalOverlayCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.docId != widget.docId ||
        _extractImageSources(oldWidget.data) !=
            _extractImageSources(widget.data)) {
      _parseImagesAsync();
    }
  }

  (String, String) _extractImageSources(Map<String, dynamic> data) {
    final isBundle = data['resourceType'] == 'Bundle';
    if (isBundle) {
      final rawEntries = data['entry'];
      final entries = rawEntries is List ? rawEntries : const <dynamic>[];
      return (
        _extractMediaFromBundle(entries, 'RGB Optical Image'),
        _extractMediaFromBundle(entries, 'Thermal Infrared Image'),
      );
    }
    final rawComps = data['component'];
    final comps = rawComps is List ? rawComps : const <dynamic>[];
    return (
      _extractValLegacy(comps, 'RGB Optical Image', 'Wound image'),
      _extractValLegacy(comps, 'Thermal Infrared Image', 'Thermal Image'),
    );
  }

  String _extractMediaFromBundle(List<dynamic> entries, String title) {
    for (final e in entries) {
      if (e is! Map) continue;
      final resource = e['resource'];
      if (resource is! Map || resource['resourceType'] != 'Media') continue;
      final content = resource['content'];
      if (content is! Map || content['title'] != title) continue;
      final url = content['url'];
      if (url is String && url.isNotEmpty) return url;
      final data = content['data'];
      if (data is String && data.isNotEmpty) return data;
    }
    return '';
  }

  Future<void> _parseImagesAsync() async {
    final requestId = ++_parseRequestId;
    setState(() => _isParsing = true);
    await Future.delayed(const Duration(milliseconds: 50));
    if (!mounted || requestId != _parseRequestId) return;
    try {
      final (rgbSource, thermalSource) = _extractImageSources(widget.data);
      final imageResults = await Future.wait<_ImageLoadResult>([
        _loadImageBytes(rgbSource),
        _loadImageBytes(thermalSource),
      ]);
      if (!mounted || requestId != _parseRequestId) return;
      final rgbResult = imageResults[0];
      final thermalResult = imageResults[1];
      _rgbBytes = rgbResult.bytes;
      _rgbLoadError = rgbResult.error;
      _thermalBytes = thermalResult.bytes;
      _thermalLoadError = thermalResult.error;
    } catch (e) {
      debugPrint('圖片解析異常: $e');
    } finally {
      if (mounted && requestId == _parseRequestId) {
        setState(() => _isParsing = false);
      }
    }
  }

  Future<_ImageLoadResult> _loadImageBytes(String? source) async {
    if (source == null || source.trim().isEmpty) {
      return const _ImageLoadResult(null, null);
    }

    final value = source.trim();
    try {
      if (value.startsWith('https://') || value.startsWith('http://')) {
        final diskCache =
            widget.diskCache ??
            (widget.imageLoader == null ? _defaultWoundImageDiskCache : null);
        if (diskCache != null) {
          final cachedBytes = await diskCache.get(value);
          if (cachedBytes != null && cachedBytes.isNotEmpty) {
            return _ImageLoadResult(cachedBytes, null);
          }
        }

        final imageLoader = widget.imageLoader;
        if (imageLoader != null) {
          final bytes = await imageLoader(value);
          if (bytes == null || bytes.isEmpty) {
            return const _ImageLoadResult(null, 'Storage 回傳空白圖片');
          }
          if (diskCache != null) {
            unawaited(diskCache.put(value, bytes));
          }
          return _ImageLoadResult(bytes, null);
        }

        await _ensureAnonymousUid();
        Uint8List? bytes;
        try {
          bytes = await FirebaseStorage.instance
              .refFromURL(value)
              .getData(10 * 1024 * 1024);
        } on ClientException {
          final idToken = await FirebaseAuth.instance.currentUser?.getIdToken();
          if (idToken == null || idToken.isEmpty) rethrow;
          final response = await http.get(
            Uri.parse(value),
            headers: {'Authorization': 'Firebase $idToken'},
          );
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw ClientException(
              'Request to $value failed with status ${response.statusCode}.',
              Uri.parse(value),
            );
          }
          bytes = response.bodyBytes;
        }
        if (bytes == null || bytes.isEmpty) {
          return const _ImageLoadResult(null, 'Storage 回傳空白圖片');
        }
        if (diskCache != null) {
          unawaited(diskCache.put(value, bytes));
        }
        return _ImageLoadResult(bytes, null);
      }

      var base64Data = value;
      if (base64Data.startsWith('data:image/')) {
        final separator = base64Data.indexOf(',');
        if (separator < 0) {
          throw const FormatException('Image data URI is missing its payload.');
        }
        base64Data = base64Data.substring(separator + 1);
      }
      base64Data = base64Data
          .replaceAll('\n', '')
          .replaceAll('\r', '')
          .replaceAll(' ', '')
          .replaceAll('-', '+')
          .replaceAll('_', '/');
      final padding = base64Data.length % 4;
      if (padding != 0) base64Data += '=' * (4 - padding);
      return _ImageLoadResult(base64Decode(base64Data), null);
    } catch (error) {
      debugPrint('圖片載入失敗: $error');
      if (error is FirebaseException) {
        return _ImageLoadResult(null, 'Storage 錯誤: ${error.code}');
      }
      if (error is ClientException) {
        return const _ImageLoadResult(
          null,
          '瀏覽器無法讀取 Storage，請確認 bucket CORS 網址設定及網路連線。',
        );
      }
      return _ImageLoadResult(null, '圖片載入失敗 (${error.runtimeType})');
    }
  }

  String _formatDateSafe(Map<String, dynamic> data) {
    if (data['effectiveDateTime'] != null) {
      try {
        DateTime d = DateTime.parse(data['effectiveDateTime']).toLocal();
        return '${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
      } catch (_) {}
    }
    dynamic t = data['timestamp'];
    if (t == null) return '剛剛記錄';
    if (t is Timestamp) {
      DateTime d = t.toDate();
      return '${d.month.toString().padLeft(2, '0')}/${d.day.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    }
    return t.toString();
  }

  String? _firstCodingCode(dynamic code) {
    if (code is! Map) return null;
    final coding = code['coding'];
    if (coding is! List || coding.isEmpty) return null;
    final first = coding.first;
    if (first is! Map) return null;
    final value = first['code'];
    return value is String ? value : null;
  }

  String _extractBundleComponent(
    List<dynamic> entries,
    String code, {
    bool isText = false,
  }) {
    for (final e in entries) {
      if (e is! Map) continue;
      final resource = e['resource'];
      if (resource is! Map ||
          resource['resourceType'] != 'Observation' ||
          _firstCodingCode(resource['code']) != '39126-8') {
        continue;
      }
      final comps = resource['component'];
      if (comps is! List) continue;
      for (final c in comps) {
        if (c is! Map) continue;
        final componentCode = c['code'];
        if (componentCode is! Map) continue;
        final matched = isText
            ? componentCode['text'] == code
            : _firstCodingCode(componentCode) == code;
        if (!matched) continue;
        final concept = c['valueCodeableConcept'];
        if (concept is Map && concept['text'] is String) {
          return concept['text'] as String;
        }
        final quantity = c['valueQuantity'];
        if (quantity is Map && quantity['value'] != null) {
          return quantity['value'].toString();
        }
      }
    }
    return '';
  }

  String _extractVitalSignFromBundle(List<dynamic> entries, String loinc) {
    for (final e in entries) {
      if (e is! Map) continue;
      final resource = e['resource'];
      if (resource is! Map ||
          resource['resourceType'] != 'Observation' ||
          _firstCodingCode(resource['code']) != loinc) {
        continue;
      }
      final quantity = resource['valueQuantity'];
      if (quantity is Map && quantity['value'] != null) {
        return quantity['value'].toString();
      }
    }
    return '';
  }

  String _extractValLegacy(
    List<dynamic> comps,
    String txt, [
    String? loincDisplay,
  ]) {
    try {
      for (var c in comps) {
        if (c is Map && c['code'] != null) {
          bool match = false;
          if (c['code']['text'] == txt) {
            match = true;
          }
          if (loincDisplay != null &&
              c['code']['coding'] != null &&
              c['code']['coding'][0]['display'] == loincDisplay) {
            match = true;
          }

          if (match) {
            if (c['valueCodeableConcept'] != null) {
              return c['valueCodeableConcept']['text'];
            }
            if (c['valueString'] != null) {
              return c['valueString'];
            }
            if (c['valueAttachment'] != null &&
                c['valueAttachment']['data'] != null) {
              return c['valueAttachment']['data'];
            }
            if (c['valueQuantity'] != null &&
                c['valueQuantity']['value'] != null) {
              return c['valueQuantity']['value'].toString();
            }
          }
        }
      }
    } catch (_) {
      return '';
    }
    return '';
  }

  Widget _buildImageProvider(Uint8List? bytes, String? error) {
    if (bytes != null && bytes.isNotEmpty) {
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        width: double.infinity,
        cacheWidth: 900,
        gaplessPlayback: true,
        filterQuality: FilterQuality.low,
        errorBuilder: (context, error, stackTrace) =>
            _buildImageError('圖片資料格式無效'),
      );
    }
    return _buildImageError(error ?? '找不到圖片連結');
  }

  Widget _buildImageError(String message) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image, color: Colors.redAccent, size: 36),
          const SizedBox(height: 6),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    bool isBundle = widget.data['resourceType'] == 'Bundle';
    String stage = '';
    String exudate = '';
    String tissue = '';
    String woundTempStr = '';
    String deltaTStr = '';

    if (isBundle) {
      List<dynamic> entries = widget.data['entry'] ?? [];
      stage = _extractBundleComponent(
        entries,
        'Pressure Ulcer Stage',
        isText: true,
      );
      exudate = _extractBundleComponent(entries, '72290-0');
      tissue = _extractBundleComponent(entries, '72289-2');
      woundTempStr = _extractVitalSignFromBundle(entries, '8310-5');
      deltaTStr = _extractBundleComponent(
        entries,
        'Temperature Difference (Delta T)',
        isText: true,
      );
    } else {
      List<dynamic> comps = widget.data['component'] ?? [];
      stage = _extractValLegacy(comps, 'Pressure Ulcer Stage');
      exudate = _extractValLegacy(
        comps,
        'Exudate Amount (滲液量)',
        'Exudate amount',
      );
      tissue = _extractValLegacy(
        comps,
        'Tissue Type (傷口組織)',
        'Tissue type in wound bed',
      );
      woundTempStr = _extractValLegacy(
        comps,
        'Wound Center Temperature',
        'Body temperature',
      );
      deltaTStr = _extractValLegacy(comps, 'Temperature Difference (Delta T)');
    }

    double? deltaT = double.tryParse(deltaTStr);
    Color deltaColor = Colors.grey;
    String alertText = '溫差評估';
    if (deltaT != null) {
      deltaColor = _deltaTColorFor(deltaT);
      if (deltaT <= -0.1) {
        // 🌟 根據文獻，加入缺血 DTI 預警判斷
        alertText = '❄️ 低溫缺血警示 (ΔT $deltaT°C)';
      } else if (deltaT >= 2.0) {
        alertText = '🔥 顯著發炎 (ΔT +$deltaT°C)';
      } else if (deltaT >= 1.0) {
        alertText = '⚠️ 輕度充血 (ΔT +$deltaT°C)';
      } else {
        alertText = '✅ 正常範圍 (ΔT $deltaT°C)';
      }
    }

    return Card(
      elevation: 4,
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.accessibility_new,
                  color: Colors.blueAccent,
                  size: 20,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    (widget.data['bodySite'] != null)
                        ? widget.data['bodySite']['text'] ?? '未知部位'
                        : '未知部位',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  _formatDateSafe(widget.data),
                  style: const TextStyle(color: Colors.grey, fontSize: 11),
                ),
                IconButton(
                  padding: const EdgeInsets.only(left: 8),
                  constraints: const BoxConstraints(),
                  icon: const Icon(
                    Icons.delete_outline,
                    color: Colors.redAccent,
                    size: 22,
                  ),
                  onPressed: widget.onDelete,
                ),
              ],
            ),
            const Divider(height: 16, color: Colors.white12),

            // 🌟 顯示完整的壓傷分級與特徵
            if (stage.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '📌 分級: $stage',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: Colors.blueAccent,
                  ),
                ),
              ),

            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Wrap(
                alignment: WrapAlignment.start,
                runSpacing: 6,
                spacing: 10,
                children: [
                  Text(
                    '💧 滲液: ${exudate.isEmpty ? '未評估' : exudate}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.amberAccent,
                    ),
                  ),
                  Text(
                    '🔬 組織: ${tissue.isEmpty ? '未評估' : tissue}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.lightGreenAccent,
                    ),
                  ),
                  if (woundTempStr.isNotEmpty)
                    Text(
                      '🌡️ 傷口: $woundTempStr°C',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                      ),
                    ),
                ],
              ),
            ),
            if (deltaT != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 8),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: deltaColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: deltaColor.withValues(alpha: 0.5)),
                ),
                child: Center(
                  child: Text(
                    alertText,
                    style: TextStyle(
                      color: deltaColor,
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                ),
              ),
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: Container(
                color: Colors.black,
                width: double.infinity,
                child: _isParsing
                    ? const AspectRatio(
                        aspectRatio: 4 / 3,
                        child: Center(child: CircularProgressIndicator()),
                      )
                    : AspectRatio(
                        aspectRatio: 4 / 3,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            _buildImageProvider(_rgbBytes, _rgbLoadError),
                            Positioned.fill(
                              child: Opacity(
                                opacity: _thermalOpacity,
                                child: _buildImageProvider(
                                  _thermalBytes,
                                  _thermalLoadError,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                const Text(
                  '光學',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.blueAccent,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Expanded(
                  child: Slider(
                    value: _thermalOpacity,
                    min: 0.0,
                    max: 1.0,
                    activeColor: Colors.deepOrangeAccent,
                    inactiveColor: Colors.blueAccent.withValues(alpha: 0.3),
                    onChanged: (v) => setState(() => _thermalOpacity = v),
                  ),
                ),
                const Text(
                  '透視',
                  style: TextStyle(
                    fontSize: 13,
                    color: Colors.deepOrangeAccent,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// =======================================================
// === 第二頁：歷史紀錄頁 (時間軸 Timeline 版 + 匯出 JSON) ===
// =======================================================
class PatientHistoryPage extends StatefulWidget {
  final Patient patient;
  final String patientDocId;
  final WoundDraftStore? draftStore;
  final WoundUploadRepository? uploadRepository;
  final Future<String> Function()? resolveUserUid;
  const PatientHistoryPage({
    super.key,
    required this.patient,
    required this.patientDocId,
    this.draftStore,
    this.uploadRepository,
    this.resolveUserUid,
  });
  @override
  State<PatientHistoryPage> createState() => _PatientHistoryPageState();
}

class _PatientHistoryPageState extends State<PatientHistoryPage> {
  late Stream<QuerySnapshot> _historyStream;
  String _selectedSite = '全部';

  @override
  void initState() {
    super.initState();
    _historyStream = FirebaseFirestore.instance
        .collection('patients')
        .doc(widget.patientDocId)
        .collection('observations')
        .snapshots();
  }

  Future<void> _exportHistoryJson() async {
    try {
      final querySnapshot = await FirebaseFirestore.instance
          .collection('patients')
          .doc(widget.patientDocId)
          .collection('observations')
          .get();
      if (querySnapshot.docs.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('⚠️ 目前無歷史紀錄可匯出', style: TextStyle(fontSize: 15)),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }
      List<Map<String, dynamic>> exportList = [];

      dynamic sanitize(dynamic item) {
        if (item is Timestamp) return item.toDate().toUtc().toIso8601String();
        if (item is Map) {
          Map<String, dynamic> clean = {};
          item.forEach((key, value) {
            if (key == 'timestamp') return;
            clean[key.toString()] = sanitize(value);
          });
          return clean;
        }
        if (item is List) {
          return item.map((e) => sanitize(e)).toList();
        }
        return item;
      }

      for (var doc in querySnapshot.docs) {
        var data = doc.data();
        if (_selectedSite != '全部') {
          String site = data['bodySite']?['text'] ?? '';
          if (site != _selectedSite) continue;
        }
        exportList.add(sanitize(data));
      }
      if (exportList.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('⚠️ 該部位無紀錄可匯出', style: TextStyle(fontSize: 15)),
              backgroundColor: Colors.orange,
            ),
          );
        }
        return;
      }
      JsonEncoder encoder = const JsonEncoder.withIndent('  ');
      String jsonString = encoder.convert(exportList);
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.data_object, color: Colors.blueAccent),
              SizedBox(width: 8),
              Text('匯出歷史 FHIR JSON'),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 400,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.black,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  jsonString,
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: Colors.greenAccent,
                  ),
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('關閉', style: TextStyle(color: Colors.grey)),
            ),
            ElevatedButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: jsonString));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text(
                        '✅ JSON 已複製到剪貼簿！',
                        style: TextStyle(fontSize: 14),
                      ),
                      backgroundColor: Colors.green,
                    ),
                  );
                  Navigator.pop(context);
                }
              },
              icon: const Icon(Icons.copy, size: 18),
              label: const Text('複製全部'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blueAccent,
              ),
            ),
          ],
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('匯出失敗: $e', style: const TextStyle(fontSize: 14)),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    }
  }

  Future<void> _showHandoffSummary() async {
    try {
      final querySnapshot = await FirebaseFirestore.instance
          .collection('patients')
          .doc(widget.patientDocId)
          .collection('observations')
          .get();
      final records = querySnapshot.docs.map((document) {
        final data = document.data();
        final timestamp = data['timestamp'];
        return <String, dynamic>{
          ...data,
          if (timestamp is Timestamp)
            'timestamp': timestamp.toDate().toIso8601String(),
        };
      }).toList();
      final summary = PatientHandoffSummary.generate(
        patient: widget.patient,
        woundRecords: records,
      );
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('傷口照護交班摘要'),
          content: SizedBox(
            width: double.maxFinite,
            height: 420,
            child: SingleChildScrollView(
              child: SelectableText(
                summary,
                style: const TextStyle(height: 1.5),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('關閉'),
            ),
            FilledButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: summary));
                if (!mounted || !dialogContext.mounted) return;
                Navigator.pop(dialogContext);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('交班摘要已複製到剪貼簿')),
                );
              },
              icon: const Icon(Icons.copy),
              label: const Text('複製摘要'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('產生交班摘要失敗：$error'),
            backgroundColor: Colors.redAccent,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '${widget.patient.name} - 歷程時間軸',
          style: const TextStyle(fontSize: 18),
        ),
        actions: [
          IconButton(
            tooltip: '產生交班摘要',
            onPressed: _showHandoffSummary,
            icon: const Icon(Icons.assignment_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 800),
            width: double.infinity,
            height: double.infinity,
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    vertical: 12,
                    horizontal: 16,
                  ),
                  color: const Color(0xFF1E1E1E),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          _infoItem(Icons.hotel, '床號', widget.patient.bedNumber),
                          _infoItem(Icons.badge, '病歷號', widget.patient.id),
                          _infoItem(
                            Icons.analytics,
                            'Braden',
                            widget.patient.bradenScore == null
                                ? '未評估'
                                : '${widget.patient.bradenScore!.toInt()}分',
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '年齡 ${widget.patient.displayAge} 歲  ·  出生日期 ${widget.patient.birthDate ?? '未登錄'}',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: StreamBuilder<QuerySnapshot>(
                    stream: _historyStream,
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snapshot.hasError) {
                        debugPrint('載入病患歷史紀錄失敗: ${snapshot.error}');
                        return const Center(
                          child: Text(
                            '歷史紀錄讀取失敗，請檢查網路後重試。',
                            style: TextStyle(color: Colors.redAccent),
                          ),
                        );
                      }
                      if (!snapshot.hasData || snapshot.data!.docs.isEmpty) {
                        return const Center(
                          child: Text(
                            '目前無歷史紀錄，請新增',
                            style: TextStyle(color: Colors.grey, fontSize: 16),
                          ),
                        );
                      }

                      var docs = snapshot.data!.docs;

                      DateTime? recordDateTime(Map<String, dynamic> data) {
                        final effective = data['effectiveDateTime'];
                        if (effective is String) {
                          final parsed = DateTime.tryParse(effective);
                          if (parsed != null) return parsed.toLocal();
                        }
                        final timestamp = data['timestamp'];
                        if (timestamp is Timestamp) {
                          return timestamp.toDate().toLocal();
                        }
                        return null;
                      }

                      Set<String> sites = {'全部'};
                      for (var d in docs) {
                        final bodySite = (d.data() as Map)['bodySite'];
                        final s = bodySite is Map && bodySite['text'] is String
                            ? bodySite['text'] as String
                            : '';
                        if (s.isNotEmpty) sites.add(s);
                      }

                      final activeSite = sites.contains(_selectedSite)
                          ? _selectedSite
                          : '全部';

                      var filteredDocs = docs;
                      if (activeSite != '全部') {
                        filteredDocs = docs.where((d) {
                          final bodySite = (d.data() as Map)['bodySite'];
                          final s =
                              bodySite is Map && bodySite['text'] is String
                              ? bodySite['text'] as String
                              : '';
                          return s == activeSite;
                        }).toList();
                      }

                      // 🌟 時間軸日期分組邏輯
                      Map<String, List<DocumentSnapshot>> groupedByDate = {};
                      for (var d in filteredDocs) {
                        final data = d.data() as Map<String, dynamic>;
                        final dt = recordDateTime(data);
                        final dateStr = dt == null
                            ? '未知日期'
                            : '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
                        if (!groupedByDate.containsKey(dateStr)) {
                          groupedByDate[dateStr] = [];
                        }
                        groupedByDate[dateStr]!.add(d);
                      }

                      var sortedDates = groupedByDate.keys.toList()
                        ..sort((a, b) => b.compareTo(a));

                      return Column(
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 6,
                            ),
                            color: const Color(0xFF121212),
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              physics: const AlwaysScrollableScrollPhysics(),
                              child: Row(
                                children: sites.map((site) {
                                  bool isSelected = activeSite == site;
                                  return Padding(
                                    padding: const EdgeInsets.only(right: 8.0),
                                    child: ChoiceChip(
                                      label: Text(
                                        site,
                                        style: TextStyle(
                                          color: isSelected
                                              ? Colors.white
                                              : Colors.grey.shade400,
                                          fontWeight: isSelected
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          fontSize: 13,
                                        ),
                                      ),
                                      selected: isSelected,
                                      selectedColor: Colors.blueAccent,
                                      backgroundColor: const Color(0xFF2C2C2C),
                                      showCheckmark: false,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(16),
                                      ),
                                      onSelected: (bool selected) {
                                        setState(() {
                                          _selectedSite = site;
                                        });
                                      },
                                    ),
                                  );
                                }).toList(),
                              ),
                            ),
                          ),
                          Expanded(
                            child: filteredDocs.isEmpty
                                ? const Center(
                                    child: Text(
                                      '此部位無歷史紀錄',
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 15,
                                      ),
                                    ),
                                  )
                                : ListView.builder(
                                    physics:
                                        const AlwaysScrollableScrollPhysics(),
                                    padding: const EdgeInsets.only(
                                      left: 10,
                                      right: 10,
                                      top: 4,
                                      bottom: 100,
                                    ),
                                    itemCount: sortedDates.length,
                                    itemBuilder: (context, index) {
                                      String dateKey = sortedDates[index];
                                      var dayDocs = groupedByDate[dateKey]!;
                                      dayDocs.sort((a, b) {
                                        final timeA =
                                            recordDateTime(
                                              a.data() as Map<String, dynamic>,
                                            ) ??
                                            DateTime.fromMillisecondsSinceEpoch(
                                              0,
                                            );
                                        final timeB =
                                            recordDateTime(
                                              b.data() as Map<String, dynamic>,
                                            ) ??
                                            DateTime.fromMillisecondsSinceEpoch(
                                              0,
                                            );
                                        return timeB.compareTo(timeA);
                                      });

                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Padding(
                                            padding: const EdgeInsets.only(
                                              top: 20,
                                              bottom: 12,
                                              left: 4,
                                            ),
                                            child: Row(
                                              children: [
                                                Container(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 12,
                                                        vertical: 6,
                                                      ),
                                                  decoration: BoxDecoration(
                                                    color: Colors.blueAccent
                                                        .withValues(
                                                          alpha: 0.15,
                                                        ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          20,
                                                        ),
                                                    border: Border.all(
                                                      color: Colors.blueAccent
                                                          .withValues(
                                                            alpha: 0.5,
                                                          ),
                                                    ),
                                                  ),
                                                  child: Row(
                                                    children: [
                                                      const Icon(
                                                        Icons.calendar_month,
                                                        size: 16,
                                                        color:
                                                            Colors.blueAccent,
                                                      ),
                                                      const SizedBox(width: 6),
                                                      Text(
                                                        dateKey,
                                                        style: const TextStyle(
                                                          fontSize: 15,
                                                          fontWeight:
                                                              FontWeight.bold,
                                                          color:
                                                              Colors.blueAccent,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                const SizedBox(width: 12),
                                                Expanded(
                                                  child: Container(
                                                    height: 1,
                                                    color: Colors.blueAccent
                                                        .withValues(alpha: 0.2),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          ...dayDocs.map(
                                            (doc) => DualModalOverlayCard(
                                              docId: doc.id,
                                              data:
                                                  doc.data()
                                                      as Map<String, dynamic>,
                                              onDelete: () {
                                                showDialog(
                                                  context: context,
                                                  builder: (ctx) => AlertDialog(
                                                    title: const Text(
                                                      '⚠️️ 刪除紀錄',
                                                      style: TextStyle(
                                                        fontSize: 18,
                                                      ),
                                                    ),
                                                    content: const Text(
                                                      '確定刪除紀錄？',
                                                      style: TextStyle(
                                                        fontSize: 15,
                                                      ),
                                                    ),
                                                    actions: [
                                                      TextButton(
                                                        onPressed: () =>
                                                            Navigator.pop(ctx),
                                                        child: const Text('取消'),
                                                      ),
                                                      ElevatedButton(
                                                        style:
                                                            ElevatedButton.styleFrom(
                                                              backgroundColor:
                                                                  Colors
                                                                      .redAccent,
                                                            ),
                                                        onPressed: () async {
                                                          Navigator.pop(ctx);
                                                          final messenger =
                                                              ScaffoldMessenger.of(
                                                                context,
                                                              );
                                                          try {
                                                            await _deleteStoredMediaFromBundle(
                                                              doc.data()
                                                                  as Map<
                                                                    String,
                                                                    dynamic
                                                                  >,
                                                            );
                                                            await FirebaseFirestore
                                                                .instance
                                                                .collection(
                                                                  'patients',
                                                                )
                                                                .doc(
                                                                  widget
                                                                      .patientDocId,
                                                                )
                                                                .collection(
                                                                  'observations',
                                                                )
                                                                .doc(doc.id)
                                                                .delete();
                                                          } catch (error) {
                                                            if (mounted) {
                                                              messenger.showSnackBar(
                                                                SnackBar(
                                                                  content: Text(
                                                                    '刪除紀錄失敗: $error',
                                                                  ),
                                                                  backgroundColor:
                                                                      Colors
                                                                          .redAccent,
                                                                ),
                                                              );
                                                            }
                                                          }
                                                        },
                                                        child: const Text(
                                                          '刪除',
                                                          style: TextStyle(
                                                            color: Colors.white,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                );
                                              },
                                            ),
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      floatingActionButton: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          FloatingActionButton.extended(
            heroTag: 'export_history_json',
            onPressed: _exportHistoryJson,
            icon: const Icon(Icons.data_object, size: 20),
            label: const Text('匯出歷史 JSON', style: TextStyle(fontSize: 15)),
            backgroundColor: Colors.indigoAccent,
            foregroundColor: Colors.white,
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'add_record',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (context) => BodyPartSelectionPage(
                  patient: widget.patient,
                  patientDocId: widget.patientDocId,
                  draftStore: widget.draftStore,
                  uploadRepository: widget.uploadRepository,
                  resolveUserUid: widget.resolveUserUid,
                ),
              ),
            ),
            icon: const Icon(Icons.camera_alt, size: 20),
            label: const Text('新增紀錄', style: TextStyle(fontSize: 15)),
            backgroundColor: Colors.blueAccent,
            foregroundColor: Colors.white,
          ),
        ],
      ),
    );
  }

  Widget _infoItem(IconData icon, String label, String value) => Column(
    children: [
      Icon(icon, color: Colors.grey, size: 20),
      const SizedBox(height: 4),
      Text(label, style: const TextStyle(color: Colors.grey, fontSize: 11)),
      Text(
        value,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.bold,
          fontSize: 14,
        ),
      ),
    ],
  );
}

// =======================================================
// === 拍攝流程：全螢幕引導精靈 ===
// =======================================================
class WoundCaptureWizardPage extends StatefulWidget {
  final Patient patient;
  final String partName;
  final WoundCameraService? cameraService;
  final Future<String> Function()? resolveUserUid;
  const WoundCaptureWizardPage({
    super.key,
    required this.patient,
    required this.partName,
    this.cameraService,
    this.resolveUserUid,
  });
  @override
  State<WoundCaptureWizardPage> createState() => _WoundCaptureWizardPageState();
}

enum ThermalMarkerTarget { wound, reference }

class _WoundCaptureWizardPageState extends State<WoundCaptureWizardPage> {
  int _currentStep = 0;
  WoundCameraService get _cameraService =>
      widget.cameraService ?? sensorLocator.woundCamera;
  final TemperatureSensorService _tempSensorService =
      sensorLocator.temperatureSensor;

  Uint8List? rgbBytes;
  Uint8List? thermalBytes;
  ThermalFrame? _thermalFrame;
  bool _isCapturing = false;
  String _captureStatus = '';

  Offset _woundPoint = const Offset(0.5, 0.5);
  Offset _refPoint = const Offset(0.2, 0.8);
  ThermalMarkerTarget _selectedMarker = ThermalMarkerTarget.wound;
  double _woundTemp = 38.2;
  double _referenceTemp = 35.8;
  DateTime _selectedCaptureTime = DateTime.now();

  final WoundFeatureData featureData = WoundFeatureData();
  late final TextEditingController _lengthController;
  late final TextEditingController _widthController;
  late final TextEditingController _depthController;
  late final TextEditingController _icd10Controller;
  late final TextEditingController _snomedController;
  String? _dimensionError;

  @override
  void initState() {
    super.initState();
    _lengthController = TextEditingController(
      text: featureData.lengthCm.toString(),
    );
    _widthController = TextEditingController(
      text: featureData.widthCm.toString(),
    );
    _depthController = TextEditingController(
      text: featureData.depthCm.toString(),
    );
    _icd10Controller = TextEditingController(text: featureData.icd10CmCode);
    _snomedController = TextEditingController(
      text: featureData.bodySiteSnomedCode,
    );
  }

  @override
  void dispose() {
    _lengthController.dispose();
    _widthController.dispose();
    _depthController.dispose();
    _icd10Controller.dispose();
    _snomedController.dispose();
    super.dispose();
  }

  Future<void> _pickDateTime() async {
    final DateTime? date = await showDatePicker(
      context: context,
      initialDate: _selectedCaptureTime,
      firstDate: DateTime(2020),
      lastDate: DateTime.now(),
    );
    if (date != null && mounted) {
      final TimeOfDay? time = await showTimePicker(
        context: context,
        initialTime: TimeOfDay.fromDateTime(_selectedCaptureTime),
      );
      if (time != null) {
        setState(() {
          _selectedCaptureTime = DateTime(
            date.year,
            date.month,
            date.day,
            time.hour,
            time.minute,
          );
        });
      }
    }
  }

  Future<void> _capturePair() async {
    if (_isCapturing) return;
    setState(() {
      _isCapturing = true;
      _captureStatus = '正在驗證匿名登入...';
    });
    try {
      final uid = await (widget.resolveUserUid ?? _ensureAnonymousUid)()
          .timeout(const Duration(seconds: 20));
      if (uid.isEmpty) {
        throw StateError('Anonymous sign-in returned an empty UID.');
      }
      if (mounted) {
        setState(() => _captureStatus = '請一次選取 RGB 與 Thermal 兩張影像...');
      }
      final capture = await _cameraService.capturePair();
      if (capture == null || !mounted) return;
      setState(() {
        rgbBytes = capture.rgbBytes;
        _thermalFrame = capture.thermalFrame;
        thermalBytes = capture.thermalFrame.previewBytes;
        _selectedCaptureTime = capture.captureTime;
        _woundTemp = capture.thermalFrame.temperatureAt(_woundPoint);
        _referenceTemp = capture.thermalFrame.temperatureAt(_refPoint);
      });
    } catch (error) {
      debugPrint('影像擷取失敗: $error');
      if (mounted) {
        final message = _isAbortError(error)
            ? '圖片選取已取消，請重新選取 RGB 與 Thermal 影像。'
            : error is FormatException
            ? '請一次選取兩張影像：先選 RGB，再選 Thermal。'
            : error is FirebaseAuthException ||
                  error is StateError ||
                  error is TimeoutException
            ? '匿名登入失敗，請確認 Firebase Console 已啟用 Anonymous Auth。'
            : '影像擷取失敗：$error';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (mounted) {
        setState(() {
          _isCapturing = false;
          _captureStatus = '';
        });
      }
    }
  }

  void _placeSelectedMarker(Offset normalizedPosition) {
    final thermalFrame = _thermalFrame;
    if (thermalFrame == null) return;

    final position = Offset(
      normalizedPosition.dx.clamp(0.08, 0.92).toDouble(),
      normalizedPosition.dy.clamp(0.08, 0.92).toDouble(),
    );
    setState(() {
      if (_selectedMarker == ThermalMarkerTarget.wound) {
        _woundPoint = position;
        _woundTemp = thermalFrame.temperatureAt(position);
      } else {
        _refPoint = position;
        _referenceTemp = thermalFrame.temperatureAt(position);
      }
    });
  }

  Widget _buildThermalMarker({
    required Offset position,
    required BoxConstraints constraints,
    required Color color,
    required IconData icon,
  }) {
    const double markerSize = 44.0;
    return Positioned(
      left: position.dx * constraints.maxWidth - markerSize / 2,
      top: position.dy * constraints.maxHeight - markerSize / 2,
      child: IgnorePointer(
        child: SizedBox(
          width: markerSize,
          height: markerSize,
          child: Center(
            child: Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.3),
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.5),
                        blurRadius: 4,
                      ),
                    ],
                  ),
                ),
                Icon(icon, color: color, size: 20),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmLeaveWizard() async {
    final shouldLeave = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('放棄目前拍攝？'),
        content: const Text('目前已有已擷取的影像尚未暫存，離開將會遺失本次拍攝內容。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('留下繼續'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('放棄離開', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (shouldLeave == true && mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasUnsavedCapture = rgbBytes != null || thermalBytes != null;
    return PopScope(
      canPop: !hasUnsavedCapture,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _confirmLeaveWizard();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            '標記部位：${widget.partName}',
            style: const TextStyle(fontSize: 18),
          ),
        ),
        body: SafeArea(
          child: Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 800),
              width: double.infinity,
              height: double.infinity,
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    color: const Color(0xFF1E1E1E),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        _buildStepIcon(0, Icons.camera_alt, '1. 光學'),
                        const Icon(
                          Icons.arrow_forward_ios,
                          color: Colors.grey,
                          size: 12,
                        ),
                        _buildStepIcon(1, Icons.thermostat, '2. 熱像與ΔT'),
                        const Icon(
                          Icons.arrow_forward_ios,
                          color: Colors.grey,
                          size: 12,
                        ),
                        _buildStepIcon(2, Icons.assignment, '3. 評估'),
                      ],
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.all(20.0),
                      child: _buildCurrentStepContent(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepIcon(int stepIndex, IconData icon, String label) {
    bool isActive = _currentStep == stepIndex;
    bool isPast = _currentStep > stepIndex;
    Color color = isActive
        ? Colors.blueAccent
        : (isPast ? Colors.green : Colors.grey);
    return Column(
      children: [
        CircleAvatar(
          backgroundColor: color.withValues(alpha: 0.2),
          radius: 20,
          child: Icon(icon, color: color, size: 20),
        ),
        const SizedBox(height: 4),
        Text(
          label,
          style: TextStyle(
            color: color,
            fontWeight: isActive ? FontWeight.bold : FontWeight.normal,
            fontSize: 12,
          ),
        ),
      ],
    );
  }

  Widget _buildCurrentStepContent() {
    if (_currentStep == 0) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            margin: const EdgeInsets.only(bottom: 20),
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.white12),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '實際拍攝時間 (支援回溯補登)',
                      style: TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${_selectedCaptureTime.year}-${_selectedCaptureTime.month.toString().padLeft(2, '0')}-${_selectedCaptureTime.day.toString().padLeft(2, '0')} ${_selectedCaptureTime.hour.toString().padLeft(2, '0')}:${_selectedCaptureTime.minute.toString().padLeft(2, '0')}',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Colors.blueAccent,
                      ),
                    ),
                  ],
                ),
                TextButton.icon(
                  onPressed: _pickDateTime,
                  icon: const Icon(Icons.edit, size: 16),
                  label: const Text('修改'),
                ),
              ],
            ),
          ),
          const Text(
            '擷取 RGB 與 Thermal 影像',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          const Text(
            '相簿示範模式會依序選取兩張影像；相機服務可用一次擷取回傳同步影像配對。',
            style: TextStyle(color: Colors.grey, fontSize: 13),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          if (rgbBytes != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.memory(
                rgbBytes!,
                width: double.infinity,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.low,
              ),
            ),
          if (rgbBytes == null)
            AspectRatio(
              aspectRatio: 4 / 3,
              child: Container(
                width: double.infinity,
                decoration: BoxDecoration(
                  color: Colors.black12,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.blueAccent, width: 2),
                ),
                child: const Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.camera_alt, size: 50, color: Colors.blueAccent),
                    SizedBox(height: 8),
                    Text(
                      '尚未擷取影像',
                      style: TextStyle(fontSize: 16, color: Colors.blueAccent),
                    ),
                  ],
                ),
              ),
            ),
          if (thermalBytes != null) ...[
            const SizedBox(height: 8),
            const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.thermostat,
                  color: Colors.deepOrangeAccent,
                  size: 18,
                ),
                SizedBox(width: 6),
                Text(
                  'Thermal 影像已就緒',
                  style: TextStyle(color: Colors.deepOrangeAccent),
                ),
              ],
            ),
          ],
          const SizedBox(height: 20),
          const Text(
            '相簿示範：請在同一次選取中依序選 RGB 與 Thermal 兩張影像。',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            height: 56,
            child: ElevatedButton.icon(
              onPressed: _isCapturing ? null : _capturePair,
              icon: _isCapturing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.camera_alt),
              label: Text(_isCapturing ? _captureStatus : '擷取 RGB + Thermal'),
            ),
          ),
          const SizedBox(height: 12),
          if (rgbBytes != null && thermalBytes != null)
            SizedBox(
              width: double.infinity,
              height: 56,
              child: ElevatedButton(
                onPressed: () => setState(() => _currentStep = 1),
                child: const Text('下一步'),
              ),
            ),
        ],
      );
    } else if (_currentStep == 1) {
      double deltaT = _woundTemp - _referenceTemp;
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Text(
            '熱影像採集與 ΔT 溫差測量',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 6),
          const Text(
            '選擇標記，再點擊熱影像放置位置',
            style: TextStyle(
              color: Colors.lightBlueAccent,
              fontSize: 13,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 14),
          SegmentedButton<ThermalMarkerTarget>(
            segments: const [
              ButtonSegment(
                value: ThermalMarkerTarget.wound,
                label: Text('傷口點'),
                icon: Icon(Icons.gps_fixed),
              ),
              ButtonSegment(
                value: ThermalMarkerTarget.reference,
                label: Text('對照點'),
                icon: Icon(Icons.adjust),
              ),
            ],
            selected: {_selectedMarker},
            onSelectionChanged: (selection) =>
                setState(() => _selectedMarker = selection.first),
          ),
          const SizedBox(height: 14),

          if (thermalBytes != null) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: AspectRatio(
                aspectRatio: 4 / 3,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return Stack(
                      children: [
                        Image.memory(
                          thermalBytes!,
                          width: constraints.maxWidth,
                          height: constraints.maxHeight,
                          fit: BoxFit.fill,
                          filterQuality: FilterQuality.low,
                        ),
                        Positioned.fill(
                          child: GestureDetector(
                            key: const ValueKey('thermal-image-canvas'),
                            behavior: HitTestBehavior.opaque,
                            onTapUp: (details) {
                              if (constraints.maxWidth <= 0 ||
                                  constraints.maxHeight <= 0) {
                                return;
                              }
                              _placeSelectedMarker(
                                Offset(
                                  details.localPosition.dx /
                                      constraints.maxWidth,
                                  details.localPosition.dy /
                                      constraints.maxHeight,
                                ),
                              );
                            },
                          ),
                        ),
                        _buildThermalMarker(
                          position: _refPoint,
                          constraints: constraints,
                          color: Colors.blueAccent,
                          icon: Icons.adjust,
                        ),
                        _buildThermalMarker(
                          position: _woundPoint,
                          constraints: constraints,
                          color: Colors.redAccent,
                          icon: Icons.gps_fixed,
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 12),

            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () async {
                  final obs = await _tempSensorService.captureTemperature(
                    patient: widget.patient,
                    bodySite: widget.partName,
                    captureTime: _selectedCaptureTime,
                  );
                  if (obs != null && mounted) {
                    setState(() {
                      _woundTemp = obs.temperature;
                    });
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          '✅ Pixel 溫度感測成功: $_woundTemp°C',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        backgroundColor: Colors.teal,
                      ),
                    );
                  }
                },
                icon: const Icon(Icons.sensors, size: 20),
                label: const Text('使用 Pixel 溫度感測器量測'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.teal.shade700,
                  foregroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: _deltaTColorFor(deltaT)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  Text(
                    '🔴 傷口: $_woundTemp°C',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                  Text(
                    '🔵 對照: $_referenceTemp°C',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                  Text(
                    'ΔT: ${deltaT >= 0 ? "+" : ""}${deltaT.toStringAsFixed(1)}°C',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      color: _deltaTColorFor(deltaT),
                    ),
                  ),
                ],
              ),
            ),
          ],

          if (thermalBytes == null)
            SizedBox(
              width: double.infinity,
              height: 56,
              child: OutlinedButton.icon(
                onPressed: () => setState(() => _currentStep = 0),
                icon: const Icon(Icons.arrow_back),
                label: const Text('返回擷取 RGB + Thermal'),
              ),
            ),
          const SizedBox(height: 28),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => setState(() => _currentStep = 0),
                  child: const Text('上一步'),
                ),
              ),
              if (thermalBytes != null) ...[
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: () => setState(() => _currentStep = 2),
                    child: const Text('下一步'),
                  ),
                ),
              ],
            ],
          ),
        ],
      );
    } else {
      // 🌟 核心更新：完全對應 NPUAP 2019 壓傷分級標準的介面
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '📝 臨床專業特徵評估',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),

          const Text(
            '壓傷分期 (PU Stage)',
            style: TextStyle(fontSize: 14, color: Colors.cyanAccent),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: const Color(0xFF2C2C2C),
              borderRadius: BorderRadius.circular(8),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: featureData.stage,
                isExpanded: true,
                style: const TextStyle(fontSize: 14, color: Colors.white),
                items:
                    [
                          '第一期 (Stage 1) - 完整皮膚/指壓不白',
                          '第二期 (Stage 2) - 部分皮層/粉紅傷口/血清水泡',
                          '第三期 (Stage 3) - 全層缺損/見脂肪與肉芽',
                          '第四期 (Stage 4) - 暴露骨頭/肌肉/筋膜等深層結構',
                          '無法分期 (Unstageable) - 被焦痂/腐肉完全遮蔽',
                          '深部組織損傷 (DTPI) - 紫/栗色變色或血性水泡',
                        ]
                        .map((v) => DropdownMenuItem(value: v, child: Text(v)))
                        .toList(),
                onChanged: (val) => setState(() => featureData.stage = val!),
              ),
            ),
          ),
          const SizedBox(height: 16),

          const Text(
            '傷口尺寸 (cm)',
            style: TextStyle(fontSize: 14, color: Colors.lightGreenAccent),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _lengthController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '長度',
                    suffixText: 'cm',
                    filled: true,
                  ),
                  onChanged: (value) {
                    final parsed = double.tryParse(value.trim());
                    if (parsed != null && parsed.isFinite && parsed > 0) {
                      featureData.lengthCm = parsed;
                    }
                    if (_dimensionError != null) {
                      setState(() => _dimensionError = null);
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _widthController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '寬度',
                    suffixText: 'cm',
                    filled: true,
                  ),
                  onChanged: (value) {
                    final parsed = double.tryParse(value.trim());
                    if (parsed != null && parsed.isFinite && parsed > 0) {
                      featureData.widthCm = parsed;
                    }
                    if (_dimensionError != null) {
                      setState(() => _dimensionError = null);
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _depthController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '深度',
                    suffixText: 'cm',
                    filled: true,
                  ),
                  onChanged: (value) {
                    final parsed = double.tryParse(value.trim());
                    if (parsed != null && parsed.isFinite && parsed > 0) {
                      featureData.depthCm = parsed;
                    }
                    if (_dimensionError != null) {
                      setState(() => _dimensionError = null);
                    }
                  },
                ),
              ),
            ],
          ),
          if (_dimensionError != null) ...[
            const SizedBox(height: 6),
            Text(
              _dimensionError!,
              style: const TextStyle(color: Colors.redAccent, fontSize: 13),
            ),
          ],
          const SizedBox(height: 16),
          const Text(
            '院方確認的臨床代碼',
            style: TextStyle(fontSize: 14, color: Colors.amberAccent),
          ),
          const SizedBox(height: 6),
          TextField(
            controller: _icd10Controller,
            decoration: const InputDecoration(
              labelText: 'ICD-10-CM L89 子碼',
              hintText: '例如：L89.623',
              filled: true,
            ),
            onChanged: (value) =>
                featureData.icd10CmCode = value.trim().toUpperCase(),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _snomedController,
            decoration: const InputDecoration(
              labelText: '部位 SNOMED CT code',
              hintText: '由院方臨床字典提供',
              filled: true,
            ),
            keyboardType: TextInputType.number,
            onChanged: (value) => featureData.bodySiteSnomedCode = value.trim(),
          ),
          const SizedBox(height: 16),

          const Text(
            '主要組織型態 (Tissue Type)',
            style: TextStyle(fontSize: 14, color: Colors.lightGreenAccent),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: const Color(0xFF2C2C2C),
              borderRadius: BorderRadius.circular(8),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: featureData.tissueType,
                isExpanded: true,
                style: const TextStyle(fontSize: 14, color: Colors.white),
                items:
                    [
                          '完整無破損 (Intact skin)',
                          '紅/粉紅具活性組織 (無腐肉)',
                          '黃色脂肪層 (Adipose visible)',
                          '紅色肉芽組織 (Granulation)',
                          '深層結構 (骨頭/肌肉/肌腱/筋膜)',
                          '黃/褐/灰/綠色腐肉 (Slough)',
                          '黑/褐/棕色乾燥焦痂 (Eschar)',
                          '深紫/栗色變色 (Purple/Maroon)',
                          '血清性水泡 (Serum-filled blister)',
                          '血性水泡 (Blood-filled blister)',
                        ]
                        .map((v) => DropdownMenuItem(value: v, child: Text(v)))
                        .toList(),
                onChanged: (val) =>
                    setState(() => featureData.tissueType = val!),
              ),
            ),
          ),
          const SizedBox(height: 16),

          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '滲液量 (Exudate)',
                      style: TextStyle(fontSize: 14, color: Colors.amberAccent),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF2C2C2C),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: featureData.exudateAmount,
                          isExpanded: true,
                          style: const TextStyle(
                            fontSize: 14,
                            color: Colors.white,
                          ),
                          items:
                              [
                                    '無 (None)',
                                    '少量 (Scant)',
                                    '中量 (Moderate)',
                                    '大量 (Heavy)',
                                  ]
                                  .map(
                                    (v) => DropdownMenuItem(
                                      value: v,
                                      child: Text(v),
                                    ),
                                  )
                                  .toList(),
                          onChanged: (val) =>
                              setState(() => featureData.exudateAmount = val!),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '特殊邊緣與觸感',
                      style: TextStyle(
                        fontSize: 14,
                        color: Colors.orangeAccent,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF2C2C2C),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          value: featureData.otherFeatures,
                          isExpanded: true,
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.white,
                          ), // 字體稍微縮小以防破版
                          items:
                              [
                                    '無明顯異常 (None)',
                                    '邊緣內捲 (Epibole)',
                                    '潛行與隧道 (Undermining)',
                                    '觸感軟爛/異常 (Mushy/Boggy)',
                                    '穩定乾燥焦痂 (不可清創)',
                                  ]
                                  .map(
                                    (v) => DropdownMenuItem(
                                      value: v,
                                      child: Text(
                                        v,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                          onChanged: (val) =>
                              setState(() => featureData.otherFeatures = val!),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),

          const SizedBox(height: 32),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => setState(() => _currentStep = 1),
                  child: const Text('上一步'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: ElevatedButton.icon(
                  onPressed: () {
                    final length = double.tryParse(
                      _lengthController.text.trim(),
                    );
                    final width = double.tryParse(_widthController.text.trim());
                    final depth = double.tryParse(_depthController.text.trim());
                    if (length == null ||
                        !length.isFinite ||
                        length <= 0 ||
                        width == null ||
                        !width.isFinite ||
                        width <= 0 ||
                        depth == null ||
                        !depth.isFinite ||
                        depth <= 0) {
                      setState(
                        () => _dimensionError = '請輸入大於 0 的有效傷口長度、寬度與深度數值。',
                      );
                      return;
                    }
                    featureData
                      ..lengthCm = length
                      ..widthCm = width
                      ..depthCm = depth
                      ..icd10CmCode = _icd10Controller.text.trim().toUpperCase()
                      ..bodySiteSnomedCode = _snomedController.text.trim();
                    final record = WoundPhotoRecord(
                      rgbBytes: rgbBytes!,
                      thermalBytes: thermalBytes!,
                      features: featureData,
                      woundTemp: _woundTemp,
                      referenceTemp: _referenceTemp,
                      captureTime: _selectedCaptureTime,
                    );
                    Navigator.pop(context, record);
                  },
                  icon: const Icon(Icons.check, size: 18),
                  label: const Text('完成並暫存'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.green,
                  ),
                ),
              ),
            ],
          ),
        ],
      );
    }
  }
}

// =======================================================
// === 第三頁：部位選擇與上傳 ===
// =======================================================
class BodyPartSelectionPage extends StatefulWidget {
  final Patient patient;
  final String patientDocId;
  final WoundDraftStore? draftStore;
  final WoundUploadRepository? uploadRepository;
  final Future<String> Function()? resolveUserUid;
  final Stream<Set<String>>? existingWoundsStream;
  final WoundCameraService? cameraService;
  const BodyPartSelectionPage({
    super.key,
    required this.patient,
    required this.patientDocId,
    this.draftStore,
    this.uploadRepository,
    this.resolveUserUid,
    this.existingWoundsStream,
    this.cameraService,
  });
  @override
  State<BodyPartSelectionPage> createState() => _BodyPartSelectionPageState();
}

class _BodyPartSelectionPageState extends State<BodyPartSelectionPage> {
  bool isBackView = true;
  final Map<String, WoundPhotoRecord> _capturedWounds = {};
  late Stream<Set<String>> _existingWoundsStream;

  WoundDraftStore get _draftStore =>
      widget.draftStore ?? _defaultWoundDraftStore;

  @override
  void initState() {
    super.initState();
    _existingWoundsStream =
        widget.existingWoundsStream ??
        FirebaseFirestore.instance
            .collection('patients')
            .doc(widget.patientDocId)
            .collection('observations')
            .snapshots()
            .map((snapshot) {
              final existing = <String>{};
              for (final doc in snapshot.docs) {
                final data = doc.data();
                final bodySite = data['bodySite'];
                if (bodySite is Map && bodySite['text'] is String) {
                  existing.add(bodySite['text'] as String);
                }
              }
              return existing;
            });
    _restoreSavedDrafts();
  }

  Future<void> _restoreSavedDrafts() async {
    try {
      final drafts = await _draftStore.loadDraftsForPatient(
        widget.patientDocId,
      );
      if (drafts.isEmpty || !mounted) return;
      setState(() {
        for (final draft in drafts) {
          _capturedWounds[draft.bodySite] = _photoRecordFromDraft(draft);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已自動復原 ${drafts.length} 筆未上傳傷口草稿，有訊號時可直接上傳。'),
          backgroundColor: Colors.blueGrey.shade700,
        ),
      );
    } catch (error) {
      debugPrint('復原本機傷口草稿失敗: $error');
    }
  }

  Future<void> _saveCapturedDraft(String bodySite, WoundPhotoRecord record) async {
    setState(() {
      _capturedWounds[bodySite] = record;
    });
    try {
      await _draftStore.saveDraft(
        _draftFromPhotoRecord(
          patientDocId: widget.patientDocId,
          bodySite: bodySite,
          record: record,
        ),
      );
    } catch (error) {
      debugPrint('保存本機傷口草稿失敗: $error');
    }
  }

  Future<void> _removeCapturedDraft(String bodySite) async {
    setState(() {
      _capturedWounds.remove(bodySite);
    });
    try {
      await _draftStore.deleteDraft(
        patientDocId: widget.patientDocId,
        bodySite: bodySite,
      );
    } catch (error) {
      debugPrint('移除本機傷口草稿失敗: $error');
    }
  }

  Future<void> _captureForSite(String name) async {
    final messenger = ScaffoldMessenger.of(context);
    final WoundPhotoRecord? result = await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => WoundCaptureWizardPage(
          patient: widget.patient,
          partName: name,
          cameraService: widget.cameraService,
          resolveUserUid: widget.resolveUserUid,
        ),
      ),
    );
    if (result != null && mounted) {
      await _saveCapturedDraft(name, result);
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            _draftStore.persistsToDisk
                ? '✅ 評估已暫存並備份於本機，請繼續標記或點擊上傳'
                : '✅ 評估已暫存，請繼續標記或點擊上傳',
            style: const TextStyle(fontSize: 14),
          ),
          backgroundColor: Colors.green,
        ),
      );
    }
  }

  Future<void> _showCapturedDraftActions(String name) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              title: Text(
                name,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: const Text('此部位已暫存，您可以選擇重新拍攝或移除草稿。'),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.camera_alt, color: Colors.blueAccent),
              title: const Text('重新拍攝此部位'),
              onTap: () => Navigator.pop(sheetContext, 'retake'),
            ),
            ListTile(
              leading: const Icon(
                Icons.delete_outline,
                color: Colors.redAccent,
              ),
              title: const Text('移除此暫存草稿'),
              onTap: () => Navigator.pop(sheetContext, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'retake') {
      await _captureForSite(name);
    } else if (action == 'delete') {
      await _removeCapturedDraft(name);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已移除「$name」的暫存草稿')),
      );
    }
  }

  Future<void> _confirmLeaveWithDrafts() async {
    final count = _capturedWounds.length;
    final persistedNote = _draftStore.persistsToDisk
        ? '這些草稿已自動保存在本機，下次進入此病患頁面或從主頁「一鍵補傳」仍可繼續上傳。'
        : '網頁版關閉分頁後未上傳的暫存資料將會遺失，建議先上傳再離開。';
    final shouldLeave = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('尚有未上傳的傷口草稿'),
        content: Text('目前仍有 $count 個部位尚未上傳。\n$persistedNote'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('留在此頁'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('暫時離開'),
          ),
        ],
      ),
    );
    if (shouldLeave == true && mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _exportFHIRJson() async {
    List<Map<String, dynamic>> exportList = [];
    String dialogTitle = '';
    if (_capturedWounds.isEmpty) {
      try {
        final querySnapshot = await FirebaseFirestore.instance
            .collection('patients')
            .doc(widget.patientDocId)
            .collection('observations')
            .get();
        if (querySnapshot.docs.isEmpty) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  '⚠️ 目前無暫存影像，且資料庫無歷史紀錄',
                  style: TextStyle(fontSize: 15),
                ),
                backgroundColor: Colors.orange,
              ),
            );
          }
          return;
        }
        dynamic sanitize(dynamic item) {
          if (item is Timestamp) return item.toDate().toUtc().toIso8601String();
          if (item is Map) {
            Map<String, dynamic> clean = {};
            item.forEach((key, value) {
              if (key == 'timestamp') return;
              clean[key.toString()] = sanitize(value);
            });
            return clean;
          }
          if (item is List) return item.map((e) => sanitize(e)).toList();
          return item;
        }

        for (var doc in querySnapshot.docs) {
          exportList.add(sanitize(doc.data()));
        }
        dialogTitle = '匯出 FHIR JSON (全部歷史紀錄)';
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('歷史紀錄讀取失敗: $e'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }
    } else {
      final bradenScore = widget.patient.bradenScore;
      if (bradenScore == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('請先完成 Braden 評估，再匯出本次觀察紀錄。')),
        );
        return;
      }
      final subscaleScores = widget.patient.bradenSubscaleScores;
      if (subscaleScores == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('FHIR Braden Panel 需要完整六項子分數；請重新進行詳細 Braden 評估。'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }

      final builder = FhirBundleBuilder(
        patientIdentifierSystem: 'https://hospital.example/identifiers/mrn',
        researchIdentifierSystem:
            'https://research.example/identifiers/subject',
      );
      final patientRecord = PatientRecord(
        documentId: widget.patientDocId,
        patient: widget.patient,
      );

      try {
        final bradenResult = BradenScaleResult.fromScore(
          bradenScore.toInt(),
          subscaleScores: subscaleScores,
        );
        for (var entry in _capturedWounds.entries) {
          final partName = entry.key;
          final record = entry.value;
          final features = record.features;

          if (features.icd10CmCode.isEmpty ||
              !RegExp(r'^L89\.[A-Z0-9]{2,3}$').hasMatch(features.icd10CmCode)) {
            throw ArgumentError('$partName 缺少院方確認的 ICD-10-CM L89 子碼。');
          }
          if (features.bodySiteSnomedCode.isEmpty) {
            throw ArgumentError('$partName 缺少院方臨床字典提供的部位 SNOMED CT code。');
          }

          final assessment = WoundAssessment(
            bodySite: BodySiteCoding(
              system: 'http://snomed.info/sct',
              code: features.bodySiteSnomedCode,
              display: partName,
            ),
            icd10CmCode: features.icd10CmCode,
            stage: _pressureInjuryStage(features.stage),
            lengthCm: features.lengthCm,
            widthCm: features.widthCm,
            depthCm: features.depthCm,
            deltaTCelsius: record.deltaT,
            effectiveDateTime: record.captureTime,
          );
          final imageAssets = <WoundImageAsset>[
            WoundImageAsset(
              modality: WoundImageModality.rgb,
              bytes: record.rgbBytes,
              url: buildOfflineWoundImageUrl(
                patientDocId: widget.patientDocId,
                modality: WoundImageModality.rgb,
                captureTime: record.captureTime,
              ),
              creation: record.captureTime,
            ),
            WoundImageAsset(
              modality: WoundImageModality.thermal,
              bytes: record.thermalBytes,
              url: buildOfflineWoundImageUrl(
                patientDocId: widget.patientDocId,
                modality: WoundImageModality.thermal,
                captureTime: record.captureTime,
              ),
              creation: record.captureTime,
            ),
          ];

          exportList.add(
            builder.buildTransactionBundle(
              patientRecord: patientRecord,
              bradenScaleResult: bradenResult,
              woundAssessment: assessment,
              woundImageAssets: imageAssets,
              embedBase64ForOfflineDemo: true,
            ),
          );
        }
      } catch (error) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('FHIR 匯出失敗：$error'),
              backgroundColor: Colors.redAccent,
            ),
          );
        }
        return;
      }
      dialogTitle = '匯出 FHIR JSON (本次暫存紀錄)';
    }
    JsonEncoder encoder = const JsonEncoder.withIndent('  ');
    String jsonString = encoder.convert(exportList);

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.data_object, color: Colors.blueAccent),
            const SizedBox(width: 8),
            Text(dialogTitle, style: const TextStyle(fontSize: 16)),
          ],
        ),
        content: SizedBox(
          width: double.maxFinite,
          height: 400,
          child: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(8),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                jsonString,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: Colors.greenAccent,
                ),
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('關閉', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: jsonString));
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      '✅ JSON 已複製到剪貼簿！可直接貼上存檔',
                      style: TextStyle(fontSize: 14),
                    ),
                    backgroundColor: Colors.green,
                  ),
                );
                Navigator.pop(context);
              }
            },
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('複製全部'),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.blueAccent),
          ),
        ],
      ),
    );
  }

  Future<void> _uploadAllToHospitalSystem() async {
    if (_capturedWounds.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('⚠️ 尚未拍攝任何部位影像', style: TextStyle(fontSize: 15)),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }
    final bradenScore = widget.patient.bradenScore;
    if (bradenScore == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('請先完成 Braden 評估，再上傳傷口觀察紀錄。')),
      );
      return;
    }
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => const Center(child: CircularProgressIndicator()),
    );
    final completedSites = <String>[];
    try {
      final uid = await (widget.resolveUserUid ?? _ensureAnonymousUid)();
      final records = _capturedWounds.entries.map((entry) {
        return _buildWoundUploadRecord(
          patient: widget.patient,
          bradenScore: bradenScore,
          bodySite: entry.key,
          record: entry.value,
        );
      }).toList();
      await WoundUploadService(
        repository:
            widget.uploadRepository ?? const FirebaseWoundUploadRepository(),
      ).uploadRecords(
        uid: uid,
        patientDocId: widget.patientDocId,
        records: records,
        onRecordUploaded: (bodySite) async {
          completedSites.add(bodySite);
          await _draftStore.deleteDraft(
            patientDocId: widget.patientDocId,
            bodySite: bodySite,
          );
          if (mounted) {
            setState(() => _capturedWounds.remove(bodySite));
          }
        },
      );
      if (!mounted) return;
      Navigator.pop(context);
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('🎉 FHIR 病歷上傳成功！', style: TextStyle(fontSize: 15)),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      Navigator.pop(context);
      final errorMessage = e is FirebaseAuthException
          ? '匿名登入失敗，請確認 Firebase Console 已啟用 Anonymous Auth。'
          : _isAbortError(e)
          ? '瀏覽器已中止上傳，請保持頁面開啟後重試。'
          : e is FirebaseException && e.code == 'quota-exceeded'
          ? 'Firebase Storage 容量配額已滿。請清理舊檔或升級 Firebase 方案後重試。'
          : '上傳失敗: $e';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            completedSites.isEmpty
                ? errorMessage
                : '$errorMessage（已完成：${completedSites.join('、')}；重試只會上傳未完成部位。）',
          ),
          backgroundColor: Colors.redAccent,
        ),
      );
    }
  }

  Widget _locationLegend(Color color, String label) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 12,
        height: 12,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 6),
      Text(label, style: const TextStyle(color: Colors.white70, fontSize: 12)),
    ],
  );

  List<Widget> _buildBackDots(BuildContext context, Set<String> existing) => [
    _point(context, 0.73, 0.12, '後腦勺 (Back of Head)', existing),
    _point(context, 0.58, 0.23, '左側肩胛骨 (L Shoulder Blade)', existing),
    _point(context, 0.88, 0.23, '右側肩胛骨 (R Shoulder Blade)', existing),
    _point(context, 0.46, 0.38, '左側肘部 (L Elbow)', existing),
    _point(context, 0.98, 0.38, '右側肘部 (R Elbow)', existing),
    _point(context, 0.73, 0.40, '脊椎 (Spine)', existing),
    _point(context, 0.73, 0.50, '薦骨/尾椎 (Sacrum)', existing),
    _point(context, 0.65, 0.55, '左側坐骨脊 (L Ischial Tuberosity)', existing),
    _point(context, 0.81, 0.55, '右側坐骨脊 (R Ischial Tuberosity)', existing),
    _point(context, 0.68, 0.89, '左側足跟 (L Heel)', existing),
    _point(context, 0.78, 0.89, '右側足跟 (R Heel)', existing),
  ];

  List<Widget> _buildFrontDots(BuildContext context, Set<String> existing) => [
    _point(context, 0.30, 0.16, '右側耳部 (R Ear)', existing),
    _point(context, 0.47, 0.16, '左側耳部 (L Ear)', existing),
    _point(context, 0.19, 0.25, '右側肩部 (R Shoulder)', existing),
    _point(context, 0.57, 0.25, '左側肩部 (L Shoulder)', existing),
    _point(context, 0.38, 0.34, '胸廓中央 (Chest)', existing),
    _point(context, 0.26, 0.44, '右側髖部 (R Hip)', existing),
    _point(context, 0.50, 0.44, '左側髖部 (L Hip)', existing),
    _point(context, 0.32, 0.66, '右側膝蓋 (R Knee)', existing),
    _point(context, 0.45, 0.66, '左側膝蓋 (L Knee)', existing),
    _point(context, 0.33, 0.87, '右側足趾 (R Toes)', existing),
    _point(context, 0.45, 0.87, '左側足趾 (L Toes)', existing),
  ];

  Widget _point(
    BuildContext context,
    double xPercent,
    double yPercent,
    String name,
    Set<String> existing,
  ) {
    bool isJustCaptured = _capturedWounds.containsKey(name);
    bool isHistoricallyRecorded = existing.contains(name);
    Color dotColor;
    IconData dotIcon;

    if (isJustCaptured) {
      dotColor = Colors.greenAccent.withValues(alpha: 0.9);
      dotIcon = Icons.check;
    } else if (isHistoricallyRecorded) {
      dotColor = Colors.amberAccent.withValues(alpha: 0.9);
      dotIcon = Icons.history;
    } else {
      dotColor = Colors.redAccent.withValues(alpha: 0.85);
      dotIcon = Icons.add;
    }

    final statusLabel = isJustCaptured
        ? '本次已暫存'
        : isHistoricallyRecorded
        ? '有歷史紀錄'
        : '尚未拍攝';
    return Align(
      alignment: Alignment((xPercent * 2) - 1, (yPercent * 2) - 1),
      child: Tooltip(
        message: '$name · $statusLabel',
        child: Semantics(
          button: true,
          label: '$name，$statusLabel',
          child: GestureDetector(
            onTap: () async {
              if (isJustCaptured) {
                await _showCapturedDraftActions(name);
              } else {
                await _captureForSite(name);
              }
            },
            child: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2),
                boxShadow: const [
                  BoxShadow(color: Colors.black45, blurRadius: 4),
                ],
              ),
              child: Icon(dotIcon, size: 20, color: Colors.white),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _capturedWounds.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _confirmLeaveWithDrafts();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            '${widget.patient.name} - 部位選擇',
            style: const TextStyle(fontSize: 18),
          ),
        ),
        body: SafeArea(
          child: StreamBuilder<Set<String>>(
            stream: _existingWoundsStream,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                debugPrint('載入傷口部位紀錄失敗: ${snapshot.error}');
                return const Center(
                  child: Text(
                    '傷口紀錄讀取失敗，請檢查網路後重新開啟頁面。',
                    style: TextStyle(color: Colors.redAccent),
                  ),
                );
              }
              final existingWounds = snapshot.data ?? const <String>{};

              return SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                physics: const AlwaysScrollableScrollPhysics(),
                child: Column(
                  children: [
                    Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${widget.patient.name} · 床號 ${widget.patient.bedNumber.isEmpty ? '未登錄' : widget.patient.bedNumber}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '選擇身體標記點開始拍攝；目前有 ${_capturedWounds.length} 個部位已暫存，${existingWounds.length} 個部位有歷史紀錄。',
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment(
                          value: true,
                          icon: Icon(Icons.accessibility_new),
                          label: Text('背面'),
                        ),
                        ButtonSegment(
                          value: false,
                          icon: Icon(Icons.accessibility),
                          label: Text('正面'),
                        ),
                      ],
                      selected: {isBackView},
                      onSelectionChanged: (selection) {
                        setState(() => isBackView = selection.first);
                      },
                      expandedInsets: EdgeInsets.zero,
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 14,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        _locationLegend(Colors.redAccent, '尚未拍攝'),
                        _locationLegend(Colors.amberAccent, '有歷史紀錄'),
                        _locationLegend(Colors.greenAccent, '本次已暫存'),
                      ],
                    ),
                    if (_capturedWounds.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        height: 40,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: [
                            for (final site in _capturedWounds.keys)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: Chip(
                                  avatar: const Icon(
                                    Icons.check_circle,
                                    color: Colors.greenAccent,
                                    size: 18,
                                  ),
                                  label: Text(site),
                                  onDeleted: () => _removeCapturedDraft(site),
                                  deleteButtonTooltipMessage: '移除此暫存草稿',
                                  visualDensity: VisualDensity.compact,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],

                  LayoutBuilder(
                    builder: (context, constraints) {
                        final containerWidth = constraints.maxWidth
                            .clamp(220.0, 380.0)
                            .toDouble();
                      double containerHeight = containerWidth * (600 / 350);

                      return Center(
                        child: Container(
                          width: containerWidth,
                          height: containerHeight,
                          decoration: BoxDecoration(
                            color: const Color(0xFF1E1E1E),
                            border: Border.all(color: Colors.grey.shade800),
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Stack(
                            alignment: Alignment.center,
                            clipBehavior: Clip.none,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(16),
                                child: Image.asset(
                                  isBackView
                                      ? 'assets/images/body_back.png.jpg'
                                      : 'assets/images/body_front.png.jpg',
                                  width: containerWidth,
                                  height: containerHeight,
                                  fit: BoxFit.contain,
                                  errorBuilder: (c, e, s) =>
                                      const Center(child: Text("找不到圖片")),
                                ),
                              ),
                              if (isBackView)
                                ..._buildBackDots(context, existingWounds),
                              if (!isBackView)
                                ..._buildFrontDots(context, existingWounds),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            );
          },
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: const BoxDecoration(
            color: Color(0xFF1E1E1E),
            border: Border(top: BorderSide(color: Colors.white12)),
          ),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _exportFHIRJson,
                  icon: const Icon(Icons.data_object),
                  label: const Text('匯出 JSON'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _uploadAllToHospitalSystem,
                  icon: const Icon(Icons.cloud_upload),
                  label: const Text('上傳紀錄'),
                ),
              ),
            ],
          ),
        ),
      ),
      ),
    );
  }
}
