import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/market_models.dart';
import 'package:quant_app/risk/conviction_tier.dart';
import 'package:quant_app/risk/entry_planner.dart';
import 'package:quant_app/risk/exit_policy.dart';
import 'package:quant_app/risk/proactive_exit_advisor.dart';
import 'package:quant_app/risk/risk_switch_config.dart';

DateTime _bj(String iso) =>
    DateTime.parse('${iso}Z').subtract(const Duration(hours: 8));

List<MarketCandle> _rising5mBars(
  String symbol,
  DateTime now, {
  int count = 30,
  double start = 1.20,
  double step = 0.004,
}) {
  final end = now.toUtc();
  return List<MarketCandle>.generate(count, (i) {
    final closeTime = end.subtract(Duration(minutes: (count - 1 - i) * 5));
    final open = start + i * step;
    final close = open + step * 0.85;
    return MarketCandle(
      symbol: symbol,
      market: MarketRules.resolveRegion(symbol),
      openTime: closeTime.subtract(const Duration(minutes: 5)),
      closeTime: closeTime,
      open: open,
      high: close + 0.006,
      low: open - 0.004,
      close: close,
      volume: 30000.0 + i * 800,
      source: DataSourceKind.live,
      adjustment: AdjustmentMode.none,
      isComplete: true,
    );
  });
}

void main() {
  const liveSwitches = RiskSwitchConfig(enableHighCapitalUtilization: true);
  final buyDay = _bj('2026-11-16T10:00:00');
  final nextDay = _bj('2026-11-17T10:30:00');

  PositionItem makePosition({
    String symbol = '600000',
    double costPrice = 10.0,
    double currentPrice = 10.18,
    double highestPrice = 10.22,
    int amount = 10,
    double atr = 0.05,
    List<double> history = const [10.0, 10.22, 10.18],
  }) => PositionItem(
    symbol: symbol,
    name: '测试龙头',
    costPrice: costPrice,
    currentPrice: currentPrice,
    amount: amount,
    buyTime: buyDay,
    slotType: '短线T+1波段仓',
    atr: atr,
    entryFeeRemaining: 5.0,
    highestPriceSinceBuy: highestPrice,
    priceHistory: history,
  );

  MarketStockItem makeQuote({
    String code = '600000',
    double price = 10.18,
    double open = 10.0,
    double prevClose = 10.0,
    double high = 10.22,
    double low = 9.98,
    double change = 1.8,
    List<double> bids = const [10.18, 10.17],
    List<int> bidVols = const [300, 400],
    List<double> asks = const [10.19, 10.20],
    List<int> askVols = const [200, 300],
    DateTime? timestamp,
  }) => MarketStockItem(
    code: code,
    name: '测试龙头',
    price: price,
    change: change,
    changeAmount: price - prevClose,
    volume: 5000000,
    volRatio: 2.2,
    high: high,
    low: low,
    open: open,
    prevClose: prevClose,
    board: '沪深主板',
    trend: '实时盘口',
    region: MarketRegion.aShare,
    timestamp: timestamp ?? nextDay,
    bidPrices: bids,
    bidVolumes: bidVols,
    askPrices: asks,
    askVolumes: askVols,
  );

  group('Big-wave ExitPolicy vs legacy contract', () {
    test('holds uncapped runner past 1.25R in live mode while preserving legacy default', () {
      final pos = makePosition(
        currentPrice: 10.18,
        highestPrice: 10.22,
        atr: 0.05,
      );
      final quote = makeQuote(price: 10.18, high: 10.22);

      final legacyDecision = ExitPolicy.evaluate(
        pos,
        now: nextDay,
        quote: quote,
      );
      expect(legacyDecision.shouldExit, isTrue);

      final bigWaveDecision = ExitPolicy.evaluate(
        pos,
        now: nextDay,
        quote: quote,
        riskSwitches: liveSwitches,
      );
      expect(bigWaveDecision.shouldExit, isFalse);
    });

    test('arms net-profit moat, 2.2*ATR chandelier, climax lock, and holds sealed limit-up', () {
      final stage2Pos = makePosition(
        currentPrice: 10.35,
        highestPrice: 10.38,
        atr: 0.12,
      );
      final moatFloor = ExitPolicy.floor(stage2Pos, bigWaveRunner: true);
      expect(moatFloor, greaterThan(10.06));

      final stage3Pos = makePosition(
        currentPrice: 10.65,
        highestPrice: 10.70,
        atr: 0.12,
      );
      final trailFloor = ExitPolicy.floor(stage3Pos, bigWaveRunner: true);
      expect(trailFloor, closeTo(10.70 - 2.2 * 0.12, 0.01));

      final climax14 = makePosition(
        currentPrice: 11.35,
        highestPrice: 11.40,
        atr: 0.30,
      );
      expect(
        ExitPolicy.floor(climax14, bigWaveRunner: true),
        greaterThanOrEqualTo(10.0 + 1.40 * 0.58 - 1e-6),
      );

      final climax18 = makePosition(
        currentPrice: 11.70,
        highestPrice: 11.80,
        atr: 0.30,
      );
      expect(
        ExitPolicy.floor(climax18, bigWaveRunner: true),
        closeTo(10.0 + 1.80 * 0.70, 0.01),
      );

      final limitUpPos = makePosition(
        currentPrice: 11.00,
        highestPrice: 11.20,
        atr: 0.12,
      );
      final sealedLimitUpQuote = makeQuote(
        price: 11.00,
        open: 10.30,
        prevClose: 10.00,
        high: 11.00,
        low: 10.25,
        change: 10.0,
        bids: const [11.00],
        bidVols: const [50000],
        asks: const [],
        askVols: const [],
      );
      expect(sealedLimitUpQuote.isLimitUp, isTrue);
      final limitUpDecision = ExitPolicy.evaluate(
        limitUpPos,
        now: nextDay,
        quote: sealedLimitUpQuote,
        riskSwitches: liveSwitches,
      );
      expect(limitUpDecision.shouldExit, isFalse);
    });

    test('anti-shakeout holds morning dips, rebounding lower shadows, and 20cm pullbacks while cutting crashes', () {
      final morning0931 = _bj('2026-11-17T09:31:00');
      final morningDipPos = makePosition(
        symbol: '002131',
        costPrice: 4.46,
        currentPrice: 4.35,
        highestPrice: 4.46,
        atr: 0.06,
        history: const [4.46, 4.40, 4.35],
      );
      final morningDipQuote = makeQuote(
        code: '002131',
        price: 4.35,
        open: 4.40,
        prevClose: 4.46,
        high: 4.42,
        low: 4.34,
        change: -2.47,
        bids: const [4.35],
        asks: const [4.36],
        timestamp: morning0931,
      );
      expect(
        ExitPolicy.evaluate(
          morningDipPos,
          now: morning0931,
          quote: morningDipQuote,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );

      final etfTinyDipPos = makePosition(
        symbol: '159278',
        costPrice: 0.99,
        currentPrice: 0.98,
        highestPrice: 0.99,
        atr: 0.006,
        history: const [0.99, 0.985, 0.98],
      );
      final etfTinyDipQuote = makeQuote(
        code: '159278',
        price: 0.98,
        open: 0.99,
        prevClose: 0.99,
        high: 0.99,
        low: 0.98,
        change: -1.01,
        bids: const [0.98],
        asks: const [0.981],
      );
      expect(
        ExitPolicy.evaluate(
          etfTinyDipPos,
          now: nextDay,
          quote: etfTinyDipQuote,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );

      final reboundingDipPos = makePosition(
        costPrice: 10.0,
        currentPrice: 9.65,
        highestPrice: 10.0,
        atr: 0.12,
        history: const [10.0, 9.60, 9.55, 9.65],
      );
      final reboundingDipQuote = makeQuote(
        price: 9.65,
        open: 9.95,
        prevClose: 10.0,
        high: 9.98,
        low: 9.50,
        change: -3.5,
        bids: const [9.65],
        asks: const [9.66],
      );
      expect(
        ExitPolicy.evaluate(
          reboundingDipPos,
          now: nextDay,
          quote: reboundingDipQuote,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );

      final unrecoveredPos = makePosition(
        costPrice: 10.0,
        currentPrice: 9.50,
        highestPrice: 10.0,
        atr: 0.12,
        history: const [10.0, 9.80, 9.65, 9.50],
      );
      final unrecoveredQuote = makeQuote(
        price: 9.50,
        open: 9.95,
        prevClose: 10.0,
        high: 9.98,
        low: 9.50,
        change: -5.0,
        bids: const [9.50],
        bidVols: const [100],
        asks: const [9.51],
        askVols: const [500],
      );
      final confirmedStop = ExitPolicy.evaluate(
        unrecoveredPos,
        now: nextDay,
        quote: unrecoveredQuote,
        riskSwitches: liveSwitches,
      );
      expect(confirmedStop.shouldExit, isTrue);
      expect(confirmedStop.reason, contains('结构确认止损'));

      final crashPos = makePosition(
        costPrice: 10.0,
        currentPrice: 9.30,
        highestPrice: 10.0,
        atr: 0.12,
        history: const [10.0, 9.30],
      );
      final crashQuote = makeQuote(
        price: 9.30,
        open: 9.40,
        prevClose: 10.0,
        high: 9.45,
        low: 9.28,
        change: -7.0,
        bids: const [9.30],
        asks: const [9.31],
        timestamp: morning0931,
      );
      final crashDecision = ExitPolicy.evaluate(
        crashPos,
        now: morning0931,
        quote: crashQuote,
        riskSwitches: liveSwitches,
      );
      expect(crashDecision.shouldExit, isTrue);
      expect(crashDecision.reason, contains('深跌熔断止损'));

      final runner20cmPos = makePosition(
        symbol: '301068',
        costPrice: 18.09,
        currentPrice: 18.34,
        highestPrice: 18.60,
        amount: 2,
        atr: 0.22,
        history: const [18.09, 18.60, 18.34],
      );
      final runner20cmQuote = makeQuote(
        code: '301068',
        price: 18.34,
        open: 18.20,
        prevClose: 18.09,
        high: 18.60,
        low: 18.15,
        change: 1.38,
        bids: const [18.34],
        asks: const [18.35],
      );
      expect(
        ExitPolicy.evaluate(
          runner20cmPos,
          now: nextDay,
          quote: runner20cmQuote,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );
    });
  });

  group('Big-wave ProactiveExitAdvisor discipline', () {
    test('skips micro-scalp and brief dips while shielding former winners and deep plunges', () {
      final microOscPos = makePosition(
        currentPrice: 10.12,
        highestPrice: 10.18,
        history: const [10.0, 10.18, 10.12],
      );
      final microOscQuote = makeQuote(
        price: 10.12,
        high: 10.18,
        low: 9.98,
        change: 1.2,
      );
      expect(
        ProactiveExitAdvisor.evaluateTick(
          pos: microOscPos,
          quote: microOscQuote,
          now: nextDay,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );

      final briefDipPos = makePosition(
        currentPrice: 9.81,
        highestPrice: 10.02,
        history: const [10.0, 9.95, 9.88, 9.81],
      );
      final briefDipQuote = makeQuote(
        price: 9.81,
        open: 10.02,
        prevClose: 10.00,
        high: 10.05,
        low: 9.80,
        change: -1.9,
        bids: const [9.81, 9.80],
        asks: const [9.82, 9.83],
      );
      expect(
        ProactiveExitAdvisor.evaluateTick(
          pos: briefDipPos,
          quote: briefDipQuote,
          now: nextDay,
          riskSwitches: liveSwitches,
        ).shouldExit,
        isFalse,
      );

      final fadingWinnerPos = makePosition(
        currentPrice: 10.04,
        highestPrice: 10.40,
        history: const [10.40, 10.20, 10.04],
      );
      final fadingWinnerQuote = makeQuote(
        price: 10.04,
        open: 10.20,
        prevClose: 10.15,
        high: 10.28,
        low: 10.02,
        change: -1.08,
        bids: const [10.04, 10.03],
        asks: const [10.05, 10.06],
      );
      final shieldDecision = ProactiveExitAdvisor.evaluateTick(
        pos: fadingWinnerPos,
        quote: fadingWinnerQuote,
        now: nextDay,
        riskSwitches: liveSwitches,
      );
      expect(shieldDecision.shouldExit, isTrue);
      expect(shieldDecision.reason, contains('保本防守'));

      final cliffPos = makePosition(
        currentPrice: 9.62,
        highestPrice: 10.02,
        history: const [10.0, 9.85, 9.72, 9.62],
      );
      final cliffQuote = makeQuote(
        price: 9.62,
        open: 10.02,
        prevClose: 10.00,
        high: 10.05,
        low: 9.61,
        change: -3.8,
        bids: const [9.62, 9.61],
        asks: const [9.63, 9.64],
      );
      final cliffDecision = ProactiveExitAdvisor.evaluateTick(
        pos: cliffPos,
        quote: cliffQuote,
        now: nextDay,
        riskSwitches: liveSwitches,
      );
      expect(cliffDecision.shouldExit, isTrue);
      expect(cliffDecision.reason, contains('前置止损'));
    });
  });

  group('Daytime T+0 / Tail-window T+1 scheduling and <=1000 idle cash sweep', () {
    test('defers A-share T+1 to 14:25-14:57 tail window while allowing T+0 all day', () {
      final morning1000 = _bj('2026-11-10T10:00:00');
      final afternoon1415 = _bj('2026-11-10T14:15:00');
      final tail1430 = _bj('2026-11-10T14:30:00');
      final tail1452 = _bj('2026-11-10T14:52:00');
      final closing1458 = _bj('2026-11-10T14:58:00');

      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '600000',
          now: morning1000,
          switches: liveSwitches,
        ),
        isNotNull,
      );
      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '600000',
          now: afternoon1415,
          switches: liveSwitches,
        ),
        isNotNull,
      );
      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '513050',
          now: morning1000,
          switches: liveSwitches,
        ),
        isNull,
      );
      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '159605',
          now: morning1000,
          switches: liveSwitches,
        ),
        isNull,
      );
      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '00017',
          now: morning1000,
          switches: liveSwitches,
        ),
        isNull,
      );
      expect(
        IntradayPolicy.aShareT1SessionBlock(
          '600000',
          now: tail1430,
          switches: liveSwitches,
        ),
        isNull,
      );
      expect(
        IntradayPolicy.entryBlock(
          '600000',
          now: tail1452,
          switches: liveSwitches,
        ),
        isNull,
      );
      expect(
        IntradayPolicy.entryBlock(
          '600000',
          now: closing1458,
          switches: liveSwitches,
        ),
        isNotNull,
      );
      expect(
        IntradayPolicy.entryBlock('600000', now: tail1452),
        contains('收盘前20分钟'),
      );
    });

    test('allocates concentrated sizing and sweeps leftover cash below 1000 CNY', () {
      final now = _bj('2026-11-10T10:30:00');
      final bars1 = _rising5mBars('513050', now);
      final latestClose = bars1.last.close;
      final leaderQuote1 = MarketStockItem(
        code: '513050',
        name: '中概互联ETF',
        price: latestClose,
        change: 2.1,
        changeAmount: 0.026,
        volume: 1500000,
        volRatio: 2.6,
        high: latestClose + 0.005,
        low: latestClose - 0.02,
        open: 1.20,
        prevClose: 1.20,
        board: 'ETF基金',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [latestClose - 0.001],
        bidVolumes: const [1000],
        askPrices: [latestClose],
        askVolumes: const [1000],
      );

      final conviction = ConvictionEvaluator.evaluate(
        quote: leaderQuote1,
        bars: bars1,
        confirmedRetest: false,
        netRewardToRisk: 2.6,
        consensusBullScore: 0.88,
        switches: liveSwitches,
      );
      expect(conviction.tier, ConvictionTier.excellent);
      expect(conviction.positionCapRatio, 0.85);
      expect(conviction.t1PositionCapRatio, 0.80);
      expect(conviction.riskBudgetMultiplier, 9.0);

      final plan1 = EntryPlanner.evaluate(
        quote: leaderQuote1,
        candles: bars1,
        equity: 10000,
        cash: 10000,
        marketValue: 0,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        consensusBullScore: 0.88,
        riskSwitches: liveSwitches,
        enforceTailT1Window: true,
        now: now,
      );
      expect(plan1.accepted, isTrue, reason: plan1.rejection);
      final spent1 = plan1.shares * plan1.maxEntryPrice;
      final remainingCash1 = 10000.0 - spent1;

      final bars2 = _rising5mBars('159605', now);
      final close2 = bars2.last.close;
      final leaderQuote2 = MarketStockItem(
        code: '159605',
        name: '中概互联ETF广发',
        price: close2,
        change: 1.9,
        changeAmount: 0.024,
        volume: 1400000,
        volRatio: 2.4,
        high: close2 + 0.005,
        low: close2 - 0.02,
        open: 1.20,
        prevClose: 1.20,
        board: 'ETF基金',
        trend: 'up',
        region: MarketRegion.aShare,
        timestamp: now,
        bidPrices: [close2 - 0.001],
        bidVolumes: const [1000],
        askPrices: [close2],
        askVolumes: const [1000],
      );
      final plan2 = EntryPlanner.evaluate(
        quote: leaderQuote2,
        candles: bars2,
        equity: 10000,
        cash: remainingCash1,
        marketValue: spent1,
        exposureLimit: 1.0,
        useBreakoutRetest: false,
        consensusBullScore: 0.82,
        riskSwitches: liveSwitches,
        enforceTailT1Window: true,
        now: now,
      );
      expect(plan2.accepted, isTrue, reason: plan2.rejection);
      final remainingCash2 = remainingCash1 - plan2.shares * plan2.maxEntryPrice;
      expect(remainingCash2, lessThanOrEqualTo(IntradayPolicy.maxResidualIdleCash));

      expect(
        IntradayPolicy.initialStopDistance(
          '300750',
          100.0,
          2.0,
          wideBoardBreathing: true,
        ),
        closeTo(2.8, 1e-6),
      );
      expect(
        IntradayPolicy.initialStopDistance('300750', 100.0, 2.0),
        closeTo(2.0, 1e-6),
      );
    });
  });
}
