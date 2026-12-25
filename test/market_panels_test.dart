import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/widgets/market_panels.dart';

void main() {
  testWidgets('missing order book shows unavailable levels', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SizedBox(width: 105, height: 350, child: QuoteDepthPanel(
        quote: null, decimals: 3, quoteStatus: '暂无盘口',
      ))),
    ));
    expect(find.text('—'), findsNWidgets(20));
    expect(find.textContaining('实时'), findsNothing);
  });
  testWidgets('stock identity shows the trading rule at narrow width and large text',
      (tester) async {
    MarketStockItem stock(String symbol) => MarketStockItem(
      code: symbol, name: '行情标的', price: 5, change: 1, changeAmount: .05,
      volume: 1000, volRatio: 1, high: 5, low: 4, open: 4.9,
      prevClose: 4.95, board: '沪市', trend: '', region: MarketRegion.aShare,
    );
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(2)),
        child: Scaffold(body: Center(child: SizedBox(width: 85, child: Column(
          children: [
            StockQuoteIdentity(stock: stock('513100'), exchange: '沪市'),
            StockQuoteIdentity(stock: stock('600000'), exchange: '沪市'),
          ],
        )))),
      ),
    ));
    expect(find.text('T+0').hitTestable(), findsOneWidget);
    expect(find.text('T+1').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('horizontal filters reach fund and bond entries', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: MarketIndexStrip(indices: [
      for (final category in ['A股', '港股', '美股', '红利', '债券', '基金'])
        {'name': '$category指数', 'category': category, 'status': '暂无有效报价'},
    ]))));
    await tester.fling(
        find.byType(SingleChildScrollView).first, const Offset(-600, 0), 1500);
    await tester.pumpAndSettle();
    for (final category in ['债券', '基金']) {
      await tester.tap(find.text(category));
      await tester.pumpAndSettle();
      expect(find.text('$category指数').hitTestable(), findsOneWidget);
      expect(find.text('美股指数'), findsNothing);
      expect(find.text('暂无有效报价'), findsOneWidget);
    }
  });

  for (final width in [320.0, 360.0, 412.0, 600.0, 1200.0]) {
    for (final scale in [1.0, 1.5, 2.0]) {
      testWidgets('screenshot panels reflow at $width px, text scale $scale', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(Size(width, 2000));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        var fullScreenOpened = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(splashFactory: NoSplash.splashFactory),
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(width, 2000),
                textScaler: TextScaler.linear(scale),
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Column(
                      children: [
                        const MarketIndexStrip(
                          indices: [
                            {
                              'name': '上证指数',
                              'price': 3668.10,
                              'change': .2,
                              'changeAmount': 7.31,
                            },
                            {
                              'name': '深证成指',
                              'price': 11261.54,
                              'change': 1.04,
                              'changeAmount': 116.05,
                            },
                            {
                              'name': '创业板指',
                              'price': 2499.13,
                              'change': 1.65,
                              'changeAmount': 40.57,
                            },
                            {
                              'name': '科创50',
                              'price': 1272.08,
                              'change': 1.2,
                              'changeAmount': 15.12,
                            },
                          ],
                        ),
                        const MarketBreadthPanel(
                          up: 12847,
                          flat: 10982,
                          down: 5321,
                          limitUp: 793,
                          limitDown: 163,
                          temperature: 56,
                        ),
                        QuoteSummaryHeader(
                          name: '路维光电长名称显示测试',
                          symbol: '688401',
                          price: 49.52,
                          changeAmount: 2.35,
                          changePct: 4.98,
                          previousClose: 47.17,
                          hint: '十字光标: 开:12345.67 高:12346.78 低:12344.00 收:12345.99',
                          onFullScreen: () => fullScreenOpened = true,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('涨跌停 793 : 163'), findsOneWidget);
        expect(find.text('量化模拟研究系统 1.0.0'), findsNothing);
        await tester.ensureVisible(find.text('全屏K线'));
        await tester.tap(find.text('全屏K线'));
        expect(fullScreenOpened, isTrue);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
