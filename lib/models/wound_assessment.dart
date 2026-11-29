enum PressureInjuryStage {
  stage1('Stage 1'),
  stage2('Stage 2'),
  stage3('Stage 3'),
  stage4('Stage 4'),
  unstageable('Unstageable'),
  deepTissuePressureInjury('DTPI');

  const PressureInjuryStage(this.display);

  final String display;
}

class BodySiteCoding {
  final String system;
  final String code;
  final String display;

  const BodySiteCoding({
    required this.system,
    required this.code,
    required this.display,
  });
}

class WoundAssessment {
  final BodySiteCoding bodySite;

  /// Must come from a clinically verified ICD-10-CM L89 mapping.
  final String icd10CmCode;
  final PressureInjuryStage stage;
  final double lengthCm;
  final double widthCm;
  final double depthCm;
  final double? deltaTCelsius;
  final DateTime effectiveDateTime;

  const WoundAssessment({
    required this.bodySite,
    required this.icd10CmCode,
    required this.stage,
    required this.lengthCm,
    required this.widthCm,
    required this.depthCm,
    required this.effectiveDateTime,
    this.deltaTCelsius,
  });
}
