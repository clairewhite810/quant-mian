import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/intraday_policy.dart';

void main() {
  test('successive valid opportunities deploy over 95 percent with no next-session reserve', () {
    final now = DateTime.utc(2026, 11, 13, 2);
    var cash = 10000.0;
    var marketValue = 0.0;
    var count = 0;
    for (var i = 0; i < IntradayPolicy.maxPositions; i++) {
      final symbol = '513${100 + i}';
      final quote = MarketStockItem(
        code: symbol,
        name: 'ETF',
        price: 2,
        change: 2,
        changeAmount: .04,
        volume: 100000,
        volRatio: 1,
        high: 2.1,
        low: 1.9,
        open: 1.98,
        prevClose: 1.96,
        board: 'ETF基金',
        trend: '',
        region: MarketRegion.aShare,
        timestamp: now,
      );
      final bars = List.generate(24, (n) {
        final close = now.subtract(Duration(minutes: 1 + (23 - n) * 5));
        return MarketCandle(
          symbol: symbol,
          market: MarketRegion.aShare,
          openTime: close.subtract(const Duration(minutes: 5)),
          closeTime: close,
          open: 1.998,
          high: 2.012,
          low: 1.992,
          close: 2,
          volume: 100000,
        );
      });
      final plan = EntryPlanner.evaluate(
        quote: quote,
        candles: bars,
        equity: 10000,
        cash: cash,
        marketValue: marketValue,
        exposureLimit: 1,
        now: now,
      );
      if (!plan.accepted) break;
      final execution = 2 * (1 + IntradayPolicy.slippageRate);
      final debit =
          plan.shares * execution +
          const SimulationFeeModel()
              .calculate(
                action: OrderAction.buy,
                referencePrice: execution,
                shares: plan.shares,
                symbol: symbol,
              )
              .explicitFee;
      expect(debit, lessThanOrEqualTo(cash));
      expect(debit, lessThanOrEqualTo(2000));
      cash -= debit;
      marketValue += plan.shares * 2;
      count++;
    }
    expect(count, greaterThan(4));
    expect(marketValue, greaterThanOrEqualTo(9500));
    expect(cash, lessThan(500));
  });
}
