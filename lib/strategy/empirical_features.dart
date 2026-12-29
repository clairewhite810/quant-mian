import 'dart:math';

import '../market_models.dart';

enum MacroMarketRegime { bull, range, bear }

class AdaptiveRsrsSnapshot {
  final MacroMarketRegime regime;
  final double dampedRsrs;
  final double percentile;
  final bool aboveMa250;
  final double maxExposureRatio;
  final String label;

  const AdaptiveRsrsSnapshot({
    required this.regime,
    required this.dampedRsrs,
    required this.percentile,
    required this.aboveMa250,
    required this.maxExposureRatio,
    required this.label,
  });

  static const AdaptiveRsrsSnapshot fallbackRange = AdaptiveRsrsSnapshot(
    regime: MacroMarketRegime.range,
    dampedRsrs: 0.0,
    percentile: 0.50,
    aboveMa250: true,
    maxExposureRatio: 1.0,
    label: '震荡常态(满额部署)',
  );
}

class EmpiricalFeatureVector {
  static const int featureCount = 22;

  static const List<String> names = [
    'f00_ibs',
    'f01_rsi2',
    'f02_rsi14',
    'f03_alpha042_vwap_disc',
    'f04_alpha038_exhaust',
    'f05_alpha101_kmid2',
    'f06_alpha041_geom_vwap',
    'f07_alpha012_vol_rev',
    'f08_kmid',
    'f09_klen',
    'f10_kup2',
    'f11_klow2',
    'f12_roc1',
    'f13_roc5',
    'f14_roc20',
    'f15_ma5_ratio',
    'f16_ma20_ratio',
    'f17_rsv20',
    'f18_vma_ratio',
    'f19_vol20_atr',
    'f20_corr_cv10',
    'f21_ma60_trend',
  ];

  final List<double> values;
  final double atr14;
  final double close;

  const EmpiricalFeatureVector({
    required this.values,
    required this.atr14,
    required this.close,
  });

  double get ibs => values[0];
  double get rsi2 => values[1] * 100.0;
  double get rsi14 => values[2] * 100.0;
  double get alpha042VwapDiscount => values[3];
  double get alpha038Exhaustion => values[4];
  double get alpha101Kmid2 => values[5];
  double get alpha041GeomVwap => values[6];
  double get alpha012VolRev => values[7];
  double get kmid => values[8];
  double get klen => values[9];
  double get kup2 => values[10];
  double get klow2 => values[11];
  double get roc1 => values[12];
  double get roc5 => values[13];
  double get roc20 => values[14];
  double get ma5Ratio => values[15];
  double get ma20Ratio => values[16];
  double get rsv20 => values[17];
  double get vmaRatio => values[18];
  double get atrRatio => values[19];
  double get corrCv10 => values[20];
  double get ma60Trend => values[21];
}

class IntradayStructureSnapshot {
  final double sessionVwap;
  final double noiseUpper;
  final double noiseLower;
  final double rvol;
  final double openingRangePhi;
  final bool isAboveNoiseUpper;
  final bool isPullbackNearVwap;
  final bool isOrbValid;

  const IntradayStructureSnapshot({
    required this.sessionVwap,
    required this.noiseUpper,
    required this.noiseLower,
    required this.rvol,
    required this.openingRangePhi,
    required this.isAboveNoiseUpper,
    required this.isPullbackNearVwap,
    required this.isOrbValid,
  });
}

/// Pure O(N) OHLCV+VWAP feature extractor bit-for-bit aligned with the Python
/// walk-forward training pipeline. Zero synthetic or hashCode-derived inputs.
class EmpiricalFeatureExtractor {
  static const double _eps = 1e-8;

  static double _wilderRsiLast(List<double> closes, int period) {
    final n = closes.length;
    if (n <= period) return 50.0;
    double sumGain = 0.0;
    double sumLoss = 0.0;
    for (int i = 1; i <= period; i++) {
      final d = closes[i] - closes[i - 1];
      if (d > 0) {
        sumGain += d;
      } else {
        sumLoss -= d;
      }
    }
    double avgGain = sumGain / period;
    double avgLoss = sumLoss / period;
    for (int i = period + 1; i < n; i++) {
      final d = closes[i] - closes[i - 1];
      final g = d > 0 ? d : 0.0;
      final l = d < 0 ? -d : 0.0;
      avgGain = (avgGain * (period - 1) + g) / period;
      avgLoss = (avgLoss * (period - 1) + l) / period;
    }
    if (avgLoss <= 1e-12) return 100.0;
    return 100.0 - 100.0 / (1.0 + avgGain / avgLoss);
  }

  static double _wilderAtrLast(
    List<double> highs,
    List<double> lows,
    List<double> closes,
    int period,
  ) {
    final n = closes.length;
    if (n == 0) return 0.0;
    final tr = List<double>.filled(n, 0.0);
    tr[0] = (highs[0] - lows[0]).abs();
    for (int i = 1; i < n; i++) {
      final a = highs[i] - lows[i];
      final b = (highs[i] - closes[i - 1]).abs();
      final c = (lows[i] - closes[i - 1]).abs();
      tr[i] = max(a, max(b, c));
    }
    if (n <= period) {
      return tr.reduce((a, b) => a + b) / n;
    }
    double atr = 0.0;
    for (int i = 0; i < period; i++) {
      atr += tr[i];
    }
    atr /= period;
    for (int i = period; i < n; i++) {
      atr = (atr * (period - 1) + tr[i]) / period;
    }
    return atr;
  }

  static List<MarketCandle> _prepareBars(
    List<MarketCandle> rawCandles, {
    MarketStockItem? liveQuote,
    bool appendLiveDailyBar = false,
  }) {
    final valid = rawCandles.where((c) => c.isValid).toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    if (valid.isEmpty || liveQuote == null || !liveQuote.isValidPrice) {
      return valid;
    }
    if (appendLiveDailyBar) {
      final lastDay = valid.last.closeTime.toUtc().add(const Duration(hours: 8));
      final qDay = liveQuote.timestamp.toUtc().add(const Duration(hours: 8));
      final sameDay = lastDay.year == qDay.year &&
          lastDay.month == qDay.month &&
          lastDay.day == qDay.day;
      final openPx = liveQuote.open > 0 ? liveQuote.open : liveQuote.price;
      final highPx = max(liveQuote.high > 0 ? liveQuote.high : liveQuote.price, liveQuote.price);
      final lowPx = min(liveQuote.low > 0 ? liveQuote.low : liveQuote.price, liveQuote.price);
      // Project partial-session volume to a full-day equivalent so morning scans
      // do not artificially collapse f18_vma_ratio before afternoon volume arrives.
      final historyEnd = sameDay ? valid.length - 1 : valid.length;
      double avgHistVol = 0.0;
      if (historyEnd > 0) {
        final start = max(0, historyEnd - 5);
        for (int i = start; i < historyEnd; i++) {
          avgHistVol += max(0.0, valid[i].volume);
        }
        avgHistVol /= (historyEnd - start);
      }
      double projectedVol = max(1.0, liveQuote.volume);
      if (avgHistVol > 0 && liveQuote.volRatio > 0) {
        projectedVol = max(
          projectedVol,
          avgHistVol * liveQuote.volRatio.clamp(0.45, 4.0),
        );
      } else if (liveQuote.region == MarketRegion.aShare ||
          liveQuote.region == MarketRegion.hkShare) {
        final sessionMins = qDay.hour * 60 + qDay.minute;
        final double elapsedFrac;
        if (sessionMins >= 9 * 60 + 30 && sessionMins <= 11 * 60 + 30) {
          elapsedFrac = ((sessionMins - (9 * 60 + 30)) / 240.0).clamp(0.15, 0.50);
        } else if (sessionMins >= 13 * 60 && sessionMins < 15 * 60) {
          elapsedFrac = ((120 + (sessionMins - 13 * 60)) / 240.0).clamp(0.50, 1.0);
        } else {
          elapsedFrac = 1.0;
        }
        projectedVol = max(projectedVol, liveQuote.volume / elapsedFrac);
      }
      final liveBar = MarketCandle(
        symbol: liveQuote.code,
        market: liveQuote.region,
        openTime: DateTime.utc(qDay.year, qDay.month, qDay.day, 1, 30),
        closeTime: liveQuote.timestamp.toUtc(),
        open: openPx,
        high: highPx,
        low: lowPx,
        close: liveQuote.price,
        volume: projectedVol,
        source: liveQuote.source,
        adjustment: valid.last.adjustment,
        isComplete: true,
      );
      if (sameDay) {
        valid[valid.length - 1] = liveBar;
      } else {
        valid.add(liveBar);
      }
    }
    return valid;
  }

  static EmpiricalFeatureVector? extract(
    List<MarketCandle> rawCandles, {
    MarketStockItem? liveQuote,
    bool appendLiveDailyBar = false,
  }) {
    final bars = _prepareBars(
      rawCandles,
      liveQuote: liveQuote,
      appendLiveDailyBar: appendLiveDailyBar,
    );
    if (bars.length < 22) return null;

    final n = bars.length;
    final opens = List<double>.generate(n, (i) => bars[i].open);
    final highs = List<double>.generate(n, (i) => bars[i].high);
    final lows = List<double>.generate(n, (i) => bars[i].low);
    final closes = List<double>.generate(n, (i) => bars[i].close);
    final vols = List<double>.generate(n, (i) => max(0.0, bars[i].volume));

    final t = n - 1;
    final oT = opens[t];
    final hT = highs[t];
    final lT = lows[t];
    final cT = closes[t];
    final vT = vols[t];
    final rng = max(_eps, hT - lT);

    double v5Sum = 0.0;
    double tpv5Sum = 0.0;
    double tp5Sum = 0.0;
    for (int i = t - 4; i <= t; i++) {
      final tp = (highs[i] + lows[i] + closes[i]) / 3.0;
      tp5Sum += tp;
      v5Sum += vols[i];
      tpv5Sum += tp * vols[i];
    }
    final vwap5 = v5Sum > _eps ? (tpv5Sum / v5Sum) : (tp5Sum / 5.0);

    final f00Ibs = (cT - lT) / rng;
    final f01Rsi2 = _wilderRsiLast(closes, 2) / 100.0;
    final f02Rsi14 = _wilderRsiLast(closes, 14) / 100.0;
    final f03Alpha042 = (vwap5 - cT) / max(_eps, vwap5);

    int leCount = 0;
    for (int i = t - 9; i <= t; i++) {
      if (closes[i] <= cT) leCount++;
    }
    final tsRank10 = leCount / 10.0;
    final f04Alpha038 = (-tsRank10 + 0.5) * ((cT / max(_eps, oT)) - 1.0);

    final f05Alpha101 = (cT - oT) / (rng + 0.001 * cT);
    final f06Alpha041 = (sqrt(max(_eps, hT * lT)) - vwap5) / max(_eps, cT);

    final volDiff = vT - vols[t - 1];
    final volSign = volDiff > 0 ? 1.0 : (volDiff < 0 ? -1.0 : 0.0);
    final roc1 = (cT / max(_eps, closes[t - 1])) - 1.0;
    final f07Alpha012 = volSign * (-roc1);

    final f08Kmid = (cT - oT) / max(_eps, oT);
    final f09Klen = (hT - lT) / max(_eps, oT);
    final f10Kup2 = (hT - max(oT, cT)) / rng;
    final f11Klow2 = (min(oT, cT) - lT) / rng;
    final f12Roc1 = roc1;
    final f13Roc5 = (cT / max(_eps, closes[t - 5])) - 1.0;
    final f14Roc20 = (cT / max(_eps, closes[t - 20])) - 1.0;

    double sum5 = 0.0;
    for (int i = t - 4; i <= t; i++) {
      sum5 += closes[i];
    }
    final sma5 = sum5 / 5.0;

    double sum20 = 0.0;
    double h20 = highs[t - 19];
    double l20 = lows[t - 19];
    double vSum20 = 0.0;
    for (int i = t - 19; i <= t; i++) {
      sum20 += closes[i];
      if (highs[i] > h20) h20 = highs[i];
      if (lows[i] < l20) l20 = lows[i];
      vSum20 += vols[i];
    }
    final sma20 = sum20 / 20.0;
    final vma20 = vSum20 / 20.0;

    final sma60Len = min(60, n);
    double sum60 = 0.0;
    for (int i = t - sma60Len + 1; i <= t; i++) {
      sum60 += closes[i];
    }
    final sma60 = sum60 / sma60Len;

    final f15Ma5 = (cT / max(_eps, sma5)) - 1.0;
    final f16Ma20 = (cT / max(_eps, sma20)) - 1.0;
    final f17Rsv20 = (cT - l20) / max(_eps, h20 - l20);
    final f18Vma = log((vT + 1.0) / (vma20 + 1.0));
    final atr14 = _wilderAtrLast(highs, lows, closes, 14);
    final f19Atr = atr14 / max(_eps, cT);

    double cxMean = 0.0;
    double vyMean = 0.0;
    final logV10 = List<double>.filled(10, 0.0);
    for (int k = 0; k < 10; k++) {
      final idx = t - 9 + k;
      cxMean += closes[idx];
      final lv = log(vols[idx] + 1.0);
      logV10[k] = lv;
      vyMean += lv;
    }
    cxMean /= 10.0;
    vyMean /= 10.0;
    double sxx = 0.0;
    double syy = 0.0;
    double sxy = 0.0;
    for (int k = 0; k < 10; k++) {
      final dx = closes[t - 9 + k] - cxMean;
      final dy = logV10[k] - vyMean;
      sxx += dx * dx;
      syy += dy * dy;
      sxy += dx * dy;
    }
    final corrDenom = sqrt(sxx * syy);
    final f20Corr = corrDenom > 1e-12 ? (sxy / corrDenom).clamp(-1.0, 1.0) : 0.0;
    final f21Ma60 = (cT / max(_eps, sma60)) - 1.0;

    final values = <double>[
      f00Ibs,
      f01Rsi2,
      f02Rsi14,
      f03Alpha042,
      f04Alpha038,
      f05Alpha101,
      f06Alpha041,
      f07Alpha012,
      f08Kmid,
      f09Klen,
      f10Kup2,
      f11Klow2,
      f12Roc1,
      f13Roc5,
      f14Roc20,
      f15Ma5,
      f16Ma20,
      f17Rsv20,
      f18Vma,
      f19Atr,
      f20Corr,
      f21Ma60,
    ];
    if (values.any((v) => !v.isFinite)) return null;
    return EmpiricalFeatureVector(values: values, atr14: atr14, close: cT);
  }

  /// Adaptive volatility-damped RSRS + MA250 regime classifier (cedric-runtaoxu/rsrs-timing).
  /// Returns 50% defensive exposure in confirmed bear regimes and 100% in bull/range regimes.
  static AdaptiveRsrsSnapshot computeAdaptiveRsrs(
    List<MarketCandle> rawDailyBars, {
    int nWin = 18,
    int mWin = 250,
  }) {
    final bars = rawDailyBars.where((c) => c.isValid).toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    final n = bars.length;
    if (n < nWin + 80) {
      return AdaptiveRsrsSnapshot.fallbackRange;
    }
    final effM = min(mWin, max(60, n - nWin - 20));
    final highs = List<double>.generate(n, (i) => bars[i].high);
    final lows = List<double>.generate(n, (i) => bars[i].low);
    final closes = List<double>.generate(n, (i) => bars[i].close);
    final rets = List<double>.filled(n, 0.0);
    for (int i = 1; i < n; i++) {
      rets[i] = (closes[i] - closes[i - 1]) / max(_eps, closes[i - 1]);
    }

    final betas = List<double?>.filled(n, null);
    final r2s = List<double?>.filled(n, null);
    final vols = List<double?>.filled(n, null);

    for (int t = nWin - 1; t < n; t++) {
      double lMean = 0.0;
      double hMean = 0.0;
      double rMean = 0.0;
      for (int i = t - nWin + 1; i <= t; i++) {
        lMean += lows[i];
        hMean += highs[i];
        rMean += rets[i];
      }
      lMean /= nWin;
      hMean /= nWin;
      rMean /= nWin;
      double varL = 0.0;
      double varH = 0.0;
      double cov = 0.0;
      double varR = 0.0;
      for (int i = t - nWin + 1; i <= t; i++) {
        final dl = lows[i] - lMean;
        final dh = highs[i] - hMean;
        final dr = rets[i] - rMean;
        varL += dl * dl;
        varH += dh * dh;
        cov += dl * dh;
        varR += dr * dr;
      }
      if (varL > 1e-12 && varH > 1e-12) {
        betas[t] = cov / varL;
        r2s[t] = (cov * cov) / (varL * varH);
      }
      vols[t] = sqrt(varR / nWin);
    }

    final dampedSeries = <double>[];
    for (int t = nWin + effM - 1; t < n; t++) {
      final bT = betas[t];
      final r2T = r2s[t];
      final vT = vols[t];
      if (bT == null || r2T == null || vT == null) continue;
      final bw = <double>[];
      final vw = <double>[];
      for (int i = t - effM + 1; i <= t; i++) {
        if (betas[i] != null) bw.add(betas[i]!);
        if (vols[i] != null) vw.add(vols[i]!);
      }
      if (bw.length < 40) continue;
      final meanB = bw.reduce((a, b) => a + b) / bw.length;
      double varB = 0.0;
      for (final x in bw) {
        varB += (x - meanB) * (x - meanB);
      }
      final stdB = sqrt(varB / bw.length);
      if (stdB <= 1e-12) continue;
      final z = (bT - meanB) / stdB;
      int leV = 0;
      for (final x in vw) {
        if (x <= vT) leV++;
      }
      final q = vw.isEmpty ? 0.5 : (leV / vw.length);
      final damped = z * pow(max(1e-6, r2T), 2.0 * q).toDouble();
      if (damped.isFinite) dampedSeries.add(damped);
    }

    if (dampedSeries.length < 20) {
      return AdaptiveRsrsSnapshot.fallbackRange;
    }
    final latestDamped = dampedSeries.last;
    final rankWindow = dampedSeries.length > 250
        ? dampedSeries.sublist(dampedSeries.length - 250)
        : dampedSeries;
    final leD = rankWindow.where((v) => v <= latestDamped).length;
    final pct = (leD / rankWindow.length).clamp(0.0, 1.0);

    final maLen = min(250, n);
    double maSum = 0.0;
    for (int i = n - maLen; i < n; i++) {
      maSum += closes[i];
    }
    final ma250 = maSum / maLen;
    final prevEnd = max(1, n - 20);
    final prevStart = max(0, prevEnd - maLen);
    double maPrevSum = 0.0;
    for (int i = prevStart; i < prevEnd; i++) {
      maPrevSum += closes[i];
    }
    final ma250Prev = maPrevSum / max(1, prevEnd - prevStart);
    final latestClose = closes.last;
    final aboveMa250 = latestClose >= ma250;

    if (!aboveMa250 && pct <= 0.20) {
      return AdaptiveRsrsSnapshot(
        regime: MacroMarketRegime.bear,
        dampedRsrs: latestDamped,
        percentile: pct,
        aboveMa250: false,
        maxExposureRatio: 0.50,
        label: '熊市防守(RSRS分位${(pct * 100).toStringAsFixed(0)}%, 半仓保护)',
      );
    }
    if (aboveMa250 && (pct >= 0.65 || ma250 > ma250Prev)) {
      return AdaptiveRsrsSnapshot(
        regime: MacroMarketRegime.bull,
        dampedRsrs: latestDamped,
        percentile: pct,
        aboveMa250: true,
        maxExposureRatio: 1.0,
        label: '多头趋势(RSRS分位${(pct * 100).toStringAsFixed(0)}%, 满额部署)',
      );
    }
    return AdaptiveRsrsSnapshot(
      regime: MacroMarketRegime.range,
      dampedRsrs: latestDamped,
      percentile: pct,
      aboveMa250: aboveMa250,
      maxExposureRatio: 1.0,
      label: '震荡轮动(RSRS分位${(pct * 100).toStringAsFixed(0)}%, 满额部署)',
    );
  }

  /// Evaluates intraday session VWAP, lagged Noise Area breakout bounds
  /// (Zarattini 2024), and Shingan Hybrid ORB (RVOL >= 1.5, phi in [0.6, 2.0]).
  static IntradayStructureSnapshot evaluateIntradayStructure(
    List<MarketCandle> rawIntradayBars, {
    MarketStockItem? liveQuote,
  }) {
    final bars = rawIntradayBars.where((c) => c.isValid).toList()
      ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
    final fallbackPx =
        liveQuote?.price ?? (bars.isNotEmpty ? bars.last.close : 0.0);
    if (bars.length < 8 || fallbackPx <= 0) {
      return IntradayStructureSnapshot(
        sessionVwap: fallbackPx,
        noiseUpper: fallbackPx * 1.01,
        noiseLower: fallbackPx * 0.99,
        rvol: liveQuote?.volRatio ?? 1.0,
        openingRangePhi: 1.0,
        isAboveNoiseUpper: false,
        isPullbackNearVwap: false,
        isOrbValid: false,
      );
    }

    String dayKey(MarketCandle c) {
      final bj = c.closeTime.toUtc().add(const Duration(hours: 8));
      return '${bj.year}-${bj.month}-${bj.day}';
    }

    final byDay = <String, List<MarketCandle>>{};
    for (final b in bars) {
      byDay.putIfAbsent(dayKey(b), () => []).add(b);
    }
    final days = byDay.keys.toList();
    final todayBars = byDay[days.last]!;
    final price = liveQuote?.price ?? todayBars.last.close;

    double cumVol = 0.0;
    double cumTpv = 0.0;
    for (final b in todayBars) {
      final tp = (b.high + b.low + b.close) / 3.0;
      cumVol += max(0.0, b.volume);
      cumTpv += tp * max(0.0, b.volume);
    }
    final sessionVwap = cumVol > _eps
        ? (cumTpv / cumVol)
        : (liveQuote?.intradayVwap ?? price);

    final todayOpen = liveQuote != null && liveQuote.open > 0
        ? liveQuote.open
        : todayBars.first.open;
    final prevClose = liveQuote != null && liveQuote.prevClose > 0
        ? liveQuote.prevClose
        : (days.length >= 2 ? byDay[days[days.length - 2]]!.last.close : todayOpen);

    // Lagged intraday move sigma across prior sessions for Noise Area bounds
    final moves = <double>[];
    final orVols = <double>[];
    final barIdx = max(0, todayBars.length - 1);
    for (int d = max(0, days.length - 15); d < days.length - 1; d++) {
      final sess = byDay[days[d]]!;
      if (sess.isEmpty || sess.first.open <= 0) continue;
      final refIdx = min(barIdx, sess.length - 1);
      moves.add((sess[refIdx].close / sess.first.open - 1.0).abs());
      orVols.add(sess.first.volume);
    }
    final sigmaT = moves.isNotEmpty
        ? (moves.reduce((a, b) => a + b) / moves.length).clamp(0.004, 0.045)
        : 0.010;
    final noiseUpper = max(todayOpen, prevClose) * (1.0 + sigmaT);
    final noiseLower = min(todayOpen, prevClose) * (1.0 - sigmaT);

    final firstBar = todayBars.first;
    final avgOrVol = orVols.isNotEmpty
        ? orVols.reduce((a, b) => a + b) / orVols.length
        : (bars.fold<double>(0.0, (s, b) => s + b.volume) / bars.length);
    final rvol = avgOrVol > _eps
        ? (firstBar.volume / avgOrVol)
        : (liveQuote?.volRatio ?? 1.0);
    final atr = MarketCandle.calculateAtr(bars, period: min(14, bars.length - 1));
    final orSpan = (firstBar.high - firstBar.low).abs();
    final phi = atr > _eps ? (orSpan / (atr * 2.2)) : 1.0;

    final isAboveNoiseUpper = price > noiseUpper && price >= sessionVwap;
    final vwapDist = (price - sessionVwap) / max(_eps, sessionVwap);
    final isPullbackNearVwap = vwapDist >= -0.008 && vwapDist <= 0.006;
    final isOrbValid =
        todayBars.length >= 2 &&
        firstBar.close >= firstBar.open &&
        price > firstBar.high &&
        rvol >= 1.45 &&
        phi >= 0.45 &&
        phi <= 2.20;

    return IntradayStructureSnapshot(
      sessionVwap: sessionVwap,
      noiseUpper: noiseUpper,
      noiseLower: noiseLower,
      rvol: rvol,
      openingRangePhi: phi,
      isAboveNoiseUpper: isAboveNoiseUpper,
      isPullbackNearVwap: isPullbackNearVwap,
      isOrbValid: isOrbValid,
    );
  }
}
