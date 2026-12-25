import '../market_models.dart';

/// Rotate independently within each ranked list so both T+0 and T+1
/// get early checks when the scan runs out of time.
class CandidateRotation {
  final _offsets = <bool, int>{};

  static bool deferSecondT0({
    required int opened,
    required int openedT1,
    required int checkedT1,
    required int eligibleT1,
  }) => opened == 1 && openedT1 == 0 && checkedT1 < eligibleT1;

  Iterable<MarketStockItem> schedule(List<MarketStockItem> ranked) sync* {
    final t0 = ranked.where((stock) => stock.isT0).toList();
    final t1 = ranked.where((stock) => !stock.isT0).toList();
    var usedT0 = 0, usedT1 = 0;
    while (usedT0 < t0.length || usedT1 < t1.length) {
      if (usedT1 < t1.length) {
        final offset = _offsets[false] ?? 0;
        _offsets[false] = (offset + 1) % t1.length;
        usedT1++;
        yield t1[offset % t1.length];
      }
      if (usedT0 < t0.length) {
        final offset = _offsets[true] ?? 0;
        _offsets[true] = (offset + 1) % t0.length;
        usedT0++;
        yield t0[offset % t0.length];
      }
    }
  }
}
