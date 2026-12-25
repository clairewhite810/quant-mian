import 'dart:math';

import '../market_models.dart';

class CandleAnalysis {
  final int count;
  final double ema5,
      ema20,
      rsi,
      atr,
      efficiency,
      volumeRatio,
      support,
      resistance;
  final String trend;
  const CandleAnalysis(
    this.count,
    this.ema5,
    this.ema20,
    this.rsi,
    this.atr,
    this.efficiency,
    this.volumeRatio,
    this.support,
    this.resistance,
    this.trend,
  );
  static CandleAnalysis? evaluate(List<MarketCandle> input, {DateTime? now}) {
    final clock = (now ?? DateTime.now()).toUtc();
    final unique = <int, MarketCandle>{};
    for (final c in input) {
      if (c.isValid &&
          c.isComplete &&
          !c.closeTime.isAfter(clock) &&
          (c.source == DataSourceKind.live ||
              c.source == DataSourceKind.cache)) {
        unique[c.closeTime.millisecondsSinceEpoch] = c;
      }
    }
    final bars = unique.values.toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    if (bars.length < 20) return null;
    if (bars.any((c) =>
        c.symbol != bars.first.symbol ||
        c.market != bars.first.market ||
        c.adjustment != bars.first.adjustment)) return null;
    final recent = bars.sublist(bars.length - 15);
    double gains = 0, losses = 0, path = 0;
    for (var i = 1; i < recent.length; i++) {
      final change = recent[i].close - recent[i - 1].close;
      gains += max(0, change);
      losses += max(0, -change);
      path += change.abs();
    }
    final rsi = gains + losses == 0 ? 50.0 : 100 * gains / (gains + losses);
    final ema5 = MarketCandle.calculateEma(bars, 5),
        ema20 = MarketCandle.calculateEma(bars, 20);
    final volumes = bars.sublist(bars.length - 20, bars.length - 1);
    final avgVolume =
        volumes.fold<double>(0, (v, c) => v + c.volume) / volumes.length;
    return CandleAnalysis(
      bars.length,
      ema5,
      ema20,
      rsi,
      MarketCandle.calculateAtr(bars),
      path > 0 ? (recent.last.close - recent.first.close).abs() / path : 0,
      avgVolume > 0 ? bars.last.volume / avgVolume : 0,
      recent.map((c) => c.low).reduce(min),
      recent.map((c) => c.high).reduce(max),
      ema5 > ema20 && bars.last.close >= ema20
          ? '上升'
          : ema5 < ema20 && bars.last.close < ema20
              ? '下降'
              : '震荡',
    );
  }

  String get summary => '$count根完整K线 · $trend\n'
      'EMA5 ${ema5.toStringAsFixed(3)} / EMA20 ${ema20.toStringAsFixed(3)} · RSI14 ${rsi.toStringAsFixed(1)}\n'
      'ATR14 ${atr.toStringAsFixed(3)} · 趋势效率 ${(efficiency * 100).toStringAsFixed(0)}% · 成交量比 ${volumeRatio.toStringAsFixed(2)}\n'
      '近15根支撑 ${support.toStringAsFixed(3)} / 阻力 ${resistance.toStringAsFixed(3)}（历史区间，可能突破）';
}

/// Decide whether the five-minute feed needs a fallback before entry checks.
bool hasRecentFiveMinuteBars(
  Iterable<MarketCandle> input,
  DateTime now, {
  int minimum = 20,
}) {
  final closes = <DateTime>{};
  for (final bar in input) {
    if (bar.isComplete &&
        bar.isValid &&
        !bar.closeTime.isAfter(now) &&
        bar.closeTime.difference(bar.openTime) == const Duration(minutes: 5) &&
        (bar.source == DataSourceKind.live ||
            bar.source == DataSourceKind.cache)) {
      closes.add(bar.closeTime);
    }
  }
  final cutoff = now.subtract(const Duration(minutes: 15));
  return closes.length >= minimum &&
      closes.any((time) => !time.isBefore(cutoff));
}

/// Aggregate genuine completed one-minute bars only. Missing minutes never
/// become fabricated OHLCV; the whole incomplete five-minute bucket is omitted.
List<MarketCandle> aggregateFiveMinutes(
  List<MarketCandle> input,
  DateTime now,
) {
  final buckets = <int, Map<int, MarketCandle>>{};
  for (final c in input) {
    if (!c.isValid ||
        !c.isComplete ||
        c.closeTime.isAfter(now.toUtc()) ||
        c.closeTime.difference(c.openTime) != const Duration(minutes: 1) ||
        (c.source != DataSourceKind.live && c.source != DataSourceKind.cache))
      continue;
    final minute = c.openTime.millisecondsSinceEpoch ~/ 60000;
    buckets.putIfAbsent(minute ~/ 5, () => {})[minute] = c;
  }
  final result = <MarketCandle>[];
  for (final entry in buckets.entries) {
    if (entry.value.length != 5) continue;
    final bars = entry.value.values.toList()
      ..sort((a, b) => a.openTime.compareTo(b.openTime));
    if (bars.any(
      (c) =>
          c.symbol != bars.first.symbol ||
          c.market != bars.first.market ||
          c.adjustment != bars.first.adjustment,
    )) continue;
    result.add(
      MarketCandle(
        symbol: bars.first.symbol,
        market: bars.first.market,
        openTime: bars.first.openTime,
        closeTime: bars.last.closeTime,
        open: bars.first.open,
        high: bars.map((c) => c.high).reduce(max),
        low: bars.map((c) => c.low).reduce(min),
        close: bars.last.close,
        volume: bars.fold<double>(0, (v, c) => v + c.volume),
        source: bars.first.source,
        adjustment: bars.first.adjustment,
      ),
    );
  }
  result.sort((a, b) => a.closeTime.compareTo(b.closeTime));
  return result;
}
