import '../models/patient.dart';

class PatientHandoffSummary {
  static String generate({
    required Patient patient,
    required List<Map<String, dynamic>> woundRecords,
    DateTime? generatedAt,
  }) {
    final now = generatedAt ?? DateTime.now();
    final lines = <String>[
      '傷口照護交班摘要',
      '產生時間：${_formatDateTime(now)}',
      '病患：${patient.name.isEmpty ? '未填姓名' : patient.name}',
      '床號：${patient.bedNumber.isEmpty ? '未登錄' : patient.bedNumber}',
      '病歷號：${patient.id.isEmpty ? '未登錄' : patient.id}',
      '性別：${patient.gender}',
      '年齡：${patient.ageOn(now) ?? patient.age} 歲',
      '出生日期：${patient.birthDate ?? '未登錄'}',
      'Braden：${patient.bradenScore == null ? '未評估' : '${patient.bradenScore!.toInt()} 分'}',
      '',
      '近期傷口紀錄（依部位列出最近一筆）：',
    ];

    final latestBySite = <String, Map<String, dynamic>>{};
    for (final record in woundRecords) {
      final site = _bodySite(record);
      if (site.isEmpty) continue;
      final previous = latestBySite[site];
      if (previous == null || _dateOf(record).isAfter(_dateOf(previous))) {
        latestBySite[site] = record;
      }
    }

    if (latestBySite.isEmpty) {
      lines.add('目前沒有傷口紀錄。');
    } else {
      final sites = latestBySite.keys.toList()..sort();
      for (final site in sites) {
        final record = latestBySite[site]!;
        lines.add('- $site（${_formatDateTime(_dateOf(record))}）');
        final values = _observationValues(record);
        for (final label in const ['分期', '滲液', '組織', '傷口溫度', '溫差']) {
          final value = values[label];
          if (value != null && value.isNotEmpty) {
            lines.add('  $label：$value');
          }
        }
      }
    }

    lines
      ..add('')
      ..add('交班前請依臨床原始紀錄核對；本摘要僅整理已記錄資料，不提供診斷或處置建議。');
    return lines.join('\n');
  }

  static String _bodySite(Map<String, dynamic> record) {
    final bodySite = record['bodySite'];
    if (bodySite is Map && bodySite['text'] is String) {
      return (bodySite['text'] as String).trim();
    }
    return '';
  }

  static DateTime _dateOf(Map<String, dynamic> record) {
    final value = record['effectiveDateTime'] ?? record['timestamp'];
    if (value is String) return DateTime.tryParse(value) ?? DateTime(1970);
    if (value is DateTime) return value;
    return DateTime(1970);
  }

  static Map<String, String> _observationValues(Map<String, dynamic> record) {
    final values = <String, String>{};
    final entries = record['entry'];
    if (entries is! List) return values;

    for (final entry in entries) {
      if (entry is! Map) continue;
      final resource = entry['resource'];
      if (resource is! Map || resource['resourceType'] != 'Observation') {
        continue;
      }
      final code = _codingCode(resource['code']);
      if (code == '8310-5') {
        values['傷口溫度'] = _quantity(resource['valueQuantity']);
      }

      final components = resource['component'];
      if (components is! List) continue;
      for (final component in components) {
        if (component is! Map) continue;
        final codeText = _codeText(component['code']);
        final codeValue = _codingCode(component['code']);
        if (codeText == 'Pressure Ulcer Stage') {
          values['分期'] = _conceptText(component['valueCodeableConcept']);
        } else if (codeValue == '72290-0') {
          values['滲液'] = _conceptText(component['valueCodeableConcept']);
        } else if (codeValue == '72289-2') {
          values['組織'] = _conceptText(component['valueCodeableConcept']);
        } else if (codeText == 'Temperature Difference (Delta T)') {
          values['溫差'] = _quantity(component['valueQuantity']);
        }
      }
    }
    return values;
  }

  static String _codeText(dynamic code) =>
      code is Map && code['text'] is String ? code['text'] as String : '';

  static String _codingCode(dynamic code) {
    if (code is! Map || code['coding'] is! List) return '';
    final coding = (code['coding'] as List).cast<dynamic>();
    if (coding.isEmpty || coding.first is! Map) return '';
    final value = (coding.first as Map)['code'];
    return value is String ? value : '';
  }

  static String _conceptText(dynamic concept) =>
      concept is Map && concept['text'] is String
      ? concept['text'] as String
      : '';

  static String _quantity(dynamic quantity) {
    if (quantity is! Map || quantity['value'] == null) return '';
    final unit = quantity['unit'];
    return '${quantity['value']}${unit is String ? ' $unit' : ''}';
  }

  static String _formatDateTime(DateTime dateTime) {
    final local = dateTime.toLocal();
    return '${local.year}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
  }
}
