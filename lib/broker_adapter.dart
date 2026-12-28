import 'dart:async';
// ============================================================================
// 文件路径: quant_app-main/lib/broker_adapter.dart
// 描述: 全真模拟与统一实盘网关经纪商适配器 (含零误差会计恒等式与真实市价撮合保护)
// ============================================================================

import 'dart:math';

import 'market_models.dart';
import 'market_data_service.dart';
import 'database_helper.dart';
import 'data/quote_race.dart';
import 'risk/trade_payoff.dart';
import 'risk/exit_policy.dart';
import 'risk/risk_switch_config.dart';

abstract class BaseBrokerAdapter {
  Future<OrderResult> submitOrder(TradeOrder order);
  Future<List<PositionItem>> queryPositions();
  Future<AccountInfo> queryAccount();
  Future<bool> isCircuitBreakerTriggered();
  void syncPositionsMemory(List<PositionItem> positions);
}

class PaperTradingAdapter implements BaseBrokerAdapter {
  static final PaperTradingAdapter instance = PaperTradingAdapter._init();
  PaperTradingAdapter._init()
    : _quoteProvider = MarketDataService.instance.fetchSingleStockRealtimeQuote,
      _sellQuoteProvider = MarketDataService.instance.fetchHoldingQuote,
      _clock = DateTime.now;

  PaperTradingAdapter.forTesting({
    required Future<MarketStockItem?> Function(String) quoteProvider,
    Future<MarketStockItem?> Function(String)? sellQuoteProvider,
    required DateTime Function() clock,
  }) : _quoteProvider = quoteProvider,
       _sellQuoteProvider = sellQuoteProvider ?? quoteProvider,
       _clock = clock;

  final Future<MarketStockItem?> Function(String) _quoteProvider;
  final Future<MarketStockItem?> Function(String) _sellQuoteProvider;
  final DateTime Function() _clock;

  final List<PositionItem> _memoryPositions = [];
  bool _isInitialized = false;
  final Map<String, DateTime> _t0LastClosedAtMap = {};
  final Set<String> _inFlightSellSymbols = {};
  final Map<String, double> _lastObservedPrices = {};

  final SimulationFeeModel _feeModel = const SimulationFeeModel();
  final PositionAvailabilityCalculator _availabilityCalc =
      const PositionAvailabilityCalculator();

  Future<void> _ensureLoaded() async {
    if (!_isInitialized) {
      final dbPositions = await DatabaseHelper.instance.loadPositions();
      _memoryPositions.clear();
      for (final p in dbPositions) {
        if (p.currentPrice.isFinite && p.currentPrice > 0) {
          _lastObservedPrices[p.symbol] = p.currentPrice;
        }
        _memoryPositions.add(p);
      }
      _isInitialized = true;
    }
  }

  @override
  void syncPositionsMemory(List<PositionItem> positions) {
    _memoryPositions.clear();
    for (final p in positions) {
      if (p.currentPrice.isFinite && p.currentPrice > 0) {
        _lastObservedPrices[p.symbol] = p.currentPrice;
      } else if (_lastObservedPrices.containsKey(p.symbol)) {
        final fallbackPx = _lastObservedPrices[p.symbol]!;
        _memoryPositions.add(
          PositionItem(
            symbol: p.symbol,
            name: p.name,
            costPrice: p.costPrice,
            currentPrice: fallbackPx,
            amount: p.amount,
            buyTime: p.buyTime,
            slotType: p.slotType,
            atr: p.atr,
            highestPriceSinceBuy: max(p.highestPriceSinceBuy, fallbackPx),
            lowestPriceSinceBuy: min(p.lowestPriceSinceBuy, fallbackPx),
            priceHistory: p.priceHistory,
            reservedHands: p.reservedHands,
          ),
        );
        continue;
      }
      _memoryPositions.add(p);
    }
  }

  /// 【修复】：直接复用 queryAccount() 的完整会计恒等式与账本/紧急停止校验，消除两套计算口径不一致的问题
  @override
  Future<bool> isCircuitBreakerTriggered() async {
    final account = await queryAccount();
    return account.isCircuitBreakerActive;
  }

  @override
  Future<AccountInfo> queryAccount() async {
    final db = DatabaseHelper.instance;
    final value = await db.readAccountValuation(clock: _clock);
    final emergencyHalt = await db.getEmergencyHalt();
    final anchor = value.anchor;
    final equity = value.cash + value.marketValue;

    return AccountInfo(
      initialCapital: value.capital,
      availableCash: value.cash,
      marketValue: value.marketValue,
      totalEquity: equity,
      floatingPnl: equity - value.capital - value.realizedPnl,
      realizedPnl: value.realizedPnl,
      todayPnl: equity - (anchor?.start ?? value.capital),
      entryRiskMultiplier: anchor?.riskMultiplier ?? 1,
      isCircuitBreakerActive: emergencyHalt || (anchor?.halted ?? true),
      circuitBreakerReason: emergencyHalt
          ? '已紧急停止'
          : !value.ledgerValid
          ? '账本待核验 · ${LedgerIntegrityReport.describe(value.ledgerErrors)}'
          : anchor?.reason ?? '估值暂不可用，暂停开仓',
      isLedgerConsistent: value.ledgerValid,
      riskPeakEquity: anchor?.peak,
    );
  }

  /// 全真模拟绩效与准入评估
  Future<SimulationReadinessReport> evaluateSimulationReadiness({
    AccountInfo? account,
  }) async {
    account ??= await queryAccount();
    final records = await DatabaseHelper.instance.loadTradeRecords(limit: 5000);
    final closeRecords = records
        .where((r) => (r['action']?.toString() ?? '').contains('平仓'))
        .toList();

    int winCount = 0;
    int lossCount = 0;
    int zeroCount = 0;
    double grossProfit = 0.0;
    double grossLoss = 0.0;
    double runningPnl = 0.0;
    double peakPnl = 0.0;
    double maxDrawdownCash = 0.0;

    for (final r in closeRecords.reversed) {
      final pnl = (r['realized_pnl'] as num?)?.toDouble() ?? 0.0;
      if (pnl > 0) {
        winCount++;
        grossProfit += pnl;
      } else if (pnl < 0) {
        lossCount++;
        grossLoss += pnl.abs();
      } else {
        zeroCount++;
      }
      runningPnl += pnl;
      peakPnl = max(peakPnl, runningPnl);
      maxDrawdownCash = max(maxDrawdownCash, peakPnl - runningPnl);
    }

    final int n = closeRecords.length;
    final double winRate = n > 0 ? (winCount / n) * 100.0 : 0.0;
    final double profitFactor = grossLoss > 0.01
        ? (grossProfit / grossLoss)
        : (grossProfit > 0 ? 9.99 : 0.0);
    final double maxDdPct = account.initialCapital > 0
        ? (maxDrawdownCash / account.initialCapital) * 100.0
        : 0.0;
    final double totalRetPct = account.initialCapital > 0
        ? ((account.totalEquity - account.initialCapital) /
                  account.initialCapital) *
              100.0
        : 0.0;
    final double expectancy = n > 0 ? ((grossProfit - grossLoss) / n) : 0.0;

    double score = 30.0;
    if (n >= 5) score += 15.0;
    if (n >= 15) score += 15.0;
    if (n > 0 && winRate >= 75.0) score += 15.0;
    if (n > 0 && profitFactor >= 1.5) score += 15.0;
    if (totalRetPct > 0) score += 10.0;
    if (maxDdPct > 5.0) score -= 20.0;
    if (!account.isLedgerConsistent) score = 0.0;
    score = score.clamp(0.0, 100.0);

    final bool isReady =
        account.isLedgerConsistent &&
        n >= 15 &&
        winRate >= 75.0 &&
        profitFactor >= 1.5 &&
        maxDdPct < 5.0 &&
        totalRetPct > 0;

    String verdict;
    if (!account.isLedgerConsistent) {
      verdict = "【账本对账异常 · 已暂停】检测到本地数据库账本存在不一致项，系统已进入只读保护模式。";
    } else if (n == 0) {
      verdict = "【暂无平仓样本 · 证据不足】当前已平仓交割 0 笔。系统严格基于真实平仓流水统计，无平仓样本时不生成胜率结论。";
    } else if (n < 15) {
      verdict =
          "【样本积累中 · 证据不足】当前平仓 $n 笔 (胜 $winCount / 负 $lossCount / 零 $zeroCount)，75%为观察目标；费用后PF ${profitFactor.toStringAsFixed(2)}，平均净收益 ${expectancy.toStringAsFixed(2)}。小样本不能确认未来胜率。";
    } else if (isReady) {
      verdict =
          "【模拟评估达标】已完成 $n 笔真实平仓 (胜 $winCount / 负 $lossCount)，费用后盈亏比 ${profitFactor.toStringAsFixed(2)}，最大回撤 -${maxDdPct.toStringAsFixed(2)}%（注：模拟表现不代表实盘成交承诺）。";
    } else {
      verdict =
          "【模拟观察期】当前 $n 笔平仓 (胜 $winCount / 负 $lossCount)，历史胜率 ${winRate.toStringAsFixed(1)}%，费用后盈亏比 ${profitFactor.toStringAsFixed(2)}，请结合样本外回测继续观察风险指标。";
    }

    return SimulationReadinessReport(
      closedTradeCount: n,
      winCount: winCount,
      lossCount: lossCount,
      zeroPnlCount: zeroCount,
      winRate: winRate,
      profitFactor: profitFactor,
      maxDrawdownPct: maxDdPct,
      totalReturnPct: totalRetPct,
      expectancyPerTrade: expectancy,
      averageWin: winCount == 0 ? null : grossProfit / winCount,
      averageLoss: lossCount == 0 ? null : grossLoss / lossCount,
      readinessScore: score,
      isReadyForLive: isReady,
      verdict: verdict,
    );
  }

  @override
  Future<List<PositionItem>> queryPositions() async {
    await _ensureLoaded();
    final dbPositions = await DatabaseHelper.instance.loadPositions();
    syncPositionsMemory(dbPositions);
    return List.from(_memoryPositions);
  }

  /// 统一下单与风控校验执行入口
  Future<void> _orderTail = Future<void>.value();
  Future<OrderResult> submitOrder(
    TradeOrder order, {
    MarketStockItem? observedQuote,
  }) {
    final result = _orderTail.then((_) => _submitSerialized(order, observedQuote));
    _orderTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  Future<OrderResult> _submitSerialized(
    TradeOrder order,
    MarketStockItem? observedQuote,
  ) async {
    await _ensureLoaded();
    syncPositionsMemory(await DatabaseHelper.instance.loadPositions());

    final replay = await DatabaseHelper.instance.findOrderResult(order);
    if (replay != null) return replay;
    if (!order.isValid) {
      return _rejectAndAudit(order, "无效委托参数：股数必须大于 0 且为 100 股整数倍，价格必须有效。");
    }

    // 1. 铁律：底层经纪商撮合网关强制校验标的所属交易所是否处于正式开盘连续竞价时段！
    //    严禁在闭市、午间休市 (11:30-13:00 / 12:00-13:00)、盘后或周末节假日执行任何建仓或平仓操作！
    if (!MarketTradingStatus.isAssetTradableNow(
      order.symbol,
      customUtcNow: _clock(),
    )) {
      final MarketRegion reg = MarketRules.resolveRegion(order.symbol);
      final String mktName = reg == MarketRegion.usShare
          ? "美股"
          : (reg == MarketRegion.hkShare ? "港股" : "A股/场内ETF");
      final String curStatus = MarketTradingStatus.evaluateCurrent().statusName;
      return _rejectAndAudit(
        order,
        "【交易所闭市风控拦截】$mktName标的 ${order.name}(${order.symbol}) 当前处于闭市/休市时段 ($curStatus)，严格遵守市场交易时间与规则，闭市期间严禁建仓与平仓！",
      );
    }

    // 2. 最小申报股数合规校验（如科创板 688 单笔至少 200 股 / 2 手）
    final int minOrderSharesReq = MarketRules.minOrderShares(order.symbol);
    if (order.action == OrderAction.buy && order.shares < minOrderSharesReq) {
      return _rejectAndAudit(
        order,
        "【交易规则拦截】标的 ${order.symbol} 最小买入申报数量为 $minOrderSharesReq 股（${minOrderSharesReq ~/ 100}手），当前申报 ${order.shares} 股不符合交易所规则。",
      );
    }

    final ledger = await DatabaseHelper.instance.verifyLedgerIntegrity();
    if (!ledger.valid) {
      return _rejectAndAudit(order,
        '账本待核验 · ${LedgerIntegrityReport.describe(ledger.errors)}');
    }

    final bool isSellOrder = order.action == OrderAction.sell;
    final canReuse = isSellOrder && QuoteRace.usableFor(
      order.symbol,
      observedQuote,
      now: _clock(),
      action: OrderAction.sell,
    );
    final provider = isSellOrder ? _sellQuoteProvider : _quoteProvider;
    final quote = canReuse ? observedQuote : await provider(order.symbol)
        .then<MarketStockItem?>((value) => value)
        .timeout(const Duration(seconds: 5), onTimeout: () => null);

    if (quote == null ||
        quote.code.toUpperCase() != order.symbol.toUpperCase() ||
        !quote.volume.isFinite ||
        quote.volume <= 0 ||
        !const MarketDataValidator()
            .validateQuote(
              quote,
              requireLiveSource: true,
              now: _clock(),
              maxAge: const Duration(seconds: 60),
            )
            .accepted) {
      final age = quote == null
          ? '无报价'
          : '报价已过 ${_clock().toUtc().difference(quote.timestamp).inSeconds} 秒';
      return _rejectAndAudit(order, '行情缺失或过期（$age），等待有效行情');
    }
    if (!MarketTradingStatus.isAssetTradableNow(
      order.symbol,
      customUtcNow: _clock(),
    )) {
      return _rejectAndAudit(order, '行情返回时已收盘，取消成交');
    }
    final executedPrice = IntradayPolicy.simulatedFillPrice(quote, order.action);
    if (executedPrice == null) {
      return _rejectAndAudit(order, '当前盘口缺少可成交对手价、价差过宽或无效');
    }
    final emergencyHalt = await DatabaseHelper.instance.getEmergencyHalt();
    if (emergencyHalt) return _rejectAndAudit(order, '已紧急停止');
    if (order.automated &&
        !await DatabaseHelper.instance.getAutoPilotEnabled()) {
      return _rejectAndAudit(order, '托管已关闭，取消尚未成交的自动委托');
    }
    final bool isAShare =
        MarketRules.resolveRegion(order.symbol) == MarketRegion.aShare;

    // 4. 涨跌停极值校验
    if (isAShare && quote.prevClose > 0) {
      if (order.action == OrderAction.buy && quote.isLimitUp) {
        return _rejectAndAudit(order, "标的已触及涨停板封死，买入委托已被独立风控拦截。");
      }
      if (order.action == OrderAction.sell && quote.isLimitDown) {
        return _rejectAndAudit(order, "标的已触及跌停板封死，买盘流动性匮乏暂无法撮合。");
      }
    }

    if (order.action == OrderAction.buy) {
      if (_memoryPositions.any((p) => p.symbol == order.symbol)) {
        return _rejectAndAudit(order, "账户已持有 ${order.symbol} 仓位，无需重复建仓。");
      }
      final AccountInfo account = await queryAccount();

      if (account.isCircuitBreakerActive)
        return _rejectAndAudit(order, account.circuitBreakerReason);
      final switches = RiskSwitchStore.instance.current;
      final entryBlock = IntradayPolicy.entryBlock(
        order.symbol,
        now: _clock(),
        switches: switches,
      );
      if (entryBlock != null) return _rejectAndAudit(order, entryBlock);
      if (order.maxEntryPrice != null &&
          executedPrice > order.maxEntryPrice!) {
        return _rejectAndAudit(order, '价格已偏离入场计划，等待重新评估');
      }
      final feeBreakdown = _feeModel.calculate(
        action: OrderAction.buy,
        referencePrice: executedPrice,
        shares: order.shares,
        symbol: order.symbol,
        includeSlippageInFee: false,
      );
      final double totalRequired =
          executedPrice * order.shares + feeBreakdown.explicitFee;

      if (order.automated &&
          (order.entryAtr == null ||
              !order.entryAtr!.isFinite ||
              order.entryAtr! <= 0)) {
        return _rejectAndAudit(order, '自动开仓缺少有效ATR风险依据');
      }
      final highUtil = switches.enableHighCapitalUtilization;
      final basePosCap = highUtil
          ? IntradayPolicy.highUtilMaxPosition
          : IntradayPolicy.maxPosition;
      final baseT1ExpCap = highUtil
          ? IntradayPolicy.highUtilMaxT1Exposure
          : IntradayPolicy.maxT1Exposure;
      final baseT1PosCap = highUtil
          ? IntradayPolicy.highUtilMaxT1Position
          : IntradayPolicy.maxT1Position;
      final effectivePosCap = switches.enableSinglePositionCap
          ? max(basePosCap, order.approvedPositionCapRatio ?? basePosCap)
          : 1.0;
      final effectiveT1ExpCap = switches.enableSinglePositionCap
          ? max(baseT1ExpCap, order.approvedT1ExposureCapRatio ?? baseT1ExpCap)
          : 1.0;
      final effectiveT1PosCap = switches.enableSinglePositionCap
          ? max(baseT1PosCap, order.approvedPositionCapRatio ?? baseT1PosCap)
          : 1.0;
      final boostRiskFactor = !switches.enableSinglePositionCap
          ? 9.0
          : (highUtil
              ? (effectivePosCap >= 0.65 ? 9.5 : 7.0)
              : (effectivePosCap > basePosCap ? 3.5 : 1.0));

      if (order.automated && order.entryAtr != null) {
        final stop = IntradayPolicy.initialStopDistance(
          order.symbol,
          executedPrice,
          order.entryAtr!,
          wideBoardBreathing: highUtil,
        );
        final risk = TradePayoff.lossAtStop(
          symbol: order.symbol, shares: order.shares, entryFill: executedPrice,
          stopQuote: executedPrice - stop, buyFee: feeBreakdown.explicitFee,
        );
        final performance = await evaluateSimulationReadiness();
        final rawPerfMult = min(
          account.entryRiskMultiplier,
          IntradayPolicy.performanceRiskMultiplier(performance),
        );
        final effectivePerfMult = highUtil && account.entryRiskMultiplier >= 1.0
            ? 1.0
            : rawPerfMult;
        final riskLimit =
            account.totalEquity *
            IntradayPolicy.riskPerTrade *
            boostRiskFactor *
            effectivePerfMult;
        if (risk > riskLimit + 0.000001) {
          return _rejectAndAudit(order, '最新成交价下的预计止损超出单笔风险预算');
        }
        if (!highUtil &&
            risk > IntradayPolicy.remainingOpenRisk(_memoryPositions, riskLimit) + 0.000001) {
          return _rejectAndAudit(order, '预计止损超出组合风险预算');
        }
      }

      if (totalRequired > account.totalEquity * effectivePosCap ||
          totalRequired + account.marketValue >
              account.totalEquity * IntradayPolicy.maxExposure) {
        return _rejectAndAudit(order, '超出单票仓位上限或账户可用资金上限');
      }
      if (totalRequired > account.availableCash) {
        return _rejectAndAudit(
          order,
          "所需资金 ¥${totalRequired.toStringAsFixed(2)} 超出可用现金 ¥${account.availableCash.toStringAsFixed(2)}。",
        );
      }
      if (!MarketRules.isTPlusZero(order.symbol) &&
          totalRequired >
              IntradayPolicy.t1Budget(
                account.totalEquity,
                IntradayPolicy.t1Occupied(_memoryPositions),
                _memoryPositions.where((p) => !p.isT0).length,
                maxPositionOverride: effectiveT1PosCap,
                maxExposureOverride: effectiveT1ExpCap,
                maxPositionsOverride:
                    (!switches.enableSinglePositionCap || highUtil)
                    ? IntradayPolicy.maxPositions
                    : null,
              )) {
        return _rejectAndAudit(order, 'T+1超过仓位额度（${IntradayPolicy.t1LimitsLabel}）');
      }

      final int hands = max(1, order.shares ~/ 100);
      double initialAtr =
          executedPrice * (MarketRules.isEtf(order.symbol) ? 0.012 : 0.018);
      final List<double> initialCurveHistory = [];
      try {
        final cached5m = await DatabaseHelper.instance.loadCachedKLineCandles(
          symbol: order.symbol,
          frequency: '5',
          fq: 'qfq',
          limit: 15,
        );
        final cached15m = cached5m.length >= 5
            ? cached5m
            : await DatabaseHelper.instance.loadCachedKLineCandles(
                symbol: order.symbol,
                frequency: '15',
                fq: 'qfq',
                limit: 15,
              );
        if (cached15m.length >= 5) {
          final calcAtr = MarketCandle.calculateAtr(cached15m, period: 14);
          if (calcAtr > 0) initialAtr = calcAtr;
          for (final c in cached15m.sublist(max(0, cached15m.length - 8))) {
            if (c.close > 0 &&
                (initialCurveHistory.isEmpty ||
                    (c.close - initialCurveHistory.last).abs() >= 1e-5)) {
              initialCurveHistory.add(c.close);
            }
          }
        }
      } catch (_) {}
      final List<double> liveTrail = MarketDataService.instance
          .getSymbolRecentAscendingTrail(order.symbol, executedPrice);
      for (final pVal in liveTrail) {
        if (pVal > 0 &&
            (initialCurveHistory.isEmpty ||
                (pVal - initialCurveHistory.last).abs() >= 1e-5)) {
          initialCurveHistory.add(pVal);
        }
      }
      if (initialCurveHistory.isEmpty ||
          (initialCurveHistory.last - executedPrice).abs() >= 1e-5) {
        initialCurveHistory.add(executedPrice);
      }

      final newPos = PositionItem(
        symbol: order.symbol,
        name: order.name,
        costPrice: executedPrice,
        currentPrice: executedPrice,
        amount: hands,
        buyTime: _clock().toUtc(),
        slotType: order.slotType,
        atr: order.entryAtr ?? initialAtr,
        highestPriceSinceBuy: executedPrice,
        lowestPriceSinceBuy: executedPrice,
        priceHistory: initialCurveHistory,
      );

      try {
        final lateBlock = await _finalOrderBlock(order, quote);
        if (lateBlock != null) return await _rejectAndAudit(order, lateBlock);
        final res = await DatabaseHelper.instance.executeBuyOrderTransaction(
          order: order,
          executedPrice: executedPrice,
          feeBreakdown: feeBreakdown,
          newPosition: newPos,
        );
        if (res.success) {
          final updated = await DatabaseHelper.instance.loadPositions();
          syncPositionsMemory(updated);
        }
        return res;
      } catch (e) {
        return _rejectAndAudit(order, "买入事务提交失败: $e");
      }
    } else {
      // 卖出平仓路径：严格校验当前持仓与 T+1 可卖数量
      final existingIndex = _memoryPositions.indexWhere(
        (p) => p.symbol == order.symbol,
      );
      if (existingIndex < 0) {
        return _rejectAndAudit(order, "账户未持有 ${order.symbol}，无法执行卖出平仓。");
      }

      final existing = _memoryPositions[existingIndex];
      final availability = _availabilityCalc.calculate(
        totalShares: existing.totalShares,
        reservedShares: existing.reservedHands * 100,
        sameDayBuyNotYetSettled: !existing.isSettledAt(_clock()),
        marketRequiresTPlusOne: isAShare && !existing.isT0,
      );

      if (order.shares > availability.availableShares) {
        return _rejectAndAudit(
          order,
          "可卖股数不足：申报卖出 ${order.shares} 股，当前可卖 ${availability.availableShares} 股 (原因: ${availability.reason})。",
        );
      }

      final bool isAutoSell =
          order.clientOrderId.startsWith("AUTO_") ||
          order.clientOrderId.startsWith("AUTO_SELL") ||
          order.clientOrderId.startsWith("CLOSE_");

      final int heldSeconds = max(
        0,
        _clock().toUtc().difference(existing.buyTime.toUtc()).inSeconds,
      );
      if (isAutoSell &&
          heldSeconds < 30 &&
          executedPrice > existing.dynamicStopLossPrice) {
        return _rejectAndAudit(
          order,
          "新建仓未满 30 秒建仓保护期（已持仓 ${heldSeconds}秒），拦截同秒闪烁平仓。",
        );
      }

      if (_inFlightSellSymbols.contains(order.symbol)) {
        return _rejectAndAudit(
          order,
          "标的 ${order.symbol} 平仓指令正在执行中，已拦截并发重复平仓。",
        );
      }

      final feeBreakdown = _feeModel.calculate(
        action: OrderAction.sell,
        referencePrice: executedPrice,
        shares: order.shares,
        symbol: order.symbol,
        includeSlippageInFee: false,
      );
      if (isAutoSell) {
        final bool isProfitTakeIntent =
            (order.reasonSnapshot.contains("止盈") ||
                order.reasonSnapshot.contains("锁利") ||
                order.reasonSnapshot.contains("保本")) &&
            !order.reasonSnapshot.contains("止损") &&
            !order.reasonSnapshot.contains("破位") &&
            !order.reasonSnapshot.contains("回笼");
        final netAtFill = TradePayoff.realizedNet(
          existing, order.shares, executedPrice, feeBreakdown.explicitFee,
        );
        if (isProfitTakeIntent &&
            netAtFill + 1e-8 < ExitPolicy.minimumProfitAtFill(
              existing, order.shares, order.reasonSnapshot,
            )) {
          return _rejectAndAudit(
            order,
            '最新可成交价格下，${order.shares} 股的预计净收益 '
            '${netAtFill.toStringAsFixed(2)} 未达到止盈底线，继续观察。',
          );
        }
      }

      final lateBlock = await _finalOrderBlock(order, quote);
      if (lateBlock != null) return _rejectAndAudit(order, lateBlock);

      _inFlightSellSymbols.add(order.symbol);
      try {
        final res = await DatabaseHelper.instance.executeSellOrderTransaction(
          order: order,
          executedPrice: executedPrice,
          feeBreakdown: feeBreakdown,
          executionTime: _clock(),
        );
        if (res.success && MarketRules.isTPlusZero(order.symbol)) {
          _t0LastClosedAtMap[order.symbol.toUpperCase()] = DateTime.now()
              .toUtc();
        }
        final updated = await DatabaseHelper.instance.loadPositions();
        syncPositionsMemory(updated);
        return res;
      } catch (e) {
        final updated = await DatabaseHelper.instance.loadPositions();
        syncPositionsMemory(updated);
        return _rejectAndAudit(order, "卖出事务提交失败: $e");
      } finally {
        _inFlightSellSymbols.remove(order.symbol);
      }
    }
  }

  Future<String?> _finalOrderBlock(
    TradeOrder order,
    MarketStockItem quote,
  ) async {
    if (await DatabaseHelper.instance.getEmergencyHalt()) return '已紧急停止';
    if (order.automated && !await DatabaseHelper.instance.getAutoPilotEnabled())
      return '托管已关闭，取消尚未成交的自动委托';
    if (!MarketTradingStatus.isAssetTradableNow(
      order.symbol,
      customUtcNow: _clock(),
    ))
      return '提交时已休市，取消成交';
    if (!const MarketDataValidator()
        .validateQuote(
          quote,
          now: _clock(),
          requireLiveSource: true,
          maxAge: const Duration(seconds: 60),
        )
        .accepted)
      return '提交时行情已过期，等待重新核验';
    if (order.action == OrderAction.buy) {
      final now = _clock();
      final block = IntradayPolicy.entryBlock(order.symbol, now: now);
      if (block != null) return block;
      if (order.automated) return IntradayPolicy.entryQuoteBlock(quote, now);
    }
    return null;
  }

  Future<OrderResult> _rejectAndAudit(TradeOrder order, String reason) async {
    try {
      await DatabaseHelper.instance.recordRejectedOrderAudit(order, reason);
    } catch (_) {}
    return OrderResult(
      success: false,
      clientOrderId: order.clientOrderId,
      status: OrderStatus.rejected,
      message: reason,
      executedPrice: 0.0,
      executedShares: 0,
      fee: 0.0,
    );
  }
}

/// CCXT / QuantConnect LEAN 风格统一实盘/网关经纪商适配器接口实现
class CcxtUnifiedBrokerAdapter implements BaseBrokerAdapter {
  final String gatewayBaseUrl;
  final bool fallbackToPaperWhenOffline;

  const CcxtUnifiedBrokerAdapter({
    this.gatewayBaseUrl = 'http://127.0.0.1:8000',
    this.fallbackToPaperWhenOffline = false,
  });

  @override
  Future<OrderResult> submitOrder(TradeOrder order) async {
    throw UnsupportedError('未实现实盘券商接入，禁止静默转为模拟成交');
  }

  @override
  Future<List<PositionItem>> queryPositions() async {
    return PaperTradingAdapter.instance.queryPositions();
  }

  @override
  Future<AccountInfo> queryAccount() async {
    return PaperTradingAdapter.instance.queryAccount();
  }

  @override
  Future<bool> isCircuitBreakerTriggered() async {
    return PaperTradingAdapter.instance.isCircuitBreakerTriggered();
  }

  @override
  void syncPositionsMemory(List<PositionItem> positions) {
    PaperTradingAdapter.instance.syncPositionsMemory(positions);
  }
}
