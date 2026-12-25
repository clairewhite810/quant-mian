import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/data/quote_race.dart';
import 'package:quant_app/market_models.dart';

void main() {
  final now = DateTime.utc(2026, 11, 13, 17);
  MarketStockItem quote(Duration age, {
    String code = 'STRR',
    List<double> bids = const [],
    List<double> asks = const [],
  }) =>
      MarketStockItem(
        code: code,
        name: 'US',
        price: 9,
        change: 1,
        changeAmount: .1,
        volume: 1000,
        volRatio: 1,
        high: 9.1,
        low: 8.9,
        open: 9,
        prevClose: 8.9,
        board: '美股核心',
        trend: '',
        region: MarketRegion.usShare,
        timestamp: now.subtract(age),
        bidPrices: bids,
        askPrices: asks,
        sourceRequestId: 'provider_request',
      );

  test(
    'fresh backup wins immediately even if preferred feed never responds',
    () async {
      final never = Completer<MarketStockItem?>();
      final result = await QuoteRace.fetch(
        'STRR',
        {
          'slow': () => never.future,
          'delayed': () async => quote(const Duration(minutes: 15)),
          'live': () async => quote(const Duration(seconds: 1)),
        },
        clock: () => now,
        timeout: const Duration(milliseconds: 30),
      );
      expect(result!.timestamp, now.subtract(const Duration(seconds: 1)));
      never.complete(null);
    },
  );
  test(
    'all delayed returns original newest timestamp and remains untradeable',
    () async {
      final result = await QuoteRace.fetch('STRR', {
        'old': () async => quote(const Duration(minutes: 20)),
        'newer': () async => quote(const Duration(minutes: 15)),
      }, clock: () => now);
      expect(result!.timestamp, now.subtract(const Duration(minutes: 15)));
      expect(
        const MarketDataValidator()
            .validateQuote(result, now: now, requireLiveSource: true)
            .accepted,
        isFalse,
      );
    },
  );
  test(
    'wrong symbols and a failed feed cannot produce executable quote',
    () async {
      final result = await QuoteRace.fetch('STRR', {
        'wrong': () async => quote(Duration.zero, code: 'RIOT'),
        'failed': () => Future.error(StateError('offline')),
      }, clock: () => now);
      expect(result, isNull);
    },
  );
  test('sell quote waits for a backup bid when the first book has only asks', () async {
    final askOnly = quote(Duration.zero, asks: [9.01]);
    final backup = quote(const Duration(seconds: 1), bids: [8.99]);
    final result = await QuoteRace.fetch(
      'STRR',
      {
        'ask only': () async => askOnly,
        'backup with bid': () async {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          return backup;
        },
      },
      clock: () => now,
      action: OrderAction.sell,
    );
    expect(result, same(backup));
    expect(QuoteRace.usableFor('STRR', askOnly, now: now, action: OrderAction.sell),
        isFalse);
  });
}
