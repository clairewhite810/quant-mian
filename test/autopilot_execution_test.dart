import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:quant_app/broker_adapter.dart';
import 'package:quant_app/database_helper.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/risk/trade_payoff.dart';
import 'package:quant_app/pa_agent.dart';

void main() {
  test('HK entry waits when the latest completed interval has no prints', () {
    final now = DateTime.utc(2026, 11, 26, 6, 27);
    final bars = List.generate(24, (i) {
      final end = now.subtract(Duration(minutes: (23 - i) * 5 + 2));
      return MarketCandle(
        symbol: '02623', market: MarketRegion.hkShare,
        openTime: end.subtract(const Duration(minutes: 5)), closeTime: end,
        open: 1.75, high: 1.76, low: 1.74, close: 1.75,
        volume: i == 23 ? 0 : 4000,
      );
    });
    final quote = MarketStockItem(
      code: '02623', name: 'HK issuer', price: 1.75, change: 1,
      changeAmount: .02, volume: 100000, volRatio: 1,
      high: 1.9, low: 1.54, open: 1.735, prevClose: 1.735,
      region: MarketRegion.hkShare, board: '港股', trend: '', timestamp: now,
    );
    final plan = EntryPlanner.evaluate(
      quote: quote, candles: bars, equity: 10000, cash: 10000,
      marketValue: 0, exposureLimit: 1, now: now,
    );
    expect(plan.rejection, contains('最新一个完整5分钟周期缺少成交'));
  });

  test('HK entry waits if top bid is missing and the last trade is aging', () {
    final now = DateTime.utc(2026, 11, 30, 5, 59);
    final quote = MarketStockItem(
      code: '01117', name: '现代牧业', price: 1.36, change: 1,
      changeAmount: .01, volume: 6487000, volRatio: 1,
      high: 1.37, low: 1.305, open: 1.32, prevClose: 1.35,
      region: MarketRegion.hkShare, board: '港股', trend: '',
      timestamp: now.subtract(const Duration(seconds: 31)),
    );
    final plan = EntryPlanner.evaluate(
      quote: quote, candles: const [], equity: 10000, cash: 10000,
      marketValue: 0, exposureLimit: 1, now: now,
    );
    expect(plan.rejection, contains('最近成交超过30秒'));
    expect(IntradayPolicy.entryQuoteBlock(
      quote, now.subtract(const Duration(seconds: 1)),
    ), isNull);
  });

  test('bid gap and issuer event can tighten an exit without a news-only sale', () {
    final now = DateTime.utc(2026, 11, 27, 5, 41);
    final pos = PositionItem(
      symbol: '02623', name: '香港黄金产业集团',
      costPrice: 1.762, currentPrice: 1.75,
      amount: 11, buyTime: now.subtract(const Duration(days: 1)),
      slotType: 'test', atr: .03, highestPriceSinceBuy: 1.79,
    );
    MarketStockItem quote(double bid) => MarketStockItem(
      code: pos.symbol, name: pos.name, price: 1.75,
      change: -1.1, changeAmount: -.02, volume: 2500, volRatio: 1,
      high: 1.995, low: 1.58, open: 1.79, prevClose: 1.77,
      region: MarketRegion.hkShare, board: '港股', trend: '',
      timestamp: now, bidPrices: [bid], askPrices: [1.76],
    );
    final headline = MorningNewsItem(
      title: '香港黃金產業集團（02623）披露潛在收購', source: '测试快讯',
      time: '13:30', impact: '', publishedAt: now.subtract(const Duration(minutes: 11)),
    );
    expect(ExitPolicy.hasRecentIssuerEvent(pos, [headline], now), isTrue);
    expect(ExitPolicy.hasRecentIssuerEvent(pos, [headline], now.add(const Duration(days: 2))), isFalse);
    expect(ExitPolicy.evaluate(pos, now: now, quote: quote(1.75), eventRisk: true).shouldExit, isFalse);
    expect(ExitPolicy.evaluate(pos, now: now, quote: quote(1.74), eventRisk: true).reason, contains('公告'));
    expect(ExitPolicy.evaluate(pos, now: now, quote: quote(1.58)).reason, contains('建仓止损线'));
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  final ledger = DatabaseHelper.instance;
  late Directory temp;
  late DateTime clock;
  MarketStockItem quote({
    String code = '513100',
    double price = 2,
    DateTime? timestamp,
    String? requestId,
    List<double> bids = const [],
    List<double> asks = const [],
  }) =>
      MarketStockItem(
        code: code,
        name: '测试ETF',
        price: price,
        change: 2,
        changeAmount: .04,
        volume: 1000000,
        volRatio: 1.5,
        high: 2.1,
        low: 1.9,
        open: 1.96,
        prevClose: 1.96,
        board: 'ETF基金',
        trend: '测试',
        region: MarketRegion.aShare,
        timestamp: timestamp ?? clock,
        sourceRequestId: requestId,
        bidPrices: bids,
        askPrices: asks,
      );
  List<MarketCandle> candles({double range = .02}) => List.generate(24, (i) {
        final close = 2 - (23 - i) * .001;
        final time = clock.subtract(Duration(minutes: (23 - i) * 5 + 1));
        return MarketCandle(
          symbol: '513100',
          market: MarketRegion.aShare,
          openTime: time.subtract(const Duration(minutes: 5)),
          closeTime: time,
          open: close - range * .2,
          high: close + range * .6,
          low: close - range * .4,
          close: close,
          volume: 100000,
        );
      });
  EntryPlan plan({
    double equity = 10000,
    double? cash,
    List<MarketCandle>? bars,
    MarketStockItem? tick,
  }) =>
      EntryPlanner.evaluate(
        quote: tick ?? quote(),
        candles: bars ?? candles(),
        equity: equity,
        cash: cash ?? equity,
        marketValue: 0,
        exposureLimit: .7,
        now: clock,
      );
  TradeOrder order(String id, EntryPlan p, {bool sell = false}) => TradeOrder(
        clientOrderId: id,
        symbol: '513100',
        name: '测试ETF',
        action: sell ? OrderAction.sell : OrderAction.buy,
        price: 2,
        shares: p.shares,
        slotType: 'test',
        automated: true,
        createTime: clock,
        entryAtr: sell ? null : p.atr,
        maxEntryPrice: sell ? null : 2.006,
        reasonSnapshot: sell ? '风险预算止损' : '已核验入场',
      );
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    clock = DateTime.utc(2026, 11, 10, 2, 0);
    temp = await Directory.systemTemp.createTemp('quant-auto-test-');
    await databaseFactory.setDatabasesPath(temp.path);
    await ledger.setInitialCapital(10000);
    await ledger.setAutoPilotEnabled(true);
  });
  tearDown(() async {
    await ledger.close();
    await temp.delete(recursive: true);
  });
  test('structural exit requires two distinct current closed timeframes', () {
    final pos = PositionItem(
        symbol: '513100',
        name: 'ETF',
        costPrice: 10,
        currentPrice: 9,
        amount: 1,
        buyTime: clock.subtract(const Duration(hours: 1)),
        slotType: 'test');
    List<MarketCandle> falling(int minutes, {bool lastComplete = true}) =>
        List.generate(12, (i) {
          final end = clock.subtract(Duration(minutes: (11 - i) * minutes));
          final close = 10.0 - .08 * i;
          return MarketCandle(
              symbol: pos.symbol,
              market: MarketRegion.aShare,
              openTime: end.subtract(Duration(minutes: minutes)),
              closeTime: end,
              open: close + .04,
              high: close + .06,
              low: close - .01,
              close: close,
              volume: 2000,
              isComplete: i < 11 || lastComplete);
        });
    final five = falling(5), fifteen = falling(15);
    expect(
        ExitPolicy.confirmedBreakdown(
            pos, five.reversed.toList(), fifteen, clock),
        isTrue);
    expect(ExitPolicy.confirmedBreakdown(pos, five, five, clock), isFalse);
    expect(
        ExitPolicy.confirmedBreakdown(
            pos, five, falling(15, lastComplete: false), clock),
        isFalse);
    expect(
        ExitPolicy.confirmedBreakdown(
            pos, five, fifteen, clock.add(const Duration(minutes: 5))),
        isFalse);
  });
  test(
      'unknown entry evidence stays unknown and a flat close creates no loss lock',
      () {
    final agent = AutonomousQuantTradingOrchestrator();
    final pos = PositionItem(
        symbol: '513100',
        name: 'ETF',
        costPrice: 2,
        currentPrice: 2,
        amount: 2,
        buyTime: clock,
        slotType: 'test');
    agent.recordEntryContext(
        symbol: pos.symbol,
        triggeredSkills: ['known'],
        regime: MarketRegime.rangeBound);
    agent.recordEntryContext(
        symbol: pos.symbol, triggeredSkills: const [], regime: null);
    final close = agent.onPositionClosedAndEvolve(
        closedPosition: pos,
        executedExitPrice: 2.03,
        exitFee: .3,
        exitReason: 'test');
    expect(close.triggeredSkills, isEmpty);
    expect(close.regimeAtEntry, isNull);
    final engine = AutonomousReflectionEngine.instance;
    final before = engine.consecutivePortfolioLosses;
    engine.recordTradeAndReflect(ClosedTradeAttribution(
        symbol: 'FLATTEST',
        entryPrice: 2,
        exitPrice: 2.01,
        highestPriceDuringHold: 2.02,
        lowestPriceDuringHold: 2,
        netPnlPct: 0,
        triggeredSkills: const [],
        regimeAtEntry: null,
        closedAt: clock));
    expect(engine.consecutivePortfolioLosses, before);
    expect(
        engine.isSymbolInReflectionQuarantine('FLATTEST', now: clock), isFalse);
  });
  test(
      'valid plan buys and a protective sell releases shares with a consistent ledger',
      () async {
    final p = plan();
    expect(p.accepted, isTrue, reason: p.rejection);
    expect(p.netRisk, lessThanOrEqualTo(50));
    expect(p.netReward / p.netRisk, greaterThanOrEqualTo(1.8));
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async => quote(),
      clock: () => clock,
    );
    final bought = await broker.submitOrder(order('auto-buy', p));
    expect(bought.success, isTrue, reason: bought.message);
    final held = (await ledger.loadPositions()).single;
    expect(held.atr, p.atr);
    clock = DateTime.utc(2026, 11, 10, 6, 45);
    final sold = await broker.submitOrder(order('auto-tail', p, sell: true));
    expect(sold.success, isTrue, reason: sold.message);
    expect(await ledger.loadPositions(), isEmpty);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test('sub-1400 ticket can pass when net reward and risk justify it', () {
    final p = plan(equity: 5000);
    expect(p.accepted, isTrue, reason: p.rejection);
    expect(p.shares * 2, lessThan(1400));
    expect(p.netRisk, lessThanOrEqualTo(25));
  });
  test('five qualified positions can open, then used stop risk blocks a new order', () async {
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (symbol) async => quote(code: symbol),
      clock: () => clock,
    );
    const symbols = ['513100', '513050', '513500', '159941', '513300'];
    Future<OrderResult> enter(String symbol, int shares) =>
        broker.submitOrder(TradeOrder(
          clientOrderId: 'portfolio-risk-$symbol',
          symbol: symbol,
          name: '测试ETF',
          action: OrderAction.buy,
          price: 2,
          shares: shares,
          slotType: 'test',
          automated: true,
          createTime: clock,
          entryAtr: .05,
          reasonSnapshot: '模拟组合止损预算',
        ));
    final results = await Future.wait(symbols.map((symbol) => enter(symbol, 900)));
    expect(results.map((result) => result.success), everyElement(isTrue));
    await (await ledger.database).update(
      'positions',
      {'current_price': 1.93},
      where: 'symbol IN (?, ?, ?)',
      whereArgs: symbols.take(3).toList(),
    );
    final blocked = await enter('513330', 100);
    expect(blocked.success, isFalse);
    expect(blocked.message, contains('组合风险预算'));
    expect((await ledger.loadPositions()).length, 5);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test('provider request IDs never bypass age, candle or edge checks', () {
    final stale = quote(
      timestamp: clock.subtract(const Duration(minutes: 20)),
      requestId: 'TX_BATCH_123',
    );
    expect(
      const MarketDataValidator()
          .validateQuote(stale, now: clock, requireLiveSource: true)
          .errors,
      contains('quote_stale'),
    );
    expect(plan(tick: stale).accepted, isFalse);
    expect(
      plan(
        tick: quote(requestId: 'EM_US_REAL_123'),
        bars: [],
      ).accepted,
      isFalse,
    );
    expect(
      plan(
        tick: quote(requestId: 'TX_BATCH_456'),
        bars: candles(range: .002),
      ).accepted,
      isFalse,
    );
  });
  test('risk budget can shrink to a quarter and cannot exceed hard cap', () {
    EntryPlan sized(double multiplier) => EntryPlanner.evaluate(
          quote: quote(),
          candles: candles(),
          equity: 10000,
          cash: 10000,
          marketValue: 0,
          exposureLimit: .7,
          riskMultiplier: multiplier,
          now: clock,
        );
    final reduced = sized(.25);
    expect(reduced.accepted, isTrue, reason: reduced.rejection);
    expect(reduced.netRisk, lessThanOrEqualTo(12.5));
    expect(sized(2).netRisk, lessThanOrEqualTo(50));
    expect(sized(0).accepted, isFalse);
  });
  test(
    'US position opened after 01:00 carries overnight and can exit next session',
    () async {
      clock = DateTime.utc(2026, 11, 11, 17, 6);
      MarketStockItem usQuote() => MarketStockItem(
            code: 'STRR',
            name: 'test US',
            price: 9.12,
            change: 1,
            changeAmount: .09,
            volume: 100000,
            volRatio: 1,
            high: 9.2,
            low: 9,
            open: 9,
            prevClose: 9,
            board: '美股核心',
            trend: '',
            region: MarketRegion.usShare,
            timestamp: clock,
            sourceRequestId: 'TX_US',
          );
      final broker = PaperTradingAdapter.forTesting(
        quoteProvider: (_) async => usQuote(),
        clock: () => clock,
      );
      TradeOrder usOrder(bool sell, {String? id}) => TradeOrder(
            clientOrderId: id ?? (sell ? 'us-next-session' : 'us-0106'),
            symbol: 'STRR',
            name: 'test US',
            action: sell ? OrderAction.sell : OrderAction.buy,
            price: 9.12,
            shares: 100,
            slotType: 'test',
            automated: true,
            createTime: clock,
            entryAtr: sell ? null : .1,
            reasonSnapshot: sell ? '主动平仓' : '入场',
          );
      final bought = await broker.submitOrder(usOrder(false));
      expect(bought.success, isTrue, reason: bought.message);
      final investedCash = (await broker.queryAccount()).availableCash;
      clock = DateTime.utc(2026, 11, 11, 20, 40);
      final held = (await ledger.loadPositions()).single;
      expect(ExitPolicy.evaluate(held, now: clock, quote: usQuote()).shouldExit, isFalse);
      clock = DateTime.utc(2026, 11, 11, 21, 1);
      expect((await broker.submitOrder(usOrder(true, id: 'us-closed'))).success, isFalse);
      expect((await ledger.loadPositions()).single.symbol, 'STRR');
      clock = DateTime.utc(2026, 11, 12, 15);
      final sold = await broker.submitOrder(usOrder(true));
      expect(sold.success, isTrue, reason: sold.message);
      expect(await ledger.loadPositions(), isEmpty);
      expect(
        (await broker.queryAccount()).availableCash,
        greaterThan(investedCash),
      );
      expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    },
  );
  test(
    'no signal from stale quote, stale candles, thin edge or insufficient cash',
    () {
      expect(
        plan(
          tick: quote(timestamp: clock.subtract(const Duration(minutes: 15))),
        ).accepted,
        isFalse,
      );
      final old = candles();
      clock = clock.add(const Duration(minutes: 20));
      expect(plan(bars: old).rejection, contains('未更新'));
      expect(plan(bars: candles(range: .002)).rejection, contains('收益空间不足'));
      expect(plan(cash: 50).accepted, isFalse);
    },
  );
  test('switch off while quote is pending cancels automatic buy', () async {
    final p = plan();
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async {
        await ledger.setAutoPilotEnabled(false);
        return quote();
      },
      clock: () => clock,
    );
    final result = await broker.submitOrder(order('disabled', p));
    expect(result.success, isFalse);
    expect(result.message, contains('托管已关闭'));
    expect(await ledger.loadPositions(), isEmpty);
  });
  test('price change cancels planned entry instead of chasing', () async {
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async => quote(price: 2.1),
      clock: () => clock,
    );
    final result = await broker.submitOrder(order('price-jump', plan()));
    expect(result.success, isFalse);
    expect(result.message, contains('偏离入场计划'));
  });
  test('new offer can invalidate the entry even when last trade is unchanged',
      () async {
    final p = plan();
    final broker = PaperTradingAdapter.forTesting(
        clock: () => clock,
        quoteProvider: (_) async => quote(bids: [2], asks: [2.003]));
    final result = await broker.submitOrder(TradeOrder(
        clientOrderId: 'book-changed',
        symbol: '513100',
        name: 'ETF',
        action: OrderAction.buy,
        price: 2,
        shares: p.shares,
        automated: true,
        slotType: 'test',
        entryAtr: p.atr,
        maxEntryPrice: p.maxEntryPrice));
    expect(result.success, isFalse);
    expect(result.message, contains('偏离入场计划'));
    expect(await ledger.loadPositions(), isEmpty);
  });
  test('fees and a wider exit spread feed actual paper fills and performance',
      () async {
    var tick = quote(bids: [1.999], asks: [2.002]);
    final p = plan(tick: tick);
    expect(p.accepted, isTrue, reason: p.rejection);
    expect(p.maxEntryPrice, closeTo(2.002 * 1.001, 1e-10));
    final broker = PaperTradingAdapter.forTesting(
        quoteProvider: (_) async => tick, clock: () => clock);
    expect((await broker.submitOrder(order('at-offer', p))).success, isTrue);
    final entry = (await ledger.loadPositions()).single;
    expect(entry.costPrice, closeTo(p.maxEntryPrice, 1e-10));
    clock = clock.add(const Duration(minutes: 1));
    tick = quote(bids: [1.98], asks: [2.002]);
    expect(plan(tick: tick).accepted, isFalse);
    expect((await broker.submitOrder(order('at-bid', p, sell: true))).success,
        isTrue);
    final record = (await ledger.loadTradeRecords()).first;
    expect(record['price'], closeTo(1.98 * .999, 1e-10));
    final report = await broker.evaluateSimulationReadiness();
    expect(report.closedTradeCount, 1);
    expect(report.averageWin, isNull);
    expect(report.averageLoss, closeTo(-report.expectancyPerTrade, 1e-6));
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });

  test('sell retries an unusable observed book through the sell quote route', () async {
    final p = plan();
    var sells = 0, buys = 0;
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async {
        buys++;
        return quote();
      },
      sellQuoteProvider: (_) async {
        sells++;
        return quote(bids: [1.99], asks: [2.001]);
      },
      clock: () => clock,
    );
    expect((await broker.submitOrder(order('backup-buy', p))).success, isTrue);
    clock = clock.add(const Duration(minutes: 1));
    final result = await broker.submitOrder(
      order('backup-sell', p, sell: true),
      observedQuote: quote(asks: [2.001]),
    );
    expect(result.success, isTrue, reason: result.message);
    expect(result.executedPrice, closeTo(1.99 * .999, 1e-10));
    expect(sells, 1);
    expect(buys, 1);
  });

  test('positive marked profit triggers a verified take-profit fill at the new target', () async {
    final p = plan();
    var quoteReads = 0;
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async {
        quoteReads++;
        return quote();
      },
      clock: () => clock,
    );
    expect((await broker.submitOrder(order('take-buy', p))).success, isTrue);
    clock = clock.add(const Duration(minutes: 1));
    final held = (await ledger.loadPositions()).single;
    final target = ExitPolicy.levels(held, now: clock).target;
    final initialRisk = TradePayoff.lossAtStop(
      symbol: held.symbol, shares: held.totalShares, entryFill: held.costPrice,
      stopQuote: held.initialStopLossPrice, buyFee: held.estimatedEntryFee,
    );
    final smallProfit = TradePayoff.referenceForNet(held, held.totalShares, initialRisk * .5);
    expect(target, greaterThan(smallProfit));
    final tick = quote(price: target + .002, bids: [target + .001], asks: [target + .004]);
    final marked = PositionItem(
      symbol: held.symbol, name: held.name,
      costPrice: held.costPrice, currentPrice: tick.price,
      amount: held.amount, buyTime: held.buyTime,
      slotType: held.slotType, atr: held.atr, highestPriceSinceBuy: tick.price,
      entryFeeRemaining: held.entryFeeRemaining,
    );
    final exit = ExitPolicy.evaluate(marked, now: clock, quote: tick);
    expect(exit.reason, contains('止盈'));
    final result = await broker.submitOrder(
      TradeOrder(
        clientOrderId: 'CLOSE_PROFIT', symbol: held.symbol, name: held.name,
        action: OrderAction.sell, price: tick.price, shares: held.totalShares,
        slotType: held.slotType, reasonSnapshot: exit.reason, automated: true,
      ),
      observedQuote: tick,
    );
    expect(result.success, isTrue, reason: result.message);
    expect(quoteReads, 1);
    final row = (await ledger.loadTradeRecords()).first;
    expect(row['realized_pnl'], greaterThanOrEqualTo(initialRisk * 1.25));
    expect(await ledger.loadPositions(), isEmpty);
  });

  test('pullback needs a meaningful net profit and honors an armed protective floor', () {
    PositionItem position(double current, double peak) => PositionItem(
      symbol: '600000', name: '股票', costPrice: 10, currentPrice: current,
      amount: 4, buyTime: clock.subtract(const Duration(days: 1)),
      slotType: 'test', atr: .1, highestPriceSinceBuy: peak,
    );
    final basis = position(10, 10);
    final risk = TradePayoff.lossAtStop(
      symbol: basis.symbol, shares: 400, entryFill: basis.costPrice,
      stopQuote: basis.initialStopLossPrice, buyFee: basis.estimatedEntryFee,
    );
    final canSell = TradePayoff.referenceForNet(basis, 400, risk * .65 + .1);
    final peak = TradePayoff.referenceForNet(basis, 400, risk * 1.05);
    final held = position(canSell, peak);
    final live = quote(code: held.symbol, price: held.currentPrice,
      bids: [canSell], asks: [held.currentPrice + .01]);
    expect(ExitPolicy.evaluate(held, now: clock, quote: live).reason, contains('冲高回撤'));
    final wide = quote(code: held.symbol, price: held.currentPrice,
      bids: [10.001], asks: [held.currentPrice + .01]);
    expect(ExitPolicy.evaluate(held, now: clock, quote: wide).reason, contains('移动防守'));
    final marginal = TradePayoff.referenceForNet(
      basis, 400, TradePayoff.minimumTakeProfit(basis, 400) + .1,
    );
    final modest = position(marginal, peak);
    final smallTick = quote(code: held.symbol, price: marginal,
      bids: [marginal], asks: [marginal + .01]);
    expect(ExitPolicy.evaluate(modest, now: clock, quote: smallTick).shouldExit, isFalse);
  });
  test(
      'two confirmed overhead pivots reduce reward and mixed intervals cannot form a signal',
      () {
    final bars = candles();
    MarketCandle modify(MarketCandle b, {double? high, int minutes = 5}) =>
        MarketCandle(
            symbol: b.symbol,
            market: b.market,
            openTime: b.closeTime.subtract(Duration(minutes: minutes)),
            closeTime: b.closeTime,
            open: b.open,
            high: high ?? b.high,
            low: b.low,
            close: b.close,
            volume: b.volume);
    expect(plan(bars: bars.map((b) => modify(b, minutes: 1)).toList()).accepted,
        isFalse);
    for (final i in [8, 16]) {
      bars[i] = modify(bars[i], high: 2.019);
    }
    expect(plan(bars: bars).rejection, contains('阻力'));
  });
  test('risk stop can sell during initial holding protection', () async {
    final p = plan();
    var livePrice = 2.0;
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async => quote(price: livePrice),
      clock: () => clock,
    );
    expect((await broker.submitOrder(order('stop-buy', p))).success, isTrue);
    final held = (await ledger.loadPositions()).single;
    livePrice = held.initialStopLossPrice - .001;
    clock = clock.add(const Duration(seconds: 2));
    final result = await broker.submitOrder(
      TradeOrder(
        clientOrderId: 'AUTO_STOP',
        symbol: held.symbol,
        name: held.name,
        action: OrderAction.sell,
        price: livePrice,
        shares: held.totalShares,
        slotType: 'test',
        automated: true,
        reasonSnapshot: '风险预算止损',
      ),
    );
    expect(result.success, isTrue, reason: result.message);
    expect(await ledger.loadPositions(), isEmpty);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test('15 minute delayed quote cannot be used for a fill', () async {
    final broker = PaperTradingAdapter.forTesting(
      quoteProvider: (_) async =>
          quote(timestamp: clock.subtract(const Duration(minutes: 15))),
      clock: () => clock,
    );
    final result = await broker.submitOrder(order('delayed', plan()));
    expect(result.success, isFalse);
    expect(result.message, contains('900 秒'));
    expect(await ledger.loadPositions(), isEmpty);
  });
  test(
    'new entries wait during the pre-close cutoff',
    () {
      clock = DateTime.utc(2026, 11, 10, 6, 40);
      expect(plan().rejection, contains('收盘前'));
    },
  );
  test('initial stop remains aligned with entry sizing', () {
    final p = plan();
    final held = PositionItem(
      symbol: '513100',
      name: '测试',
      costPrice: 2,
      currentPrice: 2 - p.stopDistance - .001,
      amount: p.shares ~/ 100,
      buyTime: clock,
      slotType: 'test',
      atr: p.atr,
    );
    expect(held.initialStopLossPrice, closeTo(2 - p.stopDistance, .000001));
    // Orchestrator market clock is real; deterministic gateway cases above verify execution.
    expect(
      AutonomousQuantTradingOrchestrator.instance.recommendExitHands(
        pos: held,
        exitReason: '风险预算止损',
      ),
      held.availableAmount,
    );
  });
  test(
    'HK can deploy at 15:25 and still permits a sell during the tail',
    () async {
      clock = DateTime.utc(2026, 11, 10, 7);
      var livePrice = 10.0;
      MarketStockItem hkQuote() => MarketStockItem(
            code: '00388',
            name: '测试港股',
            price: livePrice,
            change: 2,
            changeAmount: .2,
            volume: 100000,
            volRatio: 1.5,
            high: 10.2,
            low: 9.8,
            open: 9.9,
            prevClose: 9.8,
            board: '港股精选',
            trend: 'test',
            region: MarketRegion.hkShare,
            timestamp: clock,
          );
      final bars = List.generate(24, (i) {
        final close = 10 - (23 - i) * .01;
        final time = clock.subtract(Duration(minutes: (23 - i) * 5 + 1));
        return MarketCandle(
          symbol: '00388',
          market: MarketRegion.hkShare,
          openTime: time.subtract(const Duration(minutes: 5)),
          closeTime: time,
          open: close - .02,
          high: close + .12,
          low: close - .08,
          close: close,
          volume: 100000,
        );
      });
      final p = EntryPlanner.evaluate(
        quote: hkQuote(),
        candles: bars,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: .7,
        now: clock,
      );
      expect(p.accepted, isTrue, reason: p.rejection);
      expect(
        MarketTradingStatus.isRegionTradableNow(
          MarketRegion.usShare,
          customUtcNow: clock,
        ),
        isFalse,
      );
      final broker = PaperTradingAdapter.forTesting(
        quoteProvider: (_) async => hkQuote(),
        clock: () => clock,
      );
      TradeOrder hkOrder(String id, {bool sell = false}) => TradeOrder(
            clientOrderId: id,
            symbol: '00388',
            name: '测试港股',
            action: sell ? OrderAction.sell : OrderAction.buy,
            price: livePrice,
            shares: p.shares,
            slotType: 'test',
            automated: true,
            createTime: clock,
            entryAtr: sell ? null : p.atr,
            reasonSnapshot: sell ? '风险预算止损' : '测试入场',
          );
      final bought = await broker.submitOrder(hkOrder('hk-buy'));
      expect(bought.success, isTrue, reason: bought.message);
      clock = DateTime.utc(2026, 11, 10, 7, 25);
      expect(IntradayPolicy.entryBlock('00388', now: clock), isNull);
      clock = DateTime.utc(2026, 11, 10, 7, 40);
      livePrice = 9.95;
      expect(IntradayPolicy.entryBlock('00388', now: clock), contains('收盘前'));
      final sold = await broker.submitOrder(hkOrder('hk-exit', sell: true));
      expect(sold.success, isTrue, reason: sold.message);
      expect(await ledger.loadPositions(), isEmpty);
      expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    },
  );
}
