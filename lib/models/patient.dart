class Patient {
  final String bedNumber;
  final String name;
  final String id;
  final String gender;
  final int age;
  final double? bradenScore;
  final Map<String, int>? bradenSubscaleScores;

  const Patient({
    required this.bedNumber,
    required this.name,
    required this.id,
    required this.gender,
    required this.age,
    required this.bradenScore,
    this.bradenSubscaleScores,
  });

  Map<String, dynamic> toJson() => {
    'bedNumber': bedNumber,
    'name': name,
    'id': id,
    'gender': gender,
    'age': age,
    if (bradenScore != null) 'bradenScore': bradenScore,
    if (bradenSubscaleScores != null)
      'bradenSubscaleScores': bradenSubscaleScores,
  };

  factory Patient.fromJson(Map<String, dynamic> json) => Patient(
    bedNumber: _stringOrDefault(json['bedNumber']),
    name: _stringOrDefault(json['name']),
    id: _stringOrDefault(json['id']),
    gender: _stringOrDefault(json['gender'], fallback: '男'),
    age: _parseAge(json['age']),
    bradenScore: _parseBradenScore(json['bradenScore']),
    bradenSubscaleScores: _parseBradenSubscaleScores(
      json['bradenSubscaleScores'],
    ),
  );
}

String _stringOrDefault(dynamic value, {String fallback = ''}) =>
    value is String ? value : fallback;

int _parseAge(dynamic value) {
  if (value is num && value.isFinite) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? 0;
}

double? _parseBradenScore(dynamic value) {
  final score = value is num
      ? value.toDouble()
      : double.tryParse(value?.toString() ?? '');
  if (score == null ||
      !score.isFinite ||
      score < 6 ||
      score > 23 ||
      score != score.roundToDouble()) {
    return null;
  }
  return score;
}

Map<String, int>? _parseBradenSubscaleScores(dynamic value) {
  if (value is! Map) return null;
  return {
    for (final entry in value.entries)
      if (entry.value is num && (entry.value as num).isFinite)
        entry.key.toString(): (entry.value as num).toInt(),
  };
}
