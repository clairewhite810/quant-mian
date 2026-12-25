import 'dart:math';

import '../market_models.dart';
import 'risk_switch_config.dart';

/// Setup quality tier driving dynamic position sizing caps.
enum ConvictionTier {
  standard('B级常规'),
  strong('A级优质'),
  excellent('S级极佳');

  final String label;
  const ConvictionTier(this.label);
}

/// Output of [ConvictionEvaluator.evaluate], specifying effective position
/// and risk-budget limits for a candidate entry.
class ConvictionAssessment {
  final ConvictionTier tier;
  final double score;
  final double positionCapRatio;
  final double t1PositionCapRatio;
  final double t1ExposureCapRatio;
  final double riskBudgetMultiplier;
  final String summary;

  const ConvictionAssessment({
    required this.tier,
    required this.score,
    required this.positionCapRatio,
    required this.t1PositionCapRatio,
    required this.t1ExposureCapRatio,
    required this.riskBudgetMultiplier,
    required this.summary,
  });
}

/// Evaluates multi-factor setup conviction (0..100) and maps it to dynamic
/// position and risk-budget multipliers.
class ConvictionEvaluator {
  static ConvictionAssessment evaluate({
    required MarketStockItem quote,
    required List<MarketCandle> bars,
    required bool confirmedRetest,
    double? netRewardToRisk,
    double? consensusBullScore,
    RiskSwitchConfig switches = const RiskSwitchConfig(),
  }) {
    var rawScore = 0.0;
    final highlights = <String>[];

    // 1. Trend momentum & alignment (max +15): fast EMA > slow EMA and
    //    positive slope across the last 5 bars.
    if (bars.length >= 20) {
      final emaFast = MarketCandle.calculateEma(bars, 5);
      final emaSlow = MarketCandle.calculateEma(bars, 20);
      if (emaFast > emaSlow) {
        rawScore += quote.price >= emaFast ? 10.0 : 7.0;
        final prevSlice = bars.sublist(0, bars.length - 4);
        final prevFast = MarketCandle.calculateEma(prevSlice, 5);
        final positiveSlope =
            bars.last.close > bars[bars.length - 5].close &&
            emaFast > prevFast;
        if (positiveSlope) {
          rawScore += 5.0;
          highlights.add('趋势多头加速');
        } else {
          highlights.add('均线多头排列');
        }
      }
    }

    // 2. Volume surge & breakout retest confirmation.
    if (quote.volRatio.isFinite && quote.volRatio >= 1.8) {
      rawScore += 22.0;
      highlights.add('量比放量(${quote.volRatio.toStringAsFixed(2)})');
    } else if (quote.volRatio.isFinite && quote.volRatio >= 1.3) {
      rawScore += 12.0;
      highlights.add('量能温和放大(${quote.volRatio.toStringAsFixed(2)})');
    }
    if (confirmedRetest) {
      rawScore += 18.0;
      highlights.add('突破回踩确认');
    }

    // 3. Tight bid-ask spread / strong liquidity (+10).
    if (quote.bidPrices.isNotEmpty &&
        quote.askPrices.isNotEmpty &&
        quote.price > 0 &&
        quote.volume > 0) {
      final bid = quote.bidPrices.first;
      final ask = quote.askPrices.first;
      if (bid.isFinite && ask.isFinite && bid > 0 && ask >= bid) {
        final spreadRatio = (ask - bid) / quote.price;
        final tightThreshold = MarketRules.isEtf(quote.code) ? 0.0015 : 0.0025;
        if (spreadRatio <= tightThreshold) {
          rawScore += 10.0;
          highlights.add('盘口流动性优');
        }
      }
    }

    // 4. High net reward-to-risk ratio.
    if (netRewardToRisk != null && netRewardToRisk.isFinite) {
      if (netRewardToRisk >= 2.5) {
        rawScore += 20.0;
        highlights.add('高盈亏比(${netRewardToRisk.toStringAsFixed(2)})');
      } else if (netRewardToRisk >= 2.0) {
        rawScore += 12.0;
        highlights.add('良好盈亏比(${netRewardToRisk.toStringAsFixed(2)})');
      }
    }

    // 5. Multi-agent / AI consensus bull score.
    if (consensusBullScore != null && consensusBullScore.isFinite) {
      if (consensusBullScore >= 0.72) {
        rawScore += 25.0;
        highlights.add('多智能体强共识');
      } else if (consensusBullScore >= 0.55) {
        rawScore += 12.0;
        highlights.add('多智能体偏多');
      }
    }

    final score = rawScore.clamp(0.0, 100.0);

    ConvictionTier tier;
    double positionCapRatio;
    double t1PositionCapRatio;
    double t1ExposureCapRatio;
    double riskBudgetMultiplier;

    final highUtil = switches.enableHighCapitalUtilization;
    final basePos = highUtil ? 0.48 : 0.20;
    final baseT1Pos = highUtil ? 0.45 : 0.15;
    final baseT1Exp = highUtil ? 0.96 : 0.35;
    final baseRiskMult = highUtil ? 4.8 : 1.0;

    if (switches.allowDynamicConvictionBoost) {
      if (score >= (highUtil ? 74.0 : 80.0)) {
        tier = ConvictionTier.excellent;
        positionCapRatio = highUtil ? 0.85 : 0.70;
        t1PositionCapRatio = highUtil ? 0.80 : 0.55;
        t1ExposureCapRatio = highUtil ? 0.98 : 0.85;
        riskBudgetMultiplier = highUtil ? 9.0 : 3.5;
      } else if (score >= (highUtil ? 58.0 : 65.0)) {
        tier = ConvictionTier.strong;
        positionCapRatio = highUtil ? 0.65 : 0.38;
        t1PositionCapRatio = highUtil ? 0.60 : 0.30;
        t1ExposureCapRatio = highUtil ? 0.96 : 0.55;
        riskBudgetMultiplier = highUtil ? 6.8 : 1.8;
      } else {
        tier = ConvictionTier.standard;
        positionCapRatio = basePos;
        t1PositionCapRatio = baseT1Pos;
        t1ExposureCapRatio = baseT1Exp;
        riskBudgetMultiplier = baseRiskMult;
      }
    } else {
      tier = ConvictionTier.standard;
      positionCapRatio = basePos;
      t1PositionCapRatio = baseT1Pos;
      t1ExposureCapRatio = baseT1Exp;
      riskBudgetMultiplier = baseRiskMult;
    }

    if (!switches.enableSinglePositionCap) {
      positionCapRatio = 1.0;
      t1PositionCapRatio = 1.0;
      t1ExposureCapRatio = 1.0;
      riskBudgetMultiplier = max(riskBudgetMultiplier, 5.0);
      highlights.add('已关闭单票仓位上限');
    }

    final detail = highlights.isEmpty ? '常规机会' : highlights.join(' / ');
    final summary =
        '${tier.label}(${score.toStringAsFixed(0)}分)：$detail，'
        '单票上限${(positionCapRatio * 100).round()}%';

    return ConvictionAssessment(
      tier: tier,
      score: score,
      positionCapRatio: positionCapRatio,
      t1PositionCapRatio: t1PositionCapRatio,
      t1ExposureCapRatio: t1ExposureCapRatio,
      riskBudgetMultiplier: riskBudgetMultiplier,
      summary: summary,
    );
  }
}
