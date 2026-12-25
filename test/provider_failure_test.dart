import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:quant_app/database_helper.dart';
import 'package:quant_app/market_data_service.dart';
import 'package:quant_app/market_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('quant-feed-test-');
    await databaseFactory.setDatabasesPath(temp.path);
  });
  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  test(
    'provider outage returns no candles instead of invented bullish history',
    () async {
      final client = MockClient((_) async => http.Response('', 503));
      addTearDown(client.close);
      final service = MarketDataService.forTesting(client);
      for (final allowFallback in [false, true]) {
        final bars = await service.fetchRealKLineCandles(
          'STRR',
          frequency: '5',
          allowDailyFallback: allowFallback,
        );
        expect(bars, isEmpty);
      }
    },
  );

  test('HK list route returns a price with its original event timestamp', () async {
    final time = DateTime.now().toUtc().subtract(const Duration(minutes: 15));
    final client = MockClient((request) async {
      if (request.url.queryParameters['secids'] != '116.02623') {
        return http.Response('', 503);
      }
      return http.Response(jsonEncode({
        'data': {'diff': [{
          'f12': '02623', 'f13': 116, 'f14': 'HK issuer', 'f2': 1.58,
          'f5': 2500, 'f18': 1.77, 'f124': time.millisecondsSinceEpoch ~/ 1000,
        }]},
      }), 200);
    });
    addTearDown(client.close);
    final quote = await MarketDataService.forTesting(client)
        .fetchSingleStockRealtimeQuote('02623');
    expect(quote?.price, 1.58);
    expect(quote?.region, MarketRegion.hkShare);
    expect(quote?.bidPrices, isEmpty);
    expect(quote!.timestamp.difference(time).inSeconds.abs(), lessThan(2));
    expect(const MarketDataValidator().validateQuote(quote, requireLiveSource: true).accepted, isFalse);
  });

  test('holding quote can reuse a recent live snapshot but refuses an old one', () async {
    final now = DateTime.now().toUtc();
    var refreshAvailable = true;
    final client = MockClient((request) async {
      final secids = request.url.queryParameters['secids'];
      if (!refreshAvailable ||
          secids == null ||
          (secids != '116.01705' && secids != '116.01729')) {
        return http.Response('', 503);
      }
      final eventAt = secids == '116.01705'
          ? now
          : now.subtract(const Duration(minutes: 15));
      return http.Response(jsonEncode({
        'data': {'diff': [{
          'f12': secids.split('.').last, 'f13': 116, 'f14': 'HK issuer',
          'f2': 1.61, 'f5': 2500, 'f18': 1.60,
          'f124': eventAt.millisecondsSinceEpoch ~/ 1000,
        }]},
      }), 200);
    });
    addTearDown(client.close);
    final service = MarketDataService.forTesting(client);
    final recent = await service.fetchSingleStockRealtimeQuote('01705');
    expect(recent?.price, 1.61);
    expect(await service.fetchSingleStockRealtimeQuote('01729'), isNotNull);
    refreshAvailable = false;
    final holding = await service.fetchHoldingQuote('01705');
    expect(holding, same(recent));
    expect(holding?.timestamp, recent?.timestamp);
    expect(await service.fetchHoldingQuote('01729'), isNull);
  });

  test('01117 keeps provider trade time through a gap and resumes on a new print', () async {
    final now = DateTime.now().toUtc();
    var event = now.subtract(const Duration(seconds: 68));
    final client = MockClient((request) async {
      if (request.url.queryParameters['secids'] != '116.01117') {
        return http.Response('', 503);
      }
      return http.Response(jsonEncode({
        'data': {'diff': [{
          'f12': '01117', 'f13': 116, 'f14': '现代牧业', 'f2': 1.36,
          'f5': 6487000, 'f18': 1.35,
          'f124': event.millisecondsSinceEpoch ~/ 1000,
        }]},
      }), 200, headers: {'content-type': 'application/json; charset=utf-8'});
    });
    addTearDown(client.close);
    final service = MarketDataService.forTesting(client);
    expect(await service.fetchHoldingQuote('01117'), isNull);
    expect(service.holdingQuoteStatus('01117'), contains('报价已过'));
    expect(service.holdingQuoteStatus('00700'), '行情源核验中');
    event = now;
    final recovered = await service.fetchHoldingQuote('01117');
    expect(recovered?.price, 1.36);
    expect(service.holdingQuoteStatus('01117'), contains('东财港股备源 正常'));
  });

  test('30-minute chart returns provider history without waiting for fallbacks', () async {
    final requested = <Uri>[];
    final client = MockClient((request) async {
      requested.add(request.url);
      return http.Response(jsonEncode({
        'data': {'klines': ['2026-11-26 15:30,1.77,1.79,1.80,1.76,2500']},
      }), 200);
    });
    addTearDown(client.close);
    final bars = await MarketDataService.forTesting(client)
        .fetchRealKLineCandles('02623', frequency: '30', forChart: true);
    expect(bars.single.close, 1.79);
    expect(bars.single.closeTime.difference(bars.single.openTime), const Duration(minutes: 30));
    expect(requested, hasLength(1));
  });

  test(
    '20 minute old upstream timestamp survives fetching and is rejected',
    () async {
      final old = DateTime.now().toUtc().subtract(const Duration(minutes: 20));
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/ulist.np/get')) {
          return http.Response(
            jsonEncode({
              'data': {
                'diff': [
                  {
                    'f12': 'STRR',
                    'f13': 105,
                    'f14': 'test',
                    'f2': 9.12,
                    'f18': 9,
                    'f17': 9,
                    'f5': 100000,
                    'f124': old.millisecondsSinceEpoch ~/ 1000,
                  },
                ],
              },
            }),
            200,
          );
        }
        return http.Response('', 503);
      });
      addTearDown(client.close);
      final service = MarketDataService.forTesting(client);
      final quote = await service.fetchSingleStockRealtimeQuote('STRR');
      expect(quote, isNotNull);
      expect(quote!.timestamp.difference(old).inSeconds.abs(), lessThan(2));
      expect(
        const MarketDataValidator()
            .validateQuote(quote, requireLiveSource: true)
            .errors,
        contains('quote_stale'),
      );
    },
  );
  test('HK uses verified quote route, deduplicates requests and never overwrites live with delayed', () async {
    final now = DateTime.now().toUtc();
    final bj = now.add(const Duration(hours: 8));
    String pad(int n) => n.toString().padLeft(2, '0');
    final providerTime =
        '${bj.year}/${pad(bj.month)}/${pad(bj.day)} ${pad(bj.hour)}:${pad(bj.minute)}:${pad(bj.second)}';
    var txCalls = 0;
    String? requestedSymbol;
    final client = MockClient((request) async {
      if (request.url.host == 'qt.gtimg.cn') {
        txCalls++;
        requestedSymbol = request.url.path;
        final parts = List.filled(85, '0');
        parts[0] = '100';
        parts[1] = 'test HK';
        parts[2] = '00700';
        parts[3] = '390.6';
        parts[4] = '389';
        parts[5] = '390';
        parts[6] = '100000';
        parts[30] = providerTime;
        parts[33] = '391';
        parts[34] = '389';
        return http.Response('v_r_hk00700="${parts.join('~')}";', 200);
      }
      await Future<void>.delayed(const Duration(milliseconds: 60));
      return http.Response(
        jsonEncode({
          'data': {
            'f57': '00700',
            'f58': 'test HK',
            'f43': 392.4,
            'f60': 389,
            'f46': 390,
            'f47': 100000,
            'f86':
                now
                    .subtract(const Duration(minutes: 15))
                    .millisecondsSinceEpoch ~/
                1000,
          },
        }),
        200,
      );
    });
    addTearDown(client.close);
    final service = MarketDataService.forTesting(client);
    final quotes = await Future.wait([
      service.fetchSingleStockRealtimeQuote('00700'),
      service.fetchSingleStockRealtimeQuote('00700'),
    ]);
    expect(txCalls, 1);
    expect(requestedSymbol, '/q=r_hk00700');
    expect(
      quotes.every((q) => q?.price == 390.6),
      isTrue,
      reason:
          '${quotes.map((q) => "${q?.price}/${q?.timestamp}").toList()} ${service.executionFeedStatus}',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.getAllSyncedStocks().single.price, 390.6);
    expect(service.getTencentPrefixSymbol('00700'), 'hk00700');
  });
}
