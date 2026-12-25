import '../market_models.dart';
import 'exchange_calendar.dart';

class CompletedDailyBars {
  static List<MarketCandle> forAShare(
    Iterable<MarketCandle> input,
    String symbol,
    DateTime now,
  ) {
    final byDate = <DateTime, MarketCandle>{};
    for (final bar in input) {
      if (bar.symbol != symbol ||
          bar.market != MarketRegion.aShare ||
          !bar.isValid ||
          !bar.isComplete ||
          bar.closeTime.isAfter(now) ||
          bar.closeTime.difference(bar.openTime) < const Duration(hours: 4) ||
          (bar.source != DataSourceKind.live &&
              bar.source != DataSourceKind.cache)) {
        continue;
      }
      final local = ExchangeCalendar.localDateTime(bar.market, bar.closeTime);
      if (local.hour != 15 ||
          local.minute != 0 ||
          !ExchangeCalendar.isTradingDate(bar.market, local))
        continue;
      byDate[DateTime.utc(local.year, local.month, local.day)] = bar;
    }
    return byDate.values.toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
  }

  static bool coversPreviousSession(List<MarketCandle> bars, DateTime now) {
    if (bars.isEmpty) return false;
    const region = MarketRegion.aShare;
    final local = ExchangeCalendar.localDateTime(region, now);
    for (var offset = 1; offset <= 14; offset++) {
      final date = DateTime.utc(local.year, local.month, local.day - offset);
      if (ExchangeCalendar.isTradingDate(region, date)) {
        final last = ExchangeCalendar.localDateTime(
          region,
          bars.last.closeTime,
        );
        return !DateTime.utc(last.year, last.month, last.day).isBefore(date);
      }
    }
    return false;
  }
}
