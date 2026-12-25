import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/strategy/candle_analysis.dart';
import 'package:quant_app/runtime/request_cache.dart';
import 'package:quant_app/widgets/lazy_feed.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:quant_app/strategy/universe_screen.dart';

void main() {
  test('worker screening excludes closed markets and unaffordable minimum lots',
      () async {
    final clock = DateTime.utc(2026, 11, 17, 2);
    MarketStockItem quote(String symbol, double price) => MarketStockItem(
        code: symbol,
        name: '测试',
        price: price,
        change: 1,
        changeAmount: .1,
        volume: 10000,
        volRatio: 1,
        high: price * 1.01,
        low: price * .99,
        open: price,
        prevClose: price,
        board: '',
        trend: '',
        region: MarketRules.resolveRegion(symbol),
        timestamp: clock);
    final result = await compute(
        screenUniverse,
        UniverseScreenInput(
            [quote('513100', 2), quote('AAPL', 10), quote('600000', 100)],
            clock,
            10000,
            10000));
    expect(result.stocks.map((s) => s.code), ['513100']);
    expect(result.rejected['所属市场休市'], 1);
    expect(result.rejected['单票资金不足最小交易单位'], 1);
    final smallCash = screenUniverse(
      UniverseScreenInput([quote('513100', 2)], clock, 204, 10000),
    );
    expect(smallCash.stocks.single.code, '513100');
  });
  test('concurrent history reads coalesce, expire, and failed requests recover',
      () async {
    var now = DateTime.utc(2026, 11, 17, 2);
    var calls = 0;
    final cache =
        RequestCache<int>(ttl: const Duration(seconds: 30), clock: () => now);
    final pending = Completer<int>();
    final first = cache.read('a', () {
      calls++;
      return pending.future;
    });
    final second = cache.read('a', () {
      calls++;
      return Future.value(8);
    });
    pending.complete(7);
    expect(await first, 7);
    expect(await second, 7);
    expect(calls, 1);
    expect(await cache.read('a', () async => 9), 7);
    now = now.add(const Duration(seconds: 31));
    expect(await cache.read('a', () async => 9), 9);
    await expectLater(
        cache.read('bad', () async => throw StateError('offline')),
        throwsStateError);
    expect(await cache.read('bad', () async => 5), 5);
  });
  final time = DateTime.utc(2026, 11, 17, 2);
  test('five-minute history fallback ignores future and duplicate bars', () {
    MarketCandle candle(int index) => MarketCandle(
          symbol: '600000',
          openTime: time.add(Duration(minutes: index * 5)),
          closeTime: time.add(Duration(minutes: (index + 1) * 5)),
          open: 10,
          high: 11,
          low: 9,
          close: 10,
          volume: 100,
        );
    final history = List.generate(19, candle);
    final asOf = time.add(const Duration(minutes: 98));
    expect(hasRecentFiveMinuteBars([...history, history.last, candle(19)], asOf),
        isFalse);
    expect(hasRecentFiveMinuteBars([...history, candle(19)], candle(19).closeTime),
        isTrue);
    expect(hasRecentFiveMinuteBars([...history, candle(19)],
        candle(19).closeTime.add(const Duration(minutes: 16))), isFalse);
  });
  List<MarketCandle> bars(int count) => List.generate(
      count,
      (i) => MarketCandle(
          symbol: '513100',
          market: MarketRegion.aShare,
          openTime: time.add(Duration(minutes: i)),
          closeTime: time.add(Duration(minutes: i + 1)),
          open: 2 + i * .001,
          high: 2.01 + i * .001,
          low: 1.99 + i * .001,
          close: 2.002 + i * .001,
          volume: 100 + i.toDouble()));
  test(
      'five-minute aggregation uses five real contiguous minutes, missing minute rejected',
      () {
    final data = bars(25), now = time.add(const Duration(minutes: 26));
    final result = aggregateFiveMinutes(data, now);
    expect(result.length, 5);
    expect(result.first.volume, 510);
    expect(result.first.open, data.first.open);
    expect(result.first.close, data[4].close);
    expect(aggregateFiveMinutes([...data]..removeAt(2), now).length, 4);
    expect(aggregateFiveMinutes(data, time.add(const Duration(minutes: 3))),
        isEmpty);
    expect(aggregateFiveMinutes([...data, data.first], now).length, 5);
  });
  test(
      'analysis excludes unfinished and future evidence; flat prices give neutral RSI',
      () {
    expect(
        CandleAnalysis.evaluate(bars(24),
            now: time.add(const Duration(minutes: 10))),
        isNull);
    final a = CandleAnalysis.evaluate(bars(24),
        now: time.add(const Duration(minutes: 25)))!;
    expect(a.trend, '上升');
    expect(a.rsi, 100);
    expect(a.efficiency, closeTo(1, 1e-6));
    final flat = bars(24)
        .map((c) => MarketCandle(
            symbol: c.symbol,
            market: c.market,
            openTime: c.openTime,
            closeTime: c.closeTime,
            open: 2,
            high: 2,
            low: 2,
            close: 2,
            volume: 0))
        .toList();
    expect(
        CandleAnalysis.evaluate(flat,
                now: time.add(const Duration(minutes: 25)))!
            .rsi,
        50);
  });
  testWidgets(
      'large lists build visible rows only while preserving scroll position',
      (tester) async {
    var built = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: LazyFeed(
                children: List.generate(
                    1000,
                    (i) => DeferredRow(builder: (_) {
                          built++;
                          return SizedBox(height: 80, child: Text('row $i'));
                        }))))));
    expect(built, lessThan(40));
    await tester.fling(find.byType(ListView), const Offset(0, -1200), 1000);
    await tester.pumpAndSettle();
    expect(find.text('row 0'), findsNothing);
    expect(built, lessThan(150));
  });
}
