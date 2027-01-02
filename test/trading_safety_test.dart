import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/market/exchange_calendar.dart';
import 'package:quant_app/pa_agent.dart';
import 'package:quant_app/sr_detector.dart';
import 'package:quant_app/strategy/institutional_quant_suite.dart';

void main() {
  DateTime bj(String s) => DateTime.parse('${s}+08:00');
  test(
    'US summer, winter and Friday session continue after Beijing midnight',
    () {
      for (final t in [
        '2026-07-07T02:30:00',
        '2026-11-10T04:10:00',
        '2026-11-07T04:10:00',
      ]) {
        final session = MarketTradingStatus.sessionFor(
          MarketRegion.usShare,
          now: bj(t),
        );
        expect(session.open, isTrue);
        expect(session.countdownText, isNot(contains('undefined')));
      }
      expect(
        MarketTradingStatus.sessionFor(
          MarketRegion.usShare,
          now: bj('2026-07-07T04:00:00'),
        ).open,
        isFalse,
      );
      expect(
        MarketTradingStatus.sessionFor(
          MarketRegion.usShare,
          now: bj('2026-11-10T05:00:00'),
        ).open,
        isFalse,
      );
      expect(
        MarketTradingStatus.sessionFor(
          MarketRegion.usShare,
          now: bj('2026-11-09T02:00:00'),
        ).open,
        isFalse,
      );
    },
  );
  test('DST changes at the exact UTC transition', () {
    expect(ExchangeCalendar.isUsDst(DateTime.utc(2026, 3, 8, 6, 59)), isFalse);
    expect(ExchangeCalendar.isUsDst(DateTime.utc(2026, 3, 8, 7)), isTrue);
    expect(ExchangeCalendar.isUsDst(DateTime.utc(2026, 11, 1, 5, 59)), isTrue);
    expect(ExchangeCalendar.isUsDst(DateTime.utc(2026, 11, 1, 6)), isFalse);
  });
  test('US badge shows the next core open in Beijing across DST and holidays', () {
    expect(
      MarketTradingStatus.getUsSessionBadge(
        customUtcNow: bj('2026-11-27T10:27:40'),
      ),
      contains('11-27 22:30 开盘'),
    );
    expect(
      MarketTradingStatus.getUsSessionBadge(
        customUtcNow: bj('2026-11-27T22:30:00'),
      ),
      contains('交易中 · 距收盘 210 分钟'),
    );
    expect(
      MarketTradingStatus.getUsSessionBadge(
        customUtcNow: bj('2026-11-28T02:00:00'),
      ),
      contains('11-30 22:30 开盘'),
    );
    expect(
      MarketTradingStatus.getUsSessionBadge(
        customUtcNow: bj('2027-03-13T05:01:00'),
      ),
      contains('03-15 21:30 开盘'),
    );
  });
  test('HKEX 2027 holiday and half day use exchange-local dates', () {
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.hkShare, now: bj('2027-02-05T11:45:00'),
      ).minutesToClose,
      15,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.hkShare, now: bj('2027-02-05T13:00:00'),
      ).statusName,
      contains('已收盘'),
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.hkShare, now: bj('2027-02-09T10:00:00'),
      ).statusName,
      contains('节假日休市'),
    );
  });
  test('holidays, half days, lunch and unknown calendar fail closed', () {
    for (final t in ['2026-11-27T00:00:00', '2026-11-28T02:00:00']) {
      expect(
        MarketTradingStatus.sessionFor(MarketRegion.usShare, now: bj(t)).open,
        isFalse,
      );
    }
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.usShare,
        now: bj('2026-11-28T01:45:00'),
      ).minutesToClose,
      15,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.hkShare,
        now: bj('2026-12-24T11:45:00'),
      ).minutesToClose,
      15,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.hkShare,
        now: bj('2026-12-24T13:30:00'),
      ).open,
      isFalse,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: bj('2026-02-23T10:00:00'),
      ).open,
      isFalse,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: bj('2026-11-09T11:45:00'),
      ).open,
      isFalse,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: bj('2027-01-04T10:00:00'),
      ).open,
      isTrue,
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: bj('2027-01-02T13:47:00'),
      ).statusName,
      'A股周末休市',
    );
    expect(
      MarketTradingStatus.sessionFor(
        MarketRegion.aShare,
        now: bj('2028-01-04T10:00:00'),
      ).open,
      isFalse,
    );
  });
  test('new entries stop twenty minutes before each market closes', () {
    expect(
      IntradayPolicy.entryBlock('AAPL', now: bj('2026-11-10T02:00:00')),
      isNull,
    );
    expect(
      IntradayPolicy.entryBlock('AAPL', now: bj('2026-11-10T04:15:00')),
      isNull,
    );
    expect(
      IntradayPolicy.entryBlock('AAPL', now: bj('2026-11-10T04:40:00')),
      isNotNull,
    );
    expect(
      IntradayPolicy.entryBlock('AAPL', now: bj('2026-11-10T04:39:00')),
      isNull,
    );
    expect(
      IntradayPolicy.entryBlock('00700', now: bj('2026-11-09T15:40:00')),
      contains('收盘前'),
    );
    expect(
      IntradayPolicy.entryBlock('600000', now: bj('2026-11-09T14:40:00')),
      contains('收盘前'),
    );
    expect(
      IntradayPolicy.entryBlock('600000', now: bj('2026-11-09T10:00:00')),
      isNull,
    );
  });
  test('breaker rejects losses, drawdown and invalid data', () {
    const breaker = CircuitBreaker(
      maxDailyLossRatio: .03,
      maxDrawdownRatio: .08,
    );
    expect(
      breaker
          .evaluate(
            currentEquity: 9699,
            initialEquityToday: 10000,
            realizedDailyPnL: -301,
            peakEquity: 10000,
          )
          .halted,
      isTrue,
    );
    expect(
      breaker
          .evaluate(
            currentEquity: 10000,
            initialEquityToday: 10000,
            realizedDailyPnL: 0,
            peakEquity: 12000,
          )
          .halted,
      isTrue,
    );
    expect(
      breaker
          .evaluate(
            currentEquity: double.nan,
            initialEquityToday: 10000,
            realizedDailyPnL: 0,
            peakEquity: 10000,
          )
          .halted,
      isTrue,
    );
    expect(
      breaker
          .evaluate(
            currentEquity: 10010,
            initialEquityToday: 10000,
            realizedDailyPnL: 10,
            peakEquity: 10020,
          )
          .halted,
      isFalse,
    );
  });
  test('minimum cost-adjusted payoff rejects churn', () {
    expect(
      IntradayPolicy.sufficientEdge(
        symbol: 'AAPL',
        price: 10,
        shares: 100,
        stopDistance: .2,
        targetDistance: .05,
      ),
      isFalse,
    );
    expect(
      IntradayPolicy.sufficientEdge(
        symbol: 'AAPL',
        price: 10,
        shares: 100,
        stopDistance: .2,
        targetDistance: 1,
      ),
      isTrue,
    );
    expect(
      IntradayPolicy.sufficientEdge(
        symbol: 'AAPL',
        price: double.nan,
        shares: 100,
        stopDistance: .2,
        targetDistance: 1,
      ),
      isFalse,
    );
  });
  test('domestic ETF prefixes cannot bypass T+1', () {
    for (final symbol in ['159915', '159919', '159869', '159516', '600000']) {
      expect(MarketRules.isTPlusZero(symbol), isFalse);
    }
    const availability = PositionAvailabilityCalculator();
    expect(
      availability
          .calculate(
            totalShares: 100,
            reservedShares: 0,
            sameDayBuyNotYetSettled: true,
            marketRequiresTPlusOne: true,
          )
          .availableShares,
      0,
    );
    expect(
      availability
          .calculate(
            totalShares: 300,
            reservedShares: 100,
            sameDayBuyNotYetSettled: false,
            marketRequiresTPlusOne: true,
          )
          .availableShares,
      200,
    );
  });
  test('DSR, PBO, FinRL turbulence and blacklist policies are unrigged', () {
    final tearSheet = InstitutionalQuantSuite.instance
        .computeQuantStatsTearSheet([
          0.032,
          -0.011,
          0.045,
          0.028,
          -0.009,
          0.051,
          0.039,
          -0.012,
          0.062,
          0.041,
        ]);
    expect(tearSheet.deflatedSharpeRatio, inInclusiveRange(0.0, 1.0));
    expect(
      tearSheet.pboOverfitProbability,
      closeTo((1.0 - tearSheet.deflatedSharpeRatio).clamp(0.05, 0.95), 1e-6),
    );

    final shockStocks = List.generate(
      6,
      (i) => MarketStockItem(
        code: '60000$i',
        name: 'Stock$i',
        price: i.isEven ? 92.0 : 108.0,
        change: i.isEven ? -8.0 : 8.0,
        changeAmount: i.isEven ? -8.0 : 8.0,
        volume: 50000.0,
        volRatio: 2.5,
        high: 112.0,
        low: 90.0,
        open: 100.0,
        prevClose: 100.0,
        board: '主板',
        trend: '震荡',
      ),
    );
    final shockTurb = InstitutionalQuantSuite.instance.evaluateFinRlTurbulence(
      shockStocks,
    );
    expect(shockTurb['turbulenceIndex'] as double, greaterThan(50.0));
    expect(shockTurb['exposureMultiplier'] as double, lessThan(1.0));

    const policy = AdaptiveEvolutionPolicy(
      generation: 2,
      blacklistedSymbols: ['BAD1'],
      quarantinedSymbols: ['WARN1'],
    );
    expect(policy.isSymbolBlacklisted('BAD1'), isTrue);
    expect(policy.isSymbolBlacklisted('GOOD1'), isFalse);
    expect(policy.isSymbolQuarantined('WARN1'), isTrue);
    expect(policy.isSymbolQuarantined('GOOD1'), isFalse);
  });
  test(
    'PriceActionAgent rejects bearish downtrend and composite paradigm works',
    () {
      final downtrendCandles = List.generate(
        40,
        (i) => MarketCandle(
          symbol: 'AAPL',
          market: MarketRegion.usShare,
          timestamp: DateTime.utc(
            2026,
            11,
            9,
            14,
            30,
          ).add(Duration(minutes: i * 5)),
          open: 120.0 - i * 0.6,
          high: 120.2 - i * 0.6,
          low: 119.2 - i * 0.6,
          close: 119.3 - i * 0.6,
          volume: 15000.0 + i * 300.0,
        ),
      );
      final edge = ClassicQuantParadigmEngine.evaluateCompositeParadigmEdge(
        downtrendCandles,
      );
      expect(edge.tsmomSignal, lessThan(0));

      final pa = PriceActionAgent(
        srDetector: const SupportResistanceDetector(),
      );
      final signal = pa.evaluateSetup(
        symbol: 'AAPL',
        candles: downtrendCandles,
        baseEquity: 100000.0,
      );
      expect(signal.signalAction, isNot(equals(SignalAction.buy)));
      expect(signal.isVetoedByRisk, isTrue);

      final pos = PositionItem(
        symbol: 'AAPL',
        name: 'Apple',
        costPrice: 100.0,
        currentPrice: 102.0,
        amount: 6,
        buyTime: DateTime.utc(2026, 11, 9, 14, 30),
        slotType: '波段',
      );
      final partialHands = AutonomousQuantTradingOrchestrator.instance
          .recommendExitHands(pos: pos, exitReason: '追踪止盈保护回撤锁利');
      expect(partialHands, 3);
      final stopHands = AutonomousQuantTradingOrchestrator.instance
          .recommendExitHands(pos: pos, exitReason: '触发硬止损保护位');
      expect(stopHands, 6);
    },
  );
}
