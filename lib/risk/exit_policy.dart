import 'dart:math';

import '../market/exchange_calendar.dart';
import '../market_models.dart';
import 'risk_switch_config.dart';
import 'trade_payoff.dart';

/// Risk-normalized exits. Fees/slippage count toward breakeven. A ratchet stays
/// armed after a gap through its floor, including when that exit realizes a loss.
class ExitPolicy {
  static const _target = '止盈：可成交价格达到扣费后目标';
  static const _defensiveTarget = '止盈：风险信号下达到防御目标';
  static const _pullback = '止盈：冲高回撤，锁定仍可实现的净收益';
  static const _defensivePullback = '止盈：风险信号下冲高回撤';

  static double minimumProfitAtFill(PositionItem pos, int shares, String reason) {
    final minimum = TradePayoff.minimumTakeProfit(pos, shares);
    final riskMultiple = switch (reason) {
      _target => 1.25,
      _defensiveTarget => .5,
      _pullback => .65,
      _defensivePullback => .3,
      _ => 0.0,
    };
    if (riskMultiple == 0 || pos.totalShares <= 0 || shares <= 0) return minimum;
    final risk = TradePayoff.lossAtStop(
      symbol: pos.symbol,
      shares: shares,
      entryFill: pos.costPrice,
      stopQuote: pos.initialStopLossPrice,
      buyFee: pos.estimatedEntryFee * shares / pos.totalShares,
    );
    return max(minimum, risk * riskMultiple);
  }

  static bool _quoteWeak(PositionItem pos, MarketStockItem? quote) =>
      quote != null &&
      ((quote.prevClose > 0 && quote.price <= quote.prevClose * .97) ||
       pos.highestPriceSinceBuy - quote.price >= pos.costPrice - pos.initialStopLossPrice);

  static bool hasRecentIssuerEvent(
    PositionItem position,
    Iterable<MorningNewsItem> news,
    DateTime now,
  ) {
    final name = position.name.trim();
    final code = RegExp.escape(position.symbol.toUpperCase());
    final symbolTag = RegExp('(?:[（(]$code[）)]|\\b$code\\.(?:SH|SZ|HK|US)\\b)');
    final riskWords = RegExp(
      '配售|供股|折价增发|折價增發|盈利预警|盈利預警|业绩预亏|業績預虧|'
      '终止收购|終止收購|潜在收购|潛在收購|立案调查|立案調查|清盘|清盤',
    );
    return news.any((item) {
      final time = item.publishedAt;
      if (time == null || time.isAfter(now) ||
          now.difference(time) > const Duration(hours: 24)) return false;
      return (name.length >= 4 && item.title.contains(name) ||
              symbolTag.hasMatch(item.title.toUpperCase())) &&
          riskWords.hasMatch(item.title);
    });
  }

  static bool confirmedBreakdown(PositionItem pos, List<MarketCandle> five,
      List<MarketCandle> fifteen, DateTime now) {
    final market = MarketRules.resolveRegion(pos.symbol);
    AdjustmentMode? adjustment;
    bool broken(List<MarketCandle> input, Duration period) {
      final byClose = <DateTime, MarketCandle>{};
      for (final bar in input) {
        if (!bar.isComplete ||
            !bar.isValid ||
            bar.closeTime.isAfter(now) ||
            bar.symbol != pos.symbol ||
            bar.market != market ||
            bar.closeTime.difference(bar.openTime) != period ||
            (bar.source != DataSourceKind.live &&
                bar.source != DataSourceKind.cache)) continue;
        if (adjustment != null && adjustment != bar.adjustment) return false;
        adjustment = bar.adjustment;
        byClose[bar.closeTime.toUtc()] = bar;
      }
      if (byClose.length < 10) return false;
      final bars = byClose.values.toList()
        ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
      final last = bars.last, previous = bars[bars.length - 2];
      final ema10 = MarketCandle.calculateEma(bars, 10);
      return now.difference(last.closeTime) < period &&
          previous.closeTime.isAtSameMomentAs(last.openTime) &&
          previous.volume > 0 &&
          last.volume > 0 &&
          previous.isBearish &&
          last.isBearish &&
          last.close < previous.low &&
          last.close < ema10 &&
          pos.currentPrice < ema10 &&
          pos.currentPrice < MarketCandle.calculateEma(bars, 5);
    }

    return broken(five, const Duration(minutes: 5)) &&
        broken(fifteen, const Duration(minutes: 15));
  }

  /// Structural daily trend-break exit aligned with walk-forward OOS verification:
  /// exits overnight holdings that close below daily SMA20*0.988 (ETFs) or
  /// SMA50*0.985 (equities) for 3 consecutive completed daily sessions without rising.
  static bool confirmedDailyTrendBreak(
    PositionItem pos,
    List<MarketCandle> dailyCandles,
    DateTime nowUtc, {
    int consecutiveDays = 3,
  }) {
    if (pos.costPrice <= 0 || pos.isCurveRising) return false;
    final bjNow = nowUtc.toUtc().add(const Duration(hours: 8));
    final bjBuy = pos.buyTime.toUtc().add(const Duration(hours: 8));
    final isOvernight = DateTime(
      bjNow.year,
      bjNow.month,
      bjNow.day,
    ).isAfter(DateTime(bjBuy.year, bjBuy.month, bjBuy.day));
    if (!isOvernight) return false;

    final market = MarketRules.resolveRegion(pos.symbol);
    AdjustmentMode? adjustment;
    final byDate = <DateTime, MarketCandle>{};
    for (final c in dailyCandles) {
      if (!c.isValid ||
          !c.isComplete ||
          c.symbol != pos.symbol ||
          c.market != market ||
          c.closeTime.isAfter(nowUtc) ||
          (c.source != DataSourceKind.live &&
              c.source != DataSourceKind.cache)) {
        continue;
      }
      if (adjustment != null && adjustment != c.adjustment) return false;
      adjustment = c.adjustment;
      final local = ExchangeCalendar.localDateTime(market, c.closeTime);
      final dayKey = DateTime.utc(local.year, local.month, local.day);
      final existing = byDate[dayKey];
      if (existing == null || c.closeTime.isAfter(existing.closeTime)) {
        byDate[dayKey] = c;
      }
    }
    final valid = byDate.values.toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    final isEtf = MarketRules.isEtf(pos.symbol);
    final period = isEtf ? 20 : 50;
    final buffer = isEtf ? 0.988 : 0.985;
    if (valid.length < period + consecutiveDays) return false;

    for (int offset = 0; offset < consecutiveDays; offset++) {
      final idx = valid.length - 1 - offset;
      double sum = 0.0;
      for (int i = idx - period + 1; i <= idx; i++) {
        sum += valid[i].close;
      }
      final sma = sum / period;
      if (valid[idx].close >= sma * buffer) return false;
    }
    double latestSum = 0.0;
    for (int i = valid.length - period; i < valid.length; i++) {
      latestSum += valid[i].close;
    }
    final latestSma = latestSum / period;
    return pos.currentPrice < latestSma * buffer;
  }

  static double effectiveHardStopPrice(
    PositionItem pos, {
    bool bigWaveRunner = false,
  }) {
    if (!bigWaveRunner || pos.costPrice <= 0) {
      return pos.initialStopLossPrice;
    }
    final effAtr = (pos.atr.isFinite && pos.atr > 0)
        ? pos.atr
        : pos.costPrice * (MarketRules.isEtf(pos.symbol) ? 0.010 : 0.015);
    final baseDist = IntradayPolicy.initialStopDistance(
      pos.symbol,
      pos.costPrice,
      effAtr,
      wideBoardBreathing: true,
    );
    final isWide =
        MarketRules.isWidePriceLimitBoard(pos.symbol) ||
        MarketRules.resolveRegion(pos.symbol) == MarketRegion.hkShare ||
        MarketRules.resolveRegion(pos.symbol) == MarketRegion.usShare;
    final minBuffer = MarketRules.isEtf(pos.symbol)
        ? 0.022
        : (isWide ? 0.038 : 0.030);
    final maxBuffer = MarketRules.isEtf(pos.symbol)
        ? 0.038
        : (isWide ? 0.060 : 0.048);
    final widenedDist = (baseDist * 1.6).clamp(
      pos.costPrice * minBuffer,
      pos.costPrice * maxBuffer,
    );
    return pos.costPrice - widenedDist;
  }

  static double catastropheStopPrice(PositionItem pos) {
    if (pos.costPrice <= 0) return pos.initialStopLossPrice;
    final isWide =
        MarketRules.isWidePriceLimitBoard(pos.symbol) ||
        MarketRules.resolveRegion(pos.symbol) == MarketRegion.hkShare ||
        MarketRules.resolveRegion(pos.symbol) == MarketRegion.usShare;
    final ratio = MarketRules.isEtf(pos.symbol)
        ? 0.055
        : (isWide ? 0.080 : 0.065);
    return pos.costPrice * (1.0 - ratio);
  }

  static bool isBriefDipRebounding(
    PositionItem pos,
    MarketStockItem? quote,
    DateTime clock,
  ) {
    final bjNow = clock.toUtc().add(const Duration(hours: 8));
    final bjBuy = pos.buyTime.toUtc().add(const Duration(hours: 8));
    final isOvernight = DateTime(
      bjNow.year,
      bjNow.month,
      bjNow.day,
    ).isAfter(DateTime(bjBuy.year, bjBuy.month, bjBuy.day));
    final bjMins = bjNow.hour * 60 + bjNow.minute;
    final region = MarketRules.resolveRegion(pos.symbol);
    final isMorningShakeoutWindow =
        isOvernight &&
        (region == MarketRegion.aShare || region == MarketRegion.hkShare) &&
        bjMins >= 9 * 60 + 30 &&
        bjMins < 9 * 60 + 45;
    if (isMorningShakeoutWindow) return true;
    if (pos.isCurveRising) return true;
    if (quote != null) {
      final span = quote.high - quote.low;
      final hasLowerShadowBounce =
          span > 0 &&
          quote.low > 0 &&
          (quote.price - quote.low) / span >= 0.35 &&
          quote.price >= quote.low * 1.006;
      final hasBuyAbsorption =
          (quote.outerBuyVolume + quote.innerSellVolume > 0 &&
              quote.activeBuyFlowRatio >= 0.52) ||
          (quote.hasRealOrderBook && quote.orderBookImbalance >= 0.15);
      if (hasLowerShadowBounce || hasBuyAbsorption) return true;
    }
    return false;
  }

  static double floor(PositionItem pos, {bool bigWaveRunner = false}) {
    final hardStop = effectiveHardStopPrice(
      pos,
      bigWaveRunner: bigWaveRunner,
    );
    final risk = pos.costPrice - pos.initialStopLossPrice;
    final peakGain = pos.highestPriceSinceBuy - pos.costPrice;
    if (risk <= 0 || peakGain <= 0 || pos.totalShares <= 0)
      return hardStop;
    final entryDebit = pos.costPrice + pos.estimatedEntryFee / pos.totalShares;
    // Sell commission and tax depend on the exit fill. Solve at breakeven
    // so a later quote cannot loosen an already armed floor.
    var exitFill = entryDebit;
    for (var i = 0; i < 5; i++) {
      final fees = const SimulationFeeModel().calculate(
          action: OrderAction.sell,
          referencePrice: exitFill,
          shares: pos.totalShares,
          symbol: pos.symbol);
      exitFill = entryDebit + fees.explicitFee / pos.totalShares;
    }
    final breakEven = exitFill / (1 - IntradayPolicy.slippageRate);
    final costs = breakEven - pos.costPrice;
    if (bigWaveRunner) {
      final peakGainRatio = pos.costPrice > 0 ? peakGain / pos.costPrice : 0.0;
      final isT0Fast = pos.isT0 &&
          MarketRules.resolveRegion(pos.symbol) != MarketRegion.hkShare;
      final armRatio = isT0Fast ? 0.022 : 0.032;
      final trailRatio = isT0Fast ? 0.035 : 0.052;
      if (peakGainRatio < armRatio) return hardStop;
      final netMoat = breakEven + pos.costPrice * 0.0060;
      if (peakGainRatio < trailRatio) return netMoat;
      // Prevent tiny 5m-bar ATR (~0.2%) from choking big-wave chandelier trails.
      final dailyScaleFloor =
          pos.costPrice * (MarketRules.isEtf(pos.symbol) ? 0.011 : 0.012);
      final atrUnit = pos.atr > 0
          ? max(pos.atr, dailyScaleFloor)
          : pos.costPrice * 0.012;
      final chandelier = pos.highestPriceSinceBuy - 2.2 * atrUnit;
      var stopFloor = max(netMoat, chandelier);
      if (peakGainRatio >= 0.12) {
        final lockShare = peakGainRatio >= 0.16 ? 0.70 : 0.58;
        stopFloor = max(stopFloor, pos.costPrice + peakGain * lockShare);
      }
      return stopFloor;
    }
    if (peakGain < risk || peakGain < risk + costs) {
      return pos.initialStopLossPrice;
    }
    if (peakGain >= 1.8 * risk + costs) {
      return max(breakEven, pos.costPrice + peakGain * .65);
    }
    return breakEven;
  }

  static ({double stop, double target, double breakEven}) levels(
    PositionItem pos, {
    MarketStockItem? quote,
    bool eventRisk = false,
    DateTime? now,
    RiskSwitchConfig riskSwitches = const RiskSwitchConfig(),
  }) {
    final risk = pos.costPrice - pos.initialStopLossPrice;
    final stop = floor(
      pos,
      bigWaveRunner: riskSwitches.enableHighCapitalUtilization,
    );
    final shares = pos.availableSharesAt(now ?? DateTime.now());
    final quantity = shares > 0 ? shares : pos.totalShares;
    final weak = _quoteWeak(pos, quote);
    final targetReason = eventRisk || weak ? _defensiveTarget : _target;
    return (
      stop: weak && eventRisk ? max(stop, pos.costPrice - risk * .5) : stop,
      target: TradePayoff.referenceForNet(
        pos, quantity, minimumProfitAtFill(pos, quantity, targetReason),
      ),
      breakEven: TradePayoff.referenceForNet(pos, quantity, 0),
    );
  }

  static ({bool shouldExit, String reason, String lesson}) evaluate(
    PositionItem pos, {
    DateTime? now,
    MarketStockItem? quote,
    bool eventRisk = false,
    RiskSwitchConfig riskSwitches = const RiskSwitchConfig(),
    bool forceTailExit = false,
  }) {
    final clock = now ?? DateTime.now();
    if (!MarketTradingStatus.isAssetTradableNow(
          pos.symbol,
          customUtcNow: clock,
        ) ||
        pos.availableSharesAt(clock) < 100) {
      return (shouldExit: false, reason: '', lesson: '');
    }
    final bool bigWaveMode = riskSwitches.enableHighCapitalUtilization;
    if (bigWaveMode &&
        !eventRisk &&
        quote != null &&
        quote.isLimitUp &&
        (quote.askPrices.isEmpty ||
            quote.askVolumes.isEmpty ||
            quote.askVolumes.first == 0)) {
      return (shouldExit: false, reason: '', lesson: '');
    }
    final thresholds = levels(
      pos,
      quote: quote,
      eventRisk: eventRisk,
      now: clock,
      riskSwitches: riskSwitches,
    );
    final reference = quote == null || quote.bidPrices.isEmpty
        ? pos.currentPrice
        : min(pos.currentPrice, quote.bidPrices.first);
    final baseFloor = floor(pos, bigWaveRunner: bigWaveMode);
    final hardStop = effectiveHardStopPrice(pos, bigWaveRunner: bigWaveMode);
    final catastropheStop = catastropheStopPrice(pos);
    String reason = '';
    if (riskSwitches.enableHardStopLoss && bigWaveMode) {
      if (reference <= catastropheStop) {
        reason = '深跌熔断止损：价格跌破极限风控线';
      } else if (reference <= hardStop &&
          !isBriefDipRebounding(pos, quote, clock)) {
        reason = '结构确认止损：跌破防洗盘保护线且未现反弹承接';
      }
    } else if (riskSwitches.enableHardStopLoss &&
        reference <= pos.initialStopLossPrice) {
      reason = '风险预算止损：价格触及建仓止损线';
    }
    if (reason.isEmpty &&
        riskSwitches.enableHardStopLoss &&
        reference <= thresholds.stop &&
        thresholds.stop > baseFloor) {
      reason = '公告风险与报价转弱同时确认，提前止损';
    } else if (reason.isEmpty &&
        riskSwitches.enableTrailingTakeProfit &&
        reference <= thresholds.stop &&
        thresholds.stop > hardStop) {
      reason = '风险单位移动防守：已激活的保护线被触及';
    } else if (reason.isEmpty &&
        quote != null &&
        clock.difference(pos.buyTime) >= const Duration(seconds: 30)) {
      final fill = IntradayPolicy.simulatedFillPrice(quote, OrderAction.sell);
      final shares = pos.availableSharesAt(clock);
      if (fill != null) {
        final fee = const SimulationFeeModel()
            .calculate(
              action: OrderAction.sell,
              referencePrice: fill,
              shares: shares,
              symbol: pos.symbol,
            )
            .explicitFee;
        final net = TradePayoff.realizedNet(pos, shares, fill, fee);
        final defensive = eventRisk || _quoteWeak(pos, quote);
        final targetReason = defensive ? _defensiveTarget : _target;
        final pullbackReason = defensive ? _defensivePullback : _pullback;
        final targetNet = minimumProfitAtFill(pos, shares, targetReason);
        final pullbackNet = minimumProfitAtFill(pos, shares, pullbackReason);
        final risk = pos.costPrice - pos.initialStopLossPrice;
        final peakReached =
            pos.highestPriceSinceBuy >=
            TradePayoff.referenceForNet(
              pos,
              shares,
              max(pullbackNet, targetNet * .8),
            );
        if (bigWaveMode && !eventRisk) {
          // Let big trend waves run uncapped; trailing floor handles profit lock.
        } else if (net + 1e-8 >= targetNet &&
            reference + 1e-8 >= thresholds.target) {
          reason = targetReason;
        } else if (riskSwitches.enableTrailingTakeProfit &&
            net + 1e-8 >= pullbackNet &&
            peakReached &&
            pos.highestPriceSinceBuy - reference >= risk * .25) {
          reason = pullbackReason;
        }
      }
    }
    if (reason.isEmpty &&
        forceTailExit &&
        riskSwitches.enableTailWindowFreeze) {
      final session = MarketTradingStatus.sessionFor(
        MarketRules.resolveRegion(pos.symbol),
        now: clock,
      );
      if (session.open &&
          session.minutesToClose <= IntradayPolicy.stopOpeningMinutes) {
        reason = '尾盘风控清仓：收盘前${IntradayPolicy.stopOpeningMinutes}分钟内退出持仓';
      }
    }
    return (
      shouldExit: reason.isNotEmpty,
      reason: reason,
      lesson: '优先检查止损，按可成交价、股数和双边费用复核止盈',
    );
  }
}
