import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quant_app/data/quote_race.dart';
import 'package:quant_app/market/exchange_calendar.dart';
import 'package:quant_app/market_data_service.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/proactive_exit_advisor.dart';
import 'package:quant_app/risk/risk_switch_config.dart';
import 'package:quant_app/risk/trade_payoff.dart';
import 'package:quant_app/runtime/request_cache.dart';
import 'package:quant_app/strategy/smart_signal_gate.dart';

void main() {
  group('Smart strategy high-win-rate filtering', () {
    test('blocks money-market, cash, and short-bond ETFs such as 159673', () {
      expect(
        MarketRules.extractThemeKey('159673', '现金ETF汇添富'),
        'THEME_CASH_BOND',
      );
      expect(
        MarketRules.extractThemeKey('159001', '货币ETF'),
        'THEME_CASH_BOND',
      );
      expect(
        MarketRules.extractThemeKey('511360', '短融ETF'),
        'THEME_CASH_BOND',
      );

      final cashEtf = MarketStockItem(
        code: '159673',
        name: '现金ETF汇添富',
        price: 0.909,
        change: 0.35,
        changeAmount: 0.003,
        volume: 5000000,
        volRatio: 1.4,
        high: 0.911,
        low: 0.905,
        open: 0.906,
        prevClose: 0.906,
        board: 'ETF基金',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: DateTime.now().toUtc(),
      );
      expect(cashEtf.shortTermLargeProfitScore, 0.0);
    });

    List<MarketCandle> rising5mBars({
      double base = 10.0,
      double step = 0.05,
      bool distributionLast = false,
    }) {
      final now = DateTime.utc(2026, 12, 11, 3, 0);
      var prevClose = base;
      return List.generate(24, (i) {
        final end = now.subtract(Duration(minutes: (23 - i) * 5));
        final open = prevClose;
        final double close;
        if (distributionLast && i == 23) {
          close = open - step * 2.5;
        } else if (i % 3 == 1 && i != 23) {
          close = open - step * 0.55;
        } else {
          close = open + step * 0.85;
        }
        prevClose = close;
        return MarketCandle(
          symbol: '600519',
          market: MarketRegion.aShare,
          openTime: end.subtract(const Duration(minutes: 5)),
          closeTime: end,
          open: open,
          high: (open > close ? open : close) + step * 0.3,
          low: (open < close ? open : close) - step * 0.2,
          close: close,
          volume: (distributionLast && i == 23) ? 500000 : 100000,
        );
      });
    }

    MarketStockItem strongQuote({
      double price = 11.20,
      double open = 10.90,
      double high = 11.25,
      double low = 10.85,
      double change = 2.8,
    }) =>
        MarketStockItem(
          code: '600519',
          name: '测试强势股',
          price: price,
          change: change,
          changeAmount: price - 10.90,
          volume: 2000000,
          volRatio: 1.85,
          high: high,
          low: low,
          open: open,
          prevClose: 10.90,
          board: '主板',
          trend: '实时盘口',
          region: MarketRegion.aShare,
          timestamp: DateTime.utc(2026, 12, 11, 3, 0),
        );

    MultiAgentConsensus makeConsensus({
      double bullScore = 0.65,
      bool veto = false,
      SignalAction action = SignalAction.buy,
    }) =>
        MultiAgentConsensus(
          symbol: '600519',
          regime: MarketRegime.strongBull,
          opinions: const [],
          netBullScore: bullScore,
          isVetoedByRisk: veto,
          finalVerdict: '测试研判',
          suggestedPositionRate: 0.25,
          optimalEntryPrice: 11.20,
          hardStopLossPrice: 10.95,
          targetTakeProfitPrice: 11.80,
          signalAction: action,
        );

    test('SmartSignalGate rejects risk veto, underwater VWAP, distribution bar, and high fee drag', () {
      final bars = rising5mBars();
      final quote = strongQuote();

      final vetoed = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: quote,
          candles5m: bars,
          atr: 0.18,
          shares: 300,
          entryFill: 11.20,
          totalRoundTripCosts: 12.0,
          candidateAlphaScore: 86,
          marketUpRatio: 0.60,
          consensus15m: makeConsensus(veto: true),
          mlEnsembleScore: 75,
          bullSkillCount: 3,
        ),
      );
      expect(vetoed.accepted, isFalse);
      expect(vetoed.rejection, contains('否决'));

      final underwater = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: strongQuote(price: 10.86, open: 11.10, high: 11.20, low: 10.84),
          candles5m: bars,
          atr: 0.18,
          shares: 300,
          entryFill: 10.86,
          totalRoundTripCosts: 12.0,
          candidateAlphaScore: 86,
          marketUpRatio: 0.60,
          consensus15m: makeConsensus(),
          mlEnsembleScore: 75,
          bullSkillCount: 3,
        ),
      );
      expect(underwater.accepted, isFalse);
      expect(underwater.rejection, contains('VWAP'));

      final highFeeDrag = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: quote,
          candles5m: bars,
          atr: 0.18,
          shares: 100,
          entryFill: 11.20,
          totalRoundTripCosts: 12.5,
          candidateAlphaScore: 86,
          marketUpRatio: 0.60,
          consensus15m: makeConsensus(),
          mlEnsembleScore: 75,
          bullSkillCount: 3,
        ),
      );
      expect(highFeeDrag.accepted, isFalse);
      expect(highFeeDrag.rejection, contains('规费磨损'));

      final distBar = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: quote,
          candles5m: rising5mBars(distributionLast: true),
          atr: 0.18,
          shares: 300,
          entryFill: 11.20,
          totalRoundTripCosts: 12.0,
          candidateAlphaScore: 86,
          marketUpRatio: 0.60,
          consensus15m: makeConsensus(),
          mlEnsembleScore: 75,
          bullSkillCount: 3,
        ),
      );
      expect(distBar.accepted, isFalse);
      expect(distBar.rejection, contains('放量阴线'));
    });

    test('SmartSignalGate accepts resonant multi-factor bull setup with healthy fee ratio', () {
      final decision = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: strongQuote(),
          candles5m: rising5mBars(),
          atr: 0.18,
          shares: 300,
          entryFill: 11.20,
          totalRoundTripCosts: 12.0,
          candidateAlphaScore: 86,
          marketUpRatio: 0.60,
          confirmedRetest: true,
          consensus15m: makeConsensus(bullScore: 0.72),
          mlEnsembleScore: 74,
          chipSignalLabel: '主升筹码锁定',
          bullSkillCount: 3,
        ),
      );
      expect(decision.accepted, isTrue, reason: decision.rejection);
      expect(decision.compositeConfidence, greaterThan(0.70));
    });
  });

  group('Real-time K-line and 5-level orderbook resilience', () {
    test('RequestCache skips caching empty K-line misses when shouldCache rejects them', () async {
      var calls = 0;
      final cache = RequestCache<List<int>>(
        ttl: const Duration(seconds: 30),
        shouldCache: (items) => items.isNotEmpty,
      );
      final first = await cache.read('30m', () async {
        calls++;
        return const <int>[];
      });
      expect(first, isEmpty);
      final second = await cache.read('30m', () async {
        calls++;
        return const <int>[1, 2, 3];
      });
      expect(second, [1, 2, 3]);
      expect(calls, 2);
      final third = await cache.read('30m', () async {
        calls++;
        return const <int>[9];
      });
      expect(third, [1, 2, 3]);
      expect(calls, 2);
    });

    test('QuoteRace with preferOrderBook waits for book-carrying quote over bookless list quote', () async {
      final now = DateTime.utc(2026, 12, 11, 3, 0);
      final bookless = MarketStockItem(
        code: '600519',
        name: '贵州茅台',
        price: 1500,
        change: 1.2,
        changeAmount: 18,
        volume: 10000,
        volRatio: 1.2,
        high: 1510,
        low: 1490,
        open: 1495,
        prevClose: 1482,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: now,
      );
      final withBook = MarketStockItem(
        code: '600519',
        name: '贵州茅台',
        price: 1500,
        change: 1.2,
        changeAmount: 18,
        volume: 10000,
        volRatio: 1.2,
        high: 1510,
        low: 1490,
        open: 1495,
        prevClose: 1482,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: now.subtract(const Duration(seconds: 1)),
        bidPrices: const [1499.9, 1499.8],
        bidVolumes: const [10, 20],
        askPrices: const [1500.1, 1500.2],
        askVolumes: const [15, 25],
      );
      final selected = await QuoteRace.fetch(
        '600519',
        {
          'list': () async => bookless,
          'book': () async {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            return withBook;
          },
        },
        clock: () => now,
        preferOrderBook: true,
      );
      expect(selected?.hasRealOrderBook, isTrue);
      expect(selected?.bidPrices.first, 1499.9);
    });

    test('Sina CN futures K-line parser decodes 30m and daily bars cleanly', () {
      const sample30m =
          'var _k=([{"d":"2026-12-11 10:30:00","o":"3950.0","h":"3965.0","l":"3945.0","c":"3960.0","v":"12345"},{"d":"2026-12-11 11:00:00","o":"3960.0","h":"3972.0","l":"3958.0","c":"3970.0","v":"15678"}]);';
      final bars = MarketDataService.parseSinaFuturesKLineJson(
        sample30m,
        symbol: 'IF0',
        frequency: '30',
      );
      expect(bars, hasLength(2));
      expect(bars.last.symbol, 'IF0');
      expect(bars.last.market, MarketRegion.cnFutures);
      expect(bars.last.close, 3970.0);
      expect(
        bars.last.closeTime.difference(bars.last.openTime),
        const Duration(minutes: 30),
      );
    });

    test('HK Tencent quote retains bid/ask depth levels', () async {
      final now = DateTime.now().toUtc();
      final bj = now.add(const Duration(hours: 8));
      String pad(int n) => n.toString().padLeft(2, '0');
      final providerTime =
          '${bj.year}/${pad(bj.month)}/${pad(bj.day)} ${pad(bj.hour)}:${pad(bj.minute)}:${pad(bj.second)}';
      final client = MockClient((request) async {
        if (request.url.host == 'qt.gtimg.cn') {
          final parts = List.filled(85, '0');
          parts[0] = '100';
          parts[1] = 'Tencent HK';
          parts[2] = '00700';
          parts[3] = '412.6';
          parts[4] = '410.0';
          parts[5] = '411.0';
          parts[6] = '250000';
          parts[9] = '412.4';
          parts[10] = '1200';
          parts[19] = '412.8';
          parts[20] = '900';
          parts[30] = providerTime;
          parts[33] = '414.0';
          parts[34] = '410.0';
          return http.Response('v_r_hk00700="${parts.join('~')}";', 200);
        }
        return http.Response(jsonEncode({'data': null}), 200);
      });
      addTearDown(client.close);
      final service = MarketDataService.forTesting(client);
      final quote = await service.fetchSingleStockRealtimeQuote(
        '00700',
        preferOrderBook: true,
      );
      expect(quote, isNotNull);
      expect(quote!.hasRealOrderBook, isTrue);
      expect(quote.bidPrices.first, 412.4);
      expect(quote.askPrices.first, 412.8);
    });
  });

  group('Proactive cliff-drop prevention and deadlock recovery', () {
    final mondayMorning = DateTime.utc(2026, 12, 14, 1, 34); // 09:34 Beijing
    final fridayBuy = DateTime.utc(2026, 12, 11, 1, 39); // 09:39 Beijing

    test('harvests morning climax upper-wick spike while net profitable (000716 pattern)', () {
      final pos = PositionItem(
        symbol: '000716',
        name: '黑芝麻',
        costPrice: 6.11,
        currentPrice: 6.26,
        amount: 1,
        buyTime: fridayBuy,
        slotType: '短线T+1波段仓',
        atr: 0.08,
        entryFeeRemaining: 5.01,
        highestPriceSinceBuy: 6.18,
        priceHistory: const [6.11, 6.20, 6.35, 6.26],
      );
      final quote = MarketStockItem(
        code: '000716',
        name: '黑芝麻',
        price: 6.26,
        change: 2.1,
        changeAmount: 0.13,
        volume: 5000000,
        volRatio: 2.8,
        high: 6.41,
        low: 6.09,
        open: 6.12,
        prevClose: 6.13,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: mondayMorning,
        bidPrices: const [6.26, 6.25],
        bidVolumes: const [100, 200],
        askPrices: const [6.27, 6.28],
        askVolumes: const [120, 180],
      );
      final decision = ProactiveExitAdvisor.evaluateTick(
        pos: pos,
        quote: quote,
        now: mondayMorning,
      );
      expect(decision.shouldExit, isTrue);
      expect(decision.reason, contains('长上影'));
    });

    test('shields former winner near breakeven before cliff-drop (000905 pattern)', () {
      final pos = PositionItem(
        symbol: '000905',
        name: '厦门港务',
        costPrice: 8.90,
        currentPrice: 8.91,
        amount: 3,
        buyTime: fridayBuy,
        slotType: '短线T+1波段仓',
        atr: 0.11,
        entryFeeRemaining: 5.03,
        highestPriceSinceBuy: 9.29,
        priceHistory: const [9.25, 9.10, 8.98, 8.91],
      );
      final quote = MarketStockItem(
        code: '000905',
        name: '厦门港务',
        price: 8.91,
        change: -1.8,
        changeAmount: -0.16,
        volume: 8000000,
        volRatio: 3.1,
        high: 9.05,
        low: 8.90,
        open: 9.02,
        prevClose: 9.07,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: mondayMorning,
        bidPrices: const [8.91, 8.90],
        bidVolumes: const [150, 200],
        askPrices: const [8.92, 8.93],
        askVolumes: const [300, 400],
      );
      final decision = ProactiveExitAdvisor.evaluateTick(
        pos: pos,
        quote: quote,
        now: mondayMorning,
      );
      expect(decision.shouldExit, isTrue);
      expect(decision.reason, contains('保本防守'));
    });

    test('intercepts opening waterfall plunge and fast 5m breakdown before 15m close', () {
      final pos = PositionItem(
        symbol: '000905',
        name: '厦门港务',
        costPrice: 8.90,
        currentPrice: 8.80,
        amount: 3,
        buyTime: fridayBuy,
        slotType: '短线T+1波段仓',
        atr: 0.12,
        entryFeeRemaining: 5.03,
        highestPriceSinceBuy: 8.95,
        priceHistory: const [8.94, 8.90, 8.85, 8.80],
      );
      final plungeQuote = MarketStockItem(
        code: '000905',
        name: '厦门港务',
        price: 8.80,
        change: -2.2,
        changeAmount: -0.20,
        volume: 9000000,
        volRatio: 3.5,
        high: 8.96,
        low: 8.79,
        open: 8.95,
        prevClose: 9.00,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: mondayMorning,
        bidPrices: const [8.80],
        bidVolumes: const [100],
        askPrices: const [8.81],
        askVolumes: const [500],
      );
      final tickDecision = ProactiveExitAdvisor.evaluateTick(
        pos: pos,
        quote: plungeQuote,
        now: mondayMorning,
      );
      expect(tickDecision.shouldExit, isTrue);
      expect(tickDecision.reason, contains('前置止损'));

      final bars5m = List.generate(12, (i) {
        final end = mondayMorning.subtract(Duration(minutes: (11 - i) * 5 + 1));
        final close = i < 10 ? 8.95 : (i == 10 ? 8.88 : 8.80);
        final open = i < 10 ? 8.94 : (i == 10 ? 8.94 : 8.88);
        return MarketCandle(
          symbol: '000905',
          market: MarketRegion.aShare,
          openTime: end.subtract(const Duration(minutes: 5)),
          closeTime: end,
          open: open,
          high: open + 0.02,
          low: close - 0.01,
          close: close,
          volume: i == 11 ? 300000 : 100000,
        );
      });
      expect(
        ProactiveExitAdvisor.confirmedFast5mBreakdown(pos, bars5m, mondayMorning),
        isTrue,
      );
    });

    test('high-utilization 0.75 risk floor breaks zero-entry deadlock on 9958 equity', () {
      final now = DateTime.utc(2026, 12, 14, 2, 0);
      final tradingDates = <DateTime>[];
      for (var i = 1; tradingDates.length < 24; i++) {
        final day = now.subtract(Duration(days: i));
        final close = DateTime.utc(day.year, day.month, day.day, 7);
        if (ExchangeCalendar.isTradingDate(MarketRegion.aShare, close)) {
          tradingDates.add(close);
        }
      }
      var prev = 9.50;
      final bars5m = List.generate(24, (i) {
        final end = now.subtract(Duration(minutes: (23 - i) * 5 + 1));
        final open = prev;
        final close = (i % 3 == 1 && i != 23) ? open - 0.02 : open + 0.04;
        prev = close;
        return MarketCandle(
          symbol: '600519',
          market: MarketRegion.aShare,
          openTime: end.subtract(const Duration(minutes: 5)),
          closeTime: end,
          open: open,
          high: (open > close ? open : close) + 0.03,
          low: (open < close ? open : close) - 0.02,
          close: close,
          volume: 150000,
        );
      });
      final daily = List.generate(24, (i) {
        final end = tradingDates[23 - i];
        final c = 9.20 + i * 0.04;
        return MarketCandle(
          symbol: '600519',
          market: MarketRegion.aShare,
          openTime: end.subtract(const Duration(hours: 5)),
          closeTime: end,
          open: c - 0.05,
          high: c + 0.18,
          low: c - 0.25,
          close: c,
          volume: 2000000,
        );
      });
      final quote = MarketStockItem(
        code: '600519',
        name: '测试龙头',
        price: prev,
        change: 2.2,
        changeAmount: 0.21,
        volume: 3000000,
        volRatio: 1.8,
        high: prev + 0.04,
        low: prev - 0.25,
        open: prev - 0.18,
        prevClose: prev - 0.21,
        board: '主板',
        trend: '实时盘口',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [prev],
        bidVolumes: const [500],
        askPrices: [prev + 0.01],
        askVolumes: const [400],
      );
      const switches = RiskSwitchConfig(enableHighCapitalUtilization: true);
      final plan = EntryPlanner.evaluate(
        quote: quote,
        candles: bars5m,
        dailyCandles: daily,
        useNextSessionTarget: true,
        equity: 9957.92,
        cash: 9957.92,
        marketValue: 0,
        exposureLimit: 1.0,
        riskMultiplier: 0.75,
        riskSwitches: switches,
        now: now,
      );
      expect(plan.accepted, isTrue, reason: plan.rejection);
      expect(plan.shares * quote.price, greaterThanOrEqualTo(1800));
      final payoff = TradePayoff.estimate(
        symbol: quote.code,
        shares: plan.shares,
        entryFill: plan.maxEntryPrice,
        signalPrice: quote.price,
        targetQuote: plan.maxEntryPrice + plan.targetDistance,
        stopQuote: plan.maxEntryPrice - plan.stopDistance,
      );
      final gate = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: quote,
          candles5m: bars5m,
          atr: plan.atr,
          shares: plan.shares,
          entryFill: plan.maxEntryPrice,
          totalRoundTripCosts: payoff.targetCosts,
          candidateAlphaScore: 78,
          marketUpRatio: 0.50,
          mlEnsembleScore: 60,
          bullSkillCount: 1,
        ),
      );
      expect(gate.accepted, isTrue, reason: gate.rejection);
    });
  });
}
