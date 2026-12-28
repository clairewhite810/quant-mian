import 'empirical_features.dart';

class CompactGbdtRidgeModel {
  final String name;
  final String trainWindow;
  final String oosWindow;
  final double oosRankIc;
  final double oosIcir;
  final double lgbMean;
  final double lgbStd;
  final double ridgeMean;
  final double ridgeStd;
  final List<double> featMean;
  final List<double> featStd;
  final double ridgeIntercept;
  final List<double> ridgeCoef;
  final List<Object> trees;

  const CompactGbdtRidgeModel({
    required this.name,
    required this.trainWindow,
    required this.oosWindow,
    required this.oosRankIc,
    required this.oosIcir,
    required this.lgbMean,
    required this.lgbStd,
    required this.ridgeMean,
    required this.ridgeStd,
    required this.featMean,
    required this.featStd,
    required this.ridgeIntercept,
    required this.ridgeCoef,
    required this.trees,
  });

  double _evalTree(Object node, List<double> x) {
    Object cur = node;
    while (cur is List) {
      final idx = (cur[0] as num).toInt();
      final thresh = (cur[1] as num).toDouble();
      final val = (idx >= 0 && idx < x.length) ? x[idx] : 0.0;
      cur = val <= thresh ? cur[2] as Object : cur[3] as Object;
    }
    return (cur as num).toDouble();
  }

  EmbeddedMlPrediction predict(EmpiricalFeatureVector features) {
    final x = features.values;
    double rawLgb = 0.0;
    for (final tree in trees) {
      rawLgb += _evalTree(tree, x);
    }

    double rawRidge = ridgeIntercept;
    final len = x.length < ridgeCoef.length ? x.length : ridgeCoef.length;
    for (int i = 0; i < len; i++) {
      final std = featStd[i] > 1e-8 ? featStd[i] : 1.0;
      final z = ((x[i] - featMean[i]) / std).clamp(-4.0, 4.0);
      rawRidge += z * ridgeCoef[i];
    }

    final lgbZ = ((rawLgb - lgbMean) / (lgbStd > 1e-6 ? lgbStd : 1.0))
        .clamp(-3.5, 3.5);
    final ridgeZ = ((rawRidge - ridgeMean) / (ridgeStd > 1e-6 ? ridgeStd : 1.0))
        .clamp(-3.5, 3.5);
    final blendedZ = (0.60 * lgbZ + 0.40 * ridgeZ).clamp(-3.5, 3.5);
    final score = (50.0 + blendedZ * 16.0).clamp(5.0, 98.0);
    final agreement = (100.0 - (lgbZ - ridgeZ).abs() * 22.0).clamp(35.0, 99.5);

    return EmbeddedMlPrediction(
      lgbZScore: lgbZ,
      ridgeZScore: ridgeZ,
      blendedZScore: blendedZ,
      score0To100: score,
      agreementPct: agreement,
      modelName: name,
      oosWindow: oosWindow,
      oosRankIc: oosRankIc,
      oosIcir: oosIcir,
    );
  }
}

class EmbeddedMlPrediction {
  final double lgbZScore;
  final double ridgeZScore;
  final double blendedZScore;
  final double score0To100;
  final double agreementPct;
  final String modelName;
  final String oosWindow;
  final double oosRankIc;
  final double oosIcir;

  const EmbeddedMlPrediction({
    required this.lgbZScore,
    required this.ridgeZScore,
    required this.blendedZScore,
    required this.score0To100,
    required this.agreementPct,
    required this.modelName,
    required this.oosWindow,
    required this.oosRankIc,
    required this.oosIcir,
  });

  double get lgbScore0To100 => (50.0 + lgbZScore * 16.0).clamp(5.0, 98.0);
  double get ridgeScore0To100 => (50.0 + ridgeZScore * 16.0).clamp(5.0, 98.0);
}
