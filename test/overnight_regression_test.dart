import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/market_data_service.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/risk/intraday_policy.dart';

void main() {
  test('profitable strategy below observation win-rate target does not strand cash', () {
    final report = SimulationReadinessReport(
      closedTradeCount: 20,
      winRate: 70,
      profitFactor: 2,
      maxDrawdownPct: 1,
      totalReturnPct: 3,
      expectancyPerTrade: 15,
      readinessScore: 80,
      isReadyForLive: false,
      verdict: '',
    );
    expect(IntradayPolicy.performanceRiskMultiplier(report), 1);
  });
  test('screenshot 01:44 is tradable and summer Friday remains open on Beijing Saturday', () {
    for (final dates in [
      [
        DateTime.utc(2026, 11, 12, 17, 44),
        DateTime.utc(2026, 11, 12, 20, 40),
        DateTime.utc(2026, 11, 12, 21),
      ],
      [
        DateTime.utc(2026, 6, 12, 17, 44),
        DateTime.utc(2026, 6, 12, 19, 40),
        DateTime.utc(2026, 6, 12, 20),
      ],
    ]) {
      expect(IntradayPolicy.entryBlock('STRR', now: dates[0]), isNull);
      expect(IntradayPolicy.entryBlock('STRR', now: dates[1]), contains('收盘前'));
      expect(
        MarketTradingStatus.isRegionTradableNow(
          MarketRegion.usShare,
          customUtcNow: dates[2],
        ),
        isFalse,
      );
    }
  });
  test('12 closes with 33 percent wins triggers reduced entry risk', () {
    final report = SimulationReadinessReport(
      closedTradeCount: 12,
      winRate: 100 / 3,
      profitFactor: .16,
      maxDrawdownPct: 2.01,
      totalReturnPct: -2.01,
      expectancyPerTrade: -16.78,
      readinessScore: 0,
      isReadyForLive: false,
      verdict: '',
    );
    expect(IntradayPolicy.performanceRiskMultiplier(report), .25);
  });
  test(
    'US winter session remains open at 01:06 and holds through 04:40',
    () {
      final oneAm = DateTime.utc(2026, 11, 11, 17, 6);
      final tail = DateTime.utc(2026, 11, 11, 20, 40);
      expect(
        MarketTradingStatus.isRegionTradableNow(
          MarketRegion.usShare,
          customUtcNow: oneAm,
        ),
        isTrue,
      );
      final holding = PositionItem(
        symbol: 'STRR', name: 'test', costPrice: 10, currentPrice: 10,
        amount: 1, buyTime: oneAm, slotType: 'test', atr: .1,
      );
      expect(ExitPolicy.evaluate(holding, now: tail).shouldExit, isFalse);
      expect(IntradayPolicy.entryBlock('STRR', now: tail), isNotNull);
      expect(
        ExitPolicy.evaluate(holding, now: DateTime.utc(2026, 11, 11, 21)).shouldExit,
        isFalse,
      );
    },
  );

  test(
    'a quote cannot manufacture or rewrite completed historical candles',
    () {
      final time = DateTime.utc(2026, 11, 12, 2);
      final bar = MarketCandle(
        symbol: '513100',
        market: MarketRegion.aShare,
        openTime: time.subtract(const Duration(minutes: 5)),
        closeTime: time,
        open: 2,
        high: 2.1,
        low: 1.9,
        close: 2,
        volume: 100,
      );
      final quote = MarketStockItem(
        code: '513100',
        name: 'ETF',
        price: 3,
        change: 50,
        changeAmount: 1,
        volume: 900000,
        volRatio: 1,
        high: 3,
        low: 2,
        open: 2,
        prevClose: 2,
        board: 'ETF基金',
        trend: '',
        timestamp: time.add(const Duration(minutes: 20)),
      );
      final result = MarketDataService.instance.mergeRealtimeQuoteIntoCandles([
        bar,
      ], quote);
      expect(result, [same(bar)]);
      expect(result.single.close, 2);
      expect(result.single.volume, 100);
    },
  );
}
