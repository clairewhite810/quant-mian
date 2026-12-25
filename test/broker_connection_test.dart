import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/account/account_page.dart';
import 'package:quant_app/account/local_broker_controller.dart';
import 'package:quant_app/market_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('account page remains usable at narrow width and large text',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    SharedPreferences.setMockInitialValues({});

    const channel = MethodChannel('test/account-connection');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'localBrokerState') {
        return {'installed': true, 'version': 'test'};
      }
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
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
              controller: LocalBrokerController(
                  channel: channel,
                  quoteProvider: (_) async =>
                      throw StateError('Unexpected quote request')))),
    ));
    await tester.pumpAndSettle();
    expect(find.text('手机本地同花顺协同'), findsOneWidget);
    final open = find.widgetWithText(FilledButton, '打开本机同花顺');
    await tester.scrollUntilVisible(open, 200,
        scrollable: find
            .descendant(
                of: find.byType(ListView), matching: find.byType(Scrollable))
            .first);
    await tester.pumpAndSettle();
    expect(open.hitTestable(), findsOneWidget);
    calls.clear();
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(calls, ['localBrokerOpen', 'localBrokerState']);
    final help = find.text('系统提示「已限制授予无障碍」？');
    await tester.ensureVisible(help);
    await tester.tap(help);
    await tester.pumpAndSettle();
    final info = find.text('打开量化终端应用信息');
    await tester.dragUntilVisible(info.hitTestable(), find.byType(ListView), const Offset(0,-170));
    await tester.pumpAndSettle();
    expect(info.hitTestable(), findsOneWidget);
    calls.clear();
    await tester.tap(info);
    await tester.pumpAndSettle();
    expect(calls, ['localBrokerAppInfo', 'localBrokerState']);
    expect(tester.takeException(), isNull);
  });
}
