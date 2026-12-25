import 'dart:async';

import '../market_models.dart';

/// Independent feeds race; a slow/delayed preferred feed never holds up a live one.
class QuoteRace {
  static bool usableFor(
    String symbol,
    MarketStockItem? quote, {
    required DateTime now,
    OrderAction? action,
  }) =>
      quote != null &&
      quote.code == symbol &&
      quote.region == MarketRules.resolveRegion(symbol) &&
      quote.volume.isFinite &&
      quote.volume > 0 &&
      (const MarketDataValidator()
              .validateQuote(quote, requireLiveSource: true, now: now)
              .accepted ||
          MarketDataValidator.isSessionOpenOrderBookLive(quote, now: now)) &&
      (action == null || IntradayPolicy.simulatedFillPrice(quote, action) != null);

  static String _unusableReason(
    String symbol,
    MarketStockItem? quote,
    DateTime now,
    OrderAction? action,
  ) {
    if (quote == null) return '无返回报价';
    if (quote.code != symbol || quote.region != MarketRules.resolveRegion(symbol)) {
      return '代码或市场不匹配';
    }
    if (quote.timestamp.millisecondsSinceEpoch <= 0) return '缺少行情时间';
    final validation = const MarketDataValidator()
        .validateQuote(quote, requireLiveSource: true, now: now);
    if (validation.errors.contains('quote_stale')) {
      return '报价已过 ${now.difference(quote.timestamp).inSeconds} 秒';
    }
    if (!validation.accepted) return '非实时或无效报价';
    if (!quote.volume.isFinite || quote.volume <= 0) return '无有效成交量';
    return action == OrderAction.sell ? '盘口缺少可用买价' : '盘口不可用于撮合';
  }

  static Future<MarketStockItem?> fetch(
    String symbol,
    Map<String, Future<MarketStockItem?> Function()> sources, {
    DateTime Function()? clock,
    void Function(String, String)? onResult,
    Duration timeout = const Duration(seconds: 4),
    OrderAction? action,
    bool preferOrderBook = false,
  }) {
    final result = Completer<MarketStockItem?>();
    final now = clock ?? DateTime.now;
    var remaining = sources.length;
    MarketStockItem? newest;
    MarketStockItem? newestWithBook;
    if (remaining == 0) return Future.value(null);
    for (final entry in sources.entries) {
      Future<MarketStockItem?>.sync(entry.value)
          .timeout(timeout)
          .then(
            (quote) {
              final validSymbol = quote != null &&
                  quote.code == symbol &&
                  quote.region == MarketRules.resolveRegion(symbol);
              if (validSymbol && quote.isValidPrice &&
                  !quote.timestamp.isAfter(now().toUtc().add(const Duration(seconds: 5)))) {
                if (newest == null ||
                    quote.timestamp.isAfter(newest!.timestamp) ||
                    (quote.timestamp.isAtSameMomentAs(newest!.timestamp) &&
                        quote.hasRealOrderBook &&
                        !newest!.hasRealOrderBook)) {
                  newest = quote;
                }
                if (quote.hasRealOrderBook &&
                    (newestWithBook == null ||
                        quote.timestamp.isAfter(newestWithBook!.timestamp))) {
                  newestWithBook = quote;
                }
              }
              final checkedAt = now().toUtc();
              final usable = usableFor(symbol, quote, now: checkedAt, action: action);
              onResult?.call(
                entry.key,
                usable ? '正常' : _unusableReason(symbol, quote, checkedAt, action),
              );
              final readyToComplete =
                  usable && (!preferOrderBook || (quote != null && quote.hasRealOrderBook));
              if (readyToComplete && !result.isCompleted) result.complete(quote);
            },
            onError: (Object error, StackTrace stack) {
              onResult?.call(
                entry.key,
                error is TimeoutException
                    ? '请求超时'
                    : '请求失败：${error.runtimeType}',
              );
            },
          )
          .whenComplete(() {
            remaining--;
            if (remaining == 0 && !result.isCompleted) {
              if (preferOrderBook && newestWithBook != null) {
                result.complete(newestWithBook);
              } else {
                result.complete(newest);
              }
            }
          });
    }
    return result.future;
  }
}
