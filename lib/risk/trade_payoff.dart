import '../market_models.dart';

/// Cash outcomes for a long position at two specified exit levels.
class TradePayoff {
  static double minimumTakeProfit(PositionItem position, int shares) =>
      (position.costPrice * shares * .001).clamp(1.0, double.infinity);

  static double realizedNet(
    PositionItem position,
    int shares,
    double fill,
    double sellFee,
  ) => (fill - position.costPrice) * shares -
      position.estimatedEntryFee * shares / position.totalShares - sellFee;

  /// Reference price before sell-side slippage for a specified net outcome.
  static double referenceForNet(
    PositionItem position,
    int shares,
    double net,
  ) {
    if (shares <= 0 || position.totalShares <= 0) return 0;
    final allocatedBuyFee = position.estimatedEntryFee * shares / position.totalShares;
    var fill = position.costPrice + (allocatedBuyFee + net) / shares;
    for (var i = 0; i < 5; i++) {
      final sellFee = const SimulationFeeModel().calculate(
        action: OrderAction.sell, referencePrice: fill,
        shares: shares, symbol: position.symbol,
      ).explicitFee;
      fill = position.costPrice + (allocatedBuyFee + sellFee + net) / shares;
    }
    return fill / (1 - IntradayPolicy.slippageRate);
  }

  final double buyFee, netReward, netRisk, targetCosts;
  const TradePayoff._(
      this.buyFee, this.netReward, this.netRisk, this.targetCosts);

  double? get breakEvenWinRate => netReward > 0 && netRisk > 0
      ? 100 * netRisk / (netReward + netRisk)
      : null;

  static TradePayoff estimate({
    required String symbol,
    required int shares,
    required double entryFill,
    required double targetQuote,
    required double stopQuote,
    required double signalPrice,
  }) {
    const fees = SimulationFeeModel();
    double fee(OrderAction side, double price) => fees
        .calculate(
          action: side,
          referencePrice: price,
          shares: shares,
          symbol: symbol,
        )
        .explicitFee;
    final buyFee = fee(OrderAction.buy, entryFill);
    final targetFill = targetQuote * (1 - IntradayPolicy.slippageRate);
    final targetFees = buyFee + fee(OrderAction.sell, targetFill);
    return TradePayoff._(
      buyFee,
      (targetFill - entryFill) * shares - targetFees,
      lossAtStop(
          symbol: symbol,
          shares: shares,
          entryFill: entryFill,
          stopQuote: stopQuote,
          buyFee: buyFee),
      targetFees +
          ((entryFill - signalPrice) + (targetQuote - targetFill)) * shares,
    );
  }

  static double lossAtStop({
    required String symbol,
    required int shares,
    required double entryFill,
    required double stopQuote,
    required double buyFee,
  }) {
    final gap = MarketRules.isTPlusZero(symbol)
        ? 0.0
        : entryFill * IntradayPolicy.overnightGapReserve;
    final exit = (stopQuote - gap).clamp(0.0, stopQuote) *
        (1 - IntradayPolicy.slippageRate);
    return (entryFill - exit) * shares +
        buyFee +
        const SimulationFeeModel()
            .calculate(
                action: OrderAction.sell,
                referencePrice: exit,
                shares: shares,
                symbol: symbol)
            .explicitFee;
  }
}
