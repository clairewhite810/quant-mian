import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/account/account_page.dart';
import 'package:quant_app/account/closed_trade_review.dart';
import 'package:quant_app/account/local_broker_controller.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/account/closed_trade_review_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
      'broker review counts complete net results, flat trades and duplicate IDs',
      () {
    const rows =
        'A,600000,100,10,10.5,10\r\nB，600001，200，10，9.9，10\nC\t600002\t100\t10\t10.1\t10';
    final review = ClosedTradeReview.parse(rows);
    expect([review.trades, review.wins, review.losses], [3, 1, 1]);
    expect(review.net, closeTo(10, 1e-8));
    expect(review.totalFees, 30);
    expect(
        review.breakEvenRateAmongDecisiveTrades, closeTo(100 * 30 / 70, 1e-8));
    final worn = ClosedTradeReview.parse('D,600000,100,10,10.01,3');
    expect(worn.grossWinnersLostToFees, 1);
    expect(worn.breakEvenRateAmongDecisiveTrades, isNull);
    expect(review.meanNet, closeTo(10 / 3, 1e-8));
    expect(() => ClosedTradeReview.parse('$rows\nA,600000,100,10,11,1'),
        throwsFormatException);
    expect(() => ClosedTradeReview.parse('X,600000,100,10,11,NaN'),
        throwsFormatException);
    expect(ClosedTradeReview.parse('').meanNet, isNull);
    expect(ClosedTradeReview.parse('H,600000,1,10,10.005,0').net, .01);
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/local-broker');
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'localBrokerState')
        return {
          'installed': true,
          'monitoring': true,
          'accessibilityConnected': true,
          'status': '待核对',
          'bindings': 6,
          'fields': ['buy_code','buy_price','buy_quantity','sell_code','sell_price','sell_quantity'],
          'version': 'test'
        };
      return true;
    });
  });
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));
  final now = DateTime.utc(2026, 11, 17, 2);
  MarketStockItem quote(DateTime time) => MarketStockItem(
      code: '600000',
      name: '测试',
      price: 4,
      change: 1,
      changeAmount: .04,
      volume: 10000,
      volRatio: 1,
      high: 4.1,
      low: 3.9,
      open: 4,
      prevClose: 4,
      board: '',
      trend: '',
      region: MarketRegion.aShare,
      timestamp: time);
  test(
      'only a fresh bounded draft is handed to native assistance; never a submit call',
      () async {
    final local = LocalBrokerController(
        channel: channel,
        clock: () => now,
        quoteProvider: (_) async => quote(now));
    await local.prepareDraft(
        symbol: '600000',
        side: 'buy',
        shares: 100,
        price: 4,
        maxNotional: 1000);
    expect(calls.where((c) => c.method == 'localBrokerPrepare').length, 1);
    expect(
        calls.any(
            (c) => c.method.contains('Submit') || c.method.contains('Click')),
        isFalse);
    await expectLater(
        local.prepareDraft(
            symbol: '600000',
            side: 'buy',
            shares: 300,
            price: 4,
            maxNotional: 1000),
        throwsStateError);
    expect(calls.where((c) => c.method == 'localBrokerPrepare').length, 1);
  });
  test('stale quotes and closed markets cannot prepare a live-app draft',
      () async {
    final local = LocalBrokerController(
        channel: channel,
        clock: () => now,
        quoteProvider: (_) async =>
            quote(now.subtract(const Duration(minutes: 20))));
    await expectLater(
        local.prepareDraft(
            symbol: '600000',
            side: 'buy',
            shares: 100,
            price: 4,
            maxNotional: 1000),
        throwsStateError);
    final closed = LocalBrokerController(
        channel: channel,
        clock: () => DateTime.utc(2026, 11, 17, 8),
        quoteProvider: (_) async => quote(now));
    await expectLater(
        closed.prepareDraft(
            symbol: '600000',
            side: 'buy',
            shares: 100,
            price: 4,
            maxNotional: 1000),
        throwsStateError);
    expect(calls, isEmpty);
  });
  testWidgets('invalid edit preserves the saved broker review across reopen',
      (tester) async {
    Future<void> open() async {
      await tester.pumpWidget(MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: const Scaffold(body: SingleChildScrollView(child: ClosedTradeReviewPanel()))));
      await tester.pumpAndSettle();
      await tester.tap(find.text('实盘交割复盘'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('批量编辑已有记录'));
      await tester.tap(find.text('批量编辑已有记录'));
      await tester.pumpAndSettle();
    }

    await open();
    const row = 'A,600000,100,10,10.5,10';
    await tester.enterText(find.byType(TextField), row);
    await tester.tap(find.text('保存到本机并复盘'));
    await tester.pumpAndSettle();
    expect(find.textContaining('累计净收益 ¥40.00'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '$row\n$row');
    await tester.tap(find.text('保存到本机并复盘'));
    await tester.pumpAndSettle();
    expect(find.textContaining('编号重复'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await open();
    expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text, row);
    expect(find.textContaining('累计净收益 ¥40.00'), findsOneWidget);
  });
  testWidgets('guided review appends a completed trade to earlier saved rows', (tester) async {
    const key = 'brokerReview.closedRmbPositions.v1';
    SharedPreferences.setMockInitialValues({key:'old,600001,100,1,1,0'});
    await tester.pumpWidget(const MaterialApp(home: Scaffold(
      body: SingleChildScrollView(child: ClosedTradeReviewPanel()))));
    await tester.tap(find.text('实盘交割复盘'));
    await tester.pumpAndSettle();
    for (final pair in {
      '证券代码':'600000','已卖出股数':'100','买入成交均价（元）':'10',
      '卖出成交均价（元）':'10.50','买卖合计费用（元）':'10'
    }.entries) {
      await tester.enterText(find.widgetWithText(TextFormField, pair.key), pair.value);
    }
    final save = find.text('保存这笔交易并计算盈亏');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.textContaining('累计净收益 ¥40.00'), findsOneWidget);
    expect(find.text('刚保存的这笔交易：扣费后净盈亏 ¥40.00'), findsOneWidget);
    final rows=(await SharedPreferences.getInstance()).getString(key)!;
    expect(rows.split('\n').first, 'old,600001,100,1,1,0');
    expect(ClosedTradeReview.parse(rows).trades, 2);
    expect(calls.where((c) => c.method == 'localBrokerPrepare'), isEmpty);
  });
  testWidgets('buy draft scenarios update locally without sending an order',
      (tester) async {
    tester.view.physicalSize = const Size(600, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final paper = AccountInfo(
        initialCapital: 10000,
        availableCash: 10000,
        marketValue: 0,
        totalEquity: 10000,
        floatingPnl: 0,
        realizedPnl: 0,
        todayPnl: 0,
        isCircuitBreakerActive: false);
    await tester.pumpWidget(MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
            body: AccountPage(
                paper: paper,
                controller: LocalBrokerController(channel: channel)))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('买入前盈亏试算'));
    await tester.pumpAndSettle();
    Future<void> enter(String label, String value) async {
      await tester.enterText(find.widgetWithText(TextField, label), value);
      await tester.pump();
    }

    await enter('沪深证券代码（6位）', '600000');
    await enter('限价', '10');
    await enter('目标价', '11');
    await enter('止损触发价', '9.8');
    final result = find.textContaining('到目标价的净盈亏');
    expect(tester.widget<Text>(result).data, contains('¥88.33'));
    await enter('目标价', '10.01');
    expect(find.textContaining('目标涨幅不足以覆盖成本'), findsOneWidget);
    await enter('止损触发价', '10.2');
    expect(result, findsNothing);
    expect(calls.where((c) => c.method == 'localBrokerPrepare'), isEmpty);
  });
  test('bindings must belong to the current direction and connected service', () {
    final local = LocalBrokerController(channel: channel);
    local.state = {'monitoring': true, 'accessibilityConnected': true,
      'fields': ['buy_code','buy_price','buy_quantity','sell_code']};
    expect(local.readyFor('buy'), isTrue);
    expect(local.readyFor('sell'), isFalse);
    local.state['accessibilityConnected'] = false;
    expect(local.readyFor('buy'), isFalse);
  });
  testWidgets(
      'local account page has no desktop fields and reflows at large text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final paper = AccountInfo(
        initialCapital: 10000,
        availableCash: 10000,
        marketValue: 0,
        totalEquity: 10000,
        floatingPnl: 0,
        realizedPnl: 0,
        todayPnl: 0,
        isCircuitBreakerActive: false);
    await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!),
        home: Scaffold(
            body: AccountPage(
                paper: paper,
                controller: LocalBrokerController(channel: channel)))));
    await tester.pumpAndSettle();
    expect(find.text('手机本地同花顺协同'), findsOneWidget);
    expect(find.textContaining('电脑端连接地址'), findsNothing);
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
