class BradenScaleResult {
  final int totalScore;
  final String riskLevel;
  final Map<String, int>? subscaleScores;

  const BradenScaleResult({
    required this.totalScore,
    required this.riskLevel,
    this.subscaleScores,
  });

  factory BradenScaleResult.fromScore(
    int totalScore, {
    Map<String, int>? subscaleScores,
  }) {
    if (totalScore < 6 || totalScore > 23) {
      throw RangeError.range(totalScore, 6, 23, 'totalScore');
    }
    return BradenScaleResult(
      totalScore: totalScore,
      riskLevel: riskLevelFor(totalScore),
      subscaleScores: subscaleScores == null
          ? null
          : Map.unmodifiable(subscaleScores),
    );
  }

  static String riskLevelFor(int score) {
    if (score >= 19) return 'Low Risk';
    if (score >= 15) return 'Mild Risk';
    if (score >= 13) return 'Moderate Risk';
    if (score >= 10) return 'High Risk';
    return 'Severe Risk';
  }
}
