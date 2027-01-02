import 'dart:math';

import '../market_models.dart';
import 'embedded_ml_model.dart';
import 'empirical_features.dart';
import 'trained_gbdt_weights.dart';

class MultiSleeveDecision {
  final bool accepted;
  final String sleeveName;
  final bool isPullbackSetup;
  final double empiricalScore;
  final double compositeScore0To100;
  final EmbeddedMlPrediction? mlPrediction;
  final EmpiricalFeatureVector? features;
  final IntradayStructureSnapshot? intradayStructure;
  final double expectedMoveToCostRatio;
  final double volatilityTargetPositionRatio;
  final String? rejection;
  final String summary;

  const MultiSleeveDecision({
    required this.accepted,
    required this.sleeveName,
    required this.isPullbackSetup,
    required this.empiricalScore,
    required this.compositeScore0To100,
    this.mlPrediction,
    this.features,
    this.intradayStructure,
    this.expectedMoveToCostRatio = 0.0,
    this.volatilityTargetPositionRatio = 0.28,
    this.rejection,
    required this.summary,
  });
}

/// Unified empirical 3-sleeve decision engine replicating the walk-forward
/// OOS-verified rules (A-share T+0 ETFs, A-share T+1 low-vol tail pullback,
/// HK high-conviction stamp-duty-cleared trend, and US low-vol trend).
class MultiSleeveEngine {
  static double roundTripCostRatio({
    required MarketStockItem quote,
    required double referenceNotional,
  }) {
    final notional = max(2000.0, referenceNotional);
    final shares = max(
      MarketRules.minOrderShares(quote.code),
      ((notional / max(0.01, quote.price)) / 100.0).floor() * 100,
    );
    const fees = SimulationFeeModel();
    final buyF = fees
        .calculate(
          action: OrderAction.buy,
          referencePrice: quote.price,
          shares: shares,
          symbol: quote.code,
        )
        .explicitFee;
    final sellF = fees
        .calculate(
          action: OrderAction.sell,
          referencePrice: quote.price,
          shares: shares,
          symbol: quote.code,
        )
        .explicitFee;
    final actualNotional = max(1.0, shares * quote.price);
    final explicitRatio = (buyF + sellF) / actualNotional;
    // Include 2-way slippage (20 bps) and realistic HK 2-way stamp duty floor (~22 bps).
    final extraHkStamp = quote.region == MarketRegion.hkShare ? 0.0015 : 0.0;
    return explicitRatio + IntradayPolicy.slippageRate * 2.0 + extraHkStamp;
  }

  /// Stage-1 pre-screen ranking that aligns with OOS positive-edge criteria:
  /// favors zero-stamp-duty T+0 ETFs and smooth low-vol uptrends/pullbacks
  /// while penalizing euphoric spikes (IBS >= 0.82) and hype blow-offs.
  static double scoreQuoteForPreScreen(
    MarketStockItem item, {
    required bool isIntradayT0Prime,
    required bool isLateDayT1Window,
    double maxTicketCap = 10000.0,
  }) {
    if (!item.isValidPrice ||
        item.isJunkOrStStock ||
        item.isLimitUp ||
        item.isLimitDown ||
        item.themeKey == 'THEME_CASH_BOND' ||
        item.region == MarketRegion.cnFutures ||
        item.region == MarketRegion.cnOptions) {
      return 0.0;
    }
    final isEtf = MarketRules.isEtf(item.code);
    final ibs = item.ibsValue;
    final chg = item.change;
    final amp = item.amplitude;

    // Penalize euphoria spikes (Quantpedia IBS >= 0.82 skip) & extreme chase moves.
    if (ibs >= 0.88 && chg >= 4.0) return 22.0;
    if (!item.isT0 && (chg > 5.0 || amp > 7.5)) return 25.0;

    double score = 58.0;

    if (isEtf && item.isT0) {
      // Zero-stamp-duty cross-border/gold/commodity T+0 ETFs: highest OOS IC (+0.1765).
      if (isIntradayT0Prime) score += 16.0;
      if (chg >= -1.2 && chg <= 3.2) score += 12.0;
      if (ibs >= 0.20 && ibs <= 0.78) score += 8.0;
      if (amp >= 0.50 && amp <= 3.20) score += 6.0;
      if (item.volRatio >= 1.15 && item.volRatio <= 3.0) score += 4.0;
    } else if (item.region == MarketRegion.usShare) {
      if (chg >= -1.8 && chg <= 3.8) score += 14.0;
      if (ibs <= 0.78) score += 8.0;
      if (amp >= 0.70 && amp <= 4.00) score += 6.0;
      score += 8.0;
    } else if (!item.isT0 && item.region == MarketRegion.aShare) {
      // A-share T+1 tail sleeve: reward low-vol pullbacks & moderate dips, penalize hype spikes.
      if (isLateDayT1Window) score += 10.0;
      if (ibs <= 0.45) {
        score += 14.0;
      } else if (ibs <= 0.68) {
        score += 8.0;
      } else {
        score -= 10.0;
      }
      if (chg >= -3.0 && chg <= 2.8) {
        score += 10.0;
      } else if (chg > 3.5) {
        score -= 12.0;
      }
      if (amp >= 1.1 && amp <= 4.6) {
        score += 8.0;
      } else if (amp > 5.8) {
        score -= 10.0;
      }
      // Penalize blow-off retail volume spikes (negative A-share IC = -0.073).
      if (item.volRatio >= 0.75 && item.volRatio <= 1.85) {
        score += 6.0;
      } else if (item.volRatio > 2.8) {
        score -= 10.0;
      }
    } else if (item.region == MarketRegion.hkShare) {
      // HK T+0 carries ~0.25% RT stamp duty: require liquidity & moderate trend without spikes.
      if (item.price >= 3.0 && amp >= 1.6 && amp <= 4.8) score += 10.0;
      if (chg >= -1.5 && chg <= 3.2 && ibs <= 0.72) score += 10.0;
      if (item.volRatio >= 0.9 && item.volRatio <= 2.2) score += 5.0;
    }

    if (item.price >= 0.8 && item.price * 100 <= maxTicketCap * 0.95) {
      score += 3.0;
    }
    return score.clamp(15.0, 98.0);
  }

  static MultiSleeveDecision evaluateCandidate({
    required MarketStockItem quote,
    required List<MarketCandle> candles5m,
    required List<MarketCandle> candles15m,
    List<MarketCandle> dailyCandles = const [],
    AdaptiveRsrsSnapshot macroRegime = AdaptiveRsrsSnapshot.fallbackRange,
    double referenceNotional = 4000.0,
    double marketUpRatio = 0.50,
    DateTime? nowUtc,
  }) {
    final clock = (nowUtc ?? DateTime.now()).toUtc();
    final isEtf = MarketRules.isEtf(quote.code);
    final region = quote.region;
    final bool isAShareT0Etf = isEtf && quote.isT0 && region == MarketRegion.aShare;
    final bool isAShareT1 = !quote.isT0 && region == MarketRegion.aShare;
    final bool isHk = region == MarketRegion.hkShare;
    final bool isUs = region == MarketRegion.usShare;
    final bool isCnDerivative =
        region == MarketRegion.cnFutures || region == MarketRegion.cnOptions;

    final sleeveName = isAShareT0Etf
        ? 'A股T+0跨市ETF主升'
        : (isAShareT1
            ? 'A股T+1尾盘低波顺势回踩'
            : (isHk
                ? '港股T+0高确定性顺势'
                : (isUs ? '美股T+0低波趋势' : '跨市实证策略')));

    if (isCnDerivative) {
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -99.0,
        compositeScore0To100: 0.0,
        rejection: '国内期货/期权合约暂不纳入股票ETF自动托管池',
        summary: '衍生品隔离',
      );
    }

    if (quote.themeKey == 'THEME_CASH_BOND') {
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -99.0,
        compositeScore0To100: 0.0,
        rejection: '现金/货币/债券类低波品种禁止建仓',
        summary: '现金类拦截',
      );
    }

    // Skip opening 15-minute spike chaos (09:30-09:44 BJ) for A-share/HK intraday T+0 entries.
    if ((isAShareT0Etf || isHk) && !isAShareT1) {
      final bj = clock.add(const Duration(hours: 8));
      final mins = bj.hour * 60 + bj.minute;
      if (mins >= 9 * 60 + 30 && mins < 9 * 60 + 45) {
        return MultiSleeveDecision(
          accepted: false,
          sleeveName: sleeveName,
          isPullbackSetup: false,
          empiricalScore: -99.0,
          compositeScore0To100: 0.0,
          rejection: '开盘前15分钟(09:30-09:45)脉冲噪音频发，跳过追高窗口',
          summary: '开盘噪音过滤',
        );
      }
    }

    // Prefer daily bars (with live quote bar appended) for structural trend + Walk-Forward model,
    // falling back cleanly to 15m/5m bars when daily history is unavailable.
    final bool hasDaily = dailyCandles.length >= 25;
    final List<MarketCandle> modelBars = hasDaily
        ? dailyCandles
        : (candles15m.length >= 25 ? candles15m : candles5m);
    final features = EmpiricalFeatureExtractor.extract(
      modelBars,
      liveQuote: quote,
      appendLiveDailyBar: hasDaily,
    );
    if (features == null) {
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -99.0,
        compositeScore0To100: 0.0,
        rejection: '实证特征K线样本不足(需至少22根有效K线)',
        summary: '样本不足',
      );
    }

    final intradayBars = candles15m.length >= 8 ? candles15m : candles5m;
    final intradayStruct = intradayBars.length >= 8
        ? EmpiricalFeatureExtractor.evaluateIntradayStructure(
            intradayBars,
            liveQuote: quote,
          )
        : null;

    // Run real offline-trained Walk-Forward LightGBM + Ridge model.
    final primaryModel = isAShareT1
        ? TrainedGbdtModels.equityLowVol
        : TrainedGbdtModels.crossAssetT0;
    final primaryPred = primaryModel.predict(features);

    // Optional 15m intraday GBDT confirmation for A-share T+0 ETFs.
    EmbeddedMlPrediction? intradayPred;
    if (isAShareT0Etf && candles15m.length >= 22) {
      final feat15 = EmpiricalFeatureExtractor.extract(candles15m);
      if (feat15 != null) {
        intradayPred = TrainedGbdtModels.intraday15m.predict(feat15);
      }
    }

    final ibs = features.ibs;
    final rsi14 = features.rsi14;
    final ma5 = features.ma5Ratio;
    final ma20 = features.ma20Ratio;
    final ma60 = features.ma60Trend;
    final roc20 = features.roc20;
    final atrRatio = features.atrRatio;
    final klen = features.klen;
    final vma = features.vmaRatio;
    final mlZ = intradayPred != null
        ? (0.75 * primaryPred.blendedZScore + 0.25 * intradayPred.blendedZScore)
        : primaryPred.blendedZScore;

    // 1. Joint euphoria & climax spike guard: block buying intraday tops
    // while keeping narrow-range flat/pullback morning bounces eligible.
    final bool isEuphoriaIbs = ibs >= 0.85 &&
        (features.roc1 >= 0.025 ||
            quote.change >= 2.8 ||
            ma5 >= 0.015 ||
            rsi14 >= 68.0);
    final bool isEtfTopChase = isAShareT0Etf &&
        ibs >= 0.80 &&
        (features.roc1 >= 0.012 || quote.change >= 1.5) &&
        ma5 >= 0.008;
    if (isEuphoriaIbs || isEtfTopChase || rsi14 >= 75.0 || ma5 > 0.035 || ma20 > 0.052) {
      final ma5Sign = ma5 >= 0 ? '+' : '';
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -10.0,
        compositeScore0To100: primaryPred.score0To100,
        mlPrediction: primaryPred,
        features: features,
        intradayStructure: intradayStruct,
        rejection:
            '触发防追高护栏(IBS=${(ibs * 100).toStringAsFixed(0)}%, RSI14=${rsi14.toStringAsFixed(0)}, MA5乖离$ma5Sign${(ma5 * 100).toStringAsFixed(1)}%)',
        summary: '防追高拦截',
      );
    }

    // 2. Fee & stamp-duty hurdle: expected swing range (2.5 * ATR) must clear >= 2.5x round-trip cost.
    final rtCost = roundTripCostRatio(
      quote: quote,
      referenceNotional: referenceNotional,
    );
    final expectedMove = max(atrRatio * 2.5, (quote.amplitude / 100.0) * 1.2);
    final moveToCost = rtCost > 1e-6 ? (expectedMove / rtCost) : 10.0;
    final minCostMultiple = isHk ? 2.8 : 2.5;
    if (moveToCost < minCostMultiple) {
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -10.0,
        compositeScore0To100: primaryPred.score0To100,
        mlPrediction: primaryPred,
        features: features,
        intradayStructure: intradayStruct,
        expectedMoveToCostRatio: moveToCost,
        rejection:
            '预期波幅仅覆盖双边费率印花税${moveToCost.toStringAsFixed(1)}倍(<${minCostMultiple.toStringAsFixed(1)}倍门槛)',
        summary: '费率摩擦拦截',
      );
    }

    // 3. Structural uptrend gate (SMA20 > SMA60) with a guarded Reclaimed-MA20
    // recovery channel for zero-stamp-duty A-share T+0 ETFs (blocks deep bear knives).
    final sma20ToSma60 = (1.0 + ma60) / max(0.01, 1.0 + ma20);
    final bool smaUptrend =
        !hasDaily || dailyCandles.length < 40 || sma20ToSma60 > 1.003;
    final bool isReboundEtf = isAShareT0Etf &&
        !smaUptrend &&
        ma20 > 0.0 &&
        ma60 > -0.025 &&
        (roc20 > 0.005 ||
            (marketUpRatio >= 0.58 &&
                ma5 >= -0.004 &&
                features.roc5 > 0.0));
    if (!smaUptrend && !isReboundEtf) {
      return MultiSleeveDecision(
        accepted: false,
        sleeveName: sleeveName,
        isPullbackSetup: false,
        empiricalScore: -8.0,
        compositeScore0To100: primaryPred.score0To100,
        mlPrediction: primaryPred,
        features: features,
        intradayStructure: intradayStruct,
        expectedMoveToCostRatio: moveToCost,
        rejection: '中长期均线未呈多头排列(SMA20≤SMA60)，拒绝熊市接飞刀',
        summary: '趋势过滤拦截',
      );
    }

    // 4. Sleeve-specific OOS-verified rules.
    double empScore = 0.0;
    double sizeScale = 1.0;
    bool isPullback = ibs <= 0.50 ||
        features.rsi2 <= 30.0 ||
        features.alpha042VwapDiscount > 0.002 ||
        (intradayStruct?.isPullbackNearVwap ?? false);

    if (isAShareT0Etf) {
      if (isReboundEtf) {
        if (hasDaily && (atrRatio > 0.028 || atrRatio < 0.0045)) {
          return _reject(
            sleeveName,
            primaryPred,
            features,
            intradayStruct,
            moveToCost,
            'ETF修复通道波动率不在区间(ATR=${(atrRatio * 100).toStringAsFixed(2)}%)',
          );
        }
        if (mlZ < 0.12) {
          return _reject(
            sleeveName,
            primaryPred,
            features,
            intradayStruct,
            moveToCost,
            'ETF站上MA20修复实证得分偏低(Z=${mlZ.toStringAsFixed(2)}<0.12)',
          );
        }
        sizeScale = 0.80;
        isPullback = true;
        final trendSharpe = max(roc20, features.roc5) / max(0.008, atrRatio);
        final orbBonus = (intradayStruct?.isOrbValid ?? false) ? 0.30 : 0.0;
        final vwapBonus =
            (intradayStruct?.isPullbackNearVwap ?? false) ? 0.25 : 0.0;
        empScore =
            mlZ * 1.20 +
            (trendSharpe * 0.35).clamp(0.0, 1.8) +
            (ma20 * 12.0).clamp(0.0, 1.2) +
            (0.55 - ibs) * 0.35 -
            ((atrRatio - 0.015) * 25.0).clamp(0.0, 1.0) +
            orbBonus +
            vwapBonus;
      } else {
        if (hasDaily && (ma60 <= 0.004 || ma20 <= -0.010 || roc20 <= 0.005)) {
          return _reject(
            sleeveName,
            primaryPred,
            features,
            intradayStruct,
            moveToCost,
            'ETF中短期趋势偏弱(MA60=${(ma60 * 100).toStringAsFixed(1)}%, ROC20=${(roc20 * 100).toStringAsFixed(1)}%)',
          );
        }
        if (hasDaily && (atrRatio > 0.028 || atrRatio < 0.0040)) {
          return _reject(
            sleeveName,
            primaryPred,
            features,
            intradayStruct,
            moveToCost,
            'ETF波动率不在黄金区间(ATR=${(atrRatio * 100).toStringAsFixed(2)}%)',
          );
        }
        if (mlZ < 0.10) {
          return _reject(
            sleeveName,
            primaryPred,
            features,
            intradayStruct,
            moveToCost,
            'LightGBM+Ridge实证得分偏低(Z=${mlZ.toStringAsFixed(2)}<0.10)',
          );
        }
        final trendSharpe = roc20 / max(0.008, atrRatio);
        final orbBonus = (intradayStruct?.isOrbValid ?? false) ? 0.35 : 0.0;
        final noiseBonus =
            (intradayStruct?.isAboveNoiseUpper ?? false) ? 0.25 : 0.0;
        final vwapBonus =
            (intradayStruct?.isPullbackNearVwap ?? false) ? 0.25 : 0.0;
        empScore =
            mlZ * 1.25 +
            (trendSharpe * 0.40).clamp(0.0, 2.2) +
            (ma60 * 9.0).clamp(0.0, 1.5) +
            (0.48 - ibs) * 0.40 -
            ((atrRatio - 0.014) * 28.0).clamp(0.0, 1.2) +
            orbBonus +
            noiseBonus +
            vwapBonus;
      }
    } else if (isAShareT1) {
      // Anti-hype low-vol smooth trend + tail pullback (eliminates -0.115 IC blow-offs).
      if (hasDaily && (ma60 <= 0.020 || ma20 <= -0.015 || roc20 <= 0.010)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          'A股T+1尾盘仅做顺势多头标的(MA60=${(ma60 * 100).toStringAsFixed(1)}%)',
        );
      }
      if (hasDaily &&
          (atrRatio > 0.030 ||
              atrRatio < 0.009 ||
              klen > 0.045 ||
              vma > 0.45)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '高波/放量冲高题材拦截(ATR=${(atrRatio * 100).toStringAsFixed(1)}%, 振幅=${(klen * 100).toStringAsFixed(1)}%)',
        );
      }
      if (ibs > 0.65) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '尾盘IBS=${(ibs * 100).toStringAsFixed(0)}%>65%，拒绝追高买在日内高点',
        );
      }
      if (mlZ < 0.20) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          'A股尾盘LightGBM+Ridge得分不足(Z=${mlZ.toStringAsFixed(2)}<0.20)',
        );
      }
      isPullback = true;
      final trendSharpe = roc20 / max(0.010, atrRatio);
      empScore =
          mlZ * 1.05 +
          (trendSharpe * 0.40).clamp(0.0, 1.8) +
          (0.50 - ibs) * 0.65 -
          ((atrRatio - 0.015) * 45.0).clamp(0.0, 1.4);
    } else if (isHk) {
      // HK carries ~0.25% RT stamp duty: ultra-selective smooth trend leaders only.
      if (hasDaily && (ma60 <= 0.045 || ma20 <= 0.002 || roc20 <= 0.030)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '港股仅在强势多头主升趋势中参与(MA60=${(ma60 * 100).toStringAsFixed(1)}%)',
        );
      }
      if (hasDaily &&
          (atrRatio < 0.014 ||
              atrRatio > 0.032 ||
              klen > 0.045 ||
              vma > 0.45)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '港股波动/放量结构未达低摩擦标准',
        );
      }
      if (ibs > 0.60 || mlZ < 0.40) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '港股高印花税门禁拦截(IBS=${(ibs * 100).toStringAsFixed(0)}%, ML_Z=${mlZ.toStringAsFixed(2)})',
        );
      }
      final trendSharpe = roc20 / max(0.012, atrRatio);
      empScore =
          mlZ * 1.15 +
          (trendSharpe * 0.45).clamp(0.0, 2.0) +
          (0.50 - ibs) * 0.55 -
          ((atrRatio - 0.018) * 35.0).clamp(0.0, 1.2);
    } else if (isUs) {
      // US T+0 low-vol structural trend leaders.
      if (hasDaily && (ma60 <= 0.020 || ma20 <= -0.005 || roc20 <= 0.015)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '美股趋势未确认(MA60=${(ma60 * 100).toStringAsFixed(1)}%)',
        );
      }
      if (hasDaily && (atrRatio > 0.030 || atrRatio < 0.006)) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '美股波动率超出低波趋势区间(ATR=${(atrRatio * 100).toStringAsFixed(1)}%)',
        );
      }
      if (mlZ < 0.45) {
        return _reject(
          sleeveName,
          primaryPred,
          features,
          intradayStruct,
          moveToCost,
          '美股LightGBM+Ridge得分不足(Z=${mlZ.toStringAsFixed(2)}<0.45)',
        );
      }
      final trendSharpe = roc20 / max(0.010, atrRatio);
      empScore =
          mlZ * 1.10 +
          (trendSharpe * 0.55).clamp(0.0, 2.4) +
          (ma60 * 9.0).clamp(0.0, 1.6) +
          (0.50 - ibs) * 0.45 -
          ((atrRatio - 0.014) * 35.0).clamp(0.0, 1.2);
    } else {
      return _reject(
        sleeveName,
        primaryPred,
        features,
        intradayStruct,
        moveToCost,
        '未归类的跨市品种暂不参与全自动建仓',
      );
    }

    // Volatility-targeted position ratio scaled by macro RSRS regime.
    final volMult = (0.015 / max(0.008, atrRatio)).clamp(0.70, 1.35);
    final targetPos = (0.32 * volMult * sizeScale * macroRegime.maxExposureRatio)
        .clamp(0.16, 0.55);
    final composite100 = (55.0 + empScore * 12.0).clamp(50.0, 98.0);

    final tags = <String>[
      sleeveName,
      if (isReboundEtf) '站上MA20修复',
      'ML=${primaryPred.score0To100.toStringAsFixed(0)}分',
      'IBS=${(ibs * 100).toStringAsFixed(0)}%',
      '费率覆盖${moveToCost.toStringAsFixed(1)}x',
      if (intradayStruct?.isOrbValid ?? false) 'ORB共振',
      if (intradayStruct?.isAboveNoiseUpper ?? false) 'NoiseArea突破',
      if (isPullback) '低吸回踩',
    ];

    return MultiSleeveDecision(
      accepted: true,
      sleeveName: sleeveName,
      isPullbackSetup: isPullback,
      empiricalScore: empScore,
      compositeScore0To100: composite100,
      mlPrediction: primaryPred,
      features: features,
      intradayStructure: intradayStruct,
      expectedMoveToCostRatio: moveToCost,
      volatilityTargetPositionRatio: targetPos,
      summary: tags.join('·'),
    );
  }

  static MultiSleeveDecision _reject(
    String sleeveName,
    EmbeddedMlPrediction pred,
    EmpiricalFeatureVector features,
    IntradayStructureSnapshot? intraday,
    double moveToCost,
    String reason,
  ) => MultiSleeveDecision(
    accepted: false,
    sleeveName: sleeveName,
    isPullbackSetup: false,
    empiricalScore: -5.0,
    compositeScore0To100: pred.score0To100,
    mlPrediction: pred,
    features: features,
    intradayStructure: intraday,
    expectedMoveToCostRatio: moveToCost,
    rejection: reason,
    summary: reason,
  );
}
