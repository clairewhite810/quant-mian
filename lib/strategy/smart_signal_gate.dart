import 'dart:math';

import '../market_models.dart';

/// Multi-factor, multi-timeframe, regime-aware and fee-aware live entry gate.
class SmartGateInput {
  final MarketStockItem quote;
  final List<MarketCandle> candles5m;
  final double atr;
  final int shares;
  final double entryFill;
  final double totalRoundTripCosts;
  final double candidateAlphaScore;
  final double marketUpRatio;
  final bool confirmedRetest;
  final MultiAgentConsensus? consensus15m;
  final double? mlEnsembleScore;
  final String? chipSignalLabel;
  final int bullSkillCount;
  final bool residualCashSweep;
  final bool allowPullbackEntry;
  final double? minMoveToCostRatio;
  final double? expectedTargetRatio;

  const SmartGateInput({
    required this.quote,
    required this.candles5m,
    required this.atr,
    required this.shares,
    required this.entryFill,
    required this.totalRoundTripCosts,
    required this.candidateAlphaScore,
    this.marketUpRatio = 0.50,
    this.confirmedRetest = false,
    this.consensus15m,
    this.mlEnsembleScore,
    this.chipSignalLabel,
    this.bullSkillCount = 0,
    this.residualCashSweep = false,
    this.allowPullbackEntry = false,
    this.minMoveToCostRatio,
    this.expectedTargetRatio,
  });
}

class SmartGateDecision {
  final bool accepted;
  final String? rejection;
  final double compositeConfidence;
  final String badge;

  const SmartGateDecision({
    required this.accepted,
    this.rejection,
    required this.compositeConfidence,
    required this.badge,
  });
}

class SmartSignalGate {
  static SmartGateDecision evaluate(SmartGateInput input) {
    final quote = input.quote;
    if (MarketRules.extractThemeKey(quote.code, quote.name) ==
        'THEME_CASH_BOND') {
      return const SmartGateDecision(
        accepted: false,
        rejection: '货币/债券/现金类低波标的禁止建仓',
        compositeConfidence: 0.0,
        badge: '低波现金类拦截',
      );
    }

    final upRatio = input.marketUpRatio.isFinite
        ? input.marketUpRatio.clamp(0.0, 1.0)
        : 0.50;
    final double minAlpha;
    final double minNetBullScore;
    final double minMlScore;
    final int minBullSkills;
    final double maxChaseChange;
    final String regimeLabel;
    if (input.residualCashSweep && quote.isT0) {
      minAlpha = 56.0;
      minNetBullScore = 0.10;
      minMlScore = 46.0;
      minBullSkills = 0;
      maxChaseChange = 8.5;
      regimeLabel = 'T+0资金扫尾';
    } else if (upRatio >= 0.55) {
      minAlpha = 62.0;
      minNetBullScore = 0.16;
      minMlScore = 50.0;
      minBullSkills = 1;
      maxChaseChange = 7.8;
      regimeLabel = '多头主升';
    } else if (upRatio >= 0.38) {
      minAlpha = 66.0;
      minNetBullScore = 0.22;
      minMlScore = 54.0;
      minBullSkills = 1;
      maxChaseChange = 6.2;
      regimeLabel = '震荡优选';
    } else {
      minAlpha = 72.0;
      minNetBullScore = 0.30;
      minMlScore = 58.0;
      minBullSkills = 2;
      maxChaseChange = 4.5;
      regimeLabel = '弱势狙击';
    }

    if (input.candidateAlphaScore < minAlpha) {
      return SmartGateDecision(
        accepted: false,
        rejection: '$regimeLabel环境评分未达门槛(${minAlpha.toStringAsFixed(0)}分)',
        compositeConfidence: 0.0,
        badge: '评分不足',
      );
    }

    if (quote.change > maxChaseChange) {
      return SmartGateDecision(
        accepted: false,
        rejection: '$regimeLabel环境禁止追高(涨幅>${maxChaseChange.toStringAsFixed(1)}%)',
        compositeConfidence: 0.0,
        badge: '追高拦截',
      );
    }

    if (!input.allowPullbackEntry && !quote.isAboveVwap) {
      return const SmartGateDecision(
        accepted: false,
        rejection: '现价位于分时均价线(VWAP)下方，买盘承接不足',
        compositeConfidence: 0.0,
        badge: '水下弱势拦截',
      );
    }

    if (input.allowPullbackEntry &&
        quote.ibsValue >= 0.85 &&
        quote.change >= 2.8) {
      return const SmartGateDecision(
        accepted: false,
        rejection: '日内涨幅偏大且IBS>=85%属于情绪追高区，拒绝买顶',
        compositeConfidence: 0.0,
        badge: '防追高拦截',
      );
    }

    if (!input.allowPullbackEntry && quote.intradayStrength < 0.45) {
      return const SmartGateDecision(
        accepted: false,
        rejection: '日内收盘强度偏弱(<45%)，防范冲高回落',
        compositeConfidence: 0.0,
        badge: '强度不足',
      );
    }

    if (!input.allowPullbackEntry &&
        upRatio < 0.38 &&
        !input.confirmedRetest &&
        quote.intradayStrength < 0.58) {
      return const SmartGateDecision(
        accepted: false,
        rejection: '弱势盘面仅允许回踩确认或强承接标的入场',
        compositeConfidence: 0.0,
        badge: '弱势防守拦截',
      );
    }

    if (input.candles5m.length >= 15) {
      final rsi14 = MarketCandle.calculateRsi(input.candles5m, period: 14);
      if (!input.allowPullbackEntry && rsi14 < 42.0) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '5分钟动量偏弱(RSI<42)，等待多头转强',
          compositeConfidence: 0.0,
          badge: '弱动量拦截',
        );
      }
      if (rsi14 > 81.0) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '5分钟短线极端超买(RSI>81)，防范买在阶段顶',
          compositeConfidence: 0.0,
          badge: '超买拦截',
        );
      }
    }

    if (input.candles5m.length >= 6) {
      final recent = input.candles5m.sublist(input.candles5m.length - 6);
      final lastBar = recent.last;
      final priorAvgVol =
          recent.take(5).fold<double>(0.0, (s, b) => s + b.volume) / 5.0;
      if (lastBar.isBearish &&
          priorAvgVol > 0 &&
          lastBar.volume > priorAvgVol * 1.6) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '最新5分钟出现放量阴线派发信号，暂缓建仓',
          compositeConfidence: 0.0,
          badge: '放量派发拦截',
        );
      }
    }

    final consensus = input.consensus15m;
    if (consensus != null) {
      final bool isRedundantLocalPayoffVeto =
          consensus.rejectReason == SignalRejectReason.riskLimit &&
          consensus.finalVerdict.contains('扣费净盈亏比不足');
      if (consensus.isVetoedByRisk && !isRedundantLocalPayoffVeto) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '多智能体/AI风控一票否决',
          compositeConfidence: 0.0,
          badge: '风控否决',
        );
      }
      if (consensus.signalAction == SignalAction.sell) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '15分钟多智能体研判偏空',
          compositeConfidence: 0.0,
          badge: '15分偏空拦截',
        );
      }
      if (consensus.netBullScore < minNetBullScore) {
        return SmartGateDecision(
          accepted: false,
          rejection:
              '15分钟多因子共识强度不足(${consensus.netBullScore.toStringAsFixed(2)}<${minNetBullScore.toStringAsFixed(2)})',
          compositeConfidence: consensus.netBullScore.clamp(0.0, 1.0),
          badge: '共识不足',
        );
      }
      if (input.mlEnsembleScore != null &&
          input.mlEnsembleScore!.isFinite &&
          input.mlEnsembleScore! < minMlScore) {
        return SmartGateDecision(
          accepted: false,
          rejection:
              'ML集成胜率评分未达标(${input.mlEnsembleScore!.toStringAsFixed(0)}<${minMlScore.toStringAsFixed(0)})',
          compositeConfidence: consensus.netBullScore.clamp(0.0, 1.0),
          badge: 'ML未达标',
        );
      }
      final chip = input.chipSignalLabel ?? '';
      if (chip.contains('派发') ||
          chip.contains('套牢') ||
          chip.contains('出货')) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '筹码结构存在上方套牢或派发风险',
          compositeConfidence: 0.0,
          badge: '筹码风险拦截',
        );
      }
      if (input.bullSkillCount < minBullSkills && !input.confirmedRetest) {
        return SmartGateDecision(
          accepted: false,
          rejection:
              '多策略技能共振数量不足(${input.bullSkillCount}<$minBullSkills)',
          compositeConfidence: consensus.netBullScore.clamp(0.0, 1.0),
          badge: '共振不足',
        );
      }
    }

    final notional = input.shares * input.entryFill;
    if (notional > 0 && input.entryFill > 0) {
      final roundTripCostRatio = input.totalRoundTripCosts / notional;
      if (roundTripCostRatio > 0.0095) {
        return SmartGateDecision(
          accepted: false,
          rejection:
              '单笔金额偏小导致双边规费磨损过高(${(roundTripCostRatio * 100).toStringAsFixed(2)}%>0.95%)',
          compositeConfidence: 0.0,
          badge: '费率磨损拦截',
        );
      }
      final double expectedMoveRatio = max(
        max((input.atr * 3.0) / input.entryFill, quote.amplitude / 100.0),
        (input.expectedTargetRatio != null && input.expectedTargetRatio!.isFinite)
            ? input.expectedTargetRatio!
            : 0.0,
      );
      final double reqMultiple = input.minMoveToCostRatio ?? 1.8;
      if (expectedMoveRatio < roundTripCostRatio * reqMultiple) {
        return const SmartGateDecision(
          accepted: false,
          rejection: '标的波动弹性不足以覆盖交易摩擦成本',
          compositeConfidence: 0.0,
          badge: '低波过滤',
        );
      }
    }

    final double bullScore = consensus?.netBullScore.clamp(0.0, 1.0) ?? 0.55;
    final double mlNorm =
        ((input.mlEnsembleScore ?? 65.0).clamp(0.0, 100.0)) / 100.0;
    final double alphaNorm =
        (input.candidateAlphaScore.clamp(0.0, 100.0)) / 100.0;
    final double confidence =
        (bullScore * 0.45 + mlNorm * 0.30 + alphaNorm * 0.25).clamp(0.0, 1.0);
    final int pct = max(1, (confidence * 100).round());
    return SmartGateDecision(
      accepted: true,
      compositeConfidence: confidence,
      badge: '$regimeLabel·多因子共振($pct%)',
    );
  }
}
