import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quant_app/execution/live_api_broker_adapter.dart';
import 'package:quant_app/market/exchange_calendar.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/risk/risk_switch_config.dart';
import 'package:quant_app/strategy/multi_sleeve_engine.dart';

DateTime _bj(String iso) =>
    DateTime.parse('${iso}Z').subtract(const Duration(hours: 8));

List<MarketCandle> _makeDailySeries({
  required String symbol,
  required int count,
  required double start,
  required double step,
  required DateTime endUtc,
}) {
  return List<MarketCandle>.generate(count, (i) {
    final closeTime = endUtc.subtract(Duration(days: count - 1 - i));
    final close = start + i * step;
    final open = close - step * 0.4;
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(hours: 5)),
      closeTime: closeTime,
      open: open,
      high: (open > close ? open : close) * 1.008,
      low: (open < close ? open : close) * 0.992,
      close: close,
      volume: 400000.0,
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.forward,
      isComplete: true,
    );
  });
}

List<MarketCandle> _makeRising5m({
  required String symbol,
  required DateTime nowUtc,
  double start = 1.60,
  double step = 0.004,
}) {
  return List<MarketCandle>.generate(28, (i) {
    final closeTime = nowUtc.subtract(Duration(minutes: (27 - i) * 5 + 1));
    final open = start + i * step;
    final close = open + step * 0.85;
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(minutes: 5)),
      closeTime: closeTime,
      open: open,
      high: close + 0.005,
      low: open - 0.003,
      close: close,
      volume: 50000.0 + i * 1000.0,
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.none,
      isComplete: true,
    );
  });
}

void main() {
  group('2027 verified exchange calendars and market rules', () {
    test('A-share 2027 calendar resolves screenshot date, all holidays, and fails closed in 2028', () {
      // Exact screenshot timestamp: Saturday 2027-01-02 13:47 BJ must show weekend closed, never unverified.
      final screenshotStatus = MarketTradingStatus.evaluateCurrent(
        customUtcNow: _bj('2027-01-02T13:47:00'),
      );
      expect(screenshotStatus.statusName, isNot(contains('未核验')));
      expect(screenshotStatus.statusName, contains('A股周末休市'));

      // First trading day of 2027: Monday 2027-01-04 10:00 BJ must be open.
      final firstOpen = MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: _bj('2027-01-04T10:00:00'),
      );
      expect(firstOpen.open, isTrue);

      // All 7 official 2027 statutory holiday windows closed on weekdays.
      for (final closedDate in const [
        '2027-01-01T10:00:00',
        '2027-02-05T10:00:00',
        '2027-02-12T10:00:00',
        '2027-04-05T10:00:00',
        '2027-05-03T10:00:00',
        '2027-05-05T10:00:00',
        '2027-06-09T10:00:00',
        '2027-09-15T10:00:00',
        '2027-10-01T10:00:00',
        '2027-10-07T10:00:00',
      ]) {
        final s = MarketTradingStatus.sessionFor(
          MarketRegion.aShare,
          now: _bj(closedDate),
        );
        expect(s.open, isFalse, reason: '$closedDate must be closed');
        expect(s.statusName, contains('节假日休市'));
      }

      // First trading day after each holiday must be open.
      for (final openDate in const [
        '2027-02-15T10:00:00',
        '2027-04-06T10:00:00',
        '2027-05-06T10:00:00',
        '2027-06-10T10:00:00',
        '2027-09-16T10:00:00',
        '2027-10-08T10:00:00',
      ]) {
        expect(
          MarketTradingStatus.sessionFor(
            MarketRegion.aShare,
            now: _bj(openDate),
          ).open,
          isTrue,
          reason: '$openDate must be open',
        );
      }

      // Unverified 2028 A-share calendar still fails closed.
      final unverified2028 = MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: _bj('2028-01-04T10:00:00'),
      );
      expect(unverified2028.open, isFalse);
      expect(unverified2028.statusName, contains('未核验'));
    });

    test('CN futures night session closes on 2027 Friday eves before Saturday-start statutory holidays', () {
      // 2027-04-02 Fri night before Qingming (Apr 3-5) -> closed.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-04-02T21:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      // 2027-04-30 Fri night before Labor Day (May 1-5) -> closed.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-04-30T21:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      // 2027-02-04 Thu night before Spring Festival (Feb 5-13) -> closed.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-02-04T21:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      // Normal Friday 2027-01-08 night -> open.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-01-08T21:30:00'),
          symbol: 'AU2706',
        ).open,
        isTrue,
      );
      // Normal Saturday post-midnight continuation after 2027-01-08 Fri night -> open.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-01-09T00:30:00'),
          symbol: 'AU2706',
        ).open,
        isTrue,
      );
      // Saturday post-midnight after holiday Friday eves MUST stay closed.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-04-03T00:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-05-01T00:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      // Unverified 2028 rollover MUST fail closed on both evening and post-midnight.
      expect(
        ExchangeCalendar.session(
          MarketRegion.cnFutures,
          _bj('2027-12-31T21:30:00'),
          symbol: 'AU2706',
        ).open,
        isFalse,
      );
      final ny2028 = ExchangeCalendar.session(
        MarketRegion.cnFutures,
        _bj('2028-01-01T00:30:00'),
        symbol: 'AU2706',
      );
      expect(ny2028.open, isFalse);
      expect(ny2028.known, isFalse);
    });

    test('STAR ETF 588/589 use 20% limit, oil ETFs separate from US equity, and code fallbacks work', () {
      expect(MarketRules.isEtf('589000'), isTrue);
      expect(MarketRules.priceLimitRatio('588000'), 0.20);
      expect(MarketRules.priceLimitRatio('589000'), 0.20);
      expect(
        MarketRules.extractThemeKey('159577', '美国50ETF汇添富'),
        'THEME_US_EQUITY',
      );
      expect(
        MarketRules.extractThemeKey('159509', '纳指科技ETF景顺'),
        'THEME_US_EQUITY',
      );
      expect(
        MarketRules.extractThemeKey('513500', '标普500ETF'),
        'THEME_US_EQUITY',
      );
      expect(
        MarketRules.extractThemeKey('159518', '标普油气ETF'),
        'THEME_ENERGY_RESOURCE',
      );
      expect(
        MarketRules.extractThemeKey('513350', '标普油气ETF'),
        'THEME_ENERGY_RESOURCE',
      );
      expect(
        MarketRules.extractThemeKey('159934', ''),
        'THEME_GOLD',
      );
      expect(
        MarketRules.extractThemeKey('513180', ''),
        'THEME_HK_TECH',
      );
      expect(
        MarketRules.extractThemeKey('159570', ''),
        'THEME_HK_BIOMED',
      );
      expect(
        MarketRules.extractThemeKey('513030', '德国ETF'),
        'THEME_EU_EQUITY',
      );
    });
  });

  group('Stop-line display parity, daily trend-break exit, and theme cluster caps', () {
    test('ExitPolicy.levels with liveSwitches matches effectiveHardStopPrice for 159577', () {
      const liveSwitches = RiskSwitchConfig(enableHighCapitalUtilization: true);
      final pos = PositionItem(
        symbol: '159577',
        name: '美国50ETF汇添富',
        costPrice: 1.632,
        currentPrice: 1.597,
        amount: 33,
        buyTime: _bj('2026-12-29T14:26:00'),
        slotType: '短线T+0仓',
        atr: 0.004,
        highestPriceSinceBuy: 1.635,
      );
      final legacyLevels = ExitPolicy.levels(pos);
      final liveLevels = ExitPolicy.levels(pos, riskSwitches: liveSwitches);

      expect(legacyLevels.stop, closeTo(1.623, 0.001));
      expect(liveLevels.stop, lessThan(pos.currentPrice));
      expect(
        liveLevels.stop,
        closeTo(
          ExitPolicy.effectiveHardStopPrice(pos, bigWaveRunner: true),
          1e-9,
        ),
      );
    });

    test('ExitPolicy.confirmedDailyTrendBreak catches 3 consecutive closes below ETF SMA20', () {
      final now = _bj('2027-01-06T10:30:00');
      final upPart = _makeDailySeries(
        symbol: '159577',
        count: 30,
        start: 1.55,
        step: 0.005,
        endUtc: _bj('2026-12-30T15:00:00'),
      );
      // Append 3 broken closes decisively below SMA20 (~1.64).
      final broken = <MarketCandle>[
        ...upPart,
        for (int i = 0; i < 3; i++)
          MarketCandle(
            symbol: '159577',
            market: MarketRegion.aShare,
            openTime: _bj('2027-01-0${i + 3}T09:30:00'),
            closeTime: _bj('2027-01-0${i + 3}T15:00:00'),
            open: 1.60 - i * 0.015,
            high: 1.605 - i * 0.015,
            low: 1.57 - i * 0.015,
            close: 1.58 - i * 0.015,
            volume: 420000.0,
            source: DataSourceKind.live,
            adjustment: AdjustmentMode.forward,
            isComplete: true,
          ),
      ];
      final pos = PositionItem(
        symbol: '159577',
        name: '美国50ETF汇添富',
        costPrice: 1.632,
        currentPrice: 1.545,
        amount: 33,
        buyTime: _bj('2026-12-29T14:26:00'),
        slotType: '短线T+0仓',
        priceHistory: const [1.632, 1.590, 1.560, 1.545],
      );
      expect(
        ExitPolicy.confirmedDailyTrendBreak(pos, broken, now),
        isTrue,
      );

      // Duplicate bars for a single broken day must not fake 3 consecutive sessions.
      final singleDayDuplicated = <MarketCandle>[
        ...upPart,
        for (int i = 0; i < 3; i++)
          MarketCandle(
            symbol: '159577',
            market: MarketRegion.aShare,
            openTime: _bj('2027-01-04T09:30:00'),
            closeTime: _bj('2027-01-04T15:00:00'),
            open: 1.59,
            high: 1.60,
            low: 1.54,
            close: 1.55,
            volume: 420000.0,
            source: DataSourceKind.live,
            adjustment: AdjustmentMode.forward,
            isComplete: true,
          ),
      ];
      expect(
        ExitPolicy.confirmedDailyTrendBreak(pos, singleDayDuplicated, now),
        isFalse,
      );

      // Mixed adjustment modes must fail closed.
      final mixedAdj = List<MarketCandle>.from(broken);
      final lastBar = mixedAdj.removeLast();
      mixedAdj.add(
        MarketCandle(
          symbol: lastBar.symbol,
          market: lastBar.market,
          openTime: lastBar.openTime,
          closeTime: lastBar.closeTime,
          open: lastBar.open,
          high: lastBar.high,
          low: lastBar.low,
          close: lastBar.close,
          volume: lastBar.volume,
          source: lastBar.source,
          adjustment: AdjustmentMode.none,
          isComplete: true,
        ),
      );
      expect(
        ExitPolicy.confirmedDailyTrendBreak(pos, mixedAdj, now),
        isFalse,
      );
    });

    test('EntryPlanner enforces themeClusterRoom even when residual cash sweep is active', () {
      const liveSwitches = RiskSwitchConfig(enableHighCapitalUtilization: true);
      final now = _bj('2027-01-05T10:30:00');
      final bars5m = _makeRising5m(symbol: '159577', nowUtc: now);
      final px = bars5m.last.close;
      final quote = MarketStockItem(
        code: '159577',
        name: '美国50ETF汇添富',
        price: px,
        change: 0.9,
        changeAmount: 0.015,
        volume: 800000,
        volRatio: 1.8,
        high: px + 0.005,
        low: px - 0.015,
        open: px - 0.01,
        prevClose: px - 0.015,
        board: 'ETF基金',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [px - 0.001],
        bidVolumes: const [1000],
        askPrices: [px],
        askVolumes: const [1000],
      );
      // Suppose THEME_US_EQUITY already holds ¥4,600 of a ¥10,000 account -> only ¥1,900 room left to 65% cap.
      final cappedPlan = EntryPlanner.evaluate(
        quote: quote,
        candles: bars5m,
        equity: 10000,
        cash: 5400,
        marketValue: 4600,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        consensusBullScore: 0.85,
        riskSwitches: liveSwitches,
        themeClusterRoom: 1900.0,
        now: now,
      );
      expect(cappedPlan.accepted, isTrue, reason: cappedPlan.rejection);
      expect(
        cappedPlan.shares * cappedPlan.maxEntryPrice,
        lessThanOrEqualTo(1900.0),
      );
    });

    test('MultiSleeveEngine blocks ETF intraday top-chase at high IBS + >1.5% surge', () {
      final bars = _makeDailySeries(
        symbol: '159509',
        count: 70,
        start: 2.55,
        step: 0.004,
        endUtc: _bj('2026-12-28T15:00:00'),
      );
      final lastClose = bars.last.close;
      final now = _bj('2026-12-29T13:45:00');
      final topChaseQuote = MarketStockItem(
        code: '159509',
        name: '纳指科技ETF景顺',
        price: lastClose * 1.018,
        change: 1.80,
        changeAmount: lastClose * 0.018,
        volume: 2000000,
        volRatio: 1.6,
        high: lastClose * 1.0185,
        low: lastClose * 1.001,
        open: lastClose * 1.002,
        prevClose: lastClose,
        board: 'ETF基金',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
      );
      final decision = MultiSleeveEngine.evaluateCandidate(
        quote: topChaseQuote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: bars,
        nowUtc: now,
      );
      expect(decision.accepted, isFalse);
      expect(decision.rejection, contains('防追高'));
    });
  });

  group('LiveApiBrokerAdapter fill reconciliation, auto-cancel, and state preservation', () {
    test('polls submitted order until filled and cancels resting order on timeout', () async {
      int polls = 0;
      bool cancelCalled = false;
      final fillingAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          apiKey: 'k',
          apiSecret: 's',
          autoCancelTimeoutSeconds: 2,
        ),
        pollInterval: Duration.zero,
        client: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/v1/broker/orders') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-POLL-1',
                'client_order_id': 'C1',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/broker/orders/ORD-POLL-1') {
            polls++;
            if (polls >= 2) {
              return http.Response(
                jsonEncode({
                  'order_id': 'ORD-POLL-1',
                  'client_order_id': 'C1',
                  'status': 'filled',
                  'executed_price': 2.85,
                  'executed_shares': 1000,
                  'fee': 1.0,
                }),
                200,
              );
            }
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-POLL-1',
                'client_order_id': 'C1',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final filled = await fillingAdapter.submitOrder(
        TradeOrder(
          clientOrderId: 'C1',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.buy,
          price: 2.85,
          shares: 1000,
          slotType: '实盘直连',
        ),
      );
      expect(filled.success, isTrue);
      expect(filled.status, OrderStatus.filled);
      expect(filled.executedShares, 1000);
      expect(filled.executedPrice, 2.85);
      expect(polls, 2);

      final timeoutAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          apiKey: 'k',
          apiSecret: 's',
          autoCancelTimeoutSeconds: 1,
        ),
        pollInterval: const Duration(milliseconds: 1),
        client: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/v1/broker/orders') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-TIMEOUT-1',
                'client_order_id': 'C2',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          if (req.method == 'GET' &&
              req.url.path == '/v1/broker/orders/ORD-TIMEOUT-1') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-TIMEOUT-1',
                'client_order_id': 'C2',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          if (req.method == 'POST' &&
              req.url.path == '/v1/broker/orders/ORD-TIMEOUT-1/cancel') {
            cancelCalled = true;
            return http.Response(
              jsonEncode({'order_id': 'ORD-TIMEOUT-1', 'status': 'cancelled'}),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final timedOut = await timeoutAdapter.submitOrder(
        TradeOrder(
          clientOrderId: 'C2',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.sell,
          price: 2.90,
          shares: 1000,
          slotType: '实盘直连',
        ),
      );
      expect(cancelCalled, isTrue);
      expect(timedOut.success, isFalse);
      expect(timedOut.status, OrderStatus.cancelled);
      expect(timedOut.executedShares, 0);
    });

    test('queryPositions preserves buyTime and highestPriceSinceBuy across polls and parses gateway_mode', () async {
      DateTime clock = DateTime.utc(2027, 1, 5, 2, 0);
      double px = 1.68;
      final adapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          apiKey: 'k',
          apiSecret: 's',
        ),
        clock: () => clock,
        client: MockClient((req) async {
          if (req.url.path == '/v1/broker/account') {
            return http.Response(
              jsonEncode({
                'initial_capital': 10000.0,
                'available_cash': 5000.0,
                'market_value': 5000.0,
                'total_equity': 10000.0,
                'realized_pnl': 0.0,
                'today_pnl': 0.0,
                'gateway_mode': 'paper_gateway',
                'is_live_broker': false,
              }),
              200,
            );
          }
          if (req.url.path == '/v1/broker/positions') {
            // Match FastAPI default Content-Type (application/json without charset)
            // to verify UTF-8 decoding of Chinese instrument names.
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'symbol': '159577',
                    'name': '美国50ETF汇添富',
                    'side': 'long',
                    'shares': 3000,
                    'available_shares': 3000,
                    'cost_price': 1.63,
                    'current_price': px,
                    'buy_time': '2027-01-04T06:26:00Z',
                  },
                ]),
              ),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 404);
        }),
      );

      final rec = await adapter.reconcileWithBroker();
      expect(rec['gatewayMode'], 'paper_gateway');
      expect(rec['isLiveBroker'], isFalse);
      expect(adapter.cachedPositions.length, 1);
      expect(adapter.cachedPositions.first.name, '美国50ETF汇添富');
      expect(
        adapter.cachedPositions.first.buyTime,
        DateTime.utc(2027, 1, 4, 6, 26),
      );
      expect(adapter.cachedPositions.first.highestPriceSinceBuy, 1.68);

      // Next poll at lower price must preserve the prior 1.68 high watermark and buyTime.
      clock = DateTime.utc(2027, 1, 5, 3, 0);
      px = 1.65;
      final second = await adapter.queryPositions();
      expect(second.first.name, '美国50ETF汇添富');
      expect(second.first.buyTime, DateTime.utc(2027, 1, 4, 6, 26));
      expect(second.first.highestPriceSinceBuy, 1.68);
      expect(second.first.currentPrice, 1.65);
    });

    test('TradeOrder defaults spot sell offset to close and LiveApiBrokerAdapter validates offset, partial fills, cancel-race fills, path HMAC, and derivatives', () async {
      final defaultSell = TradeOrder(
        clientOrderId: 'SELL-DEF',
        symbol: '159509',
        name: '纳指科技ETF景顺',
        action: OrderAction.sell,
        price: 2.84,
        shares: 1000,
        slotType: '实盘直连',
      );
      expect(defaultSell.offset, OrderOffsetFlag.close);
      expect(
        TradeOrder(
          clientOrderId: 'BUY-DEF',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.buy,
          price: 2.84,
          shares: 1000,
          slotType: '实盘直连',
        ).offset,
        OrderOffsetFlag.open,
      );
      expect(
        TradeOrder(
          clientOrderId: 'SHORT-OPEN-DEF',
          symbol: 'AU2706',
          name: '沪金主连',
          action: OrderAction.sell,
          side: PositionSide.short,
          price: 620.0,
          shares: 2,
          slotType: '期货空头',
        ).offset,
        OrderOffsetFlag.open,
      );

      // 1. Spot sell sends offset="close" and signs full reverse-proxy path (/api/v1/broker/orders).
      Map<String, dynamic>? capturedSellBody;
      String? capturedSig;
      String? capturedTs;
      String? capturedRawBody;
      final fixedClock = DateTime.utc(2027, 1, 5, 2, 0, 0);
      final sellAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com/api',
          apiKey: 'k',
          apiSecret: 'secret-key',
          autoCancelTimeoutSeconds: 1,
        ),
        clock: () => fixedClock,
        pollInterval: Duration.zero,
        client: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/api/v1/broker/orders') {
            capturedRawBody = req.body;
            capturedSellBody = Map<String, dynamic>.from(
              jsonDecode(req.body) as Map,
            );
            capturedSig = req.headers['X-Quant-Signature'];
            capturedTs = req.headers['X-Quant-Timestamp'];
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-SELL-OK',
                'client_order_id': 'SELL-DEF',
                'status': 'filled',
                'executed_price': 2.84,
                'executed_shares': 1000,
                'fee': 1.0,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final sellRes = await sellAdapter.submitOrder(defaultSell);
      expect(sellRes.success, isTrue);
      expect(capturedSellBody?['action'], 'sell');
      expect(capturedSellBody?['side'], 'long');
      expect(capturedSellBody?['offset'], 'close');
      expect(capturedSellBody?['contract_multiplier'], 1.0);
      final expectedPayload =
          '$capturedTs:POST:/api/v1/broker/orders:$capturedRawBody';
      final expectedSig = Hmac(
        sha256,
        utf8.encode('secret-key'),
      ).convert(utf8.encode(expectedPayload)).toString();
      expect(capturedSig, expectedSig);

      // 2. Explicitly invalid sell+long+open is rejected locally without hitting HTTP.
      int badCalls = 0;
      final guardAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
        ),
        client: MockClient((_) async {
          badCalls++;
          return http.Response('{}', 200);
        }),
      );
      final badRes = await guardAdapter.submitOrder(
        TradeOrder(
          clientOrderId: 'BAD-PAIR',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.sell,
          side: PositionSide.long,
          offset: OrderOffsetFlag.open,
          price: 2.84,
          shares: 1000,
          slotType: '实盘直连',
        ),
      );
      expect(badRes.success, isFalse);
      expect(badRes.status, OrderStatus.rejected);
      expect(badCalls, 0);

      // 3. Partial fill polling -> timeout auto-cancel preserves real executed shares.
      bool partialCancelled = false;
      final partialAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          autoCancelTimeoutSeconds: 1,
        ),
        pollInterval: const Duration(milliseconds: 1),
        client: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/v1/broker/orders') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-PART-1',
                'client_order_id': 'P1',
                'status': 'partially_filled',
                'executed_price': 2.84,
                'executed_shares': 1000,
                'fee': 0.6,
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/broker/orders/ORD-PART-1') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-PART-1',
                'client_order_id': 'P1',
                'status': 'partially_filled',
                'executed_price': 2.84,
                'executed_shares': 1000,
                'fee': 0.6,
              }),
              200,
            );
          }
          if (req.method == 'POST' &&
              req.url.path == '/v1/broker/orders/ORD-PART-1/cancel') {
            partialCancelled = true;
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-PART-1',
                'client_order_id': 'P1',
                'status': 'cancelled',
                'executed_price': 2.84,
                'executed_shares': 1000,
                'fee': 0.6,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final partialRes = await partialAdapter.submitOrder(
        TradeOrder(
          clientOrderId: 'P1',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.buy,
          price: 2.84,
          shares: 3000,
          slotType: '实盘直连',
        ),
      );
      expect(partialCancelled, isTrue);
      expect(partialRes.success, isTrue);
      expect(partialRes.status, OrderStatus.partiallyFilled);
      expect(partialRes.executedShares, 1000);
      expect(partialRes.executedPrice, 2.84);
      expect(partialRes.fee, 0.6);

      // 4. Cancel race where broker filled order right before cancel -> returns filled result!
      final raceAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          autoCancelTimeoutSeconds: 1,
        ),
        pollInterval: const Duration(milliseconds: 1),
        client: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/v1/broker/orders') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-RACE-1',
                'client_order_id': 'R1',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/broker/orders/ORD-RACE-1') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-RACE-1',
                'client_order_id': 'R1',
                'status': 'submitted',
                'executed_price': 0.0,
                'executed_shares': 0,
                'fee': 0.0,
              }),
              200,
            );
          }
          if (req.method == 'POST' &&
              req.url.path == '/v1/broker/orders/ORD-RACE-1/cancel') {
            return http.Response(
              jsonEncode({
                'order_id': 'ORD-RACE-1',
                'client_order_id': 'R1',
                'status': 'filled',
                'executed_price': 2.85,
                'executed_shares': 1000,
                'fee': 1.0,
              }),
              200,
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final raceRes = await raceAdapter.submitOrder(
        TradeOrder(
          clientOrderId: 'R1',
          symbol: '159509',
          name: '纳指科技ETF景顺',
          action: OrderAction.buy,
          price: 2.85,
          shares: 1000,
          slotType: '实盘直连',
        ),
      );
      expect(raceRes.success, isTrue);
      expect(raceRes.status, OrderStatus.filled);
      expect(raceRes.executedShares, 1000);
      expect(raceRes.executedPrice, 2.85);

      // 5. Derivative positions preserve exact lot count, side, and contract multiplier.
      final derivAdapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
        ),
        client: MockClient((req) async {
          if (req.url.path == '/v1/broker/positions') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode([
                  {
                    'symbol': 'AU2706',
                    'name': '沪金2706',
                    'side': 'short',
                    'shares': 2,
                    'available_shares': 2,
                    'cost_price': 620.0,
                    'current_price': 615.0,
                    'contract_multiplier': 1000.0,
                  },
                ]),
              ),
              200,
              headers: const {'content-type': 'application/json'},
            );
          }
          return http.Response('{}', 404);
        }),
      );
      final derivPos = await derivAdapter.queryPositions();
      expect(derivPos.length, 1);
      expect(derivPos.first.amount, 2);
      expect(derivPos.first.side, PositionSide.short);
      expect(derivPos.first.contractMultiplier, 1000.0);
    });
  });
}
