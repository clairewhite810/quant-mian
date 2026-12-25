import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/strategy/breakout_retest.dart';

void main() {
  final now = DateTime.utc(2026, 11, 13, 2);
  MarketStockItem quote(
          {String code = '513100',
          double change = 6,
          DateTime? timestamp,
          MarketRegion region = MarketRegion.aShare}) =>
      MarketStockItem(
          code: code,
          name: code,
          price: 2,
          change: change,
          changeAmount: .02,
          volume: 10000,
          volRatio: 1.2,
          high: 2.1,
          low: 1.9,
          open: 2,
          prevClose: 2,
          board: '场内基金',
          trend: '',
          region: region,
          timestamp: timestamp ?? now);
  List<MarketCandle> example(
          {bool failed = false, bool complete = true, int gap = 0}) =>
      List.generate(22, (i) {
        final end =
            now.subtract(Duration(minutes: (21 - i) * 5 + (i < 21 ? gap : 0)));
        return MarketCandle(
            symbol: '513100',
            closeTime: end,
            openTime: end.subtract(const Duration(minutes: 5)),
            open: i == 21 ? (failed ? 2.02 : 2.01) : 2,
            high: i >= 20 ? 2.04 : 2.01,
            low: 1.995,
            close: i == 20
                ? 2.03
                : i == 21 && !failed
                    ? 2.02
                    : 2,
            volume: i == 20 ? 200 : 100,
            isComplete: i < 21 || complete);
      });
  test('retest needs adjacent completed candles and never uses a future close',
      () {
    expect(BreakoutRetest.evaluate(example(), now), RetestOutcome.held);
    expect(BreakoutRetest.evaluate(example(failed: true), now),
        RetestOutcome.failed);
    expect(BreakoutRetest.evaluate(example(complete: false), now),
        RetestOutcome.none);
    expect(BreakoutRetest.evaluate(example(gap: 5), now), RetestOutcome.none);
    expect(
        BreakoutRetest.evaluate(
            example(), now.subtract(const Duration(seconds: 1))),
        RetestOutcome.none);
  });
  test('a failed retest reaches the simulation entry gate', () {
    EntryPlan plan(bool enabled) => EntryPlanner.evaluate(
        quote: quote(change: .1),
        candles: example(failed: true),
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1,
        useBreakoutRetest: enabled,
        now: now);
    expect(plan(true).rejection, contains('回落区间'));
    expect(plan(false).rejection, isNot(contains('回落区间')));
  });
  test('cockpit counts fresh open-market quotes and ranks the group leader',
      () {
    final report =
        HenryQuantAnalysisSuite.instance.scanMarketInsightsAndAuctionAnomalies([
      quote(),
      quote(code: '513101', change: -7),
      quote(
          code: '513102', timestamp: now.subtract(const Duration(minutes: 2))),
      quote(code: 'PDD', region: MarketRegion.usShare),
    ], [], now: now);
    expect(report.auctionAnomalies.map((s) => s['code']), ['513101', '513100']);
    expect(report.sectorRotationRank.single['count'], '2');
    expect(report.sectorRotationRank.single['avgChange'], '-0.50%');
    expect(report.sectorRotationRank.single['leader'], contains('513100'));
    expect(report.intradaySessionStatsText, contains('有效行情 2 只'));
    final empty = HenryQuantAnalysisSuite.instance
        .scanMarketInsightsAndAuctionAnomalies([], [], now: now);
    expect(empty.auctionAnomalies, isEmpty);
    expect(empty.sectorRotationRank, isEmpty);
    expect(empty.limitUpLadderSummary, contains('0 只'));
  });
}
