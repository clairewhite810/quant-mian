import 'dart:math';

import '../market_models.dart';
import '../market/exchange_calendar.dart';
import 'trade_payoff.dart';
import 'exit_policy.dart';
import 'risk_switch_config.dart';

/// Hard limits shared by the scheduler and broker. Learning cannot loosen these.
class IntradayPolicy {
  static const maxExposure = 1.0;
  static const maxPosition = 0.20;
  static const maxPositions = 20;
  static const riskPerTrade = 0.005;
  static const maxOpenRiskUnits = 5;
  static const stopOpeningMinutes = 20;
  static const slippageRate = 0.001;
  static const maxT1Exposure = .35;
  static const maxT1Position = .15;
  static const maxT1Positions = 4;
  static const highUtilMaxPosition = 0.35;
  static const highUtilMaxT1Exposure = 0.85;
  static const highUtilMaxT1Position = 0.30;
  static const highUtilMaxT1Positions = 12;
  static const highUtilRiskBoost = 2.4;
  // Extra modeled overnight gap cost; an actual gap can exceed this estimate.
  static const overnightGapReserve = .005;
  static const hkEntryAgeWithoutBid = Duration(seconds: 30);

  static String? entryQuoteBlock(MarketStockItem quote, DateTime now) {
    if (quote.region == MarketRegion.hkShare &&
        quote.bidPrices.isEmpty &&
        now.difference(quote.timestamp) > hkEntryAgeWithoutBid) {
      return '港股缺少买盘且最近成交超过${hkEntryAgeWithoutBid.inSeconds}秒，暂缓新开仓';
    }
    return null;
  }

  static double t1Occupied(Iterable<PositionItem> positions) => positions
      .where((p) => !p.isT0)
      .fold(0.0, (sum, p) => sum + max(p.totalCost, p.marketValue));

  static double t1Budget(
    double equity,
    double occupied,
    int count, {
    double? maxPositionOverride,
    double? maxExposureOverride,
    int? maxPositionsOverride,
  }) {
    final posCap = (maxPositionOverride ?? maxT1Position).clamp(0.0, 1.0);
    final expCap = (maxExposureOverride ?? maxT1Exposure).clamp(0.0, 1.0);
    final maxCount = maxPositionsOverride ?? maxT1Positions;
    if (count >= maxCount && posCap < 1.0) return 0;
    return max(0, min(equity * posCap, equity * expCap - occupied));
  }

  static String get t1LimitsLabel =>
      '合计≤${(maxT1Exposure * 100).round()}%、'
      '单票≤${(maxT1Position * 100).round()}%、最多$maxT1Positions只';

  static double deployableCash(double cash) => max(0.0, cash - 2.0);

  static double minimumBuyDebit(String symbol, double referencePrice) {
    final shares = MarketRules.minOrderShares(symbol);
    final fill = referencePrice * (1 + slippageRate);
    final fee = const SimulationFeeModel().calculate(
      action: OrderAction.buy,
      referencePrice: fill,
      shares: shares,
      symbol: symbol,
    );
    return fill * shares + fee.explicitFee;
  }

  static double remainingOpenRisk(
    Iterable<PositionItem> positions,
    double singleTradeBudget,
  ) {
    final used = positions.fold(0.0, (risk, position) {
      final stop = min(ExitPolicy.floor(position), position.currentPrice);
      return risk +
          max(
            0.0,
            TradePayoff.lossAtStop(
              symbol: position.symbol,
              shares: position.totalShares,
              entryFill: position.costPrice,
              stopQuote: stop,
              buyFee: position.estimatedEntryFee,
            ),
          );
    });
    return max(0.0, maxOpenRiskUnits * singleTradeBudget - used);
  }

  /// Use the adverse side of a quoted book. Last trade is a fallback only
  /// when the provider supplies no book at all.
  static double? simulatedFillPrice(MarketStockItem quote, OrderAction action) {
    final buy = action == OrderAction.buy;
    final bid = quote.bidPrices.firstOrNull, ask = quote.askPrices.firstOrNull;
    if (!quote.isValidPrice ||
        (bid != null && (!bid.isFinite || bid <= 0)) ||
        (ask != null && (!ask.isFinite || ask <= 0)) ||
        (bid != null && ask != null && bid > ask))
      return null;
    double reference = quote.price;
    if (bid != null || ask != null) {
      if (buy && ask == null || !buy && bid == null) return null;
      if (buy &&
          bid != null &&
          ask != null &&
          (ask - bid) / reference >
              (MarketRules.isEtf(quote.code) ? .003 : .006)) {
        return null;
      }
      reference = buy ? max(reference, ask!) : min(reference, bid!);
    }
    return reference * (buy ? 1 + slippageRate : 1 - slippageRate);
  }

  /// A user performance target is a risk control, never a predicted win rate.
  static double performanceRiskMultiplier(SimulationReadinessReport report) =>
      report.closedTradeCount >= 8 &&
          (report.profitFactor < 1 || report.expectancyPerTrade <= 0)
      ? (report.closedTradeCount >= 10 ? 0.25 : 0.5)
      : 1.0;

  static double initialStopDistance(
    String symbol,
    double price,
    double atr, {
    bool wideBoardBreathing = false,
  }) {
    if (wideBoardBreathing) {
      final wideCap =
          (MarketRules.isWidePriceLimitBoard(symbol) ||
              MarketRules.resolveRegion(symbol) == MarketRegion.hkShare)
          ? 0.028
          : 0.022;
      return (atr * 1.85).clamp(
        price * (MarketRules.isEtf(symbol) ? 0.0085 : 0.011),
        price * wideCap,
      );
    }
    return (atr * 1.65).clamp(
      price * (MarketRules.isEtf(symbol) ? .0055 : .008),
      price * .02,
    );
  }

  static const double maxResidualIdleCash = 1000.0;
  static const int t1TailWindowStartMinutes = 14 * 60 + 25;
  static const int t1TailCutoffMinutesToClose = 3;
  static const int t0HighUtilCutoffMinutesToClose = 5;

  static bool isAShareT1TailWindow(DateTime? now) {
    final bj = ExchangeCalendar.localDateTime(
      MarketRegion.aShare,
      now ?? DateTime.now(),
    );
    final mins = bj.hour * 60 + bj.minute;
    return mins >= t1TailWindowStartMinutes && mins < 15 * 60 - t1TailCutoffMinutesToClose;
  }

  /// Daytime (09:30-14:24 BJ) deploys capital into T+0 instruments for full
  /// intraday liquidity; A-share T+1 entries wait for the 14:25-14:57 tail
  /// window when daily trend confirmation is nearly settled.
  static String? aShareT1SessionBlock(
    String symbol, {
    DateTime? now,
    RiskSwitchConfig switches = const RiskSwitchConfig(),
  }) {
    if (!switches.enableHighCapitalUtilization) return null;
    if (MarketRules.isTPlusZero(symbol)) return null;
    if (MarketRules.resolveRegion(symbol) != MarketRegion.aShare) return null;
    final bj = ExchangeCalendar.localDateTime(
      MarketRegion.aShare,
      now ?? DateTime.now(),
    );
    final mins = bj.hour * 60 + bj.minute;
    if (mins < t1TailWindowStartMinutes) {
      return '白天优先T+0调动资金，T+1移至14:25尾盘建仓';
    }
    return null;
  }

  static String? entryBlock(
    String symbol, {
    DateTime? now,
    RiskSwitchConfig switches = const RiskSwitchConfig(),
  }) {
    final s = MarketTradingStatus.sessionFor(
      MarketRules.resolveRegion(symbol),
      now: now,
    );
    if (!s.open) return '市场休市或交易日历未核验';
    if (switches.enableTailWindowFreeze) {
      final isT0 = MarketRules.isTPlusZero(symbol);
      if (switches.enableHighCapitalUtilization) {
        final cutoff = isT0
            ? t0HighUtilCutoffMinutesToClose
            : t1TailCutoffMinutesToClose;
        if (s.minutesToClose <= cutoff) {
          return '收盘前$cutoff分钟集合竞价暂停新开仓';
        }
      } else if (s.minutesToClose <= stopOpeningMinutes) {
        return '收盘前20分钟暂停新开仓';
      }
    }
    if (!MarketRules.isTPlusZero(symbol)) {
      final local = ExchangeCalendar.localDateTime(
        MarketRegion.aShare,
        now ?? DateTime.now(),
      );
      if (ExchangeCalendar.nextTradingDate(MarketRegion.aShare, local) == null) {
        return 'T+1下一交易日日历未核验';
      }
    }
    return null;
  }

  /// Include round-trip fees and adverse execution costs in expected payoff.
  static bool sufficientEdge({
    required String symbol,
    required double price,
    required int shares,
    required double stopDistance,
    required double targetDistance,
  }) {
    if (!price.isFinite ||
        !stopDistance.isFinite ||
        !targetDistance.isFinite ||
        price <= 0 ||
        shares <= 0 ||
        stopDistance <= 0 ||
        targetDistance <= 0)
      return false;
    if (stopDistance >= price) return false;
    final payoff = TradePayoff.estimate(
      symbol: symbol,
      shares: shares,
      entryFill: price * (1 + slippageRate),
      signalPrice: price,
      targetQuote: price + targetDistance,
      stopQuote: price - stopDistance,
    );
    return acceptsPayoff(
      payoff,
      equity: 0,
      stopDistance: stopDistance,
      shares: shares,
    );
  }

  static bool acceptsPayoff(
    TradePayoff payoff, {
    required double equity,
    required double stopDistance,
    required int shares,
  }) {
    // The original 1.8 ratio also stressed the stop by both execution legs.
    // Preserve this hurdle even when the actual stop is anchored to the fill.
    final stressedRisk = max(
      payoff.netRisk,
      stopDistance * shares + payoff.targetCosts,
    );
    return stressedRisk > 0 &&
        payoff.netReward >=
            max(max(3.0, equity * .001), payoff.targetCosts * 2) &&
        payoff.netReward / stressedRisk >= 1.8;
  }
}
