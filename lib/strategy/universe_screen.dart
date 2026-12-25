import 'dart:math';
import '../market_models.dart';

class UniverseScreenInput {
  final List<MarketStockItem> stocks;
  final DateTime now;
  final double cash, equity;
  final double maxSinglePositionRatio;
  const UniverseScreenInput(
    this.stocks,
    this.now,
    this.cash,
    this.equity, {
    this.maxSinglePositionRatio = 0.75,
  });
}

class UniverseScreenResult {
  final List<MarketStockItem> stocks;
  final Map<String, int> rejected;
  const UniverseScreenResult(this.stocks, this.rejected);
}

/// Runs on a worker isolate. Coarse filtering/ranking never blocks chart paint.
/// Full quote, signal, account and broker checks still run for each final order.
UniverseScreenResult screenUniverse(UniverseScreenInput input) {
  final rejected = <String, int>{},
      groups = <MarketRegion, List<MarketStockItem>>{};
  for (final s in input.stocks) {
    String? why;
    if (!MarketTradingStatus.isAssetTradableNow(s.code,
        customUtcNow: input.now))
      why = '所属市场休市';
    else if (!s.isValidPrice ||
        s.volume <= 0 ||
        s.source == DataSourceKind.demo ||
        s.source == DataSourceKind.unknown)
      why = '行情不可用';
    else if (s.isJunkOrStStock)
      why = '标的风险过滤';
    else if (IntradayPolicy.minimumBuyDebit(s.code, s.price) >
        min(IntradayPolicy.deployableCash(input.cash),
            input.equity * input.maxSinglePositionRatio)) why = '单票资金不足最小交易单位';
    if (why != null) {
      rejected.update(why, (v) => v + 1, ifAbsent: () => 1);
      continue;
    }
    groups.putIfAbsent(s.region, () => []).add(s);
  }
  final result = <MarketStockItem>[];
  for (final group in groups.values) {
    group.sort((a, b) {
      if (a.isT0 != b.isT0) return a.isT0 ? -1 : 1;
      return b.shortTermLargeProfitScore.compareTo(a.shortTermLargeProfitScore);
    });
    result.addAll(group);
  }
  return UniverseScreenResult(result, rejected);
}
