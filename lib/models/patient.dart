class Patient {
  final String bedNumber;
  final String name;
  final String id;
  final String gender;
  final int age;
  final String? birthDate;
  final double? bradenScore;
  final Map<String, int>? bradenSubscaleScores;

  const Patient({
    required this.bedNumber,
    required this.name,
    required this.id,
    required this.gender,
    required this.age,
    this.birthDate,
    required this.bradenScore,
    this.bradenSubscaleScores,
  });

  int? ageOn(DateTime date) {
    final dateOfBirth = birthDate;
    if (dateOfBirth == null) return null;
    final validDateOfBirth = _parseBirthDate(dateOfBirth);
    if (validDateOfBirth == null) return null;
    final parsed = DateTime.parse(validDateOfBirth);
    final birthDay = DateTime(parsed.year, parsed.month, parsed.day);
    final targetDay = DateTime(date.year, date.month, date.day);
    if (birthDay.isAfter(targetDay)) return null;
    return calculateAge(birthDay, onDate: targetDay);
  }

  int get displayAge => ageOn(DateTime.now()) ?? age;

  Map<String, dynamic> toJson() => {
    'bedNumber': bedNumber,
    'name': name,
    'id': id,
    'gender': gender,
    'age': age,
    if (birthDate != null) 'birthDate': birthDate,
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
    birthDate: _parseBirthDate(json['birthDate']),
    bradenScore: _parseBradenScore(json['bradenScore']),
    bradenSubscaleScores: _parseBradenSubscaleScores(
      json['bradenSubscaleScores'],
    ),
  );
}

int calculateAge(DateTime birthDate, {DateTime? onDate}) {
  final date = onDate ?? DateTime.now();
  var years = date.year - birthDate.year;
  if (date.month < birthDate.month ||
      (date.month == birthDate.month && date.day < birthDate.day)) {
    years--;
  }
  return years;
}

String _stringOrDefault(dynamic value, {String fallback = ''}) =>
    value is String ? value : fallback;

int _parseAge(dynamic value) {
  if (value is num && value.isFinite) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? 0;
}

String? _parseBirthDate(dynamic value) {
  if (value is! String) return null;
  final date = value.trim();
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) return null;
  final parsed = DateTime.tryParse(date);
  if (parsed == null) return null;
  final parts = date.split('-');
  if (parsed.year != int.parse(parts[0]) ||
      parsed.month != int.parse(parts[1]) ||
      parsed.day != int.parse(parts[2])) {
    return null;
  }
  return date;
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
