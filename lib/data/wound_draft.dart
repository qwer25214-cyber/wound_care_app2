import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class WoundDraft {
  final String patientDocId;
  final String bodySite;
  final Uint8List rgbBytes;
  final Uint8List thermalBytes;
  final double woundTemp;
  final double referenceTemp;
  final DateTime captureTime;
  final String stage;
  final String exudateAmount;
  final String tissueType;
  final String otherFeatures;
  final double lengthCm;
  final double widthCm;
  final double depthCm;
  final String icd10CmCode;
  final String bodySiteSnomedCode;

  const WoundDraft({
    required this.patientDocId,
    required this.bodySite,
    required this.rgbBytes,
    required this.thermalBytes,
    required this.woundTemp,
    required this.referenceTemp,
    required this.captureTime,
    required this.stage,
    required this.exudateAmount,
    required this.tissueType,
    required this.otherFeatures,
    required this.lengthCm,
    required this.widthCm,
    required this.depthCm,
    required this.icd10CmCode,
    required this.bodySiteSnomedCode,
  });

  static String directoryKey(String value) =>
      sha1.convert(utf8.encode(value)).toString();

  Map<String, dynamic> toMetaJson() => {
    'patientDocId': patientDocId,
    'bodySite': bodySite,
    'woundTemp': woundTemp,
    'referenceTemp': referenceTemp,
    'captureTime': captureTime.toUtc().toIso8601String(),
    'stage': stage,
    'exudateAmount': exudateAmount,
    'tissueType': tissueType,
    'otherFeatures': otherFeatures,
    'lengthCm': lengthCm,
    'widthCm': widthCm,
    'depthCm': depthCm,
    'icd10CmCode': icd10CmCode,
    'bodySiteSnomedCode': bodySiteSnomedCode,
  };

  factory WoundDraft.fromMetaJson(
    Map<String, dynamic> json, {
    required Uint8List rgbBytes,
    required Uint8List thermalBytes,
  }) {
    final captureTimeStr = json['captureTime'];
    final captureTime = captureTimeStr is String
        ? DateTime.tryParse(captureTimeStr)?.toLocal() ?? DateTime.now()
        : DateTime.now();

    return WoundDraft(
      patientDocId: _asString(json['patientDocId']),
      bodySite: _asString(json['bodySite']),
      rgbBytes: rgbBytes,
      thermalBytes: thermalBytes,
      woundTemp: _asDouble(json['woundTemp'], fallback: 36.5),
      referenceTemp: _asDouble(json['referenceTemp'], fallback: 36.0),
      captureTime: captureTime,
      stage: _asString(
        json['stage'],
        fallback: '第一期 (Stage 1) - 完整皮膚/指壓不白',
      ),
      exudateAmount: _asString(json['exudateAmount'], fallback: '無 (None)'),
      tissueType: _asString(
        json['tissueType'],
        fallback: '完整無破損 (Intact skin)',
      ),
      otherFeatures: _asString(
        json['otherFeatures'],
        fallback: '無明顯異常 (None)',
      ),
      lengthCm: _asPositiveDouble(json['lengthCm'], fallback: 1.0),
      widthCm: _asPositiveDouble(json['widthCm'], fallback: 1.0),
      depthCm: _asPositiveDouble(json['depthCm'], fallback: 0.1),
      icd10CmCode: _asString(json['icd10CmCode']),
      bodySiteSnomedCode: _asString(json['bodySiteSnomedCode']),
    );
  }
}

String _asString(dynamic value, {String fallback = ''}) =>
    value is String ? value : fallback;

double _asDouble(dynamic value, {required double fallback}) {
  if (value is num && value.isFinite) return value.toDouble();
  return double.tryParse(value?.toString() ?? '') ?? fallback;
}

double _asPositiveDouble(dynamic value, {required double fallback}) {
  final parsed = _asDouble(value, fallback: fallback);
  return parsed.isFinite && parsed > 0 ? parsed : fallback;
}
