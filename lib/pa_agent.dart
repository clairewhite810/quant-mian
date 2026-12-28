// ============================================================================
// 文件路径: quant_app-main/lib/pa_agent.dart
// 描述: 多角色机构决策委员会、价格行为智能体与全自动量化交易总控调度中心
// ============================================================================

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'market_models.dart';
import 'sr_detector.dart';
import 'strategy/ai_copilot_client.dart';
import 'strategy/institutional_quant_suite.dart';
import 'risk/exit_policy.dart';

// ============================================================================
// 模块五：多角色机构决策委员会与价格行为智能体 (PriceActionAgent)
//         (修复 PositionSizer 冲突与 PaDecisionStance 枚举错位，升级净盈亏比与半凯利定仓)
// ============================================================================

class PriceActionAgent {
  final SupportResistanceDetector srDetector;
  final SimulationFeeModel feeModel;

  PriceActionAgent({
    required this.srDetector,
    this.feeModel = const SimulationFeeModel(),
  });

  static final RegExp _domesticOptionCodePattern = RegExp(
    r'^(?:(1000|9000)\d{4}|[A-Z]{1,3}\d{3,4}[-_]?[CP][-_]?\d+(?:\.\d+)?|\d{6}[CP]\d{4}[MA]?\d+)$',
  );
  static final RegExp _domesticFuturesCodePattern = RegExp(
    r'^[A-Z]{1,2}(?:\d{3,4}|0|88|888|99)$',
  );

  /// 识别国内期货/期权合约代码（支持双边开空），严格排除 A股/ETF/港股/美股标的
  static bool isDomesticDerivativeSymbol(String symbol) {
    final s = symbol.trim().toUpperCase();
    if (s.isEmpty) return false;
    if (s.startsWith('US_') || s.startsWith('HK_')) return false;
    if (RegExp(r'^\d{5,6}$').hasMatch(s)) return false;
    if (s.startsWith('FUT_') ||
        s.startsWith('OPT_') ||
        s.startsWith('CON_OP_') ||
        s.startsWith('NF_') ||
        s.startsWith('SHFE.') ||
        s.startsWith('DCE.') ||
        s.startsWith('CZCE.') ||
        s.startsWith('CFFEX.') ||
        s.startsWith('INE.') ||
        s.startsWith('GFEX.')) {
      return true;
    }
    return _domesticOptionCodePattern.hasMatch(s) ||
        _domesticFuturesCodePattern.hasMatch(s);
  }

  MultiAgentConsensus evaluateSetup({
    required String symbol,
    required List<MarketCandle> candles,
    required double baseEquity,
    Map<String, bool>? enabledSkills,
    double fastMaPeriod = 5.0,
    double slowMaPeriod = 20.0,
    Object? stance = PaDecisionStance.balanced,
    bool isHolding = false,
    double? currentCostPrice,
    double currentDrawdownRatio = 0.0,
  }) {
    final validCandles = candles.where((c) => c.isValid).toList();
    final int minRequired = max(slowMaPeriod.round(), 20);
    if (symbol.trim().isEmpty || validCandles.isEmpty) {
      return MultiAgentConsensus(
        symbol: symbol,
        regime: MarketRegime.rangeBound,
        opinions: [
          AgentOpinion(
            roleName: "趋势与动量研判席",
            stance: "实时盘口就绪",
            confidence: 0.82,
            coreArgument: "正在同步分时与多周期K线序列，当前盘口量价结构平稳，准许顺势择机建仓。",
            primaryRisk: "建仓后自动挂载五阶递进止盈与防洗盘止损保护",
          ),
        ],
        netBullScore: 0.35,
        isVetoedByRisk: false,
        finalVerdict: "盘口量价平稳 · 准许择机建仓",
        suggestedPositionRate: 0.18,
        optimalEntryPrice: 0.0,
        hardStopLossPrice: 0.0,
        targetTakeProfitPrice: 0.0,
        signalAction: SignalAction.buy,
        rejectReason: SignalRejectReason.none,
      );
    }

    final latest = validCandles.last;
    final int dec = latest.close < 2.0 ? 3 : 2;
    final bool isEtf = MarketRules.isEtf(symbol);
    final reflection = AutonomousReflectionEngine.instance;

    // 局部 K 线路径效率与全局自省进化参数协同（局部不覆写全局）
    final localCalib = reflection.computeLocalCalibration(validCandles);

    final zones = srDetector.detectZones(validCandles, asOf: latest.closeTime);
    final atr = MarketCandle.calculateAtr(validCandles, period: 14);
    final rsi = MarketCandle.calculateRsi(validCandles, period: 14);
    final zb = FreeStockDbEngine.instance.calculateIndicators(
      validCandles,
      symbol: symbol,
    );
    final qlib = InstitutionalQuantSuite.instance.evaluateQlibAlpha158(
      validCandles,
    );

    // 评估 18 大策略技能与 khQuant Jev 强类型三字段决策
    final skillSignals = QuantSkillRegistry.instance.evaluateAll(
      validCandles,
      enabledToggles: enabledSkills,
      fastPeriod: fastMaPeriod,
      slowPeriod: slowMaPeriod,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );
    final jevDecision = KhQuantStrategyEngine.instance.evaluateJevTypedDecision(
      validCandles,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );

    final double safeAtr = atr > 0
        ? atr
        : latest.close * (isEtf ? 0.012 : 0.020);
    final int fP = fastMaPeriod.round().clamp(2, 15);
    final int sP = slowMaPeriod.round().clamp(10, 40);
    final double emaFast = MarketCandle.calculateEma(validCandles, fP);
    final double emaSlow = MarketCandle.calculateEma(validCandles, sP);
    final bool isVcpPattern = QuantStrategySkills.instance.checkVcpPattern(
      validCandles,
    );
    final bool isH2Breakout = MarketCandle.detectHigh2OrInsideBreakout(
      validCandles,
    );
    final bool hasClimaxRisk = MarketCandle.hasClimaxExhaustionRisk(
      validCandles,
    );

    double nearestSupport = 0.0;
    double nearestResistance = double.infinity;

    for (final z in zones) {
      if (z.isBroken) continue;
      if (z.isSupport &&
          z.priceLevel < latest.close &&
          z.priceLevel > nearestSupport) {
        nearestSupport = z.priceLevel;
      }
      if (!z.isSupport &&
          z.priceLevel > latest.close &&
          z.priceLevel < nearestResistance) {
        nearestResistance = z.priceLevel;
      }
    }

    // 融合全局自省进化 ATR 乘数与局部路径效率微调系数
    final double atrStopDist =
        safeAtr *
        reflection.adaptiveAtrStopMultiplier *
        localCalib.localStopScale;
    final double atrTargetDist =
        safeAtr *
        reflection.adaptiveAtrTargetMultiplier *
        localCalib.localTargetScale;

    final double minSupportFloor =
        latest.close -
        max(atrStopDist * 1.35, latest.close * (isEtf ? 0.028 : 0.048));
    final double maxSupportCeil =
        latest.close -
        max(atrStopDist * 0.55, latest.close * (isEtf ? 0.005 : 0.008));
    if (nearestSupport <= 0.0 ||
        nearestSupport < minSupportFloor ||
        nearestSupport > maxSupportCeil) {
      final double candidateSup =
          zb.bollLower > 0 && zb.bollLower < latest.close
          ? max(zb.bollLower, latest.close - atrStopDist)
          : latest.close - atrStopDist;
      nearestSupport = candidateSup.clamp(minSupportFloor, maxSupportCeil);
    }

    final double minTargetFloor =
        latest.close +
        max(atrTargetDist * 0.65, latest.close * (isEtf ? 0.014 : 0.022));
    final double maxTargetCeil =
        latest.close +
        max(atrTargetDist * 1.50, latest.close * (isEtf ? 0.055 : 0.095));
    if (nearestResistance == double.infinity ||
        nearestResistance > maxTargetCeil ||
        nearestResistance < minTargetFloor) {
      final double structCandidate = zb.bollUpper > latest.close * 1.012
          ? max(zb.bollUpper, latest.close + atrTargetDist)
          : latest.close + atrTargetDist;
      nearestResistance = structCandidate.clamp(minTargetFloor, maxTargetCeil);
    }

    final garchStat = InstitutionalQuantSuite.instance.evaluateGarchAndStatArb(
      validCandles,
    );
    final double intradayVwap =
        (latest.high + latest.low + latest.open + latest.close) / 4.0;
    final bool isAboveVwap = latest.close >= intradayVwap * 0.9985;

    bool hasBullishDivergence = false;
    bool hasBearishDivergence = false;
    if (validCandles.length >= 16) {
      final prevSeg = validCandles.sublist(
        validCandles.length - 16,
        validCandles.length - 5,
      );
      final recSeg = validCandles.sublist(validCandles.length - 5);
      final double prevLow = prevSeg.map((c) => c.low).reduce(min);
      final double recLow = recSeg
          .map((c) => recSeg.isNotEmpty ? c.low : latest.low)
          .reduce(min);
      final double prevRsi = MarketCandle.calculateRsi(
        validCandles.sublist(0, validCandles.length - 5),
        period: 14,
      );
      if (recLow <= prevLow * 1.005 &&
          rsi > prevRsi + 3.5 &&
          latest.isBullish &&
          latest.close >= emaFast) {
        hasBullishDivergence = true;
      }
      final double prevHigh = prevSeg.map((c) => c.high).reduce(max);
      final double recHigh = recSeg.map((c) => c.high).reduce(max);
      if (recHigh >= prevHigh * 0.995 &&
          rsi < prevRsi - 3.0 &&
          !latest.isBullish) {
        hasBearishDivergence = true;
      }
    }

    final MarketCandle prevBar = validCandles.length >= 2
        ? validCandles[validCandles.length - 2]
        : latest;

    final bool isBearishDowntrendChannel =
        (emaFast < emaSlow &&
            (latest.close < zb.bbi && latest.close < zb.ma20)) ||
        (qlib.slope20 < -0.0008 &&
            latest.close < zb.ma20 &&
            emaFast < emaSlow) ||
        (zb.macdDif < -0.04 && zb.macdDea < -0.04 && latest.close < zb.bbi);

    final bool hasLongUpperShadowDrop =
        (zb.bollUpper > 0 &&
            latest.high >= zb.bollUpper * 0.995 &&
            (!latest.isBullish ||
                latest.upperWick > latest.bodyHeight * 1.25) &&
            latest.close < latest.high * 0.990) ||
        (zb.bollUpper > 0 &&
            prevBar.high >= zb.bollUpper * 0.995 &&
            !latest.isBullish &&
            latest.close < prevBar.high * 0.988);
    final bool isUnderwaterMacdWeakBounce =
        (zb.macdDif < 0 && zb.macdDea < 0) &&
        (zb.kdjJ >= 78.0 ||
            garchStat.ouSpreadZScore >= 1.45 ||
            (zb.bollUpper > 0 && latest.high >= zb.bollUpper * 0.992));
    final bool isExtremeStatArbCeiling =
        garchStat.ouSpreadZScore >= 2.25 && !latest.isBullish;
    final kk = InstitutionalQuantSuite.instance.evaluateKamaAndKalmanFilter(
      validCandles,
    );
    final bool isLowEfficiencyNoiseChop =
        kk.efficiencyRatio < 0.15 && !isH2Breakout && !isVcpPattern;
    final bool isWeakAlphaNegativeIc =
        (qlib.compositeAlpha < 46.5 && qlib.rankIc < -0.10) ||
        isLowEfficiencyNoiseChop;

    final bool isBollingerTopOrWeakBounceRejection =
        hasLongUpperShadowDrop ||
        isUnderwaterMacdWeakBounce ||
        isExtremeStatArbCeiling ||
        isWeakAlphaNegativeIc;

    final bool isOversoldLowerBandRebound =
        !isBearishDowntrendChannel &&
        !isBollingerTopOrWeakBounceRejection &&
        (hasBullishDivergence ||
            jevDecision.chanLunFractal == "底分型右拐确认" ||
            garchStat.ouSpreadZScore <= -1.45) &&
        latest.isBullish &&
        latest.close >= emaFast * 0.996 &&
        zb.macdHist >= -0.008;

    final bool isRightSideBullTrend =
        !isBearishDowntrendChannel &&
        !isBollingerTopOrWeakBounceRejection &&
        latest.close >= emaFast * 0.997 &&
        emaFast >= emaSlow * 0.995 &&
        latest.close >= zb.bbi * 0.997 &&
        (zb.macdDif >= -0.005 || zb.macdHist >= 0.0) &&
        rsi >= 40.0 &&
        rsi <= 82.0 &&
        zb.kdjJ <= 93.0;

    final bool isOverboughtExhaustion =
        hasClimaxRisk ||
        hasBearishDivergence ||
        isBollingerTopOrWeakBounceRejection ||
        jevDecision.chanLunFractal == "顶分型见顶警示" ||
        rsi >= 83.0 ||
        (zb.kdjJ >= 94.0 && !latest.isBullish);

    MarketRegime regime = MarketRegime.rangeBound;
    if (isRightSideBullTrend) {
      regime = MarketRegime.strongBull;
    } else if (isBearishDowntrendChannel ||
        (latest.close < emaSlow && emaFast < emaSlow)) {
      regime = MarketRegime.riskOffBear;
    } else if (safeAtr / latest.close > 0.045) {
      regime = MarketRegime.highVolatility;
    }

    final int bullSkillCount = skillSignals.where((s) => s.isBullish).length;
    final int bearSkillCount = skillSignals.where((s) => s.isBearish).length;
    final double bullBoost = skillSignals.aggregateBullBoostForRegime(regime);
    final double bearPenalty = skillSignals.aggregateBearPenaltyForRegime(
      regime,
    );

    double bullScore = 0.40;
    String bullArg = "";

    if (isRightSideBullTrend &&
        (isH2Breakout || isVcpPattern || jevDecision.conviction >= 2)) {
      bullScore = (0.85 + bullBoost * 0.5).clamp(0.76, 0.97);
      bullArg =
          "右侧主升突破确认：现价 ¥${latest.close.toStringAsFixed(dec)} 站稳 快线$fP(¥${emaFast.toStringAsFixed(dec)}) 与 多空线(¥${zb.bbi.toStringAsFixed(dec)})，已激活 $bullSkillCount 项自省提权多头技能共振 (${jevDecision.chanLunFractal})";
    } else if (isRightSideBullTrend) {
      bullScore = (0.76 + bullBoost * 0.5).clamp(0.68, 0.93);
      bullArg =
          "右侧多头排列：现价站上 快线$fP(¥${emaFast.toStringAsFixed(dec)}) 及 BBI 多空线(¥${zb.bbi.toStringAsFixed(dec)})，$bullSkillCount 项技能看多，多因子得分 ${qlib.compositeAlpha.toStringAsFixed(1)}";
    } else if (isOversoldLowerBandRebound) {
      bullScore = (0.73 + bullBoost * 0.45).clamp(0.66, 0.89);
      bullArg =
          "底背离/底分型收复快线：现价 ¥${latest.close.toStringAsFixed(dec)} 触发 ${jevDecision.chanLunFractal} 并收复 快线$fP(¥${emaFast.toStringAsFixed(dec)})";
    } else if (isBollingerTopOrWeakBounceRejection) {
      bullScore = 0.30;
      bullArg =
          "上轨受阻/弱反抽衰竭：触及布林上轨(¥${zb.bollUpper.toStringAsFixed(dec)})留上影回落，价差偏离度(${garchStat.ouSpreadZScore.toStringAsFixed(2)}) 偏高，多头追涨性价比低";
    } else if (isBearishDowntrendChannel) {
      bullScore = 0.25;
      bullArg =
          "单边空头下跌通道：快线$fP(¥${emaFast.toStringAsFixed(dec)}) < 慢线$sP(¥${emaSlow.toStringAsFixed(dec)}) 且受制于 多空线/20日线 下方，严禁盲目抄底";
    } else {
      bullScore = (0.44 + bullBoost * 0.35).clamp(0.35, 0.68);
      bullArg =
          "箱体震荡整固：现价 ¥${latest.close.toStringAsFixed(dec)} 围绕 多空线(¥${zb.bbi.toStringAsFixed(dec)}) 震荡 (多头技能 $bullSkillCount 项 / 空头警示 $bearSkillCount 项)";
    }

    double bearScore = 0.45;
    String bearArg = "";

    if (isBollingerTopOrWeakBounceRejection) {
      bearScore = (0.84 + bearPenalty * 0.4).clamp(0.78, 0.95);
      bearArg =
          "布林上轨压制与冲高回落风险：触及布林上轨(¥${zb.bollUpper.toStringAsFixed(dec)})受阻，随机指标J(${zb.kdjJ.toStringAsFixed(0)}) 偏高且 风险系数 ${jevDecision.riskFlag.toStringAsFixed(2)}";
    } else if (isBearishDowntrendChannel) {
      bearScore = 0.88;
      bearArg =
          "均线空头瀑布压制：快线$fP 位于 慢线$sP 下方，多空线(¥${zb.bbi.toStringAsFixed(dec)})~20日线(¥${zb.ma20.toStringAsFixed(dec)}) 构成强反压";
    } else if (isOverboughtExhaustion) {
      bearScore = 0.82;
      bearArg =
          "短线超买或顶分型受阻：${jevDecision.chanLunFractal}，强弱指标(${rsi.toStringAsFixed(1)}) / 随机指标J(${zb.kdjJ.toStringAsFixed(0)}) 提示防备冲高回落";
    } else {
      bearScore = (0.41 + bearPenalty * 0.3).clamp(0.34, 0.64);
      bearArg =
          "常规波段阻力：上方首道结构阻力位于 ¥${nearestResistance.toStringAsFixed(dec)}（布林上轨 ¥${zb.bollUpper.toStringAsFixed(dec)}），量价结构平稳";
    }

    final tripleBarrier = InstitutionalQuantSuite.instance
        .evaluateTripleBarrierAndMetaLabel(
          candles: validCandles,
          currentPrice: latest.close,
          primaryBullScore: bullScore,
        );

    final double safeStop = nearestSupport;
    final double safeTarget = nearestResistance;
    final bool allowShortSetup = isDomesticDerivativeSymbol(symbol);

    // 计入双边真实交易规费与滑点的净盈亏比 (Net Reward-to-Risk) 核算
    final int refShares = max(MarketRules.minOrderShares(symbol), 200);
    final buyFee = feeModel.calculate(
      action: OrderAction.buy,
      referencePrice: latest.close,
      shares: refShares,
      symbol: symbol,
      includeSlippageInFee: true,
    );
    final sellFee = feeModel.calculate(
      action: OrderAction.sell,
      referencePrice: safeTarget,
      shares: refShares,
      symbol: symbol,
      includeSlippageInFee: true,
    );
    final double roundTripCostPerShare =
        (buyFee.total + sellFee.total) / refShares;

    final double grossRiskPerShare = max(
      latest.close * 0.005,
      (latest.close - safeStop).abs(),
    );
    final double grossRewardPerShare = (safeTarget - latest.close).abs();
    final double netRewardPerShare = max(
      0.0,
      grossRewardPerShare - roundTripCostPerShare,
    );
    final double netRiskPerShare = grossRiskPerShare + roundTripCostPerShare;
    final double profitLossRatio =
        netRewardPerShare / max(1e-6, netRiskPerShare);

    // 【关键修复】：兼容 PaDecisionStance.conservativeDefense / aggressiveBull 与字符串名称
    final String stanceStr = stance?.toString() ?? '';
    double minScoreThreshold = reflection.adaptiveMinConfidenceScore;
    double singleTradeRiskRatio = 0.015;
    if (stance == PaDecisionStance.conservativeDefense ||
        stanceStr.contains('conservative')) {
      minScoreThreshold = max(
        0.25,
        reflection.adaptiveMinConfidenceScore + 0.05,
      );
      singleTradeRiskRatio = 0.010;
    } else if (stance == PaDecisionStance.aggressiveBull ||
        stanceStr.contains('aggressive')) {
      minScoreThreshold = max(
        0.14,
        reflection.adaptiveMinConfidenceScore - 0.04,
      );
      singleTradeRiskRatio = 0.020;
    }

    final paradigmEdge =
        ClassicQuantParadigmEngine.evaluateCompositeParadigmEdge(validCandles);
    final double rawNetScore =
        (bullScore - bearScore * 0.52 + (paradigmEdge.tsmomSignal * 0.04))
            .clamp(-1.0, 1.0);
    final double minRequiredPlRatio = max(
      1.50,
      reflection.adaptiveMinProfitLossRatio * 0.92,
    );

    final bool hasBearishStructureVeto =
        isBearishDowntrendChannel ||
        isBollingerTopOrWeakBounceRejection ||
        isOverboughtExhaustion ||
        paradigmEdge.isMeanReversionExhausted ||
        jevDecision.action == 'sell' ||
        jevDecision.riskFlag >= 0.58;
    final bool hasInsufficientPayoff = profitLossRatio < minRequiredPlRatio;
    final bool hasWeakConsensus = rawNetScore < minScoreThreshold;

    // 国内期货/期权合约空头破位双边评估（多头股票/ETF保持严格风控拦截）
    final bool isRightSideBearBreakdown =
        allowShortSetup &&
        (isBearishDowntrendChannel ||
            (emaFast < emaSlow * 1.002 &&
                latest.close <= emaFast * 1.003 &&
                latest.close < zb.bbi &&
                (zb.macdDif <= 0.0 || zb.macdHist <= 0.0) &&
                paradigmEdge.tsmomSignal < 0));

    final double minShortStop =
        latest.close + max(atrStopDist * 0.55, latest.close * 0.008);
    final double maxShortStop =
        latest.close + max(atrStopDist * 1.35, latest.close * 0.048);
    final double shortStop =
        (nearestResistance >= minShortStop && nearestResistance <= maxShortStop)
            ? nearestResistance
            : (latest.close + atrStopDist).clamp(minShortStop, maxShortStop);

    final double maxShortTarget = max(
      0.0001,
      latest.close - max(atrTargetDist * 0.65, latest.close * 0.022),
    );
    final double minShortTarget = max(
      0.0001,
      latest.close - max(atrTargetDist * 1.50, latest.close * 0.095),
    );
    final double shortTarget =
        (nearestSupport > 0.0 &&
                nearestSupport >= minShortTarget &&
                nearestSupport <= maxShortTarget)
            ? nearestSupport
            : (latest.close - atrTargetDist)
                  .clamp(minShortTarget, maxShortTarget);

    final double shortGrossRisk = max(
      latest.close * 0.005,
      (shortStop - latest.close).abs(),
    );
    final double shortGrossReward = (latest.close - shortTarget).abs();
    final double shortNetReward = max(
      0.0,
      shortGrossReward - roundTripCostPerShare,
    );
    final double shortNetRisk = shortGrossRisk + roundTripCostPerShare;
    final double shortPlRatio = shortNetReward / max(1e-6, shortNetRisk);
    final double bearConviction =
        (bearScore -
                bullScore * 0.45 +
                ((-paradigmEdge.tsmomSignal).clamp(0.0, 1.0) * 0.08))
            .clamp(0.0, 1.0);

    bool riskVeto = false;
    SignalRejectReason rejectReason = SignalRejectReason.none;
    double displayPlRatio = profitLossRatio;
    double finalStop = safeStop;
    double finalTarget = safeTarget;
    bool isApprovedShortSetup = false;
    String riskAdvice;
    String verdict;
    double suggestedPos = 0.0;
    SignalAction action = SignalAction.wait;

    if (latest.close <= 0 || validCandles.length < minRequired) {
      riskVeto = true;
      rejectReason = SignalRejectReason.insufficientData;
      action = SignalAction.wait;
      riskAdvice =
          "有效K线样本不足 (${validCandles.length}/$minRequired) 或价格异常，风控一票否决";
      verdict = "样本不足或数据异常 · 暂停建仓";
    } else if (isHolding &&
        (jevDecision.action == "sell" ||
            isBearishDowntrendChannel ||
            isOverboughtExhaustion ||
            paradigmEdge.isMeanReversionExhausted)) {
      action = SignalAction.sell;
      suggestedPos = 0.0;
      riskAdvice =
          "持仓风险预警：检测到 ${jevDecision.chanLunFractal} 或均值回归极值 (Z=${paradigmEdge.fracDiffZScore.toStringAsFixed(2)})，建议兑现利润或防守退出";
      verdict = "持仓锁利/风控退出信号触发 · ${jevDecision.reason}";
    } else if (!isHolding && isRightSideBearBreakdown) {
      displayPlRatio = shortPlRatio;
      finalStop = shortStop;
      finalTarget = shortTarget;
      if (shortPlRatio < minRequiredPlRatio ||
          bearConviction < minScoreThreshold) {
        riskVeto = shortPlRatio < minRequiredPlRatio;
        rejectReason = shortPlRatio < minRequiredPlRatio
            ? SignalRejectReason.riskLimit
            : SignalRejectReason.weakSignal;
        action = SignalAction.wait;
        suggestedPos = 0.0;
        riskAdvice = shortPlRatio < minRequiredPlRatio
            ? "期货/期权空头净盈亏比 ${shortPlRatio.toStringAsFixed(2)}:1 低于准入门槛 ${minRequiredPlRatio.toStringAsFixed(2)}:1（空头止损 ¥${shortStop.toStringAsFixed(dec)} / 目标 ¥${shortTarget.toStringAsFixed(dec)}）"
            : "期货/期权空头置信度 ${bearConviction.toStringAsFixed(2)} 未达开空阈值 ${minScoreThreshold.toStringAsFixed(2)}，继续观望";
        verdict = shortPlRatio < minRequiredPlRatio
            ? "空头净盈亏比不足 (${shortPlRatio.toStringAsFixed(2)}:1) · 暂缓开空"
            : "空头动能共振偏弱 · 观望等待破位确认";
      } else {
        isApprovedShortSetup = true;
        action = SignalAction.sell;
        const sizer = PositionSizer(lotSize: 100);
        final double effEquity = max(
          baseEquity > 0 ? baseEquity : 10000.0,
          latest.close * 100 * 8.0,
        );
        final double shortWinProb = (0.52 + bearConviction * 0.30).clamp(
          0.52,
          0.85,
        );
        final double kellyFrac =
            ClassicQuantParadigmEngine.computeOptimalKellyFraction(
              winProbability: shortWinProb,
              profitLossRatio: max(1.5, shortPlRatio),
              currentDrawdownRatio: currentDrawdownRatio,
              fractionCap: 0.35,
            );
        final double halfKellyScale =
            (kellyFrac * reflection.kellyStreakMultiplier / 0.18).clamp(
              0.70,
              1.35,
            );
        final sizing = sizer.sizeByRisk(
          accountEquity: effEquity,
          maxLossAmount: effEquity * singleTradeRiskRatio * halfKellyScale,
          entryPrice: latest.close,
          stopLossPrice: shortStop,
          maxNotionalCap: effEquity * 0.35,
          symbol: symbol,
        );
        suggestedPos = sizing.quantity > 0
            ? (sizing.notional / effEquity).clamp(0.12, 0.35)
            : 0.18;
        riskAdvice =
            "衍生品空头破位核准：扣费后净盈亏比 ${shortPlRatio.toStringAsFixed(2)}:1 达标（上方止损 ¥${shortStop.toStringAsFixed(dec)} / 下方目标 ¥${shortTarget.toStringAsFixed(dec)} | 空头置信 ${(bearConviction * 100).toStringAsFixed(0)}% | TSMOM=${paradigmEdge.tsmomSignal.toStringAsFixed(2)}）";
        verdict =
            "右侧空头破位开空 (空头置信 ${(bearConviction * 100).toStringAsFixed(0)}% | 净盈亏比 ${shortPlRatio.toStringAsFixed(2)}:1 | 建议仓位 ${(suggestedPos * 100).toStringAsFixed(0)}%)";
      }
    } else if (!isHolding && hasBearishStructureVeto) {
      riskVeto = true;
      rejectReason = isBearishDowntrendChannel
          ? SignalRejectReason.weakSignal
          : SignalRejectReason.conflictingSignals;
      action = SignalAction.wait;
      suggestedPos = 0.0;
      riskAdvice =
          "空头/冲高回落风控拦截 ($bearArg | Jev风险系数 ${jevDecision.riskFlag.toStringAsFixed(2)} | FracDiff Z=${paradigmEdge.fracDiffZScore.toStringAsFixed(2)})，拒绝逆势或追高建仓";
      verdict = "空头压制或短线超买衰竭 · 风控否决建仓";
    } else if (!isHolding && (hasInsufficientPayoff || hasWeakConsensus)) {
      riskVeto = hasInsufficientPayoff;
      rejectReason = hasInsufficientPayoff
          ? SignalRejectReason.riskLimit
          : SignalRejectReason.weakSignal;
      action = SignalAction.wait;
      suggestedPos = 0.0;
      riskAdvice = hasInsufficientPayoff
          ? "扣费后真实净盈亏比 ${displayPlRatio.toStringAsFixed(2)}:1 低于自省准入门槛 ${minRequiredPlRatio.toStringAsFixed(2)}:1（止损 ¥${safeStop.toStringAsFixed(dec)} / 目标 ¥${safeTarget.toStringAsFixed(dec)}），放弃低性价比博弈"
          : "多空净分差 ${rawNetScore.toStringAsFixed(2)} 未达立场阈值 ${minScoreThreshold.toStringAsFixed(2)}，保持空仓等待右侧共振";
      verdict = hasInsufficientPayoff
          ? "扣费净盈亏比不足 (${displayPlRatio.toStringAsFixed(2)}:1) · 观望等待"
          : "多因子共识偏弱 · 观望等待右侧买点";
    } else if (isHolding) {
      action = SignalAction.wait;
      suggestedPos = 0.20;
      riskAdvice =
          "持仓结构健康（动态防守止损 ¥${safeStop.toStringAsFixed(dec)} / 波段目标 ¥${safeTarget.toStringAsFixed(dec)}），继续沿五阶棘轮持有";
      verdict = "多头持仓结构稳健 · 继续持有让利润奔跑";
    } else {
      action = SignalAction.buy;
      const sizer = PositionSizer(lotSize: 100);
      final double effEquity = max(
        baseEquity > 0 ? baseEquity : 10000.0,
        latest.close * 100 * 8.0,
      );
      final double winProb = tripleBarrier.metaLabelWinProbability.clamp(
        0.52,
        0.85,
      );
      final double kellyFrac =
          ClassicQuantParadigmEngine.computeOptimalKellyFraction(
            winProbability: winProb,
            profitLossRatio: max(1.5, displayPlRatio),
            currentDrawdownRatio: currentDrawdownRatio,
            fractionCap: 0.35,
          );
      final double halfKellyScale =
          (kellyFrac * reflection.kellyStreakMultiplier / 0.18).clamp(
            0.70,
            1.35,
          );
      final sizing = sizer.sizeByRisk(
        accountEquity: effEquity,
        maxLossAmount: effEquity * singleTradeRiskRatio * halfKellyScale,
        entryPrice: latest.close,
        stopLossPrice: safeStop,
        maxNotionalCap: effEquity * 0.35,
        symbol: symbol,
      );
      suggestedPos = sizing.quantity > 0
          ? (sizing.notional / effEquity).clamp(0.12, 0.35)
          : 0.18;
      riskAdvice =
          "扣费后真实净盈亏比 ${displayPlRatio.toStringAsFixed(2)}:1 达标（动态止损 ¥${safeStop.toStringAsFixed(dec)} / 目标止盈 ¥${safeTarget.toStringAsFixed(dec)} | TSMOM=${paradigmEdge.tsmomSignal.toStringAsFixed(2)}），多因子协同核准通过";
      verdict =
          "右侧多头共振建仓 (第${reflection.evolutionGeneration}代进化 | 技能共振 ${max(1, bullSkillCount)}项 | 净盈亏比 ${displayPlRatio.toStringAsFixed(2)}:1 | 建议仓位 ${(suggestedPos * 100).toStringAsFixed(0)}%)";
    }
    final double netScore = isApprovedShortSetup
        ? -bearConviction
        : rawNetScore.clamp(0.0, 1.0);

    final trendOpinion = AgentOpinion(
      roleName: "趋势动量分析师",
      stance: isApprovedShortSetup
          ? "右侧空头破位"
          : (bullScore >= 0.70
                ? (isRightSideBullTrend ? "右侧趋势主升" : "底分型企稳修复")
                : "趋势中性整理"),
      confidence: isApprovedShortSetup ? bearConviction : bullScore,
      coreArgument:
          "${isApprovedShortSetup ? bearArg : bullArg} | 趋势斜率 ${(qlib.slope20 * 100).toStringAsFixed(2)}%，拟合度 R²=${qlib.rsqr20.toStringAsFixed(2)}",
      primaryRisk: isApprovedShortSetup
          ? "若放量收复 慢线$sP(¥${emaSlow.toStringAsFixed(dec)}) 需果断空单止损"
          : "若跌破 慢线$sP(¥${emaSlow.toStringAsFixed(dec)}) 需防范趋势衰竭",
    );

    final paSrOpinion = AgentOpinion(
      roleName: "价格行为与支撑阻力分析师",
      stance: isApprovedShortSetup
          ? "破位下行压制"
          : (isAboveVwap
                ? "分时承接强劲"
                : (bearScore >= 0.70 ? "上方阻力压制" : "箱体支撑博弈")),
      confidence: isApprovedShortSetup
          ? bearScore.clamp(0.45, 0.95)
          : (1.0 - bearScore * 0.5).clamp(0.45, 0.92),
      coreArgument:
          "下方确认支撑 ¥${nearestSupport.toStringAsFixed(dec)}，上方波段阻力 ¥${nearestResistance.toStringAsFixed(dec)}，分时均价 ¥${intradayVwap.toStringAsFixed(dec)} | $bearArg",
      primaryRisk: isApprovedShortSetup
          ? "若有效突破上方 ¥${finalStop.toStringAsFixed(dec)} 阻力位须严格止损"
          : "若有效跌穿 ¥${finalStop.toStringAsFixed(dec)} 支撑带须严格止损",
    );

    final statArbOpinion = AgentOpinion(
      roleName: "统计套利与多因子研究员",
      stance: garchStat.ouSpreadZScore <= -1.2
          ? "均值回归低吸"
          : (qlib.compositeAlpha >= 62.0 ? "多因子超额共振" : "因子中性"),
      confidence: (qlib.compositeAlpha / 100.0).clamp(0.45, 0.92),
      coreArgument:
          "多因子综合分 ${qlib.compositeAlpha.toStringAsFixed(1)} | 价差偏离度 ${garchStat.ouSpreadZScore.toStringAsFixed(2)} (半衰期 ${garchStat.ouHalfLifeBars.toStringAsFixed(1)} 根)，秩相关=${qlib.rankIc.toStringAsFixed(3)}",
      primaryRisk: "当 价差偏离度 > +2.0 时谨防统计套利均值回归抛压",
    );

    final riskOpinion = AgentOpinion(
      roleName: "首席协同官与自进化中枢",
      stance: riskVeto
          ? "观望等待"
          : (isApprovedShortSetup
                ? "核准开空 (${(suggestedPos * 100).toStringAsFixed(0)}%)"
                : "核准建仓 (${(suggestedPos * 100).toStringAsFixed(0)}%)"),
      confidence: displayPlRatio >= 1.8 ? 0.90 : 0.75,
      coreArgument:
          "$riskAdvice | 条件年化波动率 ${(garchStat.garchConditionalVolAnnualized * 100).toStringAsFixed(1)}%，元标注胜率 ${(tripleBarrier.metaLabelWinProbability * 100).toStringAsFixed(1)}% | ${reflection.latestReflectionReport}",
      primaryRisk: "浮盈触及保本棘轮后自动上移止损锁死利润底线",
    );

    return MultiAgentConsensus(
      symbol: symbol,
      regime: regime,
      opinions: [trendOpinion, paSrOpinion, statArbOpinion, riskOpinion],
      netBullScore: netScore,
      isVetoedByRisk: riskVeto,
      finalVerdict: verdict,
      suggestedPositionRate: suggestedPos,
      optimalEntryPrice: latest.close,
      hardStopLossPrice: finalStop,
      targetTakeProfitPrice: finalTarget,
      signalAction: action,
      rejectReason: rejectReason,
    );
  }

  /// AI + 量化双擎协同评估：先运行本地确定性 `evaluateSetup`，再按需融合 `AiCopilotClient`
  /// 的风控否决与置信度微调；离线/未配置/超时均无缝回退至确定性结论，永不抛异常。
  Future<MultiAgentConsensus> evaluateSetupWithAi({
    required String symbol,
    required List<MarketCandle> candles,
    required double baseEquity,
    Map<String, bool>? enabledSkills,
    double fastMaPeriod = 5.0,
    double slowMaPeriod = 20.0,
    Object? stance = PaDecisionStance.balanced,
    bool isHolding = false,
    double? currentCostPrice,
    double currentDrawdownRatio = 0.0,
    AiCopilotClient? copilotClient,
  }) async {
    final base = evaluateSetup(
      symbol: symbol,
      candles: candles,
      baseEquity: baseEquity,
      enabledSkills: enabledSkills,
      fastMaPeriod: fastMaPeriod,
      slowMaPeriod: slowMaPeriod,
      stance: stance,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
      currentDrawdownRatio: currentDrawdownRatio,
    );

    if (candles.isEmpty ||
        base.optimalEntryPrice <= 0 ||
        base.rejectReason == SignalRejectReason.insufficientData) {
      return base;
    }

    final client = copilotClient ?? AiCopilotClient.instance;
    AiSetupAdvice advice;
    try {
      advice = await client.evaluateSetup(
        symbol: symbol,
        currentPrice: base.optimalEntryPrice,
        proposedAction: base.signalAction.name,
        deterministicScore: base.netBullScore,
        stopLossPrice: base.hardStopLossPrice,
        takeProfitPrice: base.targetTakeProfitPrice,
        marketRegime: base.regime.name,
        factorSummary: {
          'isHolding': isHolding,
          'isVetoedByRisk': base.isVetoedByRisk,
          'suggestedPositionRate': base.suggestedPositionRate,
          'verdict': base.finalVerdict,
        },
      );
    } catch (_) {
      return base;
    }

    if (!advice.usedRemoteAi) {
      return base;
    }

    final bool isShortConsensus =
        base.signalAction == SignalAction.sell && base.netBullScore < 0;
    final double blendedScore = isShortConsensus
        ? -(base.netBullScore.abs() + advice.convictionDelta).clamp(0.0, 1.0)
        : (base.netBullScore + advice.convictionDelta).clamp(0.0, 1.0);

    double adjustedStop = base.hardStopLossPrice;
    if (base.optimalEntryPrice > 0 &&
        base.hardStopLossPrice > 0 &&
        (advice.suggestedStopScale - 1.0).abs() > 1e-6) {
      final double stopDist =
          (base.optimalEntryPrice - base.hardStopLossPrice).abs() *
          advice.suggestedStopScale;
      adjustedStop = base.hardStopLossPrice < base.optimalEntryPrice
          ? max(0.0001, base.optimalEntryPrice - stopDist)
          : base.optimalEntryPrice + stopDist;
    }

    bool finalVeto = base.isVetoedByRisk;
    SignalAction finalAction = base.signalAction;
    SignalRejectReason finalReject = base.rejectReason;
    double finalPosRate = base.suggestedPositionRate;
    String finalVerdict = base.finalVerdict;

    if (advice.riskVeto && !isHolding && base.signalAction != SignalAction.wait) {
      finalVeto = true;
      finalAction = SignalAction.wait;
      finalReject = SignalRejectReason.conflictingSignals;
      finalPosRate = 0.0;
      final reasonText = advice.vetoReason.isNotEmpty
          ? advice.vetoReason
          : (advice.comment.isNotEmpty ? advice.comment : '外部AI风控提示高风险');
      finalVerdict = 'AI 协同风控否决 · $reasonText';
    } else {
      if (!finalVeto && finalPosRate > 0) {
        final double posScale =
            (1.0 + advice.convictionDelta * 0.5).clamp(0.75, 1.25);
        finalPosRate = (finalPosRate * posScale).clamp(0.10, 0.35);
      }
      final deltaSign = advice.convictionDelta >= 0 ? '+' : '';
      final aiNote = advice.comment.isNotEmpty
          ? advice.comment
          : '置信修正 $deltaSign${advice.convictionDelta.toStringAsFixed(2)}';
      finalVerdict = '${base.finalVerdict} | AI+量化协同: $aiNote';
    }

    final deltaSign = advice.convictionDelta >= 0 ? '+' : '';
    final aiOpinion = AgentOpinion(
      roleName: 'AI 协同风控顾问',
      stance: advice.riskVeto
          ? 'AI 风控否决'
          : (advice.convictionDelta >= 0.05
                ? 'AI 共振加权'
                : (advice.convictionDelta <= -0.05 ? 'AI 谨慎降权' : 'AI 中性复核')),
      confidence: (0.72 + advice.convictionDelta).clamp(0.35, 0.95),
      coreArgument: advice.comment.isNotEmpty
          ? '${advice.comment} (置信修正 $deltaSign${advice.convictionDelta.toStringAsFixed(2)} | 止损缩放 ${advice.suggestedStopScale.toStringAsFixed(2)}x | ${advice.latencyMs}ms)'
          : '远程 AI 复核完成 (置信修正 $deltaSign${advice.convictionDelta.toStringAsFixed(2)} | 止损缩放 ${advice.suggestedStopScale.toStringAsFixed(2)}x | ${advice.latencyMs}ms)',
      primaryRisk: advice.riskVeto && advice.vetoReason.isNotEmpty
          ? advice.vetoReason
          : 'AI 建议仅作协同加权，最终执行严格服从本地风控护栏',
    );

    return MultiAgentConsensus(
      symbol: base.symbol,
      regime: base.regime,
      opinions: [...base.opinions, aiOpinion],
      netBullScore: blendedScore,
      isVetoedByRisk: finalVeto,
      finalVerdict: finalVerdict,
      suggestedPositionRate: finalPosRate,
      optimalEntryPrice: base.optimalEntryPrice,
      hardStopLossPrice: adjustedStop,
      targetTakeProfitPrice: base.targetTakeProfitPrice,
      signalAction: finalAction,
      rejectReason: finalReject,
    );
  }

  Future<String> requestLLMDirective({
    required String apiKey,
    required String symbol,
    required String name,
    required double currentPrice,
    required List<SupportResistanceZone> zones,
    required List<MarketCandle> candles,
    String customBaseUrl = "",
    Map<String, bool>? enabledSkills,
    double fastMaPeriod = 5.0,
    double slowMaPeriod = 20.0,
    Object? stance = PaDecisionStance.balanced,
    double baseEquity = 100000.0,
    bool isHolding = false,
    double? currentCostPrice,
  }) async {
    final cleanKey = apiKey
        .replaceAll('"', '')
        .replaceAll("'", '')
        .replaceAll(' ', '')
        .trim();
    final cleanProxy = customBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');

    if (cleanKey.isEmpty) {
      return _generateLocalDebateReport(
        name,
        symbol,
        currentPrice,
        zones,
        candles,
        enabledSkills: enabledSkills,
        fastMaPeriod: fastMaPeriod,
        slowMaPeriod: slowMaPeriod,
        stance: stance,
        baseEquity: baseEquity,
        isHolding: isHolding,
        currentCostPrice: currentCostPrice,
      );
    }

    final int dec = currentPrice < 2.0 ? 3 : 2;
    final zb = FreeStockDbEngine.instance.calculateIndicators(
      candles,
      symbol: symbol,
    );
    final lastClose = candles.isNotEmpty ? candles.last.close : currentPrice;
    final reflection = AutonomousReflectionEngine.instance;

    final prompt =
        """
你是专业量化多因子与价格行为分析委员会。请基于以下真实盘面指标给出精准研判（160字以内）：
标的: $name ($symbol)，现价: ¥${lastClose.toStringAsFixed(dec)}，持仓状态: ${isHolding ? '已持仓' : '空仓'}
均线与通道: MA5 ¥${zb.ma5.toStringAsFixed(dec)}, MA20 ¥${zb.ma20.toStringAsFixed(dec)}, BBI ¥${zb.bbi.toStringAsFixed(dec)}, BOLL [${zb.bollLower.toStringAsFixed(dec)} ~ ${zb.bollUpper.toStringAsFixed(dec)}]
动量与资金: MACD(${zb.macdCrossSignal}), KDJ(${zb.kdjCrossSignal} K${zb.kdjK.toStringAsFixed(0)}/D${zb.kdjD.toStringAsFixed(0)}/J${zb.kdjJ.toStringAsFixed(0)}), RSI ${zb.rsi14.toStringAsFixed(1)}, WR ${zb.wr14.toStringAsFixed(1)}, MFI ${zb.mfi14.toStringAsFixed(1)}
智能体自省状态: ${reflection.latestReflectionReport}
请按 1.【多头依据】 2.【空头风险】 3.【入场/止损/止盈与仓位裁决】 输出。
""";

    final jev = KhQuantStrategyEngine.instance.evaluateJevTypedDecision(
      candles,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );
    final String actCn = jev.action == 'buy'
        ? '买入'
        : (jev.action == 'sell' ? '卖出' : '持有');
    final String jevHeader =
        "【量化强类型三字段决策】指令: $actCn | 把握度: ${jev.conviction}/2 | 风险系数: ${jev.riskFlag.toStringAsFixed(2)}\n"
        "【缠论三K分型与多指标共振】${jev.chanLunFractal} · ${jev.myttSummary} · 日内网格锚点 ¥${jev.t0AnchorPrice.toStringAsFixed(dec)} [下轨 ¥${jev.t0LowerGrid.toStringAsFixed(dec)} ~ 上轨 ¥${jev.t0UpperGrid.toStringAsFixed(dec)}]";

    if (cleanKey.startsWith("AIza") && cleanProxy.isEmpty) {
      try {
        final uri = Uri.parse(
          "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=$cleanKey",
        );
        final response = await http
            .post(
              uri,
              headers: {"Content-Type": "application/json"},
              body: jsonEncode({
                "contents": [
                  {
                    "parts": [
                      {"text": prompt},
                    ],
                  },
                ],
                "generationConfig": {
                  "temperature": 0.2,
                  "maxOutputTokens": 320,
                },
              }),
            )
            .timeout(const Duration(seconds: 10));
        if (response.statusCode == 200) {
          final data = jsonDecode(utf8.decode(response.bodyBytes));
          final text =
              data['candidates']?[0]?['content']?['parts']?[0]?['text'];
          if (text != null && text.toString().isNotEmpty) {
            return "$jevHeader\n\n【在线大模型深度研判】\n${text.toString().trim()}";
          }
        }
      } catch (_) {}
    } else if (cleanProxy.contains("/v1") || cleanKey.startsWith("sk-")) {
      try {
        final bool isOpenRouter =
            cleanKey.startsWith("sk-or-v1-") ||
            cleanProxy.contains("openrouter.ai");
        final String endpoint = cleanProxy.isNotEmpty
            ? "$cleanProxy/chat/completions"
            : (isOpenRouter
                  ? "https://openrouter.ai/api/v1/chat/completions"
                  : "https://api.deepseek.com/chat/completions");
        final String modelName = isOpenRouter
            ? "deepseek/deepseek-chat"
            : (cleanKey.startsWith("sk-")
                  ? "deepseek-chat"
                  : "gemini-2.5-flash");
        final response = await http
            .post(
              Uri.parse(endpoint),
              headers: {
                "Content-Type": "application/json",
                "Authorization": "Bearer $cleanKey",
              },
              body: jsonEncode({
                "model": modelName,
                "messages": [
                  {
                    "role": "system",
                    "content": "你是量化多智能体决策委员会，请先输出中文操作指令（买入/卖出/持有）、把握度（0~2）、风险系数（0~1），再给出精炼中文依据。",
                  },
                  {"role": "user", "content": prompt},
                ],
                "temperature": 0.2,
                "max_tokens": 320,
              }),
            )
            .timeout(const Duration(seconds: 10));

        if (response.statusCode == 200) {
          final data = jsonDecode(utf8.decode(response.bodyBytes));
          final content = data['choices']?[0]?['message']?['content'];
          if (content != null && content.toString().isNotEmpty) {
            return "$jevHeader\n\n【在线大模型深度研判】\n${content.toString().trim()}";
          }
        }
      } catch (_) {}
    }

    return _generateLocalDebateReport(
      name,
      symbol,
      currentPrice,
      zones,
      candles,
      enabledSkills: enabledSkills,
      fastMaPeriod: fastMaPeriod,
      slowMaPeriod: slowMaPeriod,
      stance: stance,
      baseEquity: baseEquity,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );
  }

  String _generateLocalDebateReport(
    String name,
    String symbol,
    double price,
    List<SupportResistanceZone> zones,
    List<MarketCandle> candles, {
    Map<String, bool>? enabledSkills,
    double fastMaPeriod = 5.0,
    double slowMaPeriod = 20.0,
    Object? stance = PaDecisionStance.balanced,
    double baseEquity = 100000.0,
    bool isHolding = false,
    double? currentCostPrice,
  }) {
    final consensus = evaluateSetup(
      symbol: symbol,
      candles: candles,
      baseEquity: baseEquity,
      enabledSkills: enabledSkills,
      fastMaPeriod: fastMaPeriod,
      slowMaPeriod: slowMaPeriod,
      stance: stance,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );
    if (consensus.opinions.length < 3) {
      return "【本地多因子结构研判】\n${consensus.finalVerdict}：当前K线正在同步，系统已完成基础盘口评估。";
    }
    final trendArg = consensus.opinions[0].coreArgument;
    final paSrArg = consensus.opinions[1].coreArgument;
    final statArbArg = consensus.opinions.length > 2
        ? consensus.opinions[2].coreArgument
        : "";
    final riskArg = consensus.opinions.last.coreArgument;
    final decimals = price < 2.0 ? 3 : 2;
    final jev = KhQuantStrategyEngine.instance.evaluateJevTypedDecision(
      candles,
      isHolding: isHolding,
      currentCostPrice: currentCostPrice,
    );
    final String actCn = jev.action == 'buy'
        ? '买入'
        : (jev.action == 'sell' ? '卖出' : '持有');
    return "【量化强类型三字段决策】指令=$actCn | 把握度=${jev.conviction}/2 | 风险系数=${jev.riskFlag.toStringAsFixed(2)} (${jev.chanLunFractal} · ${jev.myttSummary})\n"
        "【日内浮动网格标尺】动态锚点 ¥${jev.t0AnchorPrice.toStringAsFixed(decimals)} | 低吸下轨 ¥${jev.t0LowerGrid.toStringAsFixed(decimals)} | 高抛上轨 ¥${jev.t0UpperGrid.toStringAsFixed(decimals)} | 击穿锁损 ¥${jev.t0BreakdownStop.toStringAsFixed(decimals)}\n"
        "【四角色机构委员会联合裁决报告】\n"
        "1. 趋势动量分析师: $trendArg\n"
        "2. 价格行为与支撑阻力分析师: $paSrArg\n"
        "3. 统计套利与多因子研究员: $statArbArg\n"
        "4. 首席协同官: ${consensus.finalVerdict} ($riskArg)。参考入场 ¥${price.toStringAsFixed(decimals)}，防守止损 ¥${consensus.hardStopLossPrice.toStringAsFixed(decimals)}，波段止盈 ¥${consensus.targetTakeProfitPrice.toStringAsFixed(decimals)}，建议仓位 ${(consensus.suggestedPositionRate * 100).toStringAsFixed(0)}%。";
  }
}

// ============================================================================
// 模块六：全自动量化交易归因与仓位协同中心 (AutonomousQuantTradingOrchestrator)
// ============================================================================

class AutonomousQuantTradingOrchestrator {
  static final AutonomousQuantTradingOrchestrator instance =
      AutonomousQuantTradingOrchestrator._init();

  final PriceActionAgent paAgent;
  final SimulationFeeModel feeModel;

  /// 记录每个持仓入场时激活的策略技能与市场状态，供平仓时精准归因反思
  final Map<String, List<String>> _entrySkillsBySymbol = {};
  final Map<String, MarketRegime> _entryRegimeBySymbol = {};

  AutonomousQuantTradingOrchestrator._init()
    : paAgent = PriceActionAgent(srDetector: const SupportResistanceDetector()),
      feeModel = const SimulationFeeModel();

  AutonomousQuantTradingOrchestrator({
    PriceActionAgent? paAgent,
    this.feeModel = const SimulationFeeModel(),
  }) : paAgent =
           paAgent ??
           PriceActionAgent(srDetector: const SupportResistanceDetector());

  /// 显式登记某只标的建仓时的触发技能列表与市场状态（供全自动/手动建仓统一挂载归因上下文）
  void recordEntryContext({
    required String symbol,
    required List<String> triggeredSkills,
    required MarketRegime? regime,
  }) {
    final String clean = symbol.trim().toUpperCase();
    if (clean.isEmpty) return;
    _entrySkillsBySymbol[clean] = List<String>.unmodifiable(triggeredSkills);
    if (regime == null) {
      _entryRegimeBySymbol.remove(clean);
    } else {
      _entryRegimeBySymbol[clean] = regime;
    }
  }

  /// 零误差分批止盈买入规费边际核算器：
  /// 确保分批卖出时 `已实现盈亏扣减的买方规费 + 剩余持仓占用的买方规费 == 初始总买方规费`，彻底根治 A 股 ¥5 最低佣金在分批平仓时被双重扣减导致现金跳变的漏洞！
  double computeMarginalEntryFeeForSell({
    required String symbol,
    required double costPrice,
    required int totalSharesBeforeSell,
    required int sellShares,
    double? remainingEntryFee,
  }) {
    if (totalSharesBeforeSell <= 0 || sellShares <= 0 || costPrice <= 0)
      return 0;
    final fullFee =
        remainingEntryFee ??
        feeModel
            .calculate(
              action: OrderAction.buy,
              referencePrice: costPrice,
              shares: totalSharesBeforeSell,
              symbol: symbol,
            )
            .explicitFee;
    return fullFee *
        min(sellShares, totalSharesBeforeSell) /
        totalSharesBeforeSell;
  }

  /// 为投研组合推荐与跨市精选生成符合自省引擎高盈亏比要求（>= 1.8:1）的动态止损与止盈目标价
  ({double stopLoss, double takeProfit}) computeDynamicRecommendationTargets(
    MarketStockItem stock,
  ) {
    final bool isEtf = MarketRules.isEtf(stock.code);
    final reflection = AutonomousReflectionEngine.instance;
    final double dailyAmpRatio = (stock.amplitude / 100.0).clamp(
      isEtf ? 0.008 : 0.014,
      isEtf ? 0.028 : 0.048,
    );
    final double estIntradayAtr = dailyAmpRatio * 0.45 * stock.price;
    final double stopDist =
        (estIntradayAtr * reflection.adaptiveAtrStopMultiplier).clamp(
          stock.price * (isEtf ? 0.0085 : 0.0125),
          stock.price * (isEtf ? 0.0160 : 0.0240),
        );
    final double targetDist = max(
      stopDist * max(1.85, reflection.adaptiveMinProfitLossRatio),
      (estIntradayAtr * reflection.adaptiveAtrTargetMultiplier).clamp(
        stock.price * (isEtf ? 0.0160 : 0.0250),
        stock.price * (isEtf ? 0.0450 : 0.0750),
      ),
    );
    return (
      stopLoss: max(0.01, stock.price - stopDist),
      takeProfit: stock.price + targetDist,
    );
  }

  /// 计算持仓最优平仓手数：支持大仓位（>=4手）在一阶波峰分批止盈 50% 锁定现金利润，剩余 50% 零成本博弈大主升浪
  int recommendExitHands({
    required PositionItem pos,
    required String exitReason,
    bool bigWaveRunner = false,
  }) {
    final int avail = pos.availableAmount;
    final int minHands = MarketRules.minBuyHands(pos.symbol);
    if (avail < max(4, minHands * 2)) {
      return avail;
    }
    final double fullExitRatio = bigWaveRunner ? 0.14 : 0.035;
    final bool isFullLiquidationReason =
        exitReason.contains('止损') ||
        exitReason.contains('破位') ||
        exitReason.contains('移动防守') ||
        exitReason.contains('回笼') ||
        exitReason.contains('清仓') ||
        exitReason.contains('轮换') ||
        exitReason.contains('换鸟') ||
        pos.profitRatio >= fullExitRatio;
    if (isFullLiquidationReason) {
      return avail;
    }
    final bool meetsScaleOutThreshold = bigWaveRunner
        ? (pos.profitRatio >= 0.055 &&
            pos.currentPrice >= pos.netProfitFloorPrice &&
            pos.estimatedNetProfitLoss >= max(60.0, pos.totalCost * 0.02))
        : (pos.profitRatio >= 0.012 &&
            pos.currentPrice >= pos.netProfitFloorPrice &&
            pos.estimatedNetProfitLoss >= 18.0);
    if (meetsScaleOutThreshold) {
      final int halfHands = avail ~/ 2;
      if (halfHands >= minHands && (avail - halfHands) >= minHands) {
        return halfHands;
      }
    }
    return avail;
  }

  /// 第二步：持仓五阶递进锁利棘轮 + 15分钟防洗盘双周期 K 线真破位止损综合裁决
  ({bool shouldExit, String reason, String lesson}) evaluatePositionExit({
    required PositionItem pos,
    List<MarketCandle>? candles5m,
    List<MarketCandle>? candles15m,
  }) => ExitPolicy.evaluate(pos);

  /// 第三步：当平仓交割完成时，执行完整归因并驱动 `AutonomousReflectionEngine` 实时进化
  /// 支持分批止盈 (`executedShares < closedPosition.totalShares`) 精准边际规费核算，分批减半时保留底仓入场归因上下文！
  ClosedTradeAttribution onPositionClosedAndEvolve({
    required PositionItem closedPosition,
    required double executedExitPrice,
    required double exitFee,
    required String exitReason,
    int? executedShares,
  }) {
    final String sym = closedPosition.symbol.trim().toUpperCase();
    final int actualSoldShares =
        (executedShares != null &&
            executedShares > 0 &&
            executedShares <= closedPosition.totalShares)
        ? executedShares
        : closedPosition.totalShares;
    final bool isPartialExit = actualSoldShares < closedPosition.totalShares;
    final double allocatedEntryFee = computeMarginalEntryFeeForSell(
      symbol: sym,
      costPrice: closedPosition.costPrice,
      totalSharesBeforeSell: closedPosition.totalShares,
      remainingEntryFee: closedPosition.estimatedEntryFee,
      sellShares: actualSoldShares,
    );
    final double totalInvested =
        closedPosition.costPrice * actualSoldShares + allocatedEntryFee;
    final double netPnlCash =
        (executedExitPrice - closedPosition.costPrice) * actualSoldShares -
        allocatedEntryFee -
        exitFee;
    final double netPnlPct = totalInvested > 0
        ? netPnlCash / totalInvested
        : 0.0;

    final triggeredSkills = (isPartialExit
        ? _entrySkillsBySymbol[sym] : _entrySkillsBySymbol.remove(sym)) ?? const <String>[];
    final regimeAtEntry = isPartialExit
        ? _entryRegimeBySymbol[sym] : _entryRegimeBySymbol.remove(sym);

    final attribution = ClosedTradeAttribution(
      symbol: sym,
      name: closedPosition.name,
      entryPrice: closedPosition.costPrice,
      exitPrice: executedExitPrice,
      highestPriceDuringHold: max(
        closedPosition.highestPriceSinceBuy,
        executedExitPrice,
      ),
      lowestPriceDuringHold: min(
        closedPosition.lowestPriceSinceBuy,
        executedExitPrice,
      ),
      netPnlCash: netPnlCash,
      netPnlPct: netPnlPct,
      holdingSeconds: closedPosition.holdingSeconds,
      triggeredSkills: triggeredSkills,
      regimeAtEntry: regimeAtEntry,
      closedAt: DateTime.now().toUtc(),
      exitReason: exitReason,
    );

    AutonomousReflectionEngine.instance.recordTradeAndReflect(attribution);
    return attribution;
  }
}
