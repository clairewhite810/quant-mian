import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:quant_app/database_helper.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/broker_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ledger = DatabaseHelper.instance;
  late Directory temp;
  late Database db;
  const fee = FeeBreakdown(commission: 5, tax: 0, transferFee: 0, slippage: 0);
  TradeOrder order(String id, String symbol, int shares, {bool sell = false}) =>
      TradeOrder(
        clientOrderId: id,
        symbol: symbol,
        name: symbol,
        action: sell ? OrderAction.sell : OrderAction.buy,
        price: 10,
        shares: shares,
        slotType: 'test',
      );
  PositionItem pos(String symbol, int hands, {double price = 10}) =>
      PositionItem(
        symbol: symbol,
        name: symbol,
        costPrice: 10,
        currentPrice: price,
        amount: hands,
        buyTime: DateTime.now().toUtc(),
        slotType: 'test',
      );
  Future<OrderResult> buy(String id, String symbol, int shares) =>
      ledger.executeBuyOrderTransaction(
        order: order(id, symbol, shares),
        executedPrice: 10,
        feeBreakdown: fee,
        newPosition: pos(symbol, shares ~/ 100),
      );
  final openTime = DateTime.utc(2026, 11, 9, 15);
  MarketStockItem quote(String symbol, DateTime time, {double price = 10}) =>
      MarketStockItem(
        code: symbol,
        name: symbol,
        price: price,
        change: 1,
        changeAmount: .1,
        volume: 10000,
        volRatio: 1.5,
        high: 11,
        low: 9,
        open: 10,
        prevClose: 10,
        board: 'test',
        trend: 'test',
        region: MarketRules.resolveRegion(symbol),
        timestamp: time,
      );
  PaperTradingAdapter broker({DateTime? now, MarketStockItem? tick}) =>
      PaperTradingAdapter.forTesting(
        quoteProvider: (_) async => tick,
        clock: () => now ?? openTime,
      );
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('quant-ledger-test-');
    await databaseFactory.setDatabasesPath(temp.path);
    db = await ledger.database;
  });
  tearDown(() async {
    await ledger.close();
    await temp.delete(recursive: true);
  });
  setUp(() async {
    await ledger.setInitialCapital(10000);
  });
  test('loss cooldown follows the exchange date across Beijing midnight', () async {
    Future<void> record(String symbol, String time, double net, String action) async {
      await db.insert('trade_records', {
        'symbol': symbol,
        'name': symbol,
        'action': action,
        'price': 10,
        'amount': 1,
        'fee': 5,
        'realized_pnl': net,
        'trade_time': DateTime.parse(time).toIso8601String(),
      });
    }

    await record('AAPL', '2026-11-09T15:59:00Z', -10, '平仓成交');
    await record('MSFT', '2026-11-09T15:59:00Z', 10, '平仓成交');
    await record('600000', '2026-11-09T06:00:00Z', 0, '买入成交');
    expect(
      await ledger.loadSessionEntryCooldowns(DateTime.utc(2026, 11, 9, 16, 1)),
      {'AAPL'},
    );
    expect(
      await ledger.loadSessionEntryCooldowns(DateTime.utc(2026, 11, 10, 15)),
      isEmpty,
    );
  });
  test(
    'concurrent buys cannot overspend and failure rolls back all records',
    () async {
      final results = await Future.wait(
        ['AAPL', 'MSFT'].map((s) async {
          try {
            return (await buy(s, s, 700)).success;
          } catch (_) {
            return false;
          }
        }),
      );
      expect(results.where((r) => r).length, 1);
      expect(await ledger.getAvailableCash(), 2995);
      expect((await db.query('positions')).length, 1);
      expect((await db.query('fills')).length, 1);
      expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    },
  );
  test('partial sale allocates original fee once and stale quotes cannot restore quantity', () async {
    await buy('buy', 'AAPL', 400);
    final sell = order('sell', 'AAPL', 200, sell: true);
    await ledger.executeSellOrderTransaction(
      order: sell,
      executedPrice: 11,
      feeBreakdown: fee,
    );
    await ledger.savePosition(pos('AAPL', 4, price: 12));
    expect((await ledger.loadPositions()).single.amount, 2);
    expect((await db.query('positions')).single['entry_fee_remaining'], 2.5);
    expect((await ledger.loadPositions()).single.estimatedEntryFee, 2.5);
    expect(await ledger.getAvailableCash(), 8190);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    await ledger.executeSellOrderTransaction(
      order: order('sell2', 'AAPL', 200, sell: true),
      executedPrice: 11,
      feeBreakdown: fee,
    );
    await ledger.savePosition(pos('AAPL', 4));
    expect(await ledger.loadPositions(), isEmpty);
    expect(await ledger.getAvailableCash(), 10385);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test(
    'idempotent replay and rejection audit preserve filled result',
    () async {
      await buy('same', 'AAPL', 100);
      await ledger.recordRejectedOrderAudit(
        order('same', 'AAPL', 100),
        'duplicate',
      );
      expect((await buy('same', 'AAPL', 100)).success, isTrue);
      expect(await ledger.getAvailableCash(), 8995);
      expect((await db.query('fills')).length, 1);
    },
  );
  test('T+1 restriction also enforced inside transaction', () async {
    await buy('buy', '600000', 100);
    final result = await ledger.executeSellOrderTransaction(
      order: order('sell', '600000', 100, sell: true),
      executedPrice: 11,
      feeBreakdown: fee,
    );
    expect(result.success, isFalse);
    expect(await ledger.getAvailableCash(), 8995);
  });
  test('ledger detects cash corruption without rewriting it', () async {
    await db.update('account', {'cash': 99999}, where: 'id = 1');
    expect((await ledger.verifyLedgerIntegrity()).valid, isFalse);
    expect((await ledger.verifyLedgerIntegrity(checkStorage: false)).valid, isFalse);
    expect(await ledger.getAvailableCash(), 99999);
  });

  test('manual exit can proceed after an exact duplicate summary is reconciled', () async {
    await buy('buy', 'AAPL', 200);
    expect((await ledger.executeSellOrderTransaction(
      order: order('first-sell', 'AAPL', 100, sell: true),
      executedPrice: 11, feeBreakdown: fee,
    )).success, isTrue);
    final original = (await db.query(
      'trade_records', where: "action = '平仓成交'",
    )).single;
    final duplicate = Map<String, Object?>.of(original)..remove('id');
    await db.insert('trade_records', duplicate);
    expect((await ledger.loadTradeRecords()).length, 3);
    final result = await broker(tick: quote('AAPL', openTime)).submitOrder(
      order('manual-exit', 'AAPL', 100, sell: true),
    );
    expect(result.success, isTrue, reason: result.message);
    expect(await ledger.loadPositions(), isEmpty);
    expect((await db.query('fills')).length, 3);
    expect((await db.query('trade_records')).length, 3);
    expect((await db.query('trade_records', where: 'id = ?',
      whereArgs: [original['id']])).single, original);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    expect((await db.query('audit_events',
      where: "event_type = 'close_summary_reconciled'")).length, 1);
  });

  test('missing close summary is reconstructed exactly once on concurrent checks', () async {
    await buy('buy', 'AAPL', 100);
    await ledger.executeSellOrderTransaction(
      order: order('sell', 'AAPL', 100, sell: true),
      executedPrice: 11, feeBreakdown: fee,
    );
    await db.delete('trade_records', where: "action = '平仓成交'");
    final balance = await ledger.getAvailableCash();
    expect((await ledger.loadTradeRecords()).length, 1);
    final results = await Future.wait([
      ledger.verifyLedgerIntegrity().then((report) => report.valid),
      broker().queryAccount().then((account) => account.isLedgerConsistent),
    ]);
    expect(results, everyElement(isTrue));
    expect(await ledger.getAvailableCash(), balance);
    expect((await db.query('trade_records',
      where: "action = '平仓成交'")).single['realized_pnl'], 90.0);
    expect((await db.query('audit_events',
      where: "event_type = 'close_summary_reconciled'")).length, 1);
  });

  test('unexplained cash difference blocks manual exit without rewriting evidence', () async {
    await buy('buy', 'AAPL', 100);
    await db.update('account', {'cash': 8996}, where: 'id = 1');
    final result = await broker(tick: quote('AAPL', openTime)).submitOrder(
      order('manual-blocked', 'AAPL', 100, sell: true),
    );
    expect(result.success, isFalse);
    expect(result.message, contains('8996.00'));
    expect(result.message, contains('8995.00'));
    expect(await ledger.getAvailableCash(), 8996);
    expect((await ledger.loadPositions()).single.totalShares, 100);
    expect((await db.query('fills')).length, 1);
  });
  test('risk latch persists after equity recovers', () async {
    await ledger.updateRiskAnchor(10000, 10000);
    expect((await ledger.updateRiskAnchor(9600, 10000)).halted, isTrue);
    expect((await ledger.updateRiskAnchor(10010, 10000)).halted, isTrue);
  });
  test(
    'persisted daily halt releases next cycle without touching fills or cash',
    () async {
      final now = DateTime.utc(2026, 11, 12, 8);
      await ledger.updateRiskAnchor(10000, 10000, now: now);
      await ledger.updateRiskAnchor(9600, 10000, now: now);
      await ledger.close();
      db = await ledger.database;
      final resumed = await ledger.updateRiskAnchor(
        9600,
        10000,
        now: now.add(const Duration(days: 4)),
      );
      expect(resumed.halted, isFalse);
      expect(await ledger.getAvailableCash(), 10000);
      expect(await db.query('fills'), isEmpty);
      expect(
        (await db.query(
          'audit_events',
          where: "event_type = 'risk_state_transition'",
        )).length,
        3,
      );
    },
  );
  test('automated T+1 cap is atomic even when bypassing the planner', () async {
    TradeOrder t1(String id, String code) => TradeOrder(
      clientOrderId: id,
      symbol: code,
      name: code,
      action: OrderAction.buy,
      price: 4,
      shares: 200,
      slotType: 'T+1',
      automated: true,
    );
    Future<OrderResult> enter(String id, String code) =>
        ledger.executeBuyOrderTransaction(
          order: t1(id, code),
          executedPrice: 4,
          feeBreakdown: fee,
          newPosition: PositionItem(
            symbol: code,
            name: code,
            costPrice: 4,
            currentPrice: 4,
            amount: 2,
            buyTime: DateTime.utc(2026, 11, 13, 2),
            slotType: 'T+1',
          ),
        );
    expect((await enter('t1-first', '600000')).success, isTrue);
    expect((await enter('t1-second', '600001')).success, isTrue);
    expect((await enter('t1-third', '600002')).success, isTrue);
    expect((await enter('t1-fourth', '600003')).success, isTrue);
    await expectLater(enter('t1-fifth', '600004'), throwsStateError);
    expect((await ledger.loadPositions()).length, 4);
    expect(await ledger.getAvailableCash(), 6780);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    final sell = order('t1-locked', '600000', 100, sell: true);
    expect(
      (await ledger.executeSellOrderTransaction(
        order: sell,
        executedPrice: 4,
        feeBreakdown: fee,
        executionTime: DateTime.utc(2026, 11, 13, 6, 45),
      )).success,
      isFalse,
    );
    expect(
      (await ledger.executeSellOrderTransaction(
        order: order('t1-next', '600000', 200, sell: true),
        executedPrice: 4,
        feeBreakdown: fee,
        executionTime: DateTime.utc(2026, 11, 16, 6, 45),
      )).success,
      isTrue,
    );
    expect((await ledger.loadPositions()).length, 3);
  });
  test('reopening preserves existing cash and historical losses', () async {
    await buy('buy', 'AAPL', 100);
    await ledger.executeSellOrderTransaction(
      order: order('loss', 'AAPL', 100, sell: true),
      executedPrice: 9,
      feeBreakdown: fee,
    );
    await ledger.close();
    db = await ledger.database;
    expect(await ledger.getAvailableCash(), 9890);
    expect((await db.query('fills')).length, 2);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test('missing account reconstructs only from the existing ledger', () async {
    await buy('buy', 'AAPL', 100);
    await db.delete('account');
    await ledger.close();
    db = await ledger.database;
    expect(await ledger.getAvailableCash(), 8995);
    expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
  });
  test(
    'cash update failure rolls back position, fill and trade together',
    () async {
      await db.execute(
        "CREATE TRIGGER fail_cash BEFORE UPDATE ON account BEGIN SELECT RAISE(ABORT, 'test cash failure'); END",
      );
      await expectLater(buy('fail', 'AAPL', 100), throwsA(anything));
      expect(await db.query('positions'), isEmpty);
      expect(await db.query('fills'), isEmpty);
      expect(await db.query('trade_records'), isEmpty);
      expect(await ledger.getAvailableCash(), 10000);
    },
  );
  test('gateway rejects missing and stale quotes, never fills at the requested price', () async {
    expect(
      (await broker().submitOrder(order('missing', 'AAPL', 100))).success,
      isFalse,
    );
    final stale = quote('AAPL', openTime.subtract(const Duration(minutes: 2)));
    expect(
      (await broker(tick: stale).submitOrder(order('stale', 'AAPL', 100)))
          .success,
      isFalse,
    );
    expect(await ledger.getAvailableCash(), 10000);
  });
  test('gateway enforces position cap and persistent emergency stop', () async {
    final b = broker(tick: quote('AAPL', openTime));
    expect((await b.submitOrder(order('large', 'AAPL', 300))).success, isFalse);
    await ledger.setEmergencyHalt(true);
    expect(
      (await b.submitOrder(order('halted', 'AAPL', 100))).success,
      isFalse,
    );
    expect((await b.queryAccount()).isCircuitBreakerActive, isTrue);
    await ledger.setEmergencyHalt(false);
  });
  test('equity and persisted risk stay consistent during a concurrent fill', () async {
    final b = broker();
    expect((await b.queryAccount()).totalEquity, 10000);
    final pending = buy('concurrent-mark', 'AAPL', 100);
    for (var i = 0; i < 3; i++) {
      final account = await b.queryAccount();
      expect(account.isLedgerConsistent, isTrue);
      expect(account.isCircuitBreakerActive, isFalse);
      expect(account.riskPeakEquity, 10000);
      expect(account.totalEquity, anyOf(10000, 9995));
    }
    expect((await pending).success, isTrue);
    expect((await b.queryAccount()).totalEquity, 9995);
  });
  test('a missing holding mark pauses entries without recording a drawdown', () async {
    final b = broker();
    expect((await b.queryAccount()).riskPeakEquity, 10000);
    expect((await buy('invalid-mark', 'AAPL', 100)).success, isTrue);
    await db.update('positions', {'current_price': 0});
    final blocked = await b.queryAccount();
    expect(blocked.isLedgerConsistent, isTrue);
    expect(blocked.isCircuitBreakerActive, isTrue);
    expect(blocked.circuitBreakerReason, contains('估值暂不可用'));
    expect(blocked.totalEquity, 9995);
    await db.update('positions', {'current_price': 10});
    final resumed = await b.queryAccount();
    expect(resumed.isCircuitBreakerActive, isFalse);
    expect(resumed.riskPeakEquity, 10000);
  });
  test(
    'drawdown breaker blocks entry but permits an automatic stop loss',
    () async {
      await buy('buy', 'AAPL', 100);
      final closeTime = DateTime.utc(2026, 11, 9, 20, 45);
      final haltTime = closeTime.subtract(const Duration(hours: 2));
      await ledger.updateRiskAnchor(11000, 10000, now: haltTime);
      expect((await broker(now: haltTime).queryAccount()).isCircuitBreakerActive,
          isTrue);
      await ledger.setAutoPilotEnabled(true);
      final b = PaperTradingAdapter.forTesting(
        clock: () => closeTime,
        quoteProvider: (symbol) async => quote(symbol, closeTime, price: 9),
      );
      final entry = await b.submitOrder(order('blocked', 'MSFT', 100));
      expect(entry.success, isFalse);
      expect(entry.message, contains('8%回撤保护'));
      final exitOrder = TradeOrder(
        clientOrderId: 'CLOSE_AAPL',
        symbol: 'AAPL',
        name: 'AAPL',
        action: OrderAction.sell,
        price: 9,
        shares: 100,
        slotType: 'test',
        automated: true,
        reasonSnapshot: '风险预算止损',
      );
      final exit = await b.submitOrder(exitOrder);
      expect(exit.success, isTrue);
      expect(exit.executedPrice, lessThan(9));
      expect(await ledger.loadPositions(), isEmpty);
      expect((await b.submitOrder(exitOrder)).success, isTrue);
      expect((await db.query('fills')).length, 2);
    },
  );
  test(
    'backup restores matching cash, positions, fills and fee allocation',
    () async {
      await buy('buy', 'AAPL', 100);
      final backup = await ledger.createBackup();
      expect((await ledger.validateBackup(backup.path)).valid, isTrue);
      await buy('buy2', 'MSFT', 100);
      await ledger.restoreBackup(
        backup.path,
        confirmationToken: 'CONFIRM_RESTORE',
      );
      expect(await ledger.getAvailableCash(), 8995);
      expect(
        (await db.query('fills')).length,
        2,
      ); // historical audit remains append-only
      expect((await db.query('trade_records')).length, 1);
      expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    },
  );
  test(
    'existing settled mainland stock exits at its own tail session',
    () async {
      final oldTime = DateTime.utc(2026, 11, 9, 2);
      final oldPosition = PositionItem(
        symbol: '600000',
        name: '已有A股仓位',
        costPrice: 10,
        currentPrice: 10,
        amount: 1,
        buyTime: oldTime,
        slotType: 'existing',
      );
      await ledger.executeBuyOrderTransaction(
        order: order('existing-buy', '600000', 100),
        executedPrice: 10,
        feeBreakdown: fee,
        newPosition: oldPosition,
      );
      final close = DateTime.utc(2026, 11, 10, 6, 45);
      expect(IntradayPolicy.entryBlock('600000', now: close), isNotNull);
      expect(IntradayPolicy.entryBlock('00700', now: close), isNull);
      final b = broker(now: close, tick: quote('600000', close, price: 9.9));
      final sold = await b.submitOrder(
        order('CLOSE_A_SHARE', '600000', 100, sell: true),
      );
      expect(sold.success, isTrue, reason: sold.message);
      expect(await ledger.loadPositions(), isEmpty);
      expect((await ledger.verifyLedgerIntegrity()).valid, isTrue);
    },
  );
}
