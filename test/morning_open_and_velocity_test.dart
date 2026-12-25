import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:quant_app/data/quote_race.dart';
import 'package:quant_app/database_helper.dart';
import 'package:quant_app/market_data_service.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/proactive_exit_advisor.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('quant-morning-test-');
    await databaseFactory.setDatabasesPath(temp.path);
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  MarketStockItem makeAShareQuote({
    required DateTime timestampUtc,
    List<double> bids = const [10.01, 10.00],
    List<double> asks = const [10.02, 10.03],
    double price = 10.02,
    double high = 10.08,
    double low = 9.95,
    double outerBuy = 6000,
    double innerSell = 4000,
  }) => MarketStockItem(
    code: '600519',
    name: 'TestLeader',
    price: price,
    change: 1.8,
    changeAmount: 0.18,
    volume: 12000,
    volRatio: 1.8,
    high: high,
    low: low,
    open: 9.98,
    prevClose: 9.84,
    board: '沪深主板',
    trend: '实时盘口',
    region: MarketRegion.aShare,
    timestamp: timestampUtc,
    bidPrices: bids,
    bidVolumes: bids.map((_) => 100).toList(),
    askPrices: asks,
    askVolumes: asks.map((_) => 100).toList(),
    outerBuyVolume: outerBuy,
    innerSellVolume: innerSell,
    sourceRequestId: 'test_req',
  );

  test(
    'morning 09:31 BJ quote with 09:25 call-auction timestamp and live orderbook is usable',
    () {
      // 2026-12-16 is Wednesday. 09:31:10 BJ == 01:31:10 UTC.
      final nowUtc = DateTime.utc(2026, 12, 16, 1, 31, 10);
      final auctionTsUtc = DateTime.utc(2026, 12, 16, 1, 25, 0);
      final quote = makeAShareQuote(timestampUtc: auctionTsUtc);

      expect(
        MarketDataValidator.isSessionOpenOrderBookLive(quote, now: nowUtc),
        isTrue,
      );
      expect(
        QuoteRace.usableFor(
          '600519',
          quote,
          now: nowUtc,
          action: OrderAction.sell,
        ),
        isTrue,
      );
    },
  );

  test(
    'stale quote without orderbook or outside morning open window remains strictly rejected',
    () {
      final morningUtc = DateTime.utc(2026, 12, 16, 1, 31, 10);
      final auctionTsUtc = DateTime.utc(2026, 12, 16, 1, 25, 0);
      final noBookQuote = makeAShareQuote(
        timestampUtc: auctionTsUtc,
        bids: const [],
        asks: const [],
      );
      expect(
        MarketDataValidator.isSessionOpenOrderBookLive(
          noBookQuote,
          now: morningUtc,
        ),
        isFalse,
      );
      expect(
        QuoteRace.usableFor('600519', noBookQuote, now: morningUtc),
        isFalse,
      );

      final midSessionUtc = DateTime.utc(2026, 12, 16, 2, 15, 0);
      final staleMidQuote = makeAShareQuote(
        timestampUtc: midSessionUtc.subtract(const Duration(seconds: 75)),
      );
      expect(
        MarketDataValidator.isSessionOpenOrderBookLive(
          staleMidQuote,
          now: midSessionUtc,
        ),
        isFalse,
      );
      expect(
        QuoteRace.usableFor('600519', staleMidQuote, now: midSessionUtc),
        isFalse,
      );
    },
  );

  test(
    'Sina 3-way race rescues A-share L1 quote with 5-level book when Tencent and Eastmoney fail',
    () async {
      final nowBj = DateTime.now().toUtc().add(const Duration(hours: 8));
      final dateStr =
          '${nowBj.year.toString().padLeft(4, '0')}-'
          '${nowBj.month.toString().padLeft(2, '0')}-'
          '${nowBj.day.toString().padLeft(2, '0')}';
      final timeStr =
          '${nowBj.hour.toString().padLeft(2, '0')}:'
          '${nowBj.minute.toString().padLeft(2, '0')}:'
          '${nowBj.second.toString().padLeft(2, '0')}';
      final sinaPayload =
          'var hq_str_sh600519="TestStock,10.00,9.90,10.20,10.25,9.95,10.19,10.20,'
          '250000,2550000,12000,10.19,8000,10.18,5000,10.17,4000,10.16,3000,10.15,'
          '9000,10.20,7000,10.21,6000,10.22,5000,10.23,4000,10.24,'
          '$dateStr,$timeStr,00,";';

      final client = MockClient((request) async {
        if (request.url.host == 'hq.sinajs.cn' &&
            request.url.path.contains('sh600519')) {
          return http.Response.bytes(utf8.encode(sinaPayload), 200);
        }
        return http.Response('', 503);
      });
      addTearDown(client.close);

      final service = MarketDataService.forTesting(client);
      final quote = await service.fetchSingleStockRealtimeQuote('600519');
      expect(quote, isNotNull);
      expect(quote!.price, closeTo(10.20, 1e-6));
      expect(quote.volume, closeTo(2500.0, 1e-6));
      expect(quote.bidPrices, hasLength(5));
      expect(quote.askPrices, hasLength(5));
      expect(quote.bidPrices.first, closeTo(10.19, 1e-6));
      expect(quote.askPrices.first, closeTo(10.20, 1e-6));
    },
  );

  test(
    'EntryPlanner.isBarFreshAcrossSessionOpen accepts prior closing 5m bar at 09:32 BJ and rejects stale mid-session bars',
    () {
      // Wednesday 09:32:00 BJ == 01:32:00 UTC; Tuesday 15:00:00 BJ == 07:00:00 UTC
      final morningNow = DateTime.utc(2026, 12, 16, 1, 32, 0);
      final priorClose = DateTime.utc(2026, 12, 15, 7, 0, 0);
      expect(
        EntryPlanner.isBarFreshAcrossSessionOpen(
          MarketRegion.aShare,
          priorClose,
          morningNow,
        ),
        isTrue,
      );

      // Wednesday 10:30:00 BJ == 02:30:00 UTC; bar from 10:00 BJ is stale
      final midSessionNow = DateTime.utc(2026, 12, 16, 2, 30, 0);
      final staleBar = DateTime.utc(2026, 12, 16, 2, 0, 0);
      expect(
        EntryPlanner.isBarFreshAcrossSessionOpen(
          MarketRegion.aShare,
          staleBar,
          midSessionNow,
        ),
        isFalse,
      );
    },
  );

  test(
    'ProactiveExitAdvisor lets strong active runner keep trending instead of premature wave harvest',
    () {
      // Wednesday 10:15 BJ == 02:15 UTC
      final nowUtc = DateTime.utc(2026, 12, 16, 2, 15, 0);
      final pos = PositionItem(
        symbol: '600519',
        name: 'TestLeader',
        costPrice: 10.00,
        currentPrice: 10.30,
        amount: 2,
        buyTime: DateTime.utc(2026, 12, 15, 6, 30, 0),
        slotType: '短线T+1波段仓',
        atr: 0.15,
        priceHistory: const [10.05, 10.18, 10.32, 10.30],
        highestPriceSinceBuy: 10.32,
        lowestPriceSinceBuy: 10.00,
      );
      final strongQuote = makeAShareQuote(
        timestampUtc: nowUtc.subtract(const Duration(seconds: 2)),
        price: 10.30,
        high: 10.32,
        low: 10.00,
        bids: const [10.29, 10.28],
        asks: const [10.30, 10.31],
        outerBuy: 8200,
        innerSell: 3800,
      );
      final decision = ProactiveExitAdvisor.evaluateTick(
        pos: pos,
        quote: strongQuote,
        now: nowUtc,
      );
      expect(decision.shouldExit, isFalse);
    },
  );
}
