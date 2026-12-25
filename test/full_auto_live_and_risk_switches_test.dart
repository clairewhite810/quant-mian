import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quant_app/account/local_broker_controller.dart';
import 'package:quant_app/execution/broker_router.dart';
import 'package:quant_app/execution/live_api_broker_adapter.dart';
import 'package:quant_app/execution/local_auto_broker_adapter.dart';
import 'package:quant_app/market/derivatives_spec.dart';
import 'package:quant_app/market/exchange_calendar.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/account_risk_state.dart';
import 'package:quant_app/risk/conviction_tier.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/risk/risk_switch_config.dart';
import 'package:quant_app/strategy/ai_copilot_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _bj(String iso) =>
    DateTime.parse('${iso}Z').subtract(const Duration(hours: 8));

List<MarketCandle> _rising5mBars(
  String symbol,
  DateTime now, {
  int count = 30,
  double start = 10.0,
  double step = 0.04,
}) {
  final end = now.toUtc();
  return List<MarketCandle>.generate(count, (i) {
    final closeTime = end.subtract(Duration(minutes: (count - 1 - i) * 5));
    final open = start + i * step;
    final close = open + step * 0.85;
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(minutes: 5)),
      closeTime: closeTime,
      open: open,
      high: close + 0.03,
      low: open - 0.02,
      close: close,
      volume: 20000.0 + i * 500,
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.none,
      isComplete: true,
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Domestic futures & options multi-market support', () {
    test('resolves futures/options without misclassifying equities', () {
      expect(MarketRules.resolveRegion('IF2612'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('IF0'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('AU0'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('EC0'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('AU2612'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('RB2705'), MarketRegion.cnFutures);
      expect(MarketRules.resolveRegion('10008001'), MarketRegion.cnOptions);
      expect(MarketRules.resolveRegion('IO2612-C-4000'), MarketRegion.cnOptions);
      expect(MarketRules.resolveRegion('AAPL'), MarketRegion.usShare);
      expect(MarketRules.resolveRegion('MA'), MarketRegion.usShare);
      expect(MarketRules.resolveRegion('V'), MarketRegion.usShare);
      expect(MarketRules.resolveRegion('PDD'), MarketRegion.usShare);
      expect(MarketRules.resolveRegion('00700'), MarketRegion.hkShare);
      expect(MarketRules.resolveRegion('600000'), MarketRegion.aShare);

      expect(MarketRules.isTPlusZero('IF2612'), isTrue);
      expect(MarketRules.isTPlusZero('10008001'), isTrue);
      expect(DerivativeContractSpec.contractMultiplier('IF2612'), 300.0);
      expect(DerivativeContractSpec.contractMultiplier('AU2612'), 1000.0);
      expect(DerivativeContractSpec.marginRatio('IF2612'), 0.12);
      expect(DerivativeContractSpec.hasNightSession('AU2612'), isTrue);
      expect(DerivativeContractSpec.hasNightSession('IF2612'), isFalse);
    });

    test('supports commodity futures night session and short P&L', () {
      final nightOpen = ExchangeCalendar.session(
        MarketRegion.cnFutures,
        _bj('2026-11-10T21:30:00'),
        symbol: 'AU2612',
      );
      expect(nightOpen.open, isTrue);

      final shortPos = PositionItem(
        symbol: 'RB2705',
        name: '螺纹钢主连',
        costPrice: 3500,
        currentPrice: 3400,
        amount: 2,
        buyTime: _bj('2026-11-10T21:15:00'),
        slotType: '国内期货空头',
        side: PositionSide.short,
        contractMultiplier: 10,
        marginRatio: 0.10,
      );
      expect(shortPos.profitLoss, greaterThan(0));
      expect(shortPos.profitRatio, greaterThan(0));

      final derivOrder = TradeOrder(
        clientOrderId: 'FUT_1',
        symbol: 'AU2612',
        name: '沪金主连',
        action: OrderAction.sell,
        side: PositionSide.short,
        offset: OrderOffsetFlag.open,
        price: 620.0,
        shares: 2,
        contractMultiplier: 1000,
        marginRatio: 0.10,
        slotType: '期货空开',
      );
      expect(derivOrder.isValid, isTrue);
    });
  });

  group('Dynamic conviction sizing & manual multi-level risk switches', () {
    test('S-tier excellent market setup dynamically unlocks larger sizing', () {
      final now = _bj('2026-11-10T10:30:00');
      final bars = _rising5mBars('513050', now, count: 30, start: 1.20, step: 0.004);
      final latestClose = bars.last.close;
      final baseQuote = MarketStockItem(
        code: '513050',
        name: '中概互联ETF',
        price: latestClose,
        change: 1.5,
        changeAmount: 0.02,
        volume: 500000,
        volRatio: 1.0,
        high: latestClose + 0.01,
        low: latestClose - 0.02,
        open: 1.20,
        prevClose: 1.20,
        board: 'ETF',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [latestClose - 0.001],
        askPrices: [latestClose + 0.001],
      );
      final hotQuote = MarketStockItem(
        code: '513050',
        name: '中概互联ETF',
        price: latestClose,
        change: 1.8,
        changeAmount: 0.022,
        volume: 1200000,
        volRatio: 2.6,
        high: latestClose + 0.01,
        low: latestClose - 0.02,
        open: 1.20,
        prevClose: 1.20,
        board: 'ETF',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [latestClose - 0.001],
        askPrices: [latestClose + 0.001],
      );

      final standardPlan = EntryPlanner.evaluate(
        quote: baseQuote,
        candles: bars,
        equity: 100000,
        cash: 100000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        now: now,
      );
      final excellentPlan = EntryPlanner.evaluate(
        quote: hotQuote,
        candles: bars,
        equity: 100000,
        cash: 100000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        consensusBullScore: 0.88,
        now: now,
      );

      expect(standardPlan.accepted, isTrue);
      expect(excellentPlan.accepted, isTrue);
      expect(excellentPlan.convictionTier, ConvictionTier.excellent);
      expect(excellentPlan.shares, greaterThan(standardPlan.shares));
      expect(
        excellentPlan.effectivePositionCap,
        greaterThan(IntradayPolicy.maxPosition),
      );
    });

    test('manual risk switches independently toggle hard risk controls', () {
      final now = _bj('2026-11-10T14:50:00');
      expect(
        IntradayPolicy.entryBlock('513050', now: now),
        isNotNull,
      );
      expect(
        IntradayPolicy.entryBlock(
          '513050',
          now: now,
          switches: const RiskSwitchConfig(enableTailWindowFreeze: false),
        ),
        isNull,
      );

      final haltedDaily = AccountRiskState.advance(
        previous: {'capital': 100000.0, 'cycle': AccountRiskState.cycleAt(now), 'start': 100000.0, 'peak': 100000.0},
        equity: 96000,
        capital: 100000,
        flat: true,
        now: now,
      );
      expect(haltedDaily.halted, isTrue);

      final bypassedDaily = AccountRiskState.advance(
        previous: {'capital': 100000.0, 'cycle': AccountRiskState.cycleAt(now), 'start': 100000.0, 'peak': 100000.0},
        equity: 96000,
        capital: 100000,
        flat: true,
        now: now,
        switches: const RiskSwitchConfig(enableDailyLossLock: false),
      );
      expect(bypassedDaily.halted, isFalse);

      final bypassedDrawdown = AccountRiskState.advance(
        previous: {'capital': 100000.0, 'cycle': AccountRiskState.cycleAt(now), 'start': 100000.0, 'peak': 100000.0},
        equity: 90000,
        capital: 100000,
        flat: true,
        now: now,
        switches: const RiskSwitchConfig(
          enableDailyLossLock: false,
          enableDrawdownCircuitBreaker: false,
        ),
      );
      expect(bypassedDrawdown.halted, isFalse);

      final manualReset = AccountRiskState.advance(
        previous: haltedDaily.data,
        equity: 96000,
        capital: 100000,
        flat: true,
        now: now,
        forceClearCooldown: true,
      );
      expect(manualReset.halted, isFalse);

      final pos = PositionItem(
        symbol: '513050',
        name: '中概互联ETF',
        costPrice: 1.50,
        currentPrice: 1.30,
        amount: 10,
        buyTime: _bj('2026-11-10T10:00:00'),
        slotType: '短期T+0高频',
        atr: 0.02,
      );
      final exitWithStopOff = ExitPolicy.evaluate(
        pos,
        now: _bj('2026-11-10T10:30:00'),
        riskSwitches: const RiskSwitchConfig(
          enableHardStopLoss: false,
          enableTrailingTakeProfit: false,
          enableTailWindowFreeze: false,
        ),
      );
      expect(exitWithStopOff.shouldExit, isFalse);
    });
  });

  group('AI copilot fallback & dual-channel live broker router', () {
    test('AiCopilotClient gracefully falls back on timeout or offline error', () async {
      final client = AiCopilotClient.forTesting(
        initialConfig: const AiCopilotConfig(
          enabled: true,
          apiEndpoint: 'https://llm.example.com/v1/chat/completions',
          apiKey: 'test-key',
          modelName: 'gpt-4o-mini',
          timeoutMs: 80,
        ),
        httpClient: MockClient((_) async {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          return http.Response('{}', 200);
        }),
      );

      final advice = await client.evaluateSetup(
        symbol: '600000',
        currentPrice: 10.0,
        proposedAction: 'buy',
        deterministicScore: 0.78,
        stopLossPrice: 9.7,
        takeProfitPrice: 10.8,
      );
      expect(advice.usedRemoteAi, isFalse);
      expect(advice.riskVeto, isFalse);
      expect(client.statusLabel, '本地确定性内核独立运行');
    });

    test('LiveApiBrokerAdapter submits, reconciles, and cancels orders via gateway', () async {
      final hits = <String>[];
      final adapter = LiveApiBrokerAdapter(
        config: const LiveApiBrokerConfig(
          baseUrl: 'https://broker.example.com',
          apiKey: 'demo-key',
          apiSecret: 'demo-secret',
        ),
        client: MockClient((req) async {
          hits.add('${req.method} ${req.url.path}');
          if (req.url.path == '/v1/broker/orders') {
            return http.Response(
              jsonEncode({
                'order_id': 'LIVE-1001',
                'client_order_id': 'ORD_LIVE_1',
                'status': 'filled',
                'executed_price': 10.25,
                'executed_shares': 200,
                'fee': 5.0,
                'message': '实盘网关已成交',
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.path == '/v1/broker/account') {
            return http.Response(
              jsonEncode({
                'initial_capital': 100000.0,
                'available_cash': 97945.0,
                'market_value': 2050.0,
                'total_equity': 99995.0,
                'realized_pnl': 0.0,
                'today_pnl': -5.0,
              }),
              200,
            );
          }
          if (req.url.path == '/v1/broker/positions') {
            return http.Response(jsonEncode({'positions': []}), 200);
          }
          if (req.url.path == '/v1/broker/cancel-all') {
            return http.Response(jsonEncode({'cancelled': 1}), 200);
          }
          return http.Response('{}', 404);
        }),
      );

      final res = await adapter.submitOrder(
        TradeOrder(
          clientOrderId: 'ORD_LIVE_1',
          symbol: '600000',
          name: '浦发银行',
          action: OrderAction.buy,
          price: 10.25,
          shares: 200,
          slotType: '实盘API全自动',
        ),
      );
      expect(res.success, isTrue);
      expect(res.executedShares, 200);

      final rec = await adapter.reconcileWithBroker();
      expect(rec['totalEquity'], 99995.0);

      final cancelAll = await adapter.cancelAllOrders();
      expect(cancelAll['cancelled'], 1);
      expect(hits, contains('POST /v1/broker/orders'));
      expect(hits, contains('POST /v1/broker/cancel-all'));
    });

    test('LocalBrokerController supports unlimited single-order notional and idempotent full-auto submit', () async {
      const channel = MethodChannel('test/local-auto-broker');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'localBrokerState') {
          return {
            'installed': true,
            'monitoring': true,
            'accessibilityConnected': true,
            'autoMode': true,
            'fullAutoReady': true,
            'status': '全自动就绪',
            'bindings': 8,
            'fields': [
              'buy_code',
              'buy_price',
              'buy_quantity',
              'buy_submit',
              'sell_code',
              'sell_price',
              'sell_quantity',
              'sell_submit',
            ],
          };
        }
        return true;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null));

      final now = _bj('2026-11-10T10:30:00');
      final controller = LocalBrokerController(
        channel: channel,
        clock: () => now,
        quoteProvider: (_) async => MarketStockItem(
          code: '600000',
          name: '浦发银行',
          price: 10.0,
          change: 1.0,
          changeAmount: 0.1,
          volume: 100000,
          volRatio: 1.5,
          high: 10.2,
          low: 9.8,
          open: 9.9,
          prevClose: 9.9,
          board: '沪市',
          trend: 'up',
          region: MarketRegion.aShare,
          timestamp: now,
        ),
      );
      await controller.refresh();

      // Unlimited notional: 50,000 shares * 10 = 500,000 RMB accepted when maxNotional is null!
      await controller.prepareDraft(
        symbol: '600000',
        side: 'buy',
        shares: 50000,
        price: 10.0,
      );
      final prepareCall = calls.firstWhere((c) => c.method == 'localBrokerPrepare');
      expect((prepareCall.arguments as Map)['maxNotional'], 'UNLIMITED');

      final localAdapter = LocalAutoBrokerAdapter(controller: controller);
      final router = BrokerRouter.forTesting(
        paperAdapter: localAdapter,
        liveApiAdapter: LiveApiBrokerAdapter(),
        localAutoAdapter: localAdapter,
        initialMode: TradingExecutionMode.fullAutoLocalApp,
      );

      final order = TradeOrder(
        clientOrderId: 'AUTO_IDEMPOTENT_1',
        symbol: '600000',
        name: '浦发银行',
        action: OrderAction.buy,
        price: 10.0,
        shares: 50000,
        slotType: '本机全自动',
      );
      final first = await router.submitOrder(order);
      final second = await router.submitOrder(order);
      expect(first.success, isTrue);
      expect(second.success, isTrue);
      expect(second.message, contains('幂等拦截'));
      expect(
        calls.where((c) => c.method == 'localBrokerAutoSubmit').length,
        1,
      );
    });
  });
}
