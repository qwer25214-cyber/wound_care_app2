import 'package:flutter_test/flutter_test.dart';
import 'package:wound_care_app2/models/patient.dart';
import 'package:wound_care_app2/services/patient_handoff_summary.dart';

void main() {
  test('calculates completed age based on whether birthday has passed', () {
    final birthday = DateTime(2000, 3, 10);

    expect(calculateAge(birthday, onDate: DateTime(2026, 3, 9)), 25);
    expect(calculateAge(birthday, onDate: DateTime(2026, 3, 10)), 26);
    expect(calculateAge(birthday, onDate: DateTime(2026, 12, 1)), 26);
  });

  test('builds a handoff summary from patient and latest wound records', () {
    final patient = Patient.fromJson({
      'bedNumber': '301-A',
      'name': '測試病患',
      'id': 'MRN-10',
      'gender': '女',
      'age': 70,
      'birthDate': '1956-01-01',
      'bradenScore': 15,
    });
    final summary = PatientHandoffSummary.generate(
      patient: patient,
      generatedAt: DateTime(2026, 11, 30, 15),
      woundRecords: [
        {
          'effectiveDateTime': '2026-11-29T10:00:00Z',
          'bodySite': {'text': '左側足跟'},
          'entry': [
            {
              'resource': {
                'resourceType': 'Observation',
                'code': {
                  'coding': [
                    {'code': '8310-5'},
                  ],
                },
                'valueQuantity': {'value': 35.8, 'unit': 'Cel'},
                'component': [
                  {
                    'code': {'text': 'Pressure Ulcer Stage'},
                    'valueCodeableConcept': {'text': '第二期'},
                  },
                ],
              },
            },
          ],
        },
        {
          'effectiveDateTime': '2026-11-30T09:00:00Z',
          'bodySite': {'text': '左側足跟'},
          'entry': [
            {
              'resource': {
                'resourceType': 'Observation',
                'component': [
                  {
                    'code': {'text': 'Pressure Ulcer Stage'},
                    'valueCodeableConcept': {'text': '第三期'},
                  },
                  {
                    'code': {
                      'coding': [
                        {'code': '72290-0'},
                      ],
                    },
                    'valueCodeableConcept': {'text': '少量'},
                  },
                  {
                    'code': {'text': 'Temperature Difference (Delta T)'},
                    'valueQuantity': {'value': 1.2, 'unit': 'Cel'},
                  },
                ],
              },
            },
          ],
        },
      ],
    );

    expect(summary, contains('年齡：70 歲'));
    expect(summary, contains('出生日期：1956-01-01'));
    expect(summary, contains('Braden：15 分'));
    expect(summary, contains('- 左側足跟（'));
    expect(summary, contains('滲液：少量'));
    expect(summary, contains('溫差：1.2 Cel'));
    expect(summary, contains('分期：第三期'));
    expect(summary, isNot(contains('分期：第二期')));
    expect(summary, contains('不提供診斷或處置建議'));
  });

  test('computes patient age in handoff summary using generatedAt date', () {
    const patient = Patient(
      bedNumber: '301-A',
      name: '測試病患',
      id: 'MRN-11',
      gender: '男',
      age: 99,
      birthDate: '1956-05-12',
      bradenScore: 16,
    );

    final beforeBirthday = PatientHandoffSummary.generate(
      patient: patient,
      woundRecords: const [],
      generatedAt: DateTime(2020, 5, 11, 10),
    );
    final onBirthday = PatientHandoffSummary.generate(
      patient: patient,
      woundRecords: const [],
      generatedAt: DateTime(2020, 5, 12, 10),
    );

    expect(beforeBirthday, contains('年齡：63 歲'));
    expect(onBirthday, contains('年齡：64 歲'));
  });
}
