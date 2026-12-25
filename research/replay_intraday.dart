// Usage: dart research/replay_intraday.dart bars.json START END
//   [--compare-retest | --compare-trend | --compare-next-session]
//   [--daily=bars_daily.json] [--extra-slippage-bps=N] [--equity=N]
// Input: {symbol: [{day: Beijing five-minute close time, open, high, low, close, volume}]}.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../lib/market_models.dart';
import '../lib/risk/entry_planner.dart';
import '../lib/risk/exit_policy.dart';

List<MarketCandle> loadBars(
  String symbol,
  List<dynamic> rows, {
  bool daily = false,
}) {
  final byClose = <DateTime, MarketCandle>{};
  for (final row in rows) {
    final day = row['day'].toString();
    final close = DateTime.parse(
      daily ? '${day}T15:00:00+08:00' : "${day.replaceFirst(' ', 'T')}+08:00",
    ).toUtc();
    double field(String key) => double.parse(row[key].toString());
    final bar = MarketCandle(
      symbol: symbol,
      market: MarketRegion.aShare,
      openTime: close.subtract(
        daily
            ? const Duration(hours: 5, minutes: 30)
            : const Duration(minutes: 5),
      ),
      closeTime: close,
      open: field('open'),
      high: field('high'),
      low: field('low'),
      close: field('close'),
      volume: field('volume'),
      adjustment: AdjustmentMode.none,
    );
    if (!bar.isValid || byClose.containsKey(close)) {
      throw FormatException('Invalid or duplicate bar: $symbol $close');
    }
    byClose[close] = bar;
  }
  return byClose.values.toList()
    ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
}

Map<String, List<MarketCandle>> readBars(String path, {bool daily = false}) {
  final raw = jsonDecode(
    File(path).readAsStringSync().replaceFirst('\uFEFF', ''),
  ) as Map<String, dynamic>;
  return raw.map(
    (symbol, rows) =>
        MapEntry(symbol, loadBars(symbol, rows as List, daily: daily)),
  );
}

void main(List<String> args) {
  if (args.length < 3) {
    throw ArgumentError('Expected bars.json start-date end-date');
  }
  String? comparison, dailyPath;
  var extraSlippage = 0.0;
  var initialEquity = 10000.0;
  for (final option in args.skip(3)) {
    if (comparison == null &&
        const {
          '--compare-retest',
          '--compare-trend',
          '--compare-next-session',
        }.contains(option)) {
      comparison = option;
    } else if (dailyPath == null && option.startsWith('--daily=')) {
      dailyPath = option.substring('--daily='.length);
    } else if (option.startsWith('--equity=')) {
      initialEquity = double.parse(option.split('=').last);
      if (!initialEquity.isFinite || initialEquity <= 0) {
        throw ArgumentError.value(initialEquity, 'equity');
      }
    } else if (option.startsWith('--extra-slippage-bps=')) {
      final bps = double.parse(option.split('=').last);
      if (!bps.isFinite ||
          bps < 0 ||
          bps / 10000 + IntradayPolicy.slippageRate >= 1) {
        throw ArgumentError.value(bps, 'extra-slippage-bps');
      }
      extraSlippage = bps / 10000;
    } else {
      throw ArgumentError('Unknown or conflicting option: $option');
    }
  }
  final start = DateTime.parse('${args[1]}T00:00:00+08:00').toUtc();
  final end = DateTime.parse('${args[2]}T00:00:00+08:00')
      .toUtc()
      .add(const Duration(days: 1));
  if (!start.isBefore(end)) throw ArgumentError('End date precedes start date');
  final data = readBars(args.first);
  final daily = dailyPath == null
      ? const <String, List<MarketCandle>>{}
      : readBars(dailyPath, daily: true);
  Map<String, dynamic> run({
    bool useRetest = true,
    bool risingTrend = false,
    bool nextSessionTarget = false,
  }) => {
    'start': args[1],
    'end': args[2],
    'extraSlippageBps': extraSlippage * 10000,
      'initialEquityPerSymbol': initialEquity,
    ...replay(
      data,
      start,
      end,
      useRetest,
      daily: daily,
      requireRisingTrend: risingTrend,
      useNextSessionTarget: nextSessionTarget,
      extraSlippage: extraSlippage,
        initialEquity: initialEquity,
    ),
  };
  print(
    jsonEncode(switch (comparison) {
      '--compare-retest' => {
        'withoutRetest': run(useRetest: false),
        'withRetest': run(),
      },
      '--compare-trend' => {
        'baseline': run(),
        'risingTrend': run(risingTrend: true),
      },
      '--compare-next-session' => {
        'baseline': run(),
        'nextSessionTarget': run(nextSessionTarget: true),
      },
      _ => run(nextSessionTarget: dailyPath != null),
    }),
  );
}

Map<String, dynamic> replay(
  Map<String, List<MarketCandle>> data,
  DateTime start,
  DateTime end,
  bool useRetest, {
  Map<String, List<MarketCandle>> daily = const {},
  bool requireRisingTrend = false,
  bool useNextSessionTarget = false,
  double extraSlippage = 0,
  double initialEquity = 10000,
}) {
  final trades = <double>[];
  var referenceMove = 0.0, slippage = 0.0, paidFees = 0.0;
  final netByExit = <String, double>{};
  final rejections = <String, int>{};
  var samples = 0, accepted = 0, repriced = 0, unclosed = 0;
  final bySymbol = <String, int>{};
  final netBySymbol = <String, double>{};
  final markedNetBySymbol = <String, double>{};
  for (final entry in data.entries) {
    final symbol = entry.key;
    final t1 = !MarketRules.isTPlusZero(symbol);
    if (MarketRules.resolveRegion(symbol) != MarketRegion.aShare ||
        (t1 && !daily.containsKey(symbol))) {
      throw ArgumentError(
        'Use mainland symbols and supply daily bars for each T+1 instrument: $symbol',
      );
    }
    final bars = entry.value;
    var equity = initialEquity, highest = 0.0, entryReference = 0.0;
    double? priorClose, lastClose;
    DateTime? lastExitDay;
    final dailyBars = daily[symbol] ?? const <MarketCandle>[];
    MarketStockItem quoteAt(MarketCandle bar, double previousClose) =>
        MarketStockItem(
          code: symbol,
          name: symbol,
          price: bar.close,
          change: (bar.close / previousClose - 1) * 100,
          changeAmount: bar.close - previousClose,
          volume: bar.volume,
          volRatio: 0,
          high: bar.high,
          low: bar.low,
          open: bar.open,
          prevClose: previousClose,
          region: MarketRegion.aShare,
          board: t1 ? '沪深主板' : 'ETF',
          trend: '',
          timestamp: bar.closeTime,
        );
    var dailyEnd = 0;
    PositionItem? holding;
    final startCount = trades.length;
    const fees = SimulationFeeModel();
    for (var i = 1; i < bars.length; i++) {
      final b = bars[i], prev = bars[i - 1];
      if (prev.closeTime.year != b.closeTime.year ||
          prev.closeTime.month != b.closeTime.month ||
          prev.closeTime.day != b.closeTime.day) {
        // A missing session close cannot supply a previous close for entry.
        priorClose = prev.closeTime.hour == 7 && prev.closeTime.minute == 0
            ? prev.close
            : null;
      }
      if (!b.closeTime.isBefore(end)) break;
      if (b.closeTime.isBefore(start)) continue;
      lastClose = b.close;
      if (holding != null) highest = max(highest, b.high);
      if (i + 1 >= bars.length) break;
      final next = bars[i + 1];
      if (!next.closeTime.isBefore(end)) break;
      if (next.openTime != b.closeTime || b.volume <= 0 || next.volume <= 0)
        continue;
      samples++;
      if (holding != null) {
        final pos = PositionItem(
          symbol: symbol,
          name: symbol,
          costPrice: holding.costPrice,
          currentPrice: b.close,
          amount: holding.amount,
          buyTime: holding.buyTime,
          slotType: 'replay',
          atr: holding.atr,
          highestPriceSinceBuy: highest,
          entryFeeRemaining: holding.entryFeeRemaining,
        );
        final decision = ExitPolicy.evaluate(
          pos,
          now: b.closeTime,
          quote: quoteAt(b, priorClose ?? b.close),
        );
        if (decision.shouldExit) {
          final exit =
              next.open * (1 - IntradayPolicy.slippageRate - extraSlippage);
          final charges =
              pos.estimatedEntryFee +
              fees
                  .calculate(
                    action: OrderAction.sell,
                    referencePrice: exit,
                    shares: pos.totalShares,
                    symbol: symbol,
                  )
                  .explicitFee;
          final rawMove = (next.open - entryReference) * pos.totalShares;
          final fillMove = (exit - pos.costPrice) * pos.totalShares;
          final pnl = fillMove - charges;
          if (decision.reason.startsWith('止盈') &&
              pnl + 1e-8 < ExitPolicy.minimumProfitAtFill(
                pos, pos.totalShares, decision.reason,
              )) {
            continue;
          }
          referenceMove += rawMove;
          slippage += rawMove - fillMove;
          paidFees += charges;
          netByExit.update(
            decision.reason,
            (v) => v + pnl,
            ifAbsent: () => pnl,
          );
          trades.add(pnl);
          equity += pnl;
          holding = null;
          lastExitDay = DateTime.utc(
            b.closeTime.year,
            b.closeTime.month,
            b.closeTime.day,
          );
        }
        continue;
      }
      if (i < 39 || priorClose == null) continue;
      if (t1 &&
          lastExitDay ==
              DateTime.utc(
                b.closeTime.year,
                b.closeTime.month,
                b.closeTime.day,
              ))
        continue;
      while (dailyEnd < dailyBars.length &&
          dailyBars[dailyEnd].closeTime.isBefore(b.closeTime)) {
        dailyEnd++;
      }
      final quote = quoteAt(b, priorClose);
      if (quote.change < .08 || (t1 && quote.change > 8.5)) continue;
      final plan = EntryPlanner.evaluate(
        quote: quote,
        candles: bars.sublist(i - 39, i + 1),
        equity: equity,
        cash: equity,
        marketValue: 0,
        exposureLimit: 1,
        now: b.closeTime,
        dailyCandles: dailyBars.sublist(max(0, dailyEnd - 40), dailyEnd),
        useBreakoutRetest: useRetest,
        requireRisingTrend: requireRisingTrend,
        useNextSessionTarget: useNextSessionTarget,
      );
      if (!plan.accepted) {
        rejections.update(
          plan.rejection!,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
        continue;
      }
      accepted++;
      final fill =
          next.open * (1 + IntradayPolicy.slippageRate + extraSlippage);
      if (fill > plan.maxEntryPrice) {
        repriced++;
        continue;
      }
      highest = fill;
      entryReference = next.open;
      holding = PositionItem(
        symbol: symbol,
        name: symbol,
        costPrice: fill,
        currentPrice: fill,
        amount: plan.shares ~/ 100,
        buyTime: next.openTime,
        slotType: 'replay',
        atr: plan.atr,
      );
    }
    final closedNet = equity - initialEquity;
    var markedNet = closedNet;
    if (holding != null && lastClose != null) {
      unclosed++;
      final exit =
          lastClose * (1 - IntradayPolicy.slippageRate - extraSlippage);
      final sellFee = fees
          .calculate(
            action: OrderAction.sell,
            referencePrice: exit,
            shares: holding.totalShares,
            symbol: symbol,
          )
          .explicitFee;
      markedNet +=
          (exit - holding.costPrice) * holding.totalShares -
          holding.estimatedEntryFee -
          sellFee;
    }
    netBySymbol[symbol] = closedNet;
    markedNetBySymbol[symbol] = markedNet;
    bySymbol[symbol] = trades.length - startCount;
  }
  final total = trades.fold(0.0, (a, b) => a + b);
  final wins = trades.where((p) => p > 0).length;
  return {
    'eligibleBarPairs': samples,
    'plans': accepted,
    'overPriceLimit': repriced,
    'closes': trades.length,
    'wins': wins,
    'net': total,
    'markedNet': markedNetBySymbol.values.fold(0.0, (sum, net) => sum + net),
    'referenceMoveBeforeCosts': referenceMove,
    'modeledSlippage': slippage,
    'explicitFees': paidFees,
    'netByExit': netByExit,
    'meanNet': trades.isEmpty ? null : total / trades.length,
    'winRatePct': trades.isEmpty ? null : wins * 100 / trades.length,
    'openAtEnd': unclosed,
    'closesBySymbol': bySymbol,
    'netBySymbol': netBySymbol,
    'markedNetBySymbol': markedNetBySymbol,
    'rejections': rejections,
  };
}
