import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/widgets/scrollable_navigation.dart';
import 'package:quant_app/widgets/market_panels.dart';
import 'package:quant_app/market_data_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  testWidgets(
      'all navigation labels remain full and last tab is reachable at 320px',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    int selected = 0;
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
                bottomNavigationBar: ScrollableNavigation(
                    selected: 0,
                    onSelected: (i) => selected = i,
                    sections: const [
                  NavigationSection(Icons.home, '选股大厅'),
                  NavigationSection(Icons.search, '操盘战策'),
                  NavigationSection(Icons.wallet, '持仓监控'),
                  NavigationSection(Icons.calendar_month, '盈亏日历'),
                  NavigationSection(Icons.bolt, 'K线分析'),
                  NavigationSection(Icons.auto_awesome, '智能驾驶舱'),
                  NavigationSection(Icons.person, '账户')
                ])))));
    await tester.pumpAndSettle();
    await tester.fling(
        find.byType(SingleChildScrollView), const Offset(-1800, 0), 2000);
    await tester.pumpAndSettle();
    await tester.tap(find.text('账户'));
    expect(selected, 6);
    final label = tester.widget<Text>(find.text('智能驾驶舱'));
    expect(label.overflow, isNot(TextOverflow.ellipsis));
    expect(tester.takeException(), isNull);
  });
  testWidgets('index strip filters categories and scrolls beyond four indices',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final indices = List.generate(
        8,
        (i) => <String, dynamic>{
              'name': '指数$i',
              'category': i < 6 ? 'A股' : '美股',
              'price': 1000 + i,
              'change': .1,
              'changeAmount': 1
            });
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(body: MarketIndexStrip(indices: indices))));
    final strips = find.byType(SingleChildScrollView);
    await tester.fling(strips.last, const Offset(-2200, 0), 2200);
    await tester.pumpAndSettle();
    expect(find.text('指数7').hitTestable(), findsOneWidget);
    await tester.tap(find.text('美股'));
    await tester.pumpAndSettle();
    expect(find.text('指数0'), findsNothing);
    expect(find.text('指数6'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  test('provider aliases and new Shanghai index quotes use the right cards', () async {
    final client = MockClient((request) async => request.url.host.contains('eastmoney')
        ? http.Response('{"data":{"diff":[{"f12":"NASDAQ","f2":20000,"f3":0,"f4":0,"f124":1781000000},{"f12":"000012","f2":210,"f3":0,"f4":0,"f124":1781000000}]}}', 200)
        : http.Response('', 503));
    addTearDown(client.close);
    final rows = await MarketDataService.forTesting(client).fetchMarketIndices();
    expect(rows.singleWhere((e) => e['code'] == '.IXIC')['price'], 20000);
    expect(rows.singleWhere((e) => e['category'] == '债券')['price'], 210);
    expect(rows.singleWhere((e) => e['category'] == '红利')['price'], isNull);
  });
  test('index outage yields missing values, never seeded prices', () async {
    final client = MockClient((_) async => http.Response('', 503));
    addTearDown(client.close);
    final items =
        await MarketDataService.forTesting(client).fetchMarketIndices();
    expect(items.length, 17);
    expect(items.every((e) => e['price'] == null), isTrue);
    expect(items.map((e) => e['category']).toSet(), {'A股', '港股', '美股', '红利', '债券', '基金'});
  });
}
