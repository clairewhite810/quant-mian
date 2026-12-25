// ============================================================================
// 文件路径: quant_app-main/lib/strategy/institutional_quant_suite.dart
// 描述: 四大经典量化策略范本、防过拟合分析套件与自适应凯利棘轮算子
// ============================================================================

import 'dart:math';

import '../market_models.dart';
export '../market_models.dart';

/// 四大经典量化范式综合评估快照
class CompositeParadigmEdgeSnapshot {
  final double tsmomSignal; // [-3.0, 3.0] 波动率缩放时间序列动量
  final double fracDiffZScore; // [-3.5, 3.5] 分数阶差分平稳序列 Z-Score
  final double ouHalfLifeBars; // Ornstein-Uhlenbeck 均值回归半衰期 (根)
  final double ouZScore; // OU 残差 Z-Score
  final double compositeEdgeScore; // [0.0, 100.0] 综合量化边际评分
  final bool isHighConvictionLong; // 多范式协同确认右侧做多
  final bool isMeanReversionExhausted; // 动量透支/均值回归高危区警示

  const CompositeParadigmEdgeSnapshot({
    required this.tsmomSignal,
    required this.fracDiffZScore,
    required this.ouHalfLifeBars,
    required this.ouZScore,
    required this.compositeEdgeScore,
    required this.isHighConvictionLong,
    required this.isMeanReversionExhausted,
  });
}

/// 四大经典量化策略范本与防过拟合分析套件：
/// 1. 时间序列动量 (TSMOM — Moskowitz, Ooi, & Pedersen 2012; Hurst et al. 2017)
/// 2. 截面多因子与 Alphalens 信息系数评估 (Fama-French / Qlib Alpha158 / IC & RankIC)
/// 3. 协整配对交易与统计套利 (Engle-Granger 协整残差 / Ornstein-Uhlenbeck 半衰期与 Z-Score)
/// 4. 均值回归、GARCH(1,1) 条件波动率预测与分数阶差分 (FracDiff)
class ClassicQuantParadigmEngine {
  static final ClassicQuantParadigmEngine instance =
      ClassicQuantParadigmEngine._init();
  ClassicQuantParadigmEngine._init();

  /// 计算 Moskowitz, Ooi & Pedersen (2012) 波动率缩放时间序列动量 (TSMOM)
  static double computeVolatilityScaledTsmom(List<MarketCandle> candles) {
    if (candles.length < 6) return 0.0;
    final List<double> returns = [];
    for (int i = 1; i < candles.length; i++) {
      final prev = candles[i - 1].close;
      if (prev > 0) {
        returns.add((candles[i].close - prev) / prev);
      }
    }
    if (returns.length < 5) return 0.0;
    final double mean = returns.reduce((a, b) => a + b) / returns.length;
    final double variance =
        returns.map((r) => pow(r - mean, 2)).reduce((a, b) => a + b) /
        max(1, returns.length - 1);
    final double dailyVol = max(0.004, sqrt(variance));

    double horizonSignal(int lookback) {
      if (candles.length <= lookback) return 0.0;
      final double past = candles[candles.length - 1 - lookback].close;
      if (past <= 0) return 0.0;
      final double rawRet = (candles.last.close - past) / past;
      return (rawRet / (dailyVol * sqrt(lookback))).clamp(-3.0, 3.0);
    }

    final double s5 = horizonSignal(min(5, candles.length - 1));
    final double s20 = horizonSignal(min(20, candles.length - 1));
    final double s60 = horizonSignal(min(60, candles.length - 1));
    return (0.45 * s5 + 0.35 * s20 + 0.20 * s60).clamp(-3.0, 3.0);
  }

  /// 计算 López de Prado 分数阶差分 (Fractional Differentiation, d = 0.40)，在保留长记忆性的同时实现平稳性
  static double computeFractionalDiffZScore(
    List<MarketCandle> candles, {
    double d = 0.40,
    int window = 15,
  }) {
    if (candles.length < window + 5) return 0.0;
    final List<double> weights = [1.0];
    for (int k = 1; k < window; k++) {
      weights.add(-weights.last / k * (d - k + 1.0));
    }
    final List<double> revWeights = weights.reversed.toList();
    final List<double> fracSeries = [];
    for (int i = window; i <= candles.length; i++) {
      double val = 0.0;
      for (int j = 0; j < window; j++) {
        val += revWeights[j] * log(max(1e-6, candles[i - window + j].close));
      }
      fracSeries.appendSafe(val);
    }
    if (fracSeries.length < 3) return 0.0;
    final double mean = fracSeries.reduce((a, b) => a + b) / fracSeries.length;
    final double std = sqrt(
      fracSeries.map((x) => pow(x - mean, 2)).reduce((a, b) => a + b) /
          max(1, fracSeries.length - 1),
    );
    if (std <= 1e-8) return 0.0;
    return ((fracSeries.last - mean) / std).clamp(-3.5, 3.5);
  }

  /// 计算自适应半凯利 (Half-Kelly) 建议仓位比例与动态移动锁利阶梯
  static double computeOptimalKellyFraction({
    required double winProbability,
    required double profitLossRatio,
    double currentDrawdownRatio = 0.0,
    double fractionCap = 0.42,
  }) {
    final double p = winProbability.clamp(0.35, 0.85);
    final double b = max(0.8, profitLossRatio);
    final double rawKelly = p - ((1.0 - p) / b);
    if (rawKelly <= 0.0) return 0.12;
    // 回撤期自动凸性缩减凯利乘数
    final double ddDampener = currentDrawdownRatio > 0.05
        ? 0.55
        : (currentDrawdownRatio > 0.025 ? 0.80 : 1.0);
    return (rawKelly * 0.55 * ddDampener).clamp(0.12, fractionCap);
  }

  /// 综合评估四大经典量化范式（TSMOM 动量 + FracDiff 分数阶差分 + GARCH/OU 均值回归 + Qlib 多因子）
  static CompositeParadigmEdgeSnapshot evaluateCompositeParadigmEdge(
    List<MarketCandle> candles,
  ) {
    final valid = candles.where((c) => c.isValid).toList();
    if (valid.length < 15) {
      return const CompositeParadigmEdgeSnapshot(
        tsmomSignal: 0.0,
        fracDiffZScore: 0.0,
        ouHalfLifeBars: 10.0,
        ouZScore: 0.0,
        compositeEdgeScore: 50.0,
        isHighConvictionLong: false,
        isMeanReversionExhausted: false,
      );
    }

    final double tsmom = computeVolatilityScaledTsmom(valid);
    final double fracZ = computeFractionalDiffZScore(valid);
    final garchOu = InstitutionalQuantSuite.instance.evaluateGarchAndStatArb(
      valid,
    );
    final qlib = InstitutionalQuantSuite.instance.evaluateQlibAlpha158(valid);

    // 当 FracDiff Z-Score 过高 (> 2.25) 或 OU Z-Score 过高 (> 2.15) 且当根K线走弱时，判定为均值回归透支高危区
    final bool exhausted =
        (fracZ >= 2.25 || garchOu.ouSpreadZScore >= 2.15) &&
        !valid.last.isBullish;

    // 结合趋势顺势动量 (TSMOM > 0.15) 或超跌企稳回归 (OU Z-Score <= -1.25 且半衰期短) 计算综合边际分
    double score = 50.0;
    score += (tsmom * 10.5).clamp(-18.0, 22.0);
    if (fracZ >= -0.8 && fracZ <= 1.85) {
      score += 8.0;
    } else if (fracZ > 2.25) {
      score -= 14.0;
    }
    if (garchOu.ouSpreadZScore <= -1.25 &&
        garchOu.ouHalfLifeBars <= 18.0 &&
        valid.last.isBullish) {
      score += 10.0;
    } else if (garchOu.ouSpreadZScore >= 2.05) {
      score -= 12.0;
    }
    score += ((qlib.compositeAlpha - 50.0) * 0.45).clamp(-12.0, 16.0);
    final double clampedScore = score.clamp(0.0, 100.0);

    final bool highConviction =
        !exhausted &&
        clampedScore >= 58.0 &&
        (tsmom >= 0.10 ||
            (garchOu.ouSpreadZScore <= -1.20 && valid.last.isBullish));

    return CompositeParadigmEdgeSnapshot(
      tsmomSignal: tsmom,
      fracDiffZScore: fracZ,
      ouHalfLifeBars: garchOu.ouHalfLifeBars,
      ouZScore: garchOu.ouSpreadZScore,
      compositeEdgeScore: clampedScore,
      isHighConvictionLong: highConviction,
      isMeanReversionExhausted: exhausted,
    );
  }
}

extension _SafeListDouble on List<double> {
  void appendSafe(double v) {
    if (v.isFinite) add(v);
  }
}
