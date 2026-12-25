import 'market_models.dart';

class SupportResistanceZone {
  final double priceLevel;
  final double topLevel;
  final double bottomLevel;
  final double strengthScore;
  final int touchCount;
  final bool isSupport;
  final DateTime firstDetectedAt;
  final DateTime confirmedAt;
  final bool isBroken;

  const SupportResistanceZone({
    required this.priceLevel,
    required this.topLevel,
    required this.bottomLevel,
    double? strengthScore,
    double? score,
    required this.touchCount,
    required this.isSupport,
    DateTime? firstDetectedAt,
    DateTime? confirmedAt,
    this.isBroken = false,
  }) : strengthScore = strengthScore ?? score ?? 0.0,
       firstDetectedAt = firstDetectedAt ?? const _DefaultEpochDateTime(),
       confirmedAt = confirmedAt ?? const _DefaultEpochDateTime();

  double get score => strengthScore;

  bool contains(double price) {
    return price >= bottomLevel && price <= topLevel;
  }
}

class _DefaultEpochDateTime implements DateTime {
  const _DefaultEpochDateTime();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
}

class SupportResistanceDetector {
  final int lookbackWindow;
  final double thresholdRatio;

  const SupportResistanceDetector({
    this.lookbackWindow = 10,
    this.thresholdRatio = 0.015,
  });

  /// 无未来函数的支撑阻力区域检测：
  /// 1. 摆动高低点在 i 处形成，但必须经历右侧 lookbackWindow 根 K 线走完后，在 i + lookbackWindow 的收盘时刻 (confirmedAt) 才算真正确认！
  /// 2. 支持传入 asOf 时间截点（回测逐根推进时只使用 confirmedAt <= asOf 的已确认区域，彻底杜绝未来函数）。
  /// 3. 聚类前先按方向与价格严格排序，确保任何时候重复运行结果 100% 确定可复现。
  List<SupportResistanceZone> detectZones(
    List<MarketCandle> candles, {
    DateTime? asOf,
    bool onlyUnbroken = false,
  }) {
    if (lookbackWindow < 1 || thresholdRatio <= 0) return [];

    final valid = candles.where((c) {
      if (!c.isValid) return false;
      if (asOf != null && c.closeTime.isAfter(asOf)) return false;
      return true;
    }).toList();

    if (valid.length < lookbackWindow * 2 + 1) {
      return [];
    }

    final rawZones = <SupportResistanceZone>[];

    for (var i = lookbackWindow; i < valid.length - lookbackWindow; i++) {
      final current = valid[i];
      final confirmCandle = valid[i + lookbackWindow];
      bool isSwingHigh = true;
      bool isSwingLow = true;

      for (var j = i - lookbackWindow; j <= i + lookbackWindow; j++) {
        if (j == i) continue;
        if (valid[j].high >= current.high) isSwingHigh = false;
        if (valid[j].low <= current.low) isSwingLow = false;
        if (!isSwingHigh && !isSwingLow) break;
      }

      if (isSwingHigh) {
        bool broken = false;
        for (var k = i + lookbackWindow + 1; k < valid.length; k++) {
          if (valid[k].close > current.high * (1.0 + thresholdRatio * 0.5)) {
            broken = true;
            break;
          }
        }
        rawZones.add(
          _buildZone(
            priceLevel: current.high,
            isSupport: false,
            pivotCandle: current,
            confirmCandle: confirmCandle,
            isBroken: broken,
          ),
        );
      }

      if (isSwingLow) {
        bool broken = false;
        for (var k = i + lookbackWindow + 1; k < valid.length; k++) {
          if (valid[k].close < current.low * (1.0 - thresholdRatio * 0.5)) {
            broken = true;
            break;
          }
        }
        rawZones.add(
          _buildZone(
            priceLevel: current.low,
            isSupport: true,
            pivotCandle: current,
            confirmCandle: confirmCandle,
            isBroken: broken,
          ),
        );
      }
    }

    // 确定性排序：先按支撑/阻力分组，再按价格升序排列，消除输入顺序依赖
    if (onlyUnbroken) rawZones.removeWhere((zone) => zone.isBroken);
    rawZones.sort((a, b) {
      if (a.isSupport != b.isSupport) {
        return a.isSupport ? -1 : 1;
      }
      return a.priceLevel.compareTo(b.priceLevel);
    });

    return _clusterZones(rawZones);
  }

  SupportResistanceZone _buildZone({
    required double priceLevel,
    required bool isSupport,
    required MarketCandle pivotCandle,
    required MarketCandle confirmCandle,
    required bool isBroken,
  }) {
    final width = (priceLevel * thresholdRatio).abs();
    return SupportResistanceZone(
      priceLevel: priceLevel,
      topLevel: priceLevel + width / 2.0,
      bottomLevel: priceLevel - width / 2.0,
      strengthScore: pivotCandle.volume,
      touchCount: 1,
      isSupport: isSupport,
      firstDetectedAt: pivotCandle.openTime,
      confirmedAt: confirmCandle.closeTime, // 右侧窗口最后一根K线收盘才确认
      isBroken: isBroken,
    );
  }

  List<SupportResistanceZone> _clusterZones(
    List<SupportResistanceZone> sortedZones,
  ) {
    if (sortedZones.isEmpty) return [];
    final clustered = <SupportResistanceZone>[sortedZones.first];

    for (var i = 1; i < sortedZones.length; i++) {
      final zone = sortedZones[i];
      final last = clustered.last;

      if (zone.isSupport == last.isSupport) {
        final diff = (zone.priceLevel - last.priceLevel).abs();
        final avg = (zone.priceLevel + last.priceLevel) / 2.0;
        final closeEnough = avg > 0 && (diff / avg) <= thresholdRatio;

        if (closeEnough) {
          final mergedTouches = last.touchCount + zone.touchCount;
          final mergedLevel =
              (last.priceLevel * last.touchCount +
                  zone.priceLevel * zone.touchCount) /
              mergedTouches;
          final width = (mergedLevel * thresholdRatio).abs();

          clustered[clustered.length - 1] = SupportResistanceZone(
            priceLevel: mergedLevel,
            topLevel: mergedLevel + width / 2.0,
            bottomLevel: mergedLevel - width / 2.0,
            strengthScore: last.strengthScore + zone.strengthScore,
            touchCount: mergedTouches,
            isSupport: zone.isSupport,
            firstDetectedAt: last.firstDetectedAt.isBefore(zone.firstDetectedAt)
                ? last.firstDetectedAt
                : zone.firstDetectedAt,
            confirmedAt: last.confirmedAt.isAfter(zone.confirmedAt)
                ? last.confirmedAt
                : zone.confirmedAt,
            isBroken: last.isBroken && zone.isBroken,
          );
          continue;
        }
      }
      clustered.add(zone);
    }

    return clustered;
  }
}
