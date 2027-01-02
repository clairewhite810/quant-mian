import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/market/completed_daily_bars.dart';
import 'package:quant_app/market/exchange_calendar.dart';
import 'package:quant_app/strategy/candidate_rotation.dart';
import 'package:quant_app/strategy/trade_evidence.dart';

void main() {
  final now = DateTime.utc(2026, 11, 16, 2);
  MarketStockItem quote({double price = 4, String code = '600000'}) =>
      MarketStockItem(
        code: code,
        name: 'test',
        price: price,
        change: 1,
        changeAmount: .04,
        volume: 100000,
        volRatio: 1.5,
        high: 4.1,
        low: 3.9,
        open: 3.96,
        prevClose: 3.96,
        board: 'test',
        trend: '',
        region: MarketRegion.aShare,
        timestamp: now,
      );
  final tradingDates = <DateTime>[];
  for (var i = 1; tradingDates.length < 24; i++) {
    final day = DateTime.utc(2026, 11, 16 - i, 7);
    if (ExchangeCalendar.isTradingDate(MarketRegion.aShare, day)) {
      tradingDates.add(day);
    }
  }
  List<MarketCandle> bars({bool daily = false}) => List.generate(24, (i) {
    final end = daily
        ? tradingDates[23 - i]
        : now.subtract(Duration(minutes: (23 - i) * 5 + 1));
    final price = 4 - (23 - i) * .001;
    return MarketCandle(
      symbol: '600000',
      market: MarketRegion.aShare,
      openTime: end.subtract(
        daily ? const Duration(hours: 5) : const Duration(minutes: 5),
      ),
      closeTime: end,
      open: price - .01,
      high: price + .02,
      low: price - .06,
      close: price,
      volume: 100000,
    );
  });
  EntryPlan plan({
    double occupied = 0,
    int count = 0,
    bool withDaily = true,
    double? openRisk,
    List<MarketCandle>? daily,
    bool useNextSessionTarget = false,
  }) => EntryPlanner.evaluate(
    quote: quote(),
    candles: bars(),
    dailyCandles: withDaily ? daily ?? bars(daily: true) : [],
    equity: 10000,
    cash: 10000,
    marketValue: occupied,
    exposureLimit: 1,
    t1Exposure: occupied,
    t1Positions: count,
    remainingOpenRisk: openRisk,
    useNextSessionTarget: useNextSessionTarget,
    now: now,
  );
  test('small T+1 requires real daily confirmation and aggregate room', () {
    final p = plan();
    expect(p.accepted, isTrue, reason: p.rejection);
    expect(p.shares * 4, lessThanOrEqualTo(1500));
    expect(p.netRisk, lessThanOrEqualTo(50));
    expect(plan(withDaily: false).rejection, contains('日线'));
    expect(plan(occupied: 1500, count: 2).accepted, isTrue);
    expect(plan(occupied: 3500).accepted, isFalse);
    expect(plan(count: 4).accepted, isFalse);
    expect(
      plan(occupied: 3100).accepted,
      isFalse,
      reason: 'one lot plus fees exceeds remaining 400',
    );
  });
  test('T+1 uses completed daily range for its target within the original risk budget', () {
    final daily = bars(daily: true).map((bar) => MarketCandle(
      symbol: bar.symbol, market: bar.market,
      openTime: bar.openTime, closeTime: bar.closeTime,
      open: bar.open, high: bar.high, low: bar.low - .3,
      close: bar.close, volume: bar.volume,
    )).toList();
    final intraday = plan(daily: daily);
    final nextSession = plan(daily: daily, useNextSessionTarget: true);
    expect(nextSession.accepted, isTrue, reason: nextSession.rejection);
    expect(nextSession.netReward, greaterThan(intraday.netReward));
    expect(nextSession.netRisk, intraday.netRisk);
    expect(nextSession.maxEntryPrice, intraday.maxEntryPrice);
    expect(plan(withDaily: false, useNextSessionTarget: true).rejection, contains('日线'));
  });
  test('T+1 may open before a weekend or holiday with verified next session', () {
    expect(IntradayPolicy.entryBlock('600000', now: now), isNull);
    expect(
      IntradayPolicy.entryBlock('600000', now: DateTime.utc(2026, 11, 13, 2)),
      isNull,
    );
    expect(
      IntradayPolicy.entryBlock('600000', now: DateTime.utc(2026, 9, 30, 2)),
      isNull,
    );
    expect(
      ExchangeCalendar.nextTradingDate(MarketRegion.aShare, DateTime.utc(2026, 9, 30)),
      DateTime.utc(2026, 10, 8),
    );
    expect(
      IntradayPolicy.entryBlock('600000', now: DateTime.utc(2026, 12, 31, 2)),
      isNull,
    );
    expect(
      ExchangeCalendar.nextTradingDate(MarketRegion.aShare, DateTime.utc(2026, 12, 31)),
      DateTime.utc(2027, 1, 4),
    );
    expect(
      IntradayPolicy.entryBlock('600000', now: DateTime.utc(2027, 12, 31, 2)),
      contains('日历未核验'),
    );
    expect(
      IntradayPolicy.entryBlock(
        '600000',
        now: DateTime.utc(2026, 11, 16, 6, 40),
      ),
      contains('收盘前'),
    );
  });
  test('Monday T+1 uses Friday close and rejects older or intraday bars', () {
    final daily = bars(daily: true);
    final close = CompletedDailyBars.forAShare(
      [...daily, ...bars(), daily.last],
      '600000',
      now,
    );
    expect(close.length, 24);
    expect(CompletedDailyBars.coversPreviousSession(close, now), isTrue);
    expect(
      CompletedDailyBars.coversPreviousSession(close.sublist(0, 23), now),
      isFalse,
    );
  });
  test('T+1 gets a check even if the ranked T+0 pool consumes the cycle', () {
    final ranked = [
      ...List.generate(100, (_) => quote(code: '159941')),
      quote(),
      quote(code: '600001'),
    ];
    final rotation = CandidateRotation();
    expect(rotation.schedule(ranked).first.code, '600000');
    expect(rotation.schedule(ranked).take(2).map((s) => s.code), [
      '600001',
      '159941',
    ]);
  });
  test('both groups are checked while both have candidates', () {
    final ranked = [
      ...List.generate(18, (_) => quote(code: '159941')),
      ...List.generate(18, (_) => quote()),
    ];
    final checked = CandidateRotation().schedule(ranked).take(24).toList();
    expect(checked.where((stock) => !stock.isT0), hasLength(12));
    expect(checked.where((stock) => stock.isT0), hasLength(12));
  });
  test('a fast second T+0 result leaves room for a pending T+1 check', () {
    expect(CandidateRotation.deferSecondT0(
      opened: 1, openedT1: 0, checkedT1: 0, eligibleT1: 2,
    ), isTrue);
    expect(CandidateRotation.deferSecondT0(
      opened: 1, openedT1: 0, checkedT1: 2, eligibleT1: 2,
    ), isFalse);
    expect(CandidateRotation.deferSecondT0(
      opened: 1, openedT1: 1, checkedT1: 1, eligibleT1: 2,
    ), isFalse);
  });
  test(
    'an exhausted portfolio stop budget blocks otherwise eligible entry',
    () {
      expect(plan(openRisk: 0).rejection, '组合止损风险额度用尽');
      expect(plan(openRisk: .1).rejection, '组合止损风险额度不足最小交易单位');
    },
  );
  PositionItem pos({
    String symbol = '600000',
    double price = 10,
    double high = 10,
  }) => PositionItem(
    symbol: symbol,
    name: 'test',
    costPrice: 10,
    currentPrice: price,
    amount: 1,
    buyTime: now,
    slotType: 'test',
    atr: .1,
    highestPriceSinceBuy: high,
  );
  test('same-day lock and next-trading-day exit remain enforced', () {
    expect(pos().availableSharesAt(now), 0);
    expect(pos().availableSharesAt(now.add(const Duration(days: 1))), 100);
    expect(pos().availableSharesAt(DateTime.utc(2026, 11, 21, 2)), 0);
    expect(ExitPolicy.evaluate(pos(price: 8), now: now).shouldExit, isFalse);
    expect(
      ExitPolicy.evaluate(
        pos(price: 8),
        now: now.add(const Duration(days: 1)),
      ).shouldExit,
      isTrue,
    );
  });
  test('profit ratchet cannot disappear after a gap below breakeven', () {
    final t = now.add(const Duration(days: 1));
    final protected = pos(price: 10.05, high: 10.5);
    expect(ExitPolicy.floor(protected), greaterThan(10));
    expect(ExitPolicy.evaluate(protected, now: t).shouldExit, isTrue);
    expect(
      ExitPolicy.evaluate(pos(price: 9.95, high: 10.5), now: t).shouldExit,
      isTrue,
    );
    expect(
      ExitPolicy.evaluate(pos(price: 10.04, high: 10.08), now: t).shouldExit,
      isFalse,
    );
  });
  test(
    'no new close does not create new learning evidence; zero is not win',
    () {
      final close = {
        'id': 1,
        'symbol': '600000',
        'action': '平仓成交',
        'realized_pnl': 0.0,
      };
      expect(
        TradeEvidence.fingerprint([close]),
        TradeEvidence.fingerprint([
          {'symbol': 'OTHER', 'action': '买入成交'},
          close,
        ]),
      );
      expect(
        TradeEvidence.fingerprint([close]),
        isNot(
          TradeEvidence.fingerprint([
            {...close, 'realized_pnl': -1.0},
          ]),
        ),
      );
      final policy = AdaptiveEvolutionPolicy.evolveFromRealTrades(
        currentGeneration: 1,
        tradeRecords: [close],
        reflections: [],
      );
      expect(policy.totalClosedTrades, 1);
      expect(policy.winTrades, 0);
      expect(policy.winRate, 0);
    },
  );
}
