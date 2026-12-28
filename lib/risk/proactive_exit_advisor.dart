import 'dart:math';

import '../market_models.dart';
import 'intraday_policy.dart';
import 'risk_switch_config.dart';
import 'trade_payoff.dart';

class ProactiveExitDecision {
  final bool shouldExit;
  final String reason;
  final String lesson;

  const ProactiveExitDecision({
    required this.shouldExit,
    this.reason = '',
    this.lesson = '',
  });

  static const hold = ProactiveExitDecision(shouldExit: false);
}

/// Pre-emptive exit engine that harvests climax upper-wick spikes, shields
/// former winners from collapsing below breakeven, and intercepts morning /
/// intraday cliff-drops before waiting for a 15m bar close or deep hard stop.
class ProactiveExitAdvisor {
  static ProactiveExitDecision evaluateTick({
    required PositionItem pos,
    required MarketStockItem quote,
    DateTime? now,
    RiskSwitchConfig riskSwitches = const RiskSwitchConfig(),
  }) {
    final clock = now ?? DateTime.now();
    if (pos.costPrice <= 0 ||
        !MarketTradingStatus.isAssetTradableNow(
          pos.symbol,
          customUtcNow: clock,
        )) {
      return ProactiveExitDecision.hold;
    }
    final shares = pos.availableSharesAt(clock);
    if (shares < 100) return ProactiveExitDecision.hold;

    final fill = IntradayPolicy.simulatedFillPrice(quote, OrderAction.sell);
    if (fill == null || !fill.isFinite || fill <= 0) {
      return ProactiveExitDecision.hold;
    }

    final bjNow = clock.toUtc().add(const Duration(hours: 8));
    final bjBuy = pos.buyTime.toUtc().add(const Duration(hours: 8));
    final bool isOvernight = DateTime(bjNow.year, bjNow.month, bjNow.day)
        .isAfter(DateTime(bjBuy.year, bjBuy.month, bjBuy.day));

    final double effectivePeak = isOvernight
        ? max(pos.highestPriceSinceBuy, max(quote.price, quote.high))
        : max(pos.highestPriceSinceBuy, quote.price);

    final sellFee = const SimulationFeeModel()
        .calculate(
          action: OrderAction.sell,
          referencePrice: fill,
          shares: shares,
          symbol: pos.symbol,
        )
        .explicitFee;
    final netNow = TradePayoff.realizedNet(pos, shares, fill, sellFee);
    final peakGrossReturn = (effectivePeak - pos.costPrice) / pos.costPrice;
    final currentGrossReturn = (fill - pos.costPrice) / pos.costPrice;
    final bool bigWaveMode = riskSwitches.enableHighCapitalUtilization;

    if (bigWaveMode && quote.isLimitUp) {
      return ProactiveExitDecision.hold;
    }

    final bool isT0Fast = pos.isT0 && quote.region != MarketRegion.hkShare;
    final double minHarvestGross = bigWaveMode ? (isT0Fast ? 0.024 : 0.036) : 0.0;
    final double minHarvestNet = bigWaveMode
        ? max(15.0, pos.totalCost * 0.0080)
        : max(3.0, pos.totalCost * 0.0025);

    if (riskSwitches.enableTrailingTakeProfit &&
        currentGrossReturn >= minHarvestGross &&
        netNow >= minHarvestNet) {
      final double span = quote.high - quote.low;
      if (quote.high >= pos.costPrice * (bigWaveMode ? 1.040 : 1.018) &&
          span > pos.costPrice * 0.012 &&
          (quote.high - quote.price) / span >= (bigWaveMode ? 0.50 : 0.45)) {
        return const ProactiveExitDecision(
          shouldExit: true,
          reason: '止盈：冲高出现长上影抛压，提前锁定净收益',
          lesson: '冲高回落形成长上影时按可成交价提前锁利，避免利润回吐',
        );
      }

      final double wavePeakTrigger = bigWaveMode ? 0.048 : 0.022;
      final double wavePullbackShare = bigWaveMode ? 0.36 : 0.32;
      final bool weakFlowOnPullback =
          !bigWaveMode || quote.activeBuyFlowRatio < 0.48;
      if (peakGrossReturn >= wavePeakTrigger &&
          (effectivePeak - quote.price) >=
              max((effectivePeak - pos.costPrice) * wavePullbackShare,
                  pos.costPrice * (bigWaveMode ? 0.014 : 0.0085)) &&
          !pos.isCurveRising &&
          weakFlowOnPullback) {
        return const ProactiveExitDecision(
          shouldExit: true,
          reason: '止盈：自波峰回撤超过保护比例，及时锁利落袋',
          lesson: '浮盈扩大后自高点回撤超过阈值时主动止盈落袋',
        );
      }

      final bool isStrongActiveRunner = peakGrossReturn >= 0.018 &&
          quote.intradayStrength >= 0.80 &&
          quote.activeBuyFlowRatio >= 0.56 &&
          (effectivePeak - quote.price) <
              (effectivePeak - pos.costPrice) * 0.28;

      if (!bigWaveMode &&
          !isStrongActiveRunner &&
          (pos.isProfitableCurvePeakingAndTurningDown ||
              pos.isOvernightT1UnlockedExitTriggered ||
              pos.isOscillatingWavePeakExit)) {
        return const ProactiveExitDecision(
          shouldExit: true,
          reason: '止盈：分时波峰动能转弱，主动锁定净利',
          lesson: '分时曲线见顶拐头时优先按实盘可成交净利出场',
        );
      }
    }

    if ((riskSwitches.enableTrailingTakeProfit ||
            riskSwitches.enableHardStopLoss) &&
        peakGrossReturn >= (bigWaveMode ? 0.026 : 0.018) &&
        quote.price <= pos.costPrice * (bigWaveMode ? 1.0055 : 1.0015) &&
        (!quote.isAboveVwap || quote.price < quote.open || !pos.isCurveRising)) {
      return const ProactiveExitDecision(
        shouldExit: true,
        reason: '保本防守：曾大幅浮盈标的回落逼近成本线，断崖前抢先平仓',
        lesson: '曾录得显著浮盈的持仓绝不允许回吐至深亏，逼近成本线且转弱即刻防守退出',
      );
    }

    if (riskSwitches.enableHardStopLoss) {
      final int heldSecs = max(
        0,
        clock.toUtc().difference(pos.buyTime.toUtc()).inSeconds,
      );
      if (!isOvernight && heldSecs < 90 && currentGrossReturn > -0.018) {
        return ProactiveExitDecision.hold;
      }

      if (bigWaveMode) {
        // HK T+0 carries ~0.25% round-trip stamp duty: avoid premature noise exits
        // during the first 90 minutes unless catastrophe stop triggers.
        if (quote.region == MarketRegion.hkShare &&
            !isOvernight &&
            heldSecs < 90 * 60 &&
            currentGrossReturn > -0.055) {
          return ProactiveExitDecision.hold;
        }
        final bjMins = bjNow.hour * 60 + bjNow.minute;
        final isMorningShakeoutWindow =
            isOvernight &&
            (quote.region == MarketRegion.aShare ||
                quote.region == MarketRegion.hkShare) &&
            bjMins >= 9 * 60 + 30 &&
            bjMins < 9 * 60 + 45;
        final span = quote.high - quote.low;
        final reboundingFromLow =
            span > 0 &&
            quote.low > 0 &&
            (quote.price - quote.low) / span >= 0.28 &&
            quote.price >= quote.low * 1.005;
        if ((isMorningShakeoutWindow || pos.isCurveRising || reboundingFromLow) &&
            currentGrossReturn > -0.055) {
          return ProactiveExitDecision.hold;
        }
      }

      if (currentGrossReturn <= (bigWaveMode ? -0.0350 : -0.0095) &&
          !quote.isAboveVwap &&
          quote.open > 0 &&
          quote.price <= quote.open * (bigWaveMode ? 0.970 : 0.991) &&
          quote.intradayStrength <= (bigWaveMode ? 0.20 : 0.25)) {
        return const ProactiveExitDecision(
          shouldExit: true,
          reason: '前置止损：跌破开盘价与分时均价线加速跳水，提前截断断崖回撤',
          lesson: '开盘或盘中跌破开盘价与分时均价线且紧贴日内低点时提前截断亏损',
        );
      }

      final bool weakFlow =
          (quote.outerBuyVolume + quote.innerSellVolume > 0 &&
              quote.activeBuyFlowRatio < 0.42) ||
          (quote.hasRealOrderBook && quote.orderBookImbalance < -0.22);
      if (currentGrossReturn <= (bigWaveMode ? -0.0320 : -0.0085) &&
          !quote.isAboveVwap &&
          !pos.isCurveRising &&
          weakFlow) {
        return const ProactiveExitDecision(
          shouldExit: true,
          reason: '前置止损：买盘承接塌陷且主动抛压占优，提前平仓避险',
          lesson: '水下弱势且盘口买盘塌陷或主动卖盘占优时不等深跌即刻止损',
        );
      }
    }

    return ProactiveExitDecision.hold;
  }

  /// Fast single-timeframe 5-minute breakdown detector that protects during
  /// 09:30-09:45 before the first 15-minute candle has closed.
  static bool confirmedFast5mBreakdown(
    PositionItem pos,
    List<MarketCandle> fiveMinBars,
    DateTime nowUtc,
  ) {
    if (pos.costPrice <= 0 || pos.profitRatio > -0.0090) return false;
    final market = MarketRules.resolveRegion(pos.symbol);
    final byClose = <DateTime, MarketCandle>{};
    for (final bar in fiveMinBars) {
      if (!bar.isComplete ||
          !bar.isValid ||
          bar.closeTime.isAfter(nowUtc) ||
          bar.symbol != pos.symbol ||
          bar.market != market ||
          bar.closeTime.difference(bar.openTime) != const Duration(minutes: 5) ||
          (bar.source != DataSourceKind.live &&
              bar.source != DataSourceKind.cache)) {
        continue;
      }
      byClose[bar.closeTime.toUtc()] = bar;
    }
    if (byClose.length < 10) return false;
    final bars = byClose.values.toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    final last = bars.last;
    if (nowUtc.difference(last.closeTime) > const Duration(minutes: 10)) {
      return false;
    }
    final previous = bars[bars.length - 2];
    final ema10 = MarketCandle.calculateEma(bars, 10);
    final ema20 = MarketCandle.calculateEma(bars, min(20, bars.length));
    final priorSlice = bars.sublist(max(0, bars.length - 6), bars.length - 1);
    final avgPriorVol = priorSlice.isEmpty
        ? 0.0
        : priorSlice.fold<double>(0.0, (s, b) => s + b.volume) /
            priorSlice.length;
    final bool volumeExpansion =
        avgPriorVol > 0 && last.volume > avgPriorVol * 1.25;
    return last.isBearish &&
        last.close < ema10 &&
        last.close < ema20 &&
        pos.currentPrice <= last.close * 1.001 &&
        (previous.isBearish || volumeExpansion);
  }
}
