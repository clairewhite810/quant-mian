/// One row per completed RMB position, using the user's broker-confirmed
/// weighted fills and total fees. IDs are local review references.
class ClosedTradeReview {
  final int trades, wins, losses, grossWinnersLostToFees;
  final double profits, lossAmount, totalFees;
  const ClosedTradeReview._(this.trades, this.wins, this.losses, this.profits,
      this.lossAmount, this.totalFees, this.grossWinnersLostToFees);
  double get net => profits - lossAmount;
  double? get meanNet => trades == 0 ? null : net / trades;
  double? get breakEvenRateAmongDecisiveTrades {
    if (wins == 0 || losses == 0) return null;
    final averageLoss = lossAmount / losses;
    return 100 * averageLoss / (profits / wins + averageLoss);
  }

  static BigInt? _scaledMoney(String text) {
    if (!RegExp(r'^\d{1,15}(?:\.\d{1,8})?$').hasMatch(text)) return null;
    final parts = text.split('.');
    final fraction = parts.length == 2 ? parts.last : '';
    return BigInt.parse(parts.first + fraction.padRight(8, '0'));
  }

  static ClosedTradeReview parse(String source) {
    final ids = <String>{};
    var wins = 0, losses = 0, grossWinnersLostToFees = 0;
    var scaledFees = BigInt.zero;
    var profits = 0.0, lossAmount = 0.0;
    final rows = source.split('\n');
    for (var i = 0; i < rows.length; i++) {
      final line = rows[i].trim();
      if (line.isEmpty) continue;
      final cells = line.split(RegExp('[,，\t]')).map((s) => s.trim()).toList();
      if (cells.length != 6 ||
          cells[0].isEmpty ||
          !RegExp(r'^\d{6}$').hasMatch(cells[1])) {
        throw FormatException('第 ${i + 1} 行需要编号、六位代码、股数、买入均价、卖出均价、双边总费用');
      }
      if (!ids.add(cells[0])) throw FormatException('第 ${i + 1} 行编号重复');
      final shares = int.tryParse(cells[2]);
      final buy = _scaledMoney(cells[3]),
          sell = _scaledMoney(cells[4]),
          fees = _scaledMoney(cells[5]);
      if (shares == null ||
          shares <= 0 ||
          buy == null ||
          buy <= BigInt.zero ||
          sell == null ||
          sell <= BigInt.zero ||
          fees == null) {
        throw FormatException('第 ${i + 1} 行的数量、成交均价或费用无效');
      }
      final amount = (sell - buy) * BigInt.from(shares) - fees;
      scaledFees += fees;
      final cents =
          (amount.abs() + BigInt.from(500000)) ~/ BigInt.from(1000000);
      if (cents.bitLength > 52) throw FormatException('第 ${i + 1} 行金额超出范围');
      final pnl = amount.sign.toInt() * cents.toInt() / 100;
      if (pnl > 0) {
        wins++;
        profits += pnl;
      } else if (pnl < 0) {
        losses++;
        lossAmount -= pnl;
        if (sell > buy) grossWinnersLostToFees++;
      }
    }
    return ClosedTradeReview._(ids.length, wins, losses, profits, lossAmount,
        scaledFees.toDouble() / 1e8, grossWinnersLostToFees);
  }
}
