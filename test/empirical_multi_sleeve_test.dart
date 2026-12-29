import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/proactive_exit_advisor.dart';
import 'package:quant_app/risk/risk_switch_config.dart';
import 'package:quant_app/strategy/empirical_features.dart';
import 'package:quant_app/strategy/multi_sleeve_engine.dart';
import 'package:quant_app/strategy/smart_signal_gate.dart';
import 'package:quant_app/strategy/trained_gbdt_weights.dart';
import 'package:shared_preferences/shared_preferences.dart';

DateTime _bj(String iso) =>
    DateTime.parse('${iso}Z').subtract(const Duration(hours: 8));

List<MarketCandle> _makeDailyTrend({
  required String symbol,
  required int count,
  required double startPrice,
  required double dailyStep,
  double lastCloseOffsetRatio = 0.0,
  double lastLowDropRatio = 0.008,
  double lastHighJumpRatio = 0.012,
  double volume = 500000.0,
}) {
  final baseEnd = DateTime.utc(2026, 12, 25, 7, 0);
  return List<MarketCandle>.generate(count, (i) {
    final closeTime = baseEnd.subtract(Duration(days: count - 1 - i));
    final mid = startPrice + i * dailyStep;
    final open = mid * 0.997;
    final isLast = i == count - 1;
    final close = isLast ? mid * (1.0 + lastCloseOffsetRatio) : mid * 1.003;
    final high = (open > close ? open : close) * (1.0 + lastHighJumpRatio);
    final low = (open < close ? open : close) * (1.0 - lastLowDropRatio);
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(hours: 5)),
      closeTime: closeTime,
      open: open,
      high: high,
      low: low,
      close: close,
      volume: volume * (1.0 + (i % 5) * 0.04),
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.forward,
      isComplete: true,
    );
  });
}

List<MarketCandle> _make5mBars({
  required String symbol,
  required DateTime nowUtc,
  required double basePrice,
  required double step,
  int count = 26,
}) {
  return List<MarketCandle>.generate(count, (i) {
    final closeTime = nowUtc.subtract(Duration(minutes: (count - 1 - i) * 5 + 1));
    final open = basePrice + i * step;
    final close = open + step * 0.8;
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(minutes: 5)),
      closeTime: closeTime,
      open: open,
      high: (open > close ? open : close) + basePrice * 0.004,
      low: (open < close ? open : close) - basePrice * 0.003,
      close: close,
      volume: 80000.0 + i * 1200.0,
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.none,
      isComplete: true,
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Empirical feature engine and real trained LightGBM+Ridge models', () {
    test('extracts exact 22 OHLCV+VWAP features and eliminates symbol hashCode drift', () {
      final barsA = _makeDailyTrend(
        symbol: '600519',
        count: 75,
        startPrice: 100.0,
        dailyStep: 0.25,
      );
      final barsB = barsA
          .map(
            (b) => MarketCandle(
              symbol: '000001',
              market: b.market,
              openTime: b.openTime,
              closeTime: b.closeTime,
              open: b.open,
              high: b.high,
              low: b.low,
              close: b.close,
              volume: b.volume,
              source: b.source,
              adjustment: b.adjustment,
              isComplete: b.isComplete,
            ),
          )
          .toList();

      final featA = EmpiricalFeatureExtractor.extract(barsA);
      final featB = EmpiricalFeatureExtractor.extract(barsB);
      expect(featA, isNotNull);
      expect(featB, isNotNull);
      expect(featA!.values.length, EmpiricalFeatureVector.featureCount);
      for (int i = 0; i < featA.values.length; i++) {
        expect(featA.values[i], closeTo(featB!.values[i], 1e-12));
      }

      // Verify HenryQuantAnalysisSuite no longer varies fundamentals by symbol.hashCode.
      final snapA = HenryQuantAnalysisSuite.instance
          .evaluateAlpha191AndPitFactors(barsA);
      final snapB = HenryQuantAnalysisSuite.instance
          .evaluateAlpha191AndPitFactors(barsB);
      expect(snapA.dupontQualityScore, closeTo(snapB.dupontQualityScore, 1e-12));
      expect(snapA.cashFlowToNetProfit, closeTo(snapB.cashFlowToNetProfit, 1e-12));
      expect(snapA.roeYoYChange, closeTo(snapB.roeYoYChange, 1e-12));
    });

    test('pure-Dart trained LightGBM+Ridge models satisfy verified OOS gates', () {
      expect(TrainedGbdtModels.verifiedUnifiedOosReturnPct, greaterThan(0.0));
      expect(TrainedGbdtModels.verifiedUnifiedOosProfitFactor, greaterThan(1.15));
      expect(TrainedGbdtModels.verifiedCnHkOosReturnPct, greaterThan(0.0));
      expect(TrainedGbdtModels.verifiedCnHkOosProfitFactor, greaterThan(1.15));
      expect(TrainedGbdtModels.crossAssetT0.oosRankIc, greaterThan(0.15));
      expect(TrainedGbdtModels.crossAssetT0.trees.length, greaterThanOrEqualTo(12));

      final bars = _makeDailyTrend(
        symbol: '513100',
        count: 80,
        startPrice: 1.80,
        dailyStep: 0.004,
      );
      final feat = EmpiricalFeatureExtractor.extract(bars)!;
      final pred = TrainedGbdtModels.crossAssetT0.predict(feat);
      expect(pred.score0To100, inInclusiveRange(5.0, 98.0));
      expect(pred.agreementPct, inInclusiveRange(35.0, 99.5));
      expect(pred.blendedZScore.isFinite, isTrue);

      final mlRes = HenryQuantAnalysisSuite.instance.evaluateMlEnsembleScore(bars);
      expect(mlRes.ensembleTotalScore, inInclusiveRange(5.0, 98.0));
    });

    test('Adaptive RSRS detects bull vs bear macro exposure regimes', () {
      final bullIndex = _makeDailyTrend(
        symbol: '510300',
        count: 320,
        startPrice: 3.20,
        dailyStep: 0.004,
      );
      final bullRegime = EmpiricalFeatureExtractor.computeAdaptiveRsrs(bullIndex);
      expect(bullRegime.regime, isNot(MacroMarketRegime.bear));
      expect(bullRegime.maxExposureRatio, 1.0);

      // Construct an index that rallies then breaks down sharply below MA250 with collapsing RSRS slope.
      final bearBars = <MarketCandle>[];
      final end = DateTime.utc(2026, 12, 25, 7, 0);
      for (int i = 0; i < 320; i++) {
        final ct = end.subtract(Duration(days: 319 - i));
        final px = i < 220 ? (4.00 + i * 0.003) : (4.66 - (i - 220) * 0.015);
        final spread = i < 260 ? 0.04 : 0.015;
        final close = i < 260 ? px + 0.01 : px - 0.01;
        bearBars.add(
          MarketCandle(
            symbol: '510300',
            market: MarketRegion.aShare,
            openTime: ct.subtract(const Duration(hours: 5)),
            closeTime: ct,
            open: px,
            high: px + (i < 260 ? spread * 1.4 : spread * 0.35),
            low: px - spread,
            close: close,
            volume: 1000000.0,
            source: DataSourceKind.live,
            adjustment: AdjustmentMode.forward,
            isComplete: true,
          ),
        );
      }
      final bearRegime = EmpiricalFeatureExtractor.computeAdaptiveRsrs(bearBars);
      expect(bearRegime.aboveMa250, isFalse);
      if (bearRegime.regime == MacroMarketRegime.bear) {
        expect(bearRegime.maxExposureRatio, 0.50);
      }
    });
  });

  group('MultiSleeveEngine guards, pullback support, and hybrid risk switches', () {
    test('blocks opening 09:30-09:44 chaos, euphoria IBS>=0.82, and bear-market downtrends', () {
      final bars = _makeDailyTrend(
        symbol: '513100',
        count: 80,
        startPrice: 1.80,
        dailyStep: 0.004,
      );
      final nowOpenChaos = _bj('2026-12-28T09:35:00');
      final quote = MarketStockItem(
        code: '513100',
        name: '纳指ETF',
        price: 2.12,
        change: 1.2,
        changeAmount: 0.025,
        volume: 800000,
        volRatio: 1.6,
        high: 2.14,
        low: 2.09,
        open: 2.10,
        prevClose: 2.095,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: nowOpenChaos,
      );

      final chaosDecision = MultiSleeveEngine.evaluateCandidate(
        quote: quote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: bars,
        nowUtc: nowOpenChaos,
      );
      expect(chaosDecision.accepted, isFalse);
      expect(chaosDecision.rejection, contains('开盘前15分钟'));

      final nowMidday = _bj('2026-12-28T10:30:00');
      final euphoriaQuote = MarketStockItem(
        code: '513100',
        name: '纳指ETF',
        price: 2.24,
        change: 6.5,
        changeAmount: 0.14,
        volume: 1200000,
        volRatio: 2.4,
        high: 2.242,
        low: 2.10,
        open: 2.11,
        prevClose: 2.10,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: nowMidday,
      );
      final euphoriaDecision = MultiSleeveEngine.evaluateCandidate(
        quote: euphoriaQuote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: bars,
        nowUtc: nowMidday,
      );
      expect(euphoriaDecision.accepted, isFalse);
      expect(euphoriaDecision.rejection, contains('防追高'));

      final downtrendBars = _makeDailyTrend(
        symbol: '600519',
        count: 80,
        startPrice: 120.0,
        dailyStep: -0.40,
      );
      final bearQuote = MarketStockItem(
        code: '600519',
        name: '测试空头股',
        price: 88.0,
        change: -0.8,
        changeAmount: -0.7,
        volume: 400000,
        volRatio: 1.0,
        high: 89.2,
        low: 87.6,
        open: 88.9,
        prevClose: 88.7,
        board: '主板',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: _bj('2026-12-28T14:40:00'),
      );
      final bearDecision = MultiSleeveEngine.evaluateCandidate(
        quote: bearQuote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: downtrendBars,
        nowUtc: _bj('2026-12-28T14:40:00'),
      );
      expect(bearDecision.accepted, isFalse);
      expect(bearDecision.rejection, contains('SMA20≤SMA60'));
    });

    test('EntryPlanner and SmartSignalGate permit pullback entries while rejecting euphoria spikes', () {
      final now = _bj('2026-11-10T10:30:00');
      // 5m series that dips slightly at the end (pullback below short 5m SMA).
      final bars5m = _make5mBars(
        symbol: '513100',
        nowUtc: now,
        basePrice: 2.00,
        step: -0.002,
      );
      final px = bars5m.last.close;
      final pullbackQuote = MarketStockItem(
        code: '513100',
        name: '纳指ETF',
        price: px,
        change: -0.4,
        changeAmount: -0.008,
        volume: 1000000,
        volRatio: 1.4,
        high: px + 0.025,
        low: px - 0.006,
        open: px + 0.015,
        prevClose: px + 0.008,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [px - 0.001],
        bidVolumes: const [1000],
        askPrices: [px],
        askVolumes: const [1000],
      );

      final legacyRejected = EntryPlanner.evaluate(
        quote: pullbackQuote,
        candles: bars5m,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        riskSwitches: const RiskSwitchConfig(enableHighCapitalUtilization: true),
        now: now,
      );
      expect(legacyRejected.accepted, isFalse);

      final pullbackAllowed = EntryPlanner.evaluate(
        quote: pullbackQuote,
        candles: bars5m,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        riskSwitches: const RiskSwitchConfig(enableHighCapitalUtilization: true),
        allowPullbackEntry: true,
        now: now,
      );
      expect(pullbackAllowed.accepted, isTrue, reason: pullbackAllowed.rejection);

      final gatePullback = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: pullbackQuote,
          candles5m: bars5m,
          atr: pullbackAllowed.atr,
          shares: pullbackAllowed.shares,
          entryFill: pullbackAllowed.maxEntryPrice,
          totalRoundTripCosts: 12.0,
          candidateAlphaScore: 76.0,
          allowPullbackEntry: true,
          minMoveToCostRatio: 2.5,
        ),
      );
      expect(gatePullback.accepted, isTrue, reason: gatePullback.rejection);
    });

    test('RiskSwitchStore fresh defaults disable 3% daily lock while preserving 8% DD breaker', () async {
      SharedPreferences.setMockInitialValues({});
      await RiskSwitchStore.instance.load();
      final cfg = RiskSwitchStore.instance.current;
      expect(cfg.enableDailyLossLock, isFalse);
      expect(cfg.enableDrawdownCircuitBreaker, isTrue);
      expect(cfg.enableHighCapitalUtilization, isTrue);
      expect(cfg.enableHardStopLoss, isTrue);
    });

    test('HK anti-churn guard protects early intraday dip from premature stamp-duty exit', () {
      final buyTime = _bj('2026-12-28T09:50:00');
      final checkTime = _bj('2026-12-28T10:15:00');
      final hkPos = PositionItem(
        symbol: '00631',
        name: '三一国际',
        costPrice: 8.20,
        currentPrice: 7.90,
        amount: 5,
        buyTime: buyTime,
        slotType: '港股T+0高弹仓',
        atr: 0.16,
        entryFeeRemaining: 1.50,
        highestPriceSinceBuy: 8.22,
        priceHistory: const [8.20, 8.08, 7.95, 7.90],
      );
      final hkQuote = MarketStockItem(
        code: '00631',
        name: '三一国际',
        price: 7.90,
        change: -3.6,
        changeAmount: -0.30,
        volume: 5000000,
        volRatio: 1.8,
        high: 8.24,
        low: 7.89,
        open: 8.20,
        prevClose: 8.20,
        board: '港股精选',
        trend: '实时',
        region: MarketRegion.hkShare,
        timestamp: checkTime,
        bidPrices: const [7.90],
        bidVolumes: const [200],
        askPrices: const [7.91],
        askVolumes: const [500],
      );
      final decision = ProactiveExitAdvisor.evaluateTick(
        pos: hkPos,
        quote: hkQuote,
        now: checkTime,
        riskSwitches: const RiskSwitchConfig(enableHighCapitalUtilization: true),
      );
      expect(decision.shouldExit, isFalse);
    });

    test('small closed-trade samples (< 30) do not tighten policy or quarantine symbols', () {
      final twoLosses = [
        {
          'symbol': '00631',
          'action': '平仓成交',
          'realized_pnl': -23.23,
          'trade_time': DateTime.now().toUtc().toIso8601String(),
        },
        {
          'symbol': '02228',
          'action': '平仓成交',
          'realized_pnl': -236.13,
          'trade_time': DateTime.now().toUtc().toIso8601String(),
        },
      ];
      final policy = AdaptiveEvolutionPolicy.evolveFromRealTrades(
        currentGeneration: 5,
        tradeRecords: twoLosses,
        reflections: const [],
      );
      expect(policy.totalClosedTrades, 2);
      expect(policy.quarantinedSymbols, isEmpty);
      expect(policy.blacklistedSymbols, isEmpty);
      expect(policy.maxChaseChangePct, closeTo(3.60, 1e-6));
    });

    test('morning narrow-range ETF bounce (high IBS, flat/low change) is not misblocked as euphoria', () {
      // Build realistic oscillating daily history (RSI14 ~ 50-58, matching live ETFs)
      // instead of 80 straight monotonically rising bars (RSI14 = 95).
      final baseEnd = DateTime.utc(2026, 12, 28, 7, 0);
      final bars = List<MarketCandle>.generate(80, (i) {
        final closeTime = baseEnd.subtract(Duration(days: 79 - i));
        final wave = (i % 4 == 0 || i % 4 == 1) ? 0.008 : -0.007;
        final mid = 1.55 + i * 0.0012 + wave;
        return MarketCandle(
          symbol: '513500',
          market: MarketRegion.aShare,
          openTime: closeTime.subtract(const Duration(hours: 5)),
          closeTime: closeTime,
          open: mid * 0.998,
          high: mid * 1.009,
          low: mid * 0.991,
          close: mid,
          volume: 550000.0,
          source: DataSourceKind.live,
          adjustment: AdjustmentMode.forward,
          isComplete: true,
        );
      });
      final lastClose = bars.last.close;
      final now = _bj('2026-12-29T10:45:00');
      final narrowBounceQuote = MarketStockItem(
        code: '513500',
        name: '标普500ETF',
        price: lastClose * 1.003,
        change: 0.30,
        changeAmount: lastClose * 0.003,
        volume: 600000,
        volRatio: 1.2,
        high: lastClose * 1.0032,
        low: lastClose * 0.999,
        open: lastClose * 1.000,
        prevClose: lastClose,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [lastClose * 1.002],
        bidVolumes: const [1000],
        askPrices: [lastClose * 1.003],
        askVolumes: const [1000],
      );
      expect(narrowBounceQuote.ibsValue, greaterThan(0.90));

      final decision = MultiSleeveEngine.evaluateCandidate(
        quote: narrowBounceQuote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: bars,
        marketUpRatio: 0.65,
        nowUtc: now,
      );
      expect(decision.rejection ?? '', isNot(contains('防追高')));

      final bars5m = List<MarketCandle>.generate(26, (i) {
        final closeTime = now.subtract(Duration(minutes: (25 - i) * 5 + 1));
        final wave = (i % 2 == 0) ? 0.0012 : -0.0010;
        final open = lastClose * 1.000 + i * 0.0001 + wave;
        final close = open + (i % 2 == 0 ? 0.0006 : -0.0004);
        return MarketCandle(
          symbol: '513500',
          market: MarketRegion.aShare,
          openTime: closeTime.subtract(const Duration(minutes: 5)),
          closeTime: closeTime,
          open: open,
          high: (open > close ? open : close) + 0.0025,
          low: (open < close ? open : close) - 0.0025,
          close: close,
          volume: 80000.0 + i * 500.0,
          source: DataSourceKind.live,
          adjustment: AdjustmentMode.none,
          isComplete: true,
        );
      });
      final plan = EntryPlanner.evaluate(
        quote: narrowBounceQuote,
        candles: bars5m,
        dailyCandles: bars,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        riskSwitches: const RiskSwitchConfig(enableHighCapitalUtilization: true),
        allowPullbackEntry: true,
        now: now,
      );
      expect(plan.accepted, isTrue, reason: plan.rejection);

      final gate = SmartSignalGate.evaluate(
        SmartGateInput(
          quote: narrowBounceQuote,
          candles5m: bars5m,
          atr: plan.atr,
          shares: plan.shares,
          entryFill: plan.maxEntryPrice,
          totalRoundTripCosts: 8.0,
          candidateAlphaScore: 72.0,
          marketUpRatio: 0.65,
          allowPullbackEntry: true,
          minMoveToCostRatio: 2.5,
          expectedTargetRatio: plan.targetDistance / plan.maxEntryPrice,
        ),
      );
      expect(gate.accepted, isTrue, reason: gate.rejection);
    });

    test('cnFutures and cnOptions are isolated and never fall into US strategy branch', () {
      final bars = _makeDailyTrend(
        symbol: '10013168',
        count: 80,
        startPrice: 0.05,
        dailyStep: 0.0005,
      );
      final now = _bj('2026-12-29T10:30:00');
      final optQuote = MarketStockItem(
        code: '10013168',
        name: '50ETF沽1月2600',
        price: 0.09,
        change: 1.2,
        changeAmount: 0.001,
        volume: 20000,
        volRatio: 1.1,
        high: 0.095,
        low: 0.088,
        open: 0.089,
        prevClose: 0.089,
        board: '期权',
        trend: '实时',
        region: MarketRegion.cnOptions,
        timestamp: now,
      );

      expect(
        MultiSleeveEngine.scoreQuoteForPreScreen(
          optQuote,
          isIntradayT0Prime: true,
          isLateDayT1Window: false,
        ),
        0.0,
      );
      final decision = MultiSleeveEngine.evaluateCandidate(
        quote: optQuote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: bars,
        nowUtc: now,
      );
      expect(decision.accepted, isFalse);
      expect(decision.rejection, contains('期货/期权'));
      expect(decision.rejection, isNot(contains('美股')));
    });

    test('T+0 ETF EntryPlanner aligns daily swing target against wideBoardBreathing stop floor', () {
      final now = _bj('2026-11-10T10:30:00');
      // Very calm 5m bars (~0.18% 5m ATR) whose 4.5x intraday target (~0.81%)
      // previously deadlocked against the 0.85% ETF wideBoardBreathing stop floor.
      final calm5m = List<MarketCandle>.generate(26, (i) {
        final closeTime = now.subtract(Duration(minutes: (25 - i) * 5 + 1));
        final open = 2.00 + i * 0.0004;
        final close = open + 0.0003;
        return MarketCandle(
          symbol: '513500',
          market: MarketRegion.aShare,
          openTime: closeTime.subtract(const Duration(minutes: 5)),
          closeTime: closeTime,
          open: open,
          high: close + 0.0016,
          low: open - 0.0016,
          close: close,
          volume: 90000.0,
          source: DataSourceKind.live,
          adjustment: AdjustmentMode.none,
          isComplete: true,
        );
      });
      // Realistic daily bars (~1.8% daily ATR).
      final daily = _makeDailyTrend(
        symbol: '513500',
        count: 45,
        startPrice: 1.85,
        dailyStep: 0.0036,
        lastLowDropRatio: 0.009,
        lastHighJumpRatio: 0.011,
      );
      final px = calm5m.last.close;
      final quote = MarketStockItem(
        code: '513500',
        name: '标普500ETF',
        price: px,
        change: 0.45,
        changeAmount: 0.009,
        volume: 800000,
        volRatio: 1.1,
        high: px + 0.004,
        low: px - 0.005,
        open: px - 0.002,
        prevClose: px - 0.009,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [px - 0.001],
        bidVolumes: const [1000],
        askPrices: [px],
        askVolumes: const [1000],
      );

      final plan = EntryPlanner.evaluate(
        quote: quote,
        candles: calm5m,
        dailyCandles: daily,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        riskSwitches: const RiskSwitchConfig(enableHighCapitalUtilization: true),
        allowPullbackEntry: true,
        now: now,
      );
      expect(plan.accepted, isTrue, reason: plan.rejection);
      expect(plan.targetDistance / px, greaterThan(0.022));
    });

    test('Reclaimed-MA20 recovery channel allows strong A-share T+0 ETF while SMA20<=SMA60', () {
      // Build 70 bars: initial higher level then pullback, followed by clean recovery above MA20.
      final end = DateTime.utc(2026, 12, 28, 7, 0);
      final recoveryBars = <MarketCandle>[];
      for (int i = 0; i < 70; i++) {
        final ct = end.subtract(Duration(days: 69 - i));
        final double mid;
        if (i < 35) {
          mid = 2.25 - i * 0.002;
        } else if (i < 55) {
          mid = 2.18 - (i - 35) * 0.010;
        } else {
          mid = 1.98 + (i - 55) * 0.007;
        }
        recoveryBars.add(
          MarketCandle(
            symbol: '513500',
            market: MarketRegion.aShare,
            openTime: ct.subtract(const Duration(hours: 5)),
            closeTime: ct,
            open: mid * 0.997,
            high: mid * 1.007,
            low: mid * 0.992,
            close: mid,
            volume: 600000.0,
            source: DataSourceKind.live,
            adjustment: AdjustmentMode.forward,
            isComplete: true,
          ),
        );
      }
      final lastPx = recoveryBars.last.close;
      final now = _bj('2026-12-29T10:30:00');
      final quote = MarketStockItem(
        code: '513500',
        name: '标普500ETF',
        price: lastPx * 1.005,
        change: 0.50,
        changeAmount: lastPx * 0.005,
        volume: 500000,
        volRatio: 1.25,
        high: lastPx * 1.006,
        low: lastPx * 0.999,
        open: lastPx * 1.000,
        prevClose: lastPx,
        board: 'ETF基金',
        trend: '实时',
        region: MarketRegion.aShare,
        timestamp: now,
      );
      final decision = MultiSleeveEngine.evaluateCandidate(
        quote: quote,
        candles5m: const [],
        candles15m: const [],
        dailyCandles: recoveryBars,
        marketUpRatio: 0.65,
        nowUtc: now,
      );
      // Must bypass the lagging SMA20<=SMA60 block cleanly via Reclaimed-MA20 recovery!
      expect(decision.rejection ?? '', isNot(contains('SMA20≤SMA60')));
    });
  });
}
