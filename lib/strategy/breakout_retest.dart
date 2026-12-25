import 'dart:math';
import '../market_models.dart' show DataSourceKind, MarketCandle;

enum RetestOutcome { none, held, failed }

class BreakoutRetest {
  static const skill = '放量突破回踩确认';
  static const lookback = 12;

  static RetestOutcome evaluate(List<MarketCandle> bars, DateTime asOf) {
    if (bars.length < lookback + 2) return RetestOutcome.none;
    final window = bars.sublist(bars.length - lookback - 2);
    final last = window.last;
    final interval = last.closeTime.difference(last.openTime);
    if (last.symbol.isEmpty ||
        last.closeTime.isAfter(asOf) ||
        (interval != const Duration(minutes: 5) &&
            interval != const Duration(minutes: 15))) {
      return RetestOutcome.none;
    }
    for (var i = 0; i < window.length; i++) {
      final bar = window[i];
      if (!bar.isComplete ||
          !bar.isValid ||
          bar.volume <= 0 ||
          (bar.source != DataSourceKind.live &&
              bar.source != DataSourceKind.cache) ||
          bar.market != last.market ||
          bar.symbol != last.symbol ||
          bar.adjustment != last.adjustment ||
          bar.closeTime.difference(bar.openTime) != interval ||
          (i > 0 && bar.openTime.isBefore(window[i - 1].closeTime)))
        return RetestOutcome.none;
    }
    final history = window.take(lookback);
    final breakout = window[lookback];
    if (breakout.openTime != history.last.closeTime ||
        last.openTime != breakout.closeTime) {
      return RetestOutcome.none;
    }
    final ceiling = history.map((b) => b.high).reduce(max);
    final meanVolume =
        history.fold<double>(0, (sum, b) => sum + b.volume) / lookback;
    if (breakout.close <= ceiling ||
        breakout.close <= breakout.open ||
        breakout.volume < 1.5 * meanVolume) {
      return RetestOutcome.none;
    }
    if (last.close < ceiling && last.volume >= meanVolume)
      return RetestOutcome.failed;
    if (last.low <= ceiling &&
        last.close >= ceiling &&
        last.close >= last.open &&
        last.volume < breakout.volume) {
      return RetestOutcome.held;
    }
    return RetestOutcome.none;
  }
}
