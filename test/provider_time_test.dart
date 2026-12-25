import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market/provider_time.dart';
import 'package:quant_app/market_models.dart';

void main() {
  test('actual mainland compact and HK slash formats are parsed', () {
    expect(
      ProviderTime.tencent('20261110142333', MarketRegion.aShare),
      DateTime.utc(2026, 11, 10, 6, 23, 33),
    );
    expect(
      ProviderTime.tencent('2026/11/10 14:08:30', MarketRegion.hkShare),
      DateTime.utc(2026, 11, 10, 6, 8, 30),
    );
  });
  test('US provider wall clock converts summer and winter to UTC', () {
    expect(
      ProviderTime.tencent('2026-11-09 16:00:01', MarketRegion.usShare),
      DateTime.utc(2026, 11, 9, 21, 0, 1),
    );
    expect(
      ProviderTime.tencent('2026-07-06 16:00:00', MarketRegion.usShare),
      DateTime.utc(2026, 7, 6, 20),
    );
  });
  test('invalid or ambiguous timestamp never becomes current time', () {
    for (final value in ['', '20260230120000', '20261110256000', '-8.23']) {
      expect(
        ProviderTime.tencent(value, MarketRegion.aShare),
        ProviderTime.unknown,
      );
    }
    expect(
      ProviderTime.tencent('2026-11-01 01:30:00', MarketRegion.usShare),
      ProviderTime.unknown,
    );
    expect(
      ProviderTime.tencent('2026-03-08 02:30:00', MarketRegion.usShare),
      ProviderTime.unknown,
    );
    expect(ProviderTime.epoch(-8.23), ProviderTime.unknown);
  });
  test('epoch seconds and milliseconds agree', () {
    expect(ProviderTime.epoch(1794292207), ProviderTime.epoch(1794292207000));
  });
  test(
    'Sina regular quote does not use refreshed receipt or postmarket time',
    () {
      final fields = List.filled(30, '');
      fields[3] = '2026-11-10 09:30:10';
      fields[24] = 'Nov 09 07:59PM EST';
      fields[25] = 'Nov 09 04:00PM EST';
      fields[29] = '2026';
      expect(ProviderTime.sinaRegular(fields), DateTime.utc(2026, 11, 9, 21));
      fields[25] = 'unknown';
      expect(ProviderTime.sinaRegular(fields), ProviderTime.unknown);
    },
  );
}
