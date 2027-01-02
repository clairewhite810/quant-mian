import 'dart:math';

import '../market_models.dart';
import 'conviction_tier.dart';
import 'intraday_policy.dart';
import 'risk_switch_config.dart';
import '../market/completed_daily_bars.dart';
import '../sr_detector.dart';
import 'trade_payoff.dart';
import '../strategy/breakout_retest.dart';

class EntryPlan {
  final int shares;
  final double atr,
      stopDistance,
      targetDistance,
      netReward,
      netRisk,
      maxEntryPrice;
  final String? rejection;
  final bool confirmedRetest;
  final ConvictionTier convictionTier;
  final double convictionScore;
  final double effectivePositionCap;
  final double effectiveT1ExposureCap;
  const EntryPlan({
    this.shares = 0,
    this.atr = 0,
    this.stopDistance = 0,
    this.targetDistance = 0,
    this.netReward = 0,
    this.netRisk = 0,
    this.maxEntryPrice = 0,
    this.rejection,
    this.confirmedRetest = false,
    this.convictionTier = ConvictionTier.standard,
    this.convictionScore = 0.0,
    this.effectivePositionCap = IntradayPolicy.maxPosition,
    this.effectiveT1ExposureCap = IntradayPolicy.maxT1Exposure,
  });
  bool get accepted => shares > 0 && rejection == null;
}

/// One fee-aware sizing decision; no fixed 1,400/1,600 minimum ticket conflicts.
class EntryPlanner {
  /// Recognizes the previous session's closing bar as fresh during the first
  /// few minutes after morning (09:30) or afternoon (13:00) open before the
  /// first new 5m/15m bar completes and propagates from providers.
  static bool isBarFreshAcrossSessionOpen(
    MarketRegion region,
    DateTime lastCloseUtc,
    DateTime clockUtc, {
    bool hkWarmupWindow = false,
  }) {
    if (region != MarketRegion.aShare && region != MarketRegion.hkShare) {
      return false;
    }
    if (lastCloseUtc.isAfter(clockUtc)) return false;
    final bjNow = clockUtc.add(const Duration(hours: 8));
    if (bjNow.weekday > DateTime.friday) return false;
    final bjBar = lastCloseUtc.add(const Duration(hours: 8));
    final nowSec = bjNow.hour * 3600 + bjNow.minute * 60 + bjNow.second;
    final barSec = bjBar.hour * 3600 + bjBar.minute * 60 + bjBar.second;
    final bool sameDay = bjNow.year == bjBar.year &&
        bjNow.month == bjBar.month &&
        bjNow.day == bjBar.day;

    final int morningEndSec =
        hkWarmupWindow ? (9 * 3600 + 51 * 60) : (9 * 3600 + 36 * 60 + 30);
    if (nowSec >= 9 * 3600 + 30 * 60 && nowSec <= morningEndSec) {
      if (sameDay) return barSec >= 9 * 3600 + 30 * 60;
      final age = clockUtc.difference(lastCloseUtc);
      return age <= const Duration(hours: 84) &&
          barSec >= 14 * 3600 + 30 * 60;
    }

    final int afternoonEndSec =
        hkWarmupWindow ? (13 * 3600 + 21 * 60) : (13 * 3600 + 6 * 60 + 30);
    if (nowSec >= 13 * 3600 && nowSec <= afternoonEndSec) {
      return sameDay && barSec >= 11 * 3600;
    }
    return false;
  }

  static EntryPlan evaluate({
    required MarketStockItem quote,
    required List<MarketCandle> candles,
    required double equity,
    required double cash,
    required double marketValue,
    required double exposureLimit,
    double riskMultiplier = 1,
    double? remainingOpenRisk,
    bool useBreakoutRetest = true,
    bool requireRisingTrend = false,
    bool useNextSessionTarget = false,
    double t1Exposure = 0,
    int t1Positions = 0,
    List<MarketCandle> dailyCandles = const [],
    AdaptiveEvolutionPolicy policy = const AdaptiveEvolutionPolicy(),
    DateTime? now,
    RiskSwitchConfig riskSwitches = const RiskSwitchConfig(),
    double? consensusBullScore,
    bool enforceTailT1Window = false,
    bool allowPullbackEntry = false,
    double? themeClusterRoom,
  }) {
    final clock = (now ?? DateTime.now()).toUtc();
    final block = IntradayPolicy.entryBlock(
      quote.code,
      now: clock,
      switches: riskSwitches,
    );
    if (block != null) return EntryPlan(rejection: block);
    if (enforceTailT1Window) {
      final t1Block = IntradayPolicy.aShareT1SessionBlock(
        quote.code,
        now: clock,
        switches: riskSwitches,
      );
      if (t1Block != null) return EntryPlan(rejection: t1Block);
    }
    if (!(const MarketDataValidator()
                .validateQuote(
                  quote,
                  now: clock,
                  requireLiveSource: true,
                  maxAge: const Duration(seconds: 60),
                )
                .accepted ||
            MarketDataValidator.isSessionOpenOrderBookLive(
              quote,
              now: clock,
            )) ||
        quote.volume <= 0)
      return const EntryPlan(rejection: '行情缺失、延迟或无成交量');
    final quoteBlock = IntradayPolicy.entryQuoteBlock(quote, clock);
    if (quoteBlock != null) return EntryPlan(rejection: quoteBlock);
    if (![
          equity,
          cash,
          marketValue,
          exposureLimit,
          riskMultiplier,
          t1Exposure,
        ].every((v) => v.isFinite) ||
        equity <= 0 ||
        cash <= 0 ||
        marketValue < 0 ||
        t1Exposure < 0 ||
        t1Positions < 0)
      return const EntryPlan(rejection: '资金数据无效');
    final buyPrice = IntradayPolicy.simulatedFillPrice(quote, OrderAction.buy);
    if (buyPrice == null) return const EntryPlan(rejection: '买入盘口缺少卖价、价差过宽或无效');
    final byTime = <int, MarketCandle>{};
    AdjustmentMode? adjustment;
    for (final c in candles) {
      if (c.isValid &&
          c.isComplete &&
          c.symbol == quote.code &&
          c.market == quote.region &&
          c.closeTime.difference(c.openTime) == const Duration(minutes: 5) &&
          !c.closeTime.isAfter(clock) &&
          (c.source == DataSourceKind.live ||
              c.source == DataSourceKind.cache)) {
        if (adjustment != null && adjustment != c.adjustment) {
          return const EntryPlan(rejection: '5分钟K线复权口径不一致');
        }
        adjustment = c.adjustment;
        byTime[c.closeTime.millisecondsSinceEpoch] = c;
      }
    }
    final bars = byTime.values.toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    final bool isMorningOrAfternoonReopen = bars.isNotEmpty &&
        isBarFreshAcrossSessionOpen(quote.region, bars.last.closeTime, clock);
    if (quote.region == MarketRegion.hkShare) {
      final activeBars = bars.where((bar) =>
          bar.volume > 0 &&
          (clock.difference(bar.closeTime) <= const Duration(minutes: 30) ||
              isBarFreshAcrossSessionOpen(
                quote.region,
                bar.closeTime,
                clock,
                hkWarmupWindow: true,
              )));
      if (activeBars.length < 4) {
        return const EntryPlan(rejection: '港股近30分钟有成交的5分钟K线不足4根');
      }
      if (bars.last.volume <= 0 ||
          (clock.difference(bars.last.closeTime) > const Duration(minutes: 5) &&
              !isMorningOrAfternoonReopen)) {
        return const EntryPlan(rejection: '港股最新一个完整5分钟周期缺少成交');
      }
    }
    final retest = useBreakoutRetest
        ? BreakoutRetest.evaluate(bars, clock)
        : RetestOutcome.none;
    if (retest == RetestOutcome.failed)
      return const EntryPlan(rejection: '放量突破后回落区间，等待重新确认');
    {
      if (bars.length < 20) return const EntryPlan(rejection: '完整5分钟K线不足20根');
      if (clock.difference(bars.last.closeTime) > const Duration(minutes: 15) &&
          !isMorningOrAfternoonReopen)
        return const EntryPlan(rejection: '5分钟K线未更新');
      if ((quote.price / bars.last.close - 1).abs() > .08)
        return const EntryPlan(rejection: '现价偏离信号，等待下一根K线');
      final recent = bars.sublist(bars.length - 5);
      final average =
          recent.fold<double>(0, (v, c) => v + c.close) / recent.length;
      final slow =
          bars
              .sublist(bars.length - 20)
              .fold<double>(0, (v, c) => v + c.close) /
          20;
      if (requireRisingTrend) {
        if (bars.length < 25)
          return const EntryPlan(rejection: '趋势斜率需要25根完整5分钟K线');
        final previousSlow = bars
                .sublist(bars.length - 25, bars.length - 5)
                .fold<double>(0, (sum, bar) => sum + bar.close) /
            20;
        if (slow <= previousSlow)
          return const EntryPlan(rejection: '20周期均线尚未上行');
      }
      if (!allowPullbackEntry &&
          (average < slow ||
              quote.price < slow ||
              bars.last.close < bars[bars.length - 2].low))
        return const EntryPlan(rejection: '短周期趋势未确认或结构破位');
      if (allowPullbackEntry &&
          quote.ibsValue >= 0.85 &&
          quote.change >= 2.8)
        return const EntryPlan(rejection: '日内放量冲高至高位追涨区间(IBS>=85%)，拒绝买顶');
      if (quote.change > policy.maxChaseChangePct ||
          quote.price > average * policy.maxEmaExtensionRatio)
        return const EntryPlan(rejection: '涨幅或均线乖离超过入场上限');
      final last = bars.last;
      final span = last.high - last.low;
      final maxUpperWickRatio = allowPullbackEntry ? .65 : .36;
      if (span > 0 &&
          last.close < bars[bars.length - 2].close &&
          (last.high - max(last.open, last.close)) / span > maxUpperWickRatio)
        return const EntryPlan(rejection: '完整K线上影过长，等待抛压消化');
    }
    final t1 = !MarketRules.isTPlusZero(quote.code);
    var targetBars = bars;
    if (t1) {
      final daily = CompletedDailyBars.forAShare(
        dailyCandles,
        quote.code,
        clock,
      );
      if (daily.length < 20)
        return const EntryPlan(rejection: 'T+1缺少20根完整真实日线');
      if (!CompletedDailyBars.coversPreviousSession(daily, clock))
        return const EntryPlan(rejection: 'T+1日线未更新至上一交易日');
      if (daily.any((bar) => bar.adjustment != daily.last.adjustment))
        return const EntryPlan(rejection: 'T+1日线复权口径不一致');
      if (MarketCandle.calculateEma(daily, 5) <
              MarketCandle.calculateEma(daily, 20) ||
          quote.price < MarketCandle.calculateEma(daily, 20))
        return const EntryPlan(rejection: 'T+1日线趋势未确认');
      if (useNextSessionTarget) targetBars = daily;
    }
    final rawAtr = bars.length >= 5
        ? MarketCandle.calculateAtr(bars, period: min(14, bars.length - 1))
        : quote.price * (MarketRules.isEtf(quote.code) ? 0.006 : 0.012);
    final atr = (rawAtr.isFinite && rawAtr > 0)
        ? rawAtr
        : quote.price * (MarketRules.isEtf(quote.code) ? 0.006 : 0.012);
    final stop = IntradayPolicy.initialStopDistance(
      quote.code,
      buyPrice,
      atr,
      wideBoardBreathing: riskSwitches.enableHighCapitalUtilization,
    );
    final minutes =
        MarketTradingStatus.sessionFor(
          quote.region,
          now: clock,
        ).minutesToClose;
    final dailyTarget = t1 && useNextSessionTarget;
    // Align T+0 swing target horizon with wideBoardBreathing stop when real daily
    // history is available, preventing 5m ATR targets from colliding with 0.85%+ stop floors.
    double targetAtr = dailyTarget
        ? MarketCandle.calculateAtr(targetBars, period: 14)
        : atr;
    double rawTarget = dailyTarget
        ? min(targetAtr * sqrt(1 + max(0, minutes) / 240),
            quote.price * MarketRules.priceLimitRatio(quote.code))
        : min(atr * 4.5, atr * sqrt(max(1, minutes / 5)));
    if (!dailyTarget &&
        riskSwitches.enableHighCapitalUtilization &&
        dailyCandles.length >= 15) {
      final validDaily = dailyCandles
          .where(
            (c) =>
                c.isValid &&
                c.isComplete &&
                c.symbol == quote.code &&
                c.market == quote.region,
          )
          .toList()
        ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
      if (validDaily.length >= 15) {
        final dailyAtr = MarketCandle.calculateAtr(validDaily, period: 14);
        if (dailyAtr.isFinite && dailyAtr > 0) {
          final maxCap = quote.region == MarketRegion.aShare
              ? quote.price * MarketRules.priceLimitRatio(quote.code)
              : quote.price * 0.08;
          final swingTarget = min(dailyAtr * 2.0, maxCap);
          if (swingTarget > rawTarget) {
            rawTarget = swingTarget;
            targetAtr = dailyAtr;
            targetBars = validDaily;
          }
        }
      }
    }
    // Keep the objective anchored to the signal. A higher offer consumes
    // potential profit and cannot move the target upwards.
    var targetQuote = quote.price + rawTarget;
    final zones = SupportResistanceDetector(
      lookbackWindow: 3,
      thresholdRatio: (targetAtr / quote.price * .5).clamp(.001, .015),
    ).detectZones(targetBars, asOf: clock, onlyUnbroken: true);
    for (final zone in zones) {
      if (!zone.isSupport &&
          !zone.isBroken &&
          zone.touchCount >= 2 &&
          zone.topLevel >= quote.price) {
        targetQuote = min(targetQuote, zone.bottomLevel);
      }
    }
    final limitedByResistance = targetQuote < quote.price + rawTarget;
    if (targetQuote <= buyPrice)
      return const EntryPlan(rejection: '买价已接近确认的阻力区或超过波动目标');
    final double? netRewardToRisk = stop > 0
        ? (targetQuote - buyPrice) / stop
        : null;
    final conviction = ConvictionEvaluator.evaluate(
      quote: quote,
      bars: bars,
      confirmedRetest: retest == RetestOutcome.held,
      netRewardToRisk: netRewardToRisk,
      consensusBullScore: consensusBullScore,
      switches: riskSwitches,
    );
    final effectiveExposureLimit = riskSwitches.enableSinglePositionCap
        ? min(IntradayPolicy.maxExposure, exposureLimit.clamp(0.0, 1.0))
        : (exposureLimit > 0 ? 1.0 : 0.0);
    final deployable = IntradayPolicy.deployableCash(cash);
    double effectivePosCap = conviction.positionCapRatio;
    double effectiveT1PosCap = conviction.t1PositionCapRatio;
    if (riskSwitches.enableHighCapitalUtilization &&
        equity > 0 &&
        deployable > IntradayPolicy.maxResidualIdleCash &&
        deployable <= equity * 0.65) {
      final sweepCap = min(0.88, deployable / equity);
      effectivePosCap = max(effectivePosCap, sweepCap);
      effectiveT1PosCap = max(effectiveT1PosCap, sweepCap);
    }
    var budget = min(
      min(deployable, equity * effectivePosCap),
      equity * effectiveExposureLimit - marketValue,
    );
    if (themeClusterRoom != null && themeClusterRoom.isFinite) {
      budget = min(budget, max(0.0, themeClusterRoom));
    }
    if (t1)
      budget = min(
        budget,
        IntradayPolicy.t1Budget(
          equity,
          t1Exposure,
          t1Positions,
          maxPositionOverride: effectiveT1PosCap,
          maxExposureOverride: conviction.t1ExposureCapRatio,
          maxPositionsOverride: !riskSwitches.enableSinglePositionCap
              ? IntradayPolicy.maxPositions
              : (riskSwitches.enableHighCapitalUtilization
                  ? IntradayPolicy.maxPositions
                  : null),
        ),
      );
    if (budget <= 0) return const EntryPlan(rejection: '仓位上限或可用余额不足');
    final singleTradeBudget =
        equity *
        IntradayPolicy.riskPerTrade *
        riskMultiplier.clamp(0.0, 1.0) *
        conviction.riskBudgetMultiplier;
    final riskBudget = riskSwitches.enableHighCapitalUtilization
        ? singleTradeBudget
        : min(singleTradeBudget, remainingOpenRisk ?? singleTradeBudget);
    if (riskBudget <= 0) return const EntryPlan(rejection: '组合止损风险额度用尽');
    final minimum = MarketRules.minOrderShares(quote.code);
    TradePayoff payoff(int shares) => TradePayoff.estimate(
      symbol: quote.code,
      shares: shares,
      entryFill: buyPrice,
      signalPrice: quote.price,
      targetQuote: targetQuote,
      stopQuote: buyPrice - stop,
    );

    // Monotonic search includes minimum commissions in both budget and risk.
    var lo = 0, hi = (budget / buyPrice / 100).floor();
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      final p = payoff(mid * 100);
      final debit = buyPrice * mid * 100 + p.buyFee;
      if (debit <= budget && p.netRisk <= riskBudget) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    if (lo * 100 < minimum) {
      final oneLot = payoff(minimum);
      final reason = buyPrice * minimum + oneLot.buyFee > budget
          ? (t1 ? 'T+1额度不足以买入最小交易单位（含费用）' : '资金不足最小交易单位（含费用）')
          : riskBudget < singleTradeBudget
          ? '组合止损风险额度不足最小交易单位'
          : '单笔止损风险额度不足最小交易单位';
      return EntryPlan(rejection: reason);
    }
    final result = payoff(lo * 100);
    if (!IntradayPolicy.acceptsPayoff(
      result,
      equity: equity,
      stopDistance: stop,
      shares: lo * 100,
    )) {
      return EntryPlan(
        rejection: limitedByResistance ? '上方阻力限制扣费后收益空间' : '扣除费用后收益空间不足',
      );
    }
    return EntryPlan(
      shares: lo * 100,
      confirmedRetest: retest == RetestOutcome.held,
      atr: atr,
      stopDistance: stop,
      targetDistance: targetQuote - buyPrice,
      maxEntryPrice: buyPrice,
      netRisk: result.netRisk,
      netReward: result.netReward,
      convictionTier: conviction.tier,
      convictionScore: conviction.score,
      effectivePositionCap: t1
          ? conviction.t1PositionCapRatio
          : conviction.positionCapRatio,
      effectiveT1ExposureCap: conviction.t1ExposureCapRatio,
    );
  }
}
