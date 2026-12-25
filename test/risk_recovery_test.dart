import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/risk/account_risk_state.dart';

void main() {
  final first = DateTime.utc(2026, 11, 12, 8);
  AccountRiskState step(
    Map<String, dynamic> old,
    double value,
    DateTime time, {
    bool flat = true,
  }) => AccountRiskState.advance(
    previous: old,
    equity: value,
    capital: 10000,
    flat: flat,
    now: time,
  );
  test(
    'daily latch persists through restart, clears at next 16:00 Beijing',
    () {
      var s = step({}, 10000, first);
      s = step(s.data, 9600, first.add(const Duration(hours: 1)));
      expect(s.halted, isTrue);
      expect(
        step(s.data, 10010, first.add(const Duration(hours: 23))).halted,
        isTrue,
      );
      s = step(s.data, 9600, first.add(const Duration(days: 1)));
      expect(s.halted, isFalse);
      expect(s.start, 9600);
    },
  );
  test(
    'deep drawdown releases only after 24 hours flat, retains historical peak',
    () {
      var s = step({}, 10000, first);
      s = step(s.data, 9100, first);
      expect(s.halted, isTrue);
      expect(
        step(s.data, 9100, first.add(const Duration(hours: 23))).halted,
        isTrue,
      );
      expect(
        step(
          s.data,
          9100,
          first.add(const Duration(days: 2)),
          flat: false,
        ).halted,
        isTrue,
      );
      s = step(s.data, 9100, first.add(const Duration(days: 7)));
      expect(s.halted, isFalse);
      expect(s.riskMultiplier, .25);
      expect(s.data['lifetimePeak'], 10000);
      expect(s.peak, 9100);
      s = step(s.data, 8800, first.add(const Duration(days: 7, hours: 1)));
      expect(
        s.halted,
        isTrue,
        reason: 'new losses must trip the original 3% limit',
      );
    },
  );
  test('legacy daily bool migrates without erasing account losses', () {
    final old = {
      'capital': 10000,
      'cycle': '2026-11-12',
      'start': 10260,
      'peak': 10260,
      'halted': true,
    };
    final s = step(old, 9940.14, DateTime.utc(2026, 11, 16, 2));
    expect(s.halted, isFalse);
    expect(s.start, 9940.14);
    expect(s.data['lifetimePeak'], 10260);
  });
  test('legacy deep drawdown cannot skip cooldown during upgrade', () {
    final s = step(
      {
        'capital': 10000,
        'cycle': '2026-11-12',
        'start': 10000,
        'peak': 11000,
        'halted': true,
      },
      9940.14,
      first.add(const Duration(days: 7)),
    );
    expect(s.halted, isTrue);
    expect(s.data['until'], isNotNull);
  });

  test('deep drawdown takes priority during a daily pause and keeps its timer', () {
    final friday = DateTime.utc(2026, 11, 27, 8);
    final monday = DateTime.utc(2026, 11, 30, 2, 6);
    var s = step({}, 10600, friday);
    s = step(s.data, 10200, friday.add(const Duration(hours: 1)), flat: false);
    expect(s.data['kind'], 'daily');
    final breached = friday.add(const Duration(hours: 2));
    s = step(s.data, 9700, breached, flat: false);
    final until = breached.add(const Duration(days: 1)).toIso8601String();
    expect(s.data['kind'], 'drawdown');
    expect(s.data['until'], until);
    expect(s.data['equity'], 9700);
    s = step(s.data, 9800, monday, flat: false);
    expect(s.halted, isTrue);
    expect(s.data['until'], until);
    expect(s.reason, contains('冷却已结束'));
    expect(s.peak, 10600);
    s = step(s.data, 9800, monday);
    expect(s.halted, isFalse);
    expect(s.riskMultiplier, .25);
  });

  test('the first breach on Monday still uses the saved account high', () {
    final friday = DateTime.utc(2026, 11, 27, 8);
    final monday = DateTime.utc(2026, 11, 30, 2, 6, 23);
    var s = step({}, 10600, friday);
    s = step(s.data, 9700, monday, flat: false);
    expect(s.start, 9700);
    expect(s.peak, 10600);
    expect(s.halted, isTrue);
    expect(s.data['until'], '2026-12-01T02:06:23.000Z');
  });
}
