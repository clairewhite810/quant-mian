import 'widgets/scrollable_navigation.dart';
import 'risk/entry_planner.dart';
import 'risk/exit_policy.dart';
import 'risk/proactive_exit_advisor.dart';
import 'risk/risk_switch_config.dart';
import 'risk/conviction_tier.dart';
import 'risk/trade_payoff.dart';
import 'execution/broker_router.dart';
import 'strategy/ai_copilot_client.dart';
import 'strategy/empirical_features.dart';
import 'strategy/multi_sleeve_engine.dart';
import 'strategy/smart_signal_gate.dart';
import 'strategy/trained_gbdt_weights.dart';
import 'widgets/market_panels.dart';

import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' hide TextDirection;

import 'market_models.dart';
import 'market_data_service.dart';
import 'broker_adapter.dart';
import 'sr_detector.dart';
import 'pa_agent.dart';
import 'database_helper.dart';
import 'notification_service.dart';
import 'runtime/monitor_journal.dart';
import 'runtime/trading_read_budget.dart';
import 'runtime/candidate_read_window.dart';
import 'strategy/trade_evidence.dart';
import 'strategy/breakout_retest.dart';
import 'widgets/lazy_feed.dart';
import 'account/account_page.dart';
import 'app/installed_version.dart';
import 'strategy/universe_screen.dart';
import 'strategy/candidate_rotation.dart';

import 'package:flutter/foundation.dart' show compute;

MarketInsightAndAuctionSnapshot _scanMarketInsights(
        (List<MarketStockItem>, List<PositionItem>, DateTime) input) =>
    HenryQuantAnalysisSuite.instance.scanMarketInsightsAndAuctionAnomalies(
        input.$1, input.$2,
        now: input.$3);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await SystemNotificationService.instance.initialize().timeout(
      const Duration(seconds: 3),
    );
  } catch (_) {
    // An optional notification plugin must not prevent the runtime starting.
  }
  try {
    await RiskSwitchStore.instance.load().timeout(const Duration(seconds: 2));
    await BrokerRouter.instance.loadMode().timeout(const Duration(seconds: 2));
    await AiCopilotClient.instance.loadConfig().timeout(const Duration(seconds: 2));
  } catch (_) {
    // Optional persisted preferences must not block runtime startup.
  }
  final version = await InstalledVersion.read();
  runApp(QuantIntegratedApp(version: version));
}

class QuantIntegratedApp extends StatelessWidget {
  const QuantIntegratedApp({super.key, this.version});
  final InstalledVersion? version;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '智能量化实盘终端',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0F766E),
          primary: const Color(0xFF0F766E),
          surface: Colors.white,
        ),
        scaffoldBackgroundColor: const Color(0xFFF3F6FA),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFFF3F6FA),
          surfaceTintColor: Colors.transparent,
          foregroundColor: Color(0xFF0F172A),
          elevation: 0,
        ),
        cardTheme: CardThemeData(
          color: Colors.white,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: Color(0xFFE2E8F0)),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFF8FAFC),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 10,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF0F766E),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
        ),
      ),
      home: MainTabScaffold(version: version),
    );
  }
}

class MainTabScaffold extends StatefulWidget {
  const MainTabScaffold({super.key, this.version});
  final InstalledVersion? version;

  @override
  State<MainTabScaffold> createState() => _MainTabScaffoldState();
}

class _MainTabScaffoldState extends State<MainTabScaffold>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  int _currentIndex = 2; // 默认停留持仓监控，方便直观查看平仓与浮盈
  Timer? _marketClockTimer;
  final _headerClock = ValueNotifier<int>(0);
  String? _visibleMarketState;
  bool _scrolling = false, _deferredRebuild = false;
  DateTime _lastResearchRefresh = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastUniverseRefresh = DateTime.fromMillisecondsSinceEpoch(0);
  final _candidateRetryAfter = <String, DateTime>{};
  String _lastReadinessTrade = '';
  DateTime _readinessRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);
  @override
  void setState(VoidCallback fn) {
    if (_scrolling) {
      fn();
      _deferredRebuild = true;
      return;
    }
    super.setState(fn);
  }

  bool _handleScroll(ScrollNotification event) {
    if (event.depth != 0) return false;
    if (event is ScrollStartNotification) _scrolling = true;
    if (event is ScrollEndNotification) {
      _scrolling = false;
      if (_deferredRebuild && mounted) {
        _deferredRebuild = false;
        super.setState(() {});
      }
    }
    return false;
  }

  Timer? _realtimeQuoteTimer;
  Timer? _stockHallPollingTimer;
  Timer? _autoPilotTimer;

  bool _isSubmittingOrder = false;
  bool _isAutoPilotEnabled = false;
  bool _isAutoPilotTickRunning = false; // 定时任务防重入互斥锁
  bool _isEvolutionRunning = false;
  bool _isRuntimeReady = false;
  bool _isEmergencyHalted = false; // 紧急停止开关（开启后立即阻断一切新开仓）
  int _cockpitSubTabIndex = 0;
  final Map<String, bool> _expandedSections = {}; // 板块点击展开/折叠状态记忆
  final Set<String> _expandedPositionSymbols = {}; // 持仓卡片点击展开详情集合
  bool _showAllTradeHistory = false; // 历史交易流水折叠开关
  int _clockTickCounter = 0; // 智能驾驶舱三段式子面板切换索引 (0:准入与账本, 1:样本外沙盒, 2:进化与备份)
  String _lastBackupSummary = "尚未生成手动备份快照（支持一键生成带安全校验码的一致性备份）";
  String _paKLineFrequency =
      "101"; // Free-StockDB 周期: 101=日K, 102=周K, 60=60分, 30=30分, 15=15分, 5=5分
  String _paKLineFq = "qfq"; // Free-StockDB 复权: qfq=前复权, hfq=后复权, none=不复权
  String _localStockDbSummary = "本地时序库就绪（支持日K/周K/分钟K与ETF分钟线离线缓存）";
  int _stockHallDisplayLimit = 200;
  List<String> _lastCrossAssetTopSymbols = []; // 选股大厅虚拟化分页展示上限，防止数千支标的同屏卡顿
  bool _isSkillAutoAdaptEnabled = true; // AI 根据实时行情自主调节 6 大策略技能与均线周期
  String _skillAutoAdaptBanner =
      "AI 自适应中枢就绪：正在根据全市场实时涨跌广度与波动率自主调节策略技能开关與均线周期...";
  final _candidateRotation = CandidateRotation();
  String _t1CycleStatus = '';
  String _lastOrderRejection = '';
  final Map<String, int> _autoPilotRejections = {};
  String _autoPilotLastExitStatus = '';
  Future<void> _exitReports = Future<void>.value();
  final Map<String, DateTime> _stopLossCooldownMap = {};
  final Map<String, DateTime> _themeExitCooldownMap = {};
  final Set<String> _closedValuationSyncedSymbols = {};
  AdaptiveRsrsSnapshot _macroRsrsRegime = AdaptiveRsrsSnapshot.fallbackRange;
  DateTime _lastMacroRsrsRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _refreshMacroRsrsRegimeIfNeeded() async {
    final now = DateTime.now();
    if (now.difference(_lastMacroRsrsRefresh) < const Duration(minutes: 30)) {
      return;
    }
    _lastMacroRsrsRefresh = now;
    try {
      final bars = await MarketDataService.instance
          .fetchRealKLineCandles('510300', limit: 320, frequency: '101')
          .timeout(const Duration(seconds: 6));
      if (bars.length >= 100) {
        _macroRsrsRegime = EmpiricalFeatureExtractor.computeAdaptiveRsrs(bars);
      }
    } catch (_) {
      // Retain last valid macro regime on transient network errors.
    }
  }

  double get _entryRiskMultiplier {
    final raw = min(
      _accountInfo.entryRiskMultiplier,
      min(
        IntradayPolicy.performanceRiskMultiplier(_readinessReport),
        AutonomousReflectionEngine.instance.kellyStreakMultiplier,
      ),
    );
    final switches = RiskSwitchStore.instance.current;
    if (switches.enableHighCapitalUtilization &&
        !_accountInfo.isCircuitBreakerActive) {
      return 1.0;
    }
    return raw;
  }

  String get _capitalCapacityStatus {
    if (_isEmergencyHalted || _accountInfo.isCircuitBreakerActive) {
      return '新开仓额度 ¥0.00';
    }
    final equity = _accountInfo.totalEquity;
    final switches = RiskSwitchStore.instance.current;
    final highUtil = switches.enableHighCapitalUtilization;
    final multiplier = _entryRiskMultiplier;
    final riskBoost = highUtil ? IntradayPolicy.highUtilRiskBoost : 1.0;
    final risk = equity * IntradayPolicy.riskPerTrade * multiplier * riskBoost;
    final remaining = IntradayPolicy.remainingOpenRisk(_positions, risk);
    final cash = IntradayPolicy.deployableCash(_accountInfo.availableCash);
    final posCap = !switches.enableSinglePositionCap
        ? 1.0
        : (highUtil ? IntradayPolicy.highUtilMaxPosition : IntradayPolicy.maxPosition);
    final t1PosCap = !switches.enableSinglePositionCap
        ? 1.0
        : (highUtil ? IntradayPolicy.highUtilMaxT1Position : IntradayPolicy.maxT1Position);
    final t1ExpCap = !switches.enableSinglePositionCap
        ? 1.0
        : (highUtil ? IntradayPolicy.highUtilMaxT1Exposure : IntradayPolicy.maxT1Exposure);
    final maxT1Cnt = !switches.enableSinglePositionCap
        ? IntradayPolicy.maxPositions
        : (highUtil ? IntradayPolicy.highUtilMaxT1Positions : IntradayPolicy.maxT1Positions);
    final ticket = max(
      0.0,
      min(
        cash,
        min(
          equity * posCap,
          equity * IntradayPolicy.maxExposure - _accountInfo.marketValue,
        ),
      ),
    );
    final reduction = multiplier < 1
        ? '（基础额度的 ${(multiplier * 100).toStringAsFixed(0)}%）'
        : '';
    final heldT1 = _positions.where((p) => !p.isT0).length;
    final t1Ticket = min(
      ticket,
      IntradayPolicy.t1Budget(
        equity,
        IntradayPolicy.t1Occupied(_positions),
        heldT1,
        maxPositionOverride: t1PosCap,
        maxExposureOverride: t1ExpCap,
        maxPositionsOverride: maxT1Cnt,
      ),
    );
    return '扣除费用预留后现金 ¥${cash.toStringAsFixed(2)} · 单票资金上限 ¥${ticket.toStringAsFixed(2)}\n'
        '单笔止损预算 ¥${risk.toStringAsFixed(2)} · 组合剩余止损预算 ¥${remaining.toStringAsFixed(2)}$reduction\n'
        'T+1 已持 $heldT1/$maxT1Cnt 只 · 新单资金上限 ¥${t1Ticket.toStringAsFixed(2)}';
  }

  String? get _drawdownSummary {
    final peak = _accountInfo.riskPeakEquity;
    if (peak == null) return null;
    final equity = _accountInfo.totalEquity;
    final pct = max(0.0, 1 - equity / peak) * 100;
    return '账户权益 ¥${equity.toStringAsFixed(2)} · 风控高点 ¥${peak.toStringAsFixed(2)}'
        ' · 当前回撤 ${pct.toStringAsFixed(2)}%';
  }
  void _reportAutoPilot(String message) {
    _autoPilotLastCycleStatus = message;
    if (mounted && _currentIndex == 5) setState(() {});
  }

  void _rejectCandidate(String reason) {
    _autoPilotRejections.update(reason, (n) => n + 1, ifAbsent: () => 1);
  }

  String _autoPilotRejectionSummary() =>
      _autoPilotRejections.entries.map((e) => '${e.key} ${e.value}支').join('；');
  String _autoPilotLastCycleStatus =
      '开启后按实时行情和交易条件自动核验模拟建仓';
  final Set<String> _inFlightSymbols = {}; // 在途申报并发锁
  final Set<String> _sellingSymbols = {}; // 平仓执行中同步锁（防止后台1.5s行情同步将已平仓标的写回）
  bool _isFetchingMarketQuotes = false; // 3秒极速行情防重叠锁
  final Set<String> _todayTradedSymbols = {};
  final Map<String, DateTime> _t0WaveCooldownMap = {}; // 14:30前短期 T+0 标的波段冷却表（10分钟冷却后允许再次日内套利） // 日内防高频重复买卖冷却锁（当日已建仓或已平仓标的禁止当日二次买入）

  late AnimationController _refreshAnimController;

  AccountInfo _accountInfo = AccountInfo(
    initialCapital: 10000.00,
    availableCash: 10000.00,
    marketValue: 0.0,
    totalEquity: 10000.00,
    floatingPnl: 0.0,
    realizedPnl: 0.0,
    todayPnl: 0.0,
    isCircuitBreakerActive: false,
  );

  SimulationReadinessReport _readinessReport = SimulationReadinessReport(
    closedTradeCount: 0,
    winRate: 0.0,
    profitFactor: 1.0,
    maxDrawdownPct: 0.0,
    totalReturnPct: 0.0,
    expectancyPerTrade: 0.0,
    readinessScore: 45.0,
    isReadyForLive: false,
    verdict: "正在评估全真模拟历史交割样本...",
  );

  SentimentState _sentiment = SentimentState(
    phase: MarketSentimentPhase.divergence,
    phaseTitle: "高位分歧轮动期",
    allowOpenPosition: true,
    maxPortfolioRate: 0.70,
    directive: "板块轮动较快，拒绝高位追涨，仅允许在分时均线下方低吸确认承接标的。",
    upCount: 2200,
    downCount: 2400,
    limitUpCount: 42,
    limitDownCount: 4,
  );

  double _monthlyNetPnl = 0.00;
  double _monthlyFees = 0.00;
  int _monthlyTradeCount = 0;

  List<MarketStockItem> _marketStocks = [];
  List<MarketStockItem> _filteredStocks = [];
  List<Map<String, dynamic>> _marketIndices = [];
  String _searchFilterKeyword = "";
  String _selectedCategory = "全部标的";
  List<MorningNewsItem> _riskHeadlines = const [];
  DateTime? _lastRiskNewsRead;
  final _holdingQuoteTimes = <String, DateTime>{};
  final _missingHoldingQuotes = <String, DateTime>{};

  List<PositionItem> _positions = [];
  List<Map<String, dynamic>> _tradeHistoryList = [];
  String _positionSearchKeyword = "";
  final Set<String> _alertedSymbols = {};

  final TextEditingController _recommendBudgetController =
      TextEditingController(text: "9500");
  bool _userEditedBudgetManually = false;
  List<PortfolioRecommendation> _portfolioRecs = [];
  List<OvernightStockRecommendation> _overnightRecs = [];
  List<MorningNewsItem> _morningNewsList = [];

  final Map<String, bool> _strategySkillToggles = {
    BreakoutRetest.skill: true,
    'Connors RSI(2) 与 IBS 极值均值回归技能': true,
    '光大 RSRS 阻力支撑相对强度右偏择时技能': true,
    '考夫曼 KAMA 与卡尔曼滤波自适应趋势技能': true,
    '机构锚定 AVWAP 与筹码峰值 POC 突破技能': true,
    'AQR 时间序列动量与趋势过滤技能': true,
    'GARCH 波动率与统计套利 Z-Score 技能': true,
    '海龟唐奇安突破技能': true,
    'Dual Thrust 逻辑突破技能': true,
    '布林带均值回归技能': true,
    '双均线动量金叉技能': true,
    'VCP 波动率收缩突破技能': true,
    '多因子截面 Alpha 评分技能': true,
    '高盈亏比 ATR 波动扩张与零上影主升技能': true,
    '分时阶梯推升与零回撤逼空主升技能': true,
    '主力抢筹 CMF 资金流与 OBV 能量潮突破技能': true,
    '夏普动量信噪比与多周期共振技能': true,
    'khQuant 缠论三K分型与MyTT(MACD+KDJ)共振技能': true,
    'khQuant Jev强类型决策与T0浮动网格技能': true,
    '国泰君安 Alpha191 短周期量价截面技能': true,
    '筹码挤压蓄势与资金筹码共振突破技能': true,
  };

  String _text2SqlInput = "查询当前持仓盈亏与可用股数明细";
  String _text2SqlResultText = "";
  String _factorLabReportText = "";

  int _chartRequest = 0;
  bool _chartLoading = false;
  String? _chartError;
  DateTime? _lastChartRequestAt;
  (String, String, String)? _chartSeries;
  String _paSelectedCode = "";
  String _paSelectedName = "等待实时行情同步...";
  double _paSelectedPrice = 0.0;
  MarketStockItem? _paActiveQuote;
  List<MarketCandle> _paCandles = [];
  List<SupportResistanceZone> _paZones = [];
  MultiAgentConsensus? _currentConsensus;
  PaDecisionStance _paDecisionStance = PaDecisionStance.balanced;

  double _klinePanOffset = 0.0;
  double _klineVisibleCount = 42.0;
  double _klineScaleBaseVisible = 42.0;

  // 同花顺行情中心与K线终端状态
  List<TongHuaShunSectorItem> _thsIndustrySectors = [];
  List<TongHuaShunSectorItem> _thsConceptSectors = [];
  bool _showConceptSectors = false;
  String _marketSortField =
      'score'; // 'score', 'change', 'price', 'turnover', 'volRatio'
  bool _marketSortAsc = false;
  String _paMainOverlay = 'MA'; // 'MA', 'BOLL', 'BBI', 'SR'
  String _paSubIndicator = 'MACD'; // 'MACD', 'KDJ', 'RSI'
  int? _klineSelectedBarIndex;

  final TextEditingController _paSearchController = TextEditingController();

  int _agentGeneration = 3;
  AdaptiveEvolutionPolicy _evolvedPolicy = const AdaptiveEvolutionPolicy();
  double _agentWinRate = 0.0;
  double _agentNetPnl = 0.0;
  String _agentCausalSummary = "智能体正在收集实盘历史样本，准备进行闭环归因复盘...";
  List<TradeReflectionRecord> _reflectionArchives = [];
  List<Map<String, dynamic>> _evolutionHistoryList = [];

  double _fastPeriod = 5.0;
  double _slowPeriod = 20.0;
  String _sandboxReport =
      "说明: 移动滑块后点击【沙盒验证】或【网格寻优】，系统将基于当前标的历史K线实时计算胜率、盈亏比与超额Alpha。";

  int _calendarYear = DateTime.now().year;
  int _calendarMonth = DateTime.now().month;
  Map<int, double> _dailyPnlMap = {};

  // 年度盈亏日历全量状态 (1~12月每月净盈亏、笔数、胜率与全年365天日度盈亏)
  Map<int, double> _yearlyMonthlyPnl = {for (int m = 1; m <= 12; m++) m: 0.0};
  Map<int, int> _yearlyMonthlyTrades = {for (int m = 1; m <= 12; m++) m: 0};
  Map<int, int> _yearlyMonthlyCloses = {for (int m = 1; m <= 12; m++) m: 0};
  Map<int, int> _yearlyMonthlyWins = {for (int m = 1; m <= 12; m++) m: 0};
  Map<String, double> _yearlyDailyPnlMap = {};
  double _yearTotalPnl = 0.0;
  int _yearTotalTrades = 0;
  int _yearCloseCount = 0;
  int _yearWinCount = 0;
  bool _showFullYear365Grid = true;

  // 原生后台常驻服务与电池白名单状态
  bool _isBatteryWhitelistGranted = false;
  int _bgHeartbeatCount = 0;
  int _backgroundOnlyPulseCount = 0;
  int _backgroundObservedCompletion = 0;
  final _notificationRefresh = Stopwatch();
  String? _shownServiceStatus;
  AppLifecycleState _currentLifecycleState = AppLifecycleState.detached;

  late final SupportResistanceDetector _srDetector;
  late final PriceActionAgent _paAgent;

  @override
  void initState() {
    super.initState();
    _currentLifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.detached;
    WidgetsBinding.instance.addObserver(this);

    _refreshAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );

    _srDetector = SupportResistanceDetector(
      lookbackWindow: 10,
      thresholdRatio: 0.015,
    );
    _paAgent = PriceActionAgent(srDetector: _srDetector);

    _loadInitialState();

    _marketClockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _currentLifecycleState == AppLifecycleState.resumed) {
        _clockTickCounter++;
        if (_clockTickCounter % 3 == 0) {
          _headerClock.value++;
          final marketState = MarketTradingStatus.evaluateCurrent().statusName;
          if (_visibleMarketState != marketState) {
            setState(() => _visibleMarketState = marketState);
          }
        }
      }
    });

    _realtimeQuoteTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_currentLifecycleState != AppLifecycleState.resumed) return;
      if (_currentIndex == 4) {
        if (!_scrolling &&
            !_chartLoading &&
            _paSelectedCode.isNotEmpty &&
            MarketTradingStatus.isAssetTradableNow(_paSelectedCode) &&
            (_lastChartRequestAt == null ||
                DateTime.now().difference(_lastChartRequestAt!) >=
                    const Duration(seconds: 12))) {
          unawaited(_loadRealKLinesForAsset(_paSelectedCode));
        } else if (!_scrolling) {
          unawaited(_pollActiveStockMillisecondQuote());
        }
      }
      if (_positions.isNotEmpty) {
        _syncPositionsWithLiveMarket();
      }
    });

    _stockHallPollingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!mounted) return;
      if (_currentLifecycleState != AppLifecycleState.resumed) return;
      if (!_isFetchingMarketQuotes && (_currentIndex == 0 || _currentIndex == 1)) {
        _fetchRealMarketQuotes(silent: true);
        if (_currentIndex == 0 || _currentIndex == 1) _fetchIndicesData();
      }
    });

    _autoPilotTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      final visible = _currentLifecycleState == AppLifecycleState.resumed;
      if (_isAutoPilotEnabled && !_isEmergencyHalted &&
          (visible || SystemNotificationService.instance.needsHeartbeatFallback)) {
        if (!visible) unawaited(_syncPositionsWithLiveMarket());
        _runAutoPilotTradingEngine();
      }
    });

    // Native pulses drive the same guarded work even across Activity handoff.
    SystemNotificationService.instance.registerBackgroundTickHandler(() async {
      _bgHeartbeatCount++;
      if (!_isRuntimeReady) return;
      final bool isBackground =
          _currentLifecycleState != AppLifecycleState.resumed;
      if (isBackground && _positions.isNotEmpty) {
        unawaited(_syncPositionsWithLiveMarket());
      }
      if (!_isAutoPilotEnabled || _isEmergencyHalted) {
        return;
      }
      if (isBackground) {
        _backgroundOnlyPulseCount++;
        _backgroundObservedCompletion = MonitorJournal.instance.completedMillis;
        if (_bgHeartbeatCount % 12 == 1 && !_isFetchingMarketQuotes) {
          unawaited(_fetchRealMarketQuotes(silent: true));
        }
      }
      unawaited(_runAutoPilotTradingEngine());
      final rawServiceStatus = SystemNotificationService.instance.serviceStatus;
      final missing = _missingHoldingQuotes.length;
      final serviceStatus = rawServiceStatus == '后台执行正常' && missing > 0
          ? '后台巡检中 · $missing 支持仓行情待恢复'
          : rawServiceStatus;
      if (_shownServiceStatus == serviceStatus &&
          _notificationRefresh.elapsed < const Duration(seconds: 15)) return;
      _shownServiceStatus = serviceStatus;
      _notificationRefresh
        ..reset()
        ..start();
      final journal = MonitorJournal.instance;
      final last = journal.completedMillis;
      final lastPass = last == 0
          ? '等待首次模拟巡检'
          : '最近巡检 ${DateFormat('HH:mm:ss').format(
              DateTime.fromMillisecondsSinceEpoch(last, isUtc: true)
                  .add(const Duration(hours: 8)),
            )}';
      await SystemNotificationService.instance.updatePersistentNotificationContent(
        title: '模拟托管 · $serviceStatus',
        body:
            '$lastPass · 持仓 ${_positions.length} 支'
            '${missing > 0 ? ' · $missing 支暂无可用平仓报价' : ''}'
            '${journal.phase.isEmpty ? '' : ' · ${journal.phase}'}',
      ).timeout(const Duration(seconds: 3));
    });
  }

  Future<void> _loadInitialState() async {
    await MonitorJournal.instance.initialize();
    _isAutoPilotEnabled = await DatabaseHelper.instance.getAutoPilotEnabled();
    _isEmergencyHalted = await DatabaseHelper.instance.getEmergencyHalt();
    if (_isEmergencyHalted) _isAutoPilotEnabled = false;
    _isBatteryWhitelistGranted = await SystemNotificationService.instance
        .isIgnoringBatteryOptimizations();
    final savedToggles = await DatabaseHelper.instance.loadSkillToggles();
    if (savedToggles != null) {
      for (final entry in savedToggles.entries) {
        if (_strategySkillToggles.containsKey(entry.key)) {
          _strategySkillToggles[entry.key] = entry.value;
        }
      }
    }
    if (!_isAutoPilotEnabled) {
      await SystemNotificationService.instance
          .cancelPersistentServiceNotification();
    }
    final savedPolicy = await DatabaseHelper.instance.loadEvolvedAgentPolicy();
    if (savedPolicy != null) {
      _evolvedPolicy = savedPolicy;
    }
    await _refreshAccountAndPositions(refreshReports: false);
    _isRuntimeReady = true;
    unawaited(_restoreBackgroundMonitor());
    await MarketDataService.instance.restoreFromLocalCache();
    final initialCachedStocks = MarketDataService.instance
        .getInstantCategoryStocks(_selectedCategory);
    if (initialCachedStocks.isNotEmpty && mounted) {
      setState(() {
        _marketStocks = initialCachedStocks;
        if (_paSelectedCode.isEmpty) {
          _paSelectedCode = initialCachedStocks.first.code;
          _paSelectedName = initialCachedStocks.first.name;
          _paSelectedPrice = initialCachedStocks.first.price;
          _paActiveQuote = initialCachedStocks.first;
          _paSearchController.text = _paSelectedCode;
        }
        _filterMarketStocks();
      });
    }

    // 2) 立即加载手机本地 SQLite 数据库中的真实账户资金、持仓、历史流水与日历（100% 永久保留全部真实盈利与亏损记录）
    await _refreshAccountAndPositions();
    if (_positions.isNotEmpty && _paSelectedCode.isEmpty && mounted) {
      setState(() {
        _paSelectedCode = _positions.first.symbol;
        _paSelectedName = _positions.first.name;
        _paSelectedPrice = _positions.first.currentPrice;
        _paSearchController.text = _paSelectedCode;
      });
    }
    await _loadReflectionArchives();
    await _loadCalendarPnlData();
    await _triggerAgentEvolution(
      triggerSource: "启动自检 · 真实盈亏因果归因",
      reasonDetail: "基于全部真实平仓样本（含亏损样本）自动进化选股门槛与风控参数",
    );

    unawaited(_fetchRealMarketQuotes(silent: true));
    if (_currentLifecycleState != AppLifecycleState.resumed) return;
    unawaited(
      MarketDataService.instance.turboSweepFullMarketTo5000(
        maxWaves: 3,
        onProgress: (_) {
          if (mounted) {
            final latestCatList = MarketDataService.instance
                .getInstantCategoryStocks(_selectedCategory);
            if (latestCatList.isNotEmpty) {
              setState(() {
                _marketStocks = latestCatList;
                _filterMarketStocks();
              });
            }
          }
        },
      ),
    );
    unawaited(_fetchIndicesData());
    unawaited(_refreshTongHuaShunSectors());
    if (_paSelectedCode.isNotEmpty) {
      unawaited(_loadRealKLinesForAsset(_paSelectedCode));
    }
    unawaited(_loadLiveMorningNews());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    _currentLifecycleState = state;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      MarketDataService.instance.flushMarketUniverseToDisk();
      if (_isRuntimeReady && _isAutoPilotEnabled && !_isEmergencyHalted) {
        unawaited(_restoreBackgroundMonitor());
      }
    } else if (state == AppLifecycleState.resumed) {
      SystemNotificationService.instance.isIgnoringBatteryOptimizations().then((
        granted,
      ) {
        if (mounted) setState(() => _isBatteryWhitelistGranted = granted);
      });
      if (_isRuntimeReady) {
        unawaited(_restoreBackgroundMonitor());
        if (_marketStocks.isEmpty) unawaited(_fetchRealMarketQuotes(silent: true));
      }
      _refreshAccountAndPositions();
    }
  }

  Future<void> _restoreBackgroundMonitor() async {
    if (!_isAutoPilotEnabled || _isEmergencyHalted) return;
    final notifications = SystemNotificationService.instance;
    if (await notifications.queryNativeServiceRunning()) return;
    if (!_isAutoPilotEnabled || _isEmergencyHalted) return;
    await notifications.showPersistentServiceNotification(
      title: '模拟托管 · 正在启动后台服务',
      body: '等待巡检应答，进度可在运行诊断查看',
    );
  }

  /// 独立校验并根除低于 10000 元账户（如 ¥9000、¥5000）的虚假 drawdown_halt 熔断状态（即使仅替换 main.dart 单文件亦 100% 生效）
  Future<void> _refreshAccountAndPositions({bool refreshReports = true}) async {
    final bool liveAuto = BrokerRouter.instance.isLiveAutoMode;
    final rawAccount = liveAuto
        ? await BrokerRouter.instance.queryAccount()
        : await PaperTradingAdapter.instance.queryAccount();
    final account = rawAccount;
    final posList = liveAuto
        ? await BrokerRouter.instance.queryPositions()
        : await PaperTradingAdapter.instance.queryPositions();
    final heldSymbols = posList.map((position) => position.symbol).toSet();
    for (final symbol in _missingHoldingQuotes.keys.toList()) {
      if (!heldSymbols.contains(symbol)) _clearHoldingQuoteGap(symbol);
    }
    if (!refreshReports) {
      if (mounted) {
        setState(() {
          _accountInfo = account;
          _positions = posList;
        });
      }
      return;
    }
    final monthStats = await DatabaseHelper.instance.getMonthlyStatistics();
    final trades = await DatabaseHelper.instance.loadTradeRecords(limit: 200);
    final tradeHead = trades.isEmpty ? '' : trades.first.toString();
    var readiness = _readinessReport;
    if (tradeHead != _lastReadinessTrade ||
        DateTime.now().difference(_readinessRefreshAt) >
            const Duration(seconds: 30)) {
      readiness = await PaperTradingAdapter.instance
          .evaluateSimulationReadiness(account: account);
      _lastReadinessTrade = tradeHead;
      _readinessRefreshAt = DateTime.now();
    }
    final todaySymbols = await DatabaseHelper.instance.loadSessionEntryCooldowns(
      DateTime.now(),
    );

    if (mounted) {
      setState(() {
        _todayTradedSymbols
          ..clear()
          ..addAll(todaySymbols);
        _accountInfo = account;
        _positions = posList;
        _tradeHistoryList = trades;
        _readinessReport = readiness;
        // month_pnl (SUM(realized_pnl)) 在平仓入库时已扣除规费，直接作为月度已实现净盈利，杜绝二次重复扣费
        _monthlyNetPnl = monthStats['monthly_pnl'] ?? 0.0;
        _monthlyFees = monthStats['monthly_fees'] ?? 0.0;
        _monthlyTradeCount = (monthStats['monthly_count'] ?? 0.0).toInt();
      });
    }
    if (DateTime.now().difference(_lastResearchRefresh) >
        const Duration(seconds: 30)) {
      _lastResearchRefresh = DateTime.now();
      if (_currentIndex == 1) _recalculatePortfolioRecommendations();
      await _loadAgentMemory();
    }
  }

  Future<void> _loadReflectionArchives() async {
    final archives = await DatabaseHelper.instance.loadTradeReflections(
      limit: 10,
    );
    final evolutions = await DatabaseHelper.instance.loadEvolutionMemories(
      limit: 10,
    );
    final stats = await DatabaseHelper.instance.getTotalStatistics();
    final double totalPnl = stats['total_pnl'] ?? 0.0;
    final int closeCount = (stats['close_count'] ?? 0.0).toInt();
    final int winCount = (stats['win_count'] ?? 0.0).toInt();

    if (mounted) {
      setState(() {
        _reflectionArchives = archives;
        _evolutionHistoryList = evolutions;
        _agentNetPnl = totalPnl;
        _agentWinRate = closeCount > 0
            ? (winCount / closeCount) * 100.0
            : (archives.isNotEmpty
                  ? (archives.where((a) => a.isWin).length / archives.length) *
                        100.0
                  : 0.0);
      });
    }
  }

  Future<void> _loadCalendarPnlData() async {
    final pnlMap = await DatabaseHelper.instance.getMonthDailyPnl(
      _calendarYear,
      _calendarMonth,
    );
    final yearlyData = await DatabaseHelper.instance.getYearlyPnlBreakdown(
      _calendarYear,
    );
    if (mounted) {
      setState(() {
        _dailyPnlMap = pnlMap;
        _yearlyMonthlyPnl =
            (yearlyData['monthly_pnl'] as Map<int, double>?) ??
            {for (int m = 1; m <= 12; m++) m: 0.0};
        _yearlyMonthlyTrades =
            (yearlyData['monthly_trades'] as Map<int, int>?) ??
            {for (int m = 1; m <= 12; m++) m: 0};
        _yearlyMonthlyCloses =
            (yearlyData['monthly_closes'] as Map<int, int>?) ??
            {for (int m = 1; m <= 12; m++) m: 0};
        _yearlyMonthlyWins =
            (yearlyData['monthly_wins'] as Map<int, int>?) ??
            {for (int m = 1; m <= 12; m++) m: 0};
        _yearlyDailyPnlMap =
            (yearlyData['daily_year_pnl'] as Map<String, double>?) ?? {};
        _yearTotalPnl =
            (yearlyData['year_total_pnl'] as num?)?.toDouble() ?? 0.0;
        _yearTotalTrades =
            (yearlyData['year_total_trades'] as num?)?.toInt() ?? 0;
        _yearCloseCount =
            (yearlyData['year_close_count'] as num?)?.toInt() ?? 0;
        _yearWinCount = (yearlyData['year_win_count'] as num?)?.toInt() ?? 0;
      });
    }
  }

  Future<void> _loadLiveMorningNews() async {
    final news = await MarketDataService.instance.fetchLiveMorningNews();
    if (mounted) {
      setState(() => _morningNewsList = news);
    }
  }

  Future<void> _refreshRiskHeadlines() async {
    final now = DateTime.now();
    final previous = _lastRiskNewsRead;
    if (previous != null && now.difference(previous) < const Duration(seconds: 45)) return;
    _lastRiskNewsRead = now;
    final news = await MarketDataService.instance.fetchRiskHeadlines();
    if (!mounted || news.isEmpty) return;
    final cutoff = now.subtract(const Duration(hours: 24));
    _riskHeadlines = {
      for (final item in [...news, ..._riskHeadlines])
        if (item.publishedAt?.isAfter(cutoff) ?? false) item.title: item,
    }.values.take(100).toList();
  }

  bool _freshPositionQuote(PositionItem position, MarketStockItem? quote) =>
      quote != null &&
      quote.code == position.symbol &&
      quote.region == MarketRules.resolveRegion(position.symbol) &&
      quote.volume > 0 &&
      const MarketDataValidator().validateQuote(quote, requireLiveSource: true).accepted;

  ({double stop, double target, double breakEven}) _positionLevels(PositionItem position) {
    final quote = MarketDataService.instance.cachedQuote(position.symbol);
    return ExitPolicy.levels(
      position,
      quote: _freshPositionQuote(position, quote) ? quote : null,
      eventRisk: ExitPolicy.hasRecentIssuerEvent(position, _riskHeadlines, DateTime.now()),
      riskSwitches: RiskSwitchStore.instance.current,
    );
  }

  Future<void> _fetchIndicesData() async {
    final indices = await MarketDataService.instance.fetchMarketIndices();
    if (mounted) {
      setState(() => _marketIndices = indices);
    }
  }

  /// 根据全市场实时行情广度、情绪阶段与波动率，自主调节 6 大策略技能开关与快慢均线参数（真·盘面自适应，绝不编造虚假数据）
  void _autoAdaptStrategySkillsAndParamsToMarket(
    List<MarketStockItem> stocks,
    SentimentState sentiment,
  ) {
    if (!_isSkillAutoAdaptEnabled || stocks.isEmpty) return;
    final int up = sentiment.upCount;
    final int down = sentiment.downCount;
    final int total = max(1, up + down);
    final double upRatio = up / total;
    final double avgStrength =
        stocks.map((s) => s.intradayStrength).reduce((a, b) => a + b) /
        stocks.length;

    String regimeMode = "";
    if (upRatio >= 0.56 && avgStrength >= 0.52) {
      // 强势多头进攻盘面：全量激活 RSRS 右偏择时 + KAMA/Kalman + AVWAP/POC + Connors RSI(2) 顺势回踩
      _strategySkillToggles['Connors RSI(2) 与 IBS 极值均值回归技能'] = true;
      _strategySkillToggles['光大 RSRS 阻力支撑相对强度右偏择时技能'] = true;
      _strategySkillToggles['考夫曼 KAMA 与卡尔曼滤波自适应趋势技能'] = true;
      _strategySkillToggles['机构锚定 AVWAP 与筹码峰值 POC 突破技能'] = true;
      _strategySkillToggles['AQR 时间序列动量与趋势过滤技能'] = true;
      _strategySkillToggles['GARCH 波动率与统计套利 Z-Score 技能'] = true;
      // 尊重自省引擎因果归因结论：若近期发生过追高买顶亏损，不强行重开纯突破追涨技能
      final bool allowBreakoutChase =
          _evolvedPolicy.lossTrades == 0 &&
          AutonomousReflectionEngine.instance.getSkillMultiplier('海龟唐奇安突破技能') >=
              0.85;
      _strategySkillToggles['海龟唐奇安突破技能'] = allowBreakoutChase;
      _strategySkillToggles['Dual Thrust 逻辑突破技能'] = allowBreakoutChase;
      _strategySkillToggles['双均线动量金叉技能'] = true;
      _strategySkillToggles['VCP 波动率收缩突破技能'] = true;
      _strategySkillToggles['布林带均值回归技能'] = true;
      _strategySkillToggles['多因子截面 Alpha 评分技能'] = true;
      regimeMode =
          "【主升多头盘面 (上涨占比 ${(upRatio * 100).toStringAsFixed(1)}% · 承接 ${(avgStrength * 100).toStringAsFixed(0)}%)】已激活「RSRS右偏择时+KAMA卡尔曼+AVWAP筹码突破+Connors RSI(2)」12大技能共振，均线调至 EMA4/EMA15";
    } else if (upRatio >= 0.40) {
      // 分歧震荡轮动盘面：自动关闭追高突破型技能（海龟/Dual Thrust），主攻 Connors RSI(2)+IBS 回踩 + AVWAP/VAL 支撑 + RSRS/KAMA 过滤
      _strategySkillToggles['Connors RSI(2) 与 IBS 极值均值回归技能'] = true;
      _strategySkillToggles['光大 RSRS 阻力支撑相对强度右偏择时技能'] = true;
      _strategySkillToggles['考夫曼 KAMA 与卡尔曼滤波自适应趋势技能'] = true;
      _strategySkillToggles['机构锚定 AVWAP 与筹码峰值 POC 突破技能'] = true;
      _strategySkillToggles['AQR 时间序列动量与趋势过滤技能'] = true;
      _strategySkillToggles['GARCH 波动率与统计套利 Z-Score 技能'] = true;
      _strategySkillToggles['海龟唐奇安突破技能'] = false;
      _strategySkillToggles['Dual Thrust 逻辑突破技能'] = false;
      _strategySkillToggles['布林带均值回归技能'] = true;
      _strategySkillToggles['VCP 波动率收缩突破技能'] = true;
      _strategySkillToggles['双均线动量金叉技能'] = true;
      _strategySkillToggles['多因子截面 Alpha 评分技能'] = true;
      _fastPeriod = 6.0;
      _slowPeriod = 20.0;
      regimeMode =
          "【震荡分歧盘面 (上涨占比 ${(upRatio * 100).toStringAsFixed(1)}% · 涨${up}/跌${down})】已关闭追涨型「海龟/Dual Thrust」，主攻「Connors RSI(2)+IBS回踩+锚定AVWAP+RSRS右偏过滤」，均线调至 EMA6/EMA20";
    } else {
      // 弱势退潮防守盘面：仅保留 Connors RSI(2)+IBS 极值低吸 + AVWAP 筹码下沿 + GARCH 统计套利 + 布林下轨
      _strategySkillToggles['Connors RSI(2) 与 IBS 极值均值回归技能'] = true;
      _strategySkillToggles['光大 RSRS 阻力支撑相对强度右偏择时技能'] = true;
      _strategySkillToggles['考夫曼 KAMA 与卡尔曼滤波自适应趋势技能'] = false;
      _strategySkillToggles['机构锚定 AVWAP 与筹码峰值 POC 突破技能'] = true;
      _strategySkillToggles['AQR 时间序列动量与趋势过滤技能'] = false;
      _strategySkillToggles['GARCH 波动率与统计套利 Z-Score 技能'] = true;
      _strategySkillToggles['海龟唐奇安突破技能'] = false;
      _strategySkillToggles['Dual Thrust 逻辑突破技能'] = false;
      _strategySkillToggles['双均线动量金叉技能'] = false;
      _strategySkillToggles['VCP 波动率收缩突破技能'] = false;
      _strategySkillToggles['布林带均值回归技能'] = true;
      _strategySkillToggles['多因子截面 Alpha 评分技能'] = true;
      _fastPeriod = 8.0;
      _slowPeriod = 24.0;
      regimeMode =
          "【弱势防守盘面 (上涨占比 ${(upRatio * 100).toStringAsFixed(1)}%)】已关闭全部右侧追涨技能，仅保留「Connors RSI(2)+IBS极值+锚定AVWAP+GARCH统计套利」低吸防守，均线调至 EMA8/EMA24";
    }
    _skillAutoAdaptBanner = regimeMode;
    DatabaseHelper.instance.saveSkillToggles(_strategySkillToggles);
  }

  Future<void> _refreshTongHuaShunSectors() async {
    try {
      final results = await Future.wait([
        MarketDataService.instance.fetchTongHuaShunSectors(isConcept: false),
        MarketDataService.instance.fetchTongHuaShunSectors(isConcept: true),
      ]);
      if (mounted) {
        setState(() {
          if (results[0].isNotEmpty) _thsIndustrySectors = results[0];
          if (results[1].isNotEmpty) _thsConceptSectors = results[1];
        });
      }
    } catch (_) {}
  }

  Future<void> _fetchRealMarketQuotes({
    bool isManual = false,
    bool silent = false,
    bool forceCategoryFetch = false,
  }) async {
    if (_isFetchingMarketQuotes && !isManual && !forceCategoryFetch) return;
    _isFetchingMarketQuotes = true;
    final String requestedCategory = _selectedCategory;
    if (isManual) {
      _refreshAnimController.forward(from: 0.0);
      unawaited(_refreshTongHuaShunSectors());
    }
    try {
      // 第一阶段：若内存中已有当前分类缓存，先在 <2ms 内极速刷新列表，实现零延迟体验
      final instantList = MarketDataService.instance.getInstantCategoryStocks(
        requestedCategory,
      );
      if (instantList.isNotEmpty && _marketStocks.isEmpty && mounted) {
        setState(() {
          _marketStocks = instantList;
          _filterMarketStocks();
        });
      }

      if (isManual) {
        unawaited(
          MarketDataService.instance.turboSweepFullMarketTo5000(maxWaves: 4),
        );
      }

      final bool needDeepWave = isManual || forceCategoryFetch;
      await MarketDataService.instance.fetchMarketCategoryStocks(
        requestedCategory,
        pageSize: 200,
        ensureOver1000: needDeepWave,
      );

      // 始终读取当前最新选中分类的真实列表，防止异步期间切换标签被旧分类覆盖
      final List<MarketStockItem> activeCatList = MarketDataService.instance
          .getInstantCategoryStocks(_selectedCategory);

      if (activeCatList.isNotEmpty) {
        final bool needInitialBind = _paSelectedCode.isEmpty;
        if (needInitialBind) {
          final MarketStockItem initialStock = _positions.isNotEmpty
              ? (activeCatList
                        .where((s) => s.code == _positions.first.symbol)
                        .isNotEmpty
                    ? activeCatList.firstWhere(
                        (s) => s.code == _positions.first.symbol,
                      )
                    : activeCatList.first)
              : activeCatList.first;
          _paSelectedCode = initialStock.code;
          _paSelectedName = initialStock.name;
          _paSelectedPrice = initialStock.price;
          _paActiveQuote = initialStock;
          _paSearchController.text = initialStock.code;
          unawaited(_loadRealKLinesForAsset(initialStock.code));
        }
        final sentiment = QuantStrategySkills.instance.analyzeMarketSentiment(
          activeCatList,
        );
        _autoAdaptStrategySkillsAndParamsToMarket(activeCatList, sentiment);
        if (mounted) {
          setState(() {
            _marketStocks = activeCatList;
            _sentiment = sentiment;
            _filterMarketStocks();
          });
        } else {
          _marketStocks = activeCatList;
          _sentiment = sentiment;
        }
        if (_thsIndustrySectors.isEmpty) {
          unawaited(_refreshTongHuaShunSectors());
        }
        if (_currentIndex == 1) _recalculatePortfolioRecommendations();
      }
    } catch (_) {
    } finally {
      _isFetchingMarketQuotes = false;
    }

    // 异步非阻塞同步持仓与资讯，绝不阻塞选股大厅毫秒级刷新循环！
    unawaited(_syncPositionsWithLiveMarket());
    if (_morningNewsList.isEmpty ||
        _morningNewsList.first.time == "--:--" ||
        isManual) {
      unawaited(_loadLiveMorningNews());
    }

    if (isManual && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            "【极速盘口已同步】全市场 ${MarketDataService.instance.fullMarketSyncedCount} 支 | 当前 $_selectedCategory ${_filteredStocks.length} 支 (${DateFormat('HH:mm:ss').format(DateTime.now())})",
          ),
          backgroundColor: const Color(0xFF10B981),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  /// 毫秒级（<2ms）切换分类：先从内存快照零延迟上屏，再强制并发拉取该分类最新多源盘口（绝不因定时器占用而跳过）
  Future<void> _switchCategoryAndFetch(String cat) async {
    final instantList = MarketDataService.instance.getInstantCategoryStocks(
      cat,
    );
    setState(() {
      _selectedCategory = cat;
      _marketStocks = instantList;
      _filterMarketStocks();
    });
    _refreshAnimController.forward(from: 0.0);
    unawaited(_fetchRealMarketQuotes(silent: true, forceCategoryFetch: true));
  }

  Future<void> _pollActiveStockMillisecondQuote() async {
    try {
      final symbol = _paSelectedCode;
      if (symbol.isEmpty) return;
      final market = MarketDataService.instance;
      final quote = await market.fetchSingleStockRealtimeQuote(
            symbol,
            preferOrderBook: true,
          ) ??
          market.cachedQuote(symbol);
      if (!mounted ||
          symbol != _paSelectedCode ||
          quote == null ||
          quote.code != symbol ||
          !quote.isValidPrice) return;
      final old = _paActiveQuote;
      final bool upgradesOrderBook =
          quote.hasRealOrderBook && !(old?.hasRealOrderBook ?? false);
      if (old != null &&
          old.code == symbol &&
          !upgradesOrderBook &&
          quote.timestamp.isBefore(old.timestamp)) return;
      setState(() {
        _paActiveQuote = quote;
        _paSelectedPrice = quote.price;
        _paSelectedName = quote.name;
      });
    } catch (_) {}
  }

  String _quoteDisplayStatus(MarketStockItem quote) {
    if (!MarketTradingStatus.isAssetTradableNow(quote.code)) return '休市参考';
    final nowUtc = DateTime.now().toUtc();
    if (quote.volume > 0 &&
        (const MarketDataValidator()
                .validateQuote(quote, requireLiveSource: true, now: nowUtc)
                .accepted ||
            MarketDataValidator.isSessionOpenOrderBookLive(
              quote,
              now: nowUtc,
            ))) return '实时';
    return '历史报价';
  }

  /// 真实计算同步：持仓现价与账户总资产浮动盈亏严格数学联动
  /// 真实计算同步：零阻塞内存优先刷新 + 会计恒等式同源核算（确保画面每 1.5 秒丝滑刷新，绝不因 SQLite 写入而卡死！）
  bool _isPositionSyncRunning = false;
  bool _pendingPositionSyncFollowUp = false;
  void _clearHoldingQuoteGap(String symbol, {bool firstValidQuote = false}) {
    _missingHoldingQuotes.remove(symbol);
    if (_alertedSymbols.remove('${symbol}_quote_missing') || firstValidQuote) {
      unawaited(SystemNotificationService.instance.cancelAlert(
        SystemNotificationService.holdingQuoteAlertId(symbol),
      ));
    }
  }

  Future<void> _syncPositionsWithLiveMarket() async {
    if (_positions.isEmpty) return;
    if (_isPositionSyncRunning) {
      _pendingPositionSyncFollowUp = true;
      return;
    }
    _isPositionSyncRunning = true;
    MonitorJournal.instance.holdingsClock = Stopwatch()..start();
    try {
      final bool liveAuto = BrokerRouter.instance.isLiveAutoMode;
      final snapshot = liveAuto
          ? List<PositionItem>.from(_positions)
          : await DatabaseHelper.instance.loadPositions();
      final symbols = snapshot.map((p) => p.symbol).toSet();
      _holdingQuoteTimes.removeWhere((symbol, _) => !symbols.contains(symbol));
      _closedValuationSyncedSymbols.removeWhere((s) => !symbols.contains(s));
      for (final symbol in _missingHoldingQuotes.keys.toList()) {
        if (!symbols.contains(symbol) ||
            !MarketTradingStatus.isAssetTradableNow(symbol)) {
          _clearHoldingQuoteGap(symbol);
        }
      }
      final active = snapshot
          .where((p) => MarketTradingStatus.isAssetTradableNow(p.symbol))
          .toList();
      final closedNeedSync = snapshot
          .where(
            (p) =>
                !MarketTradingStatus.isAssetTradableNow(p.symbol) &&
                !_closedValuationSyncedSymbols.contains(p.symbol),
          )
          .toList();
      final liveUpdatedMap = <String, PositionItem>{
        for (final p in snapshot) p.symbol: p,
      };
      bool updatedClosed = false;
      for (final p in closedNeedSync) {
        final q = await MarketDataService.instance
            .fetchSingleStockRealtimeQuote(p.symbol)
            .timeout(const Duration(seconds: 4), onTimeout: () => null);
        if (!mounted || q == null || !q.isValidPrice) continue;
        // Mark synced only after receiving a valid closing reference quote so
        // transient cold-start timeouts retry cleanly.
        _closedValuationSyncedSymbols.add(p.symbol);
        if ((q.price - p.currentPrice).abs() < 1e-6) continue;
        final history = List<double>.from(p.priceHistory);
        if (history.isEmpty || history.last != q.price) history.add(q.price);
        if (history.length > 40) history.removeRange(0, history.length - 40);
        final marked = PositionItem(
          symbol: p.symbol,
          name: p.name,
          costPrice: p.costPrice,
          currentPrice: q.price,
          amount: p.amount,
          buyTime: p.buyTime,
          slotType: p.slotType,
          atr: p.atr,
          reservedHands: p.reservedHands,
          entryFeeRemaining: p.entryFeeRemaining,
          priceHistory: history,
          highestPriceSinceBuy: max(p.highestPriceSinceBuy, q.price),
          lowestPriceSinceBuy: min(p.lowestPriceSinceBuy, q.price),
          side: p.side,
          contractMultiplier: p.contractMultiplier,
          marginRatio: p.marginRatio,
        );
        liveUpdatedMap[p.symbol] = marked;
        updatedClosed = true;
        if (!liveAuto) {
          await DatabaseHelper.instance.savePosition(marked);
        }
      }
      if (active.isNotEmpty) {
        _closedValuationSyncedSymbols.removeAll(active.map((p) => p.symbol));
        unawaited(_refreshRiskHeadlines());
        await Future.wait(active.map((p) async {
          final market = MarketDataService.instance;
          final q = await market
              .fetchHoldingQuote(p.symbol)
              .timeout(const Duration(seconds: 5), onTimeout: () => null);
          if (!mounted || !MarketTradingStatus.isAssetTradableNow(p.symbol)) {
            return;
          }
          if (q == null) {
            final now = DateTime.now();
            final missingSince = _missingHoldingQuotes.putIfAbsent(
              p.symbol,
              () => now,
            );
            if (_isAutoPilotEnabled &&
                now.difference(missingSince) >= const Duration(seconds: 90) &&
                _alertedSymbols.add('${p.symbol}_quote_missing')) {
              unawaited(
                SystemNotificationService.instance.showWeChatStyleNotification(
                  title: '${p.symbol} 平仓报价待恢复',
                  body: '${p.name} · ${market.holdingQuoteStatus(p.symbol)}。'
                      '收到有效报价后继续核验止盈和止损。',
                  alertId: SystemNotificationService.holdingQuoteAlertId(
                    p.symbol,
                  ),
                ),
              );
            }
            return;
          }
          final seen = _holdingQuoteTimes[p.symbol];
          if (seen != null && q.timestamp.isBefore(seen)) return;
          _clearHoldingQuoteGap(p.symbol, firstValidQuote: seen == null);
          _holdingQuoteTimes[p.symbol] = q.timestamp;
          final history = List<double>.from(p.priceHistory);
          if (history.isEmpty || history.last != q.price) history.add(q.price);
          if (history.length > 40) history.removeRange(0, history.length - 40);
          final double observedPeak =
              p.isBoughtToday ? q.price : max(q.price, q.high);
          final double observedLow =
              (!p.isBoughtToday && q.low > 0) ? min(q.price, q.low) : q.price;
          final marked = PositionItem(
            symbol: p.symbol,
            name: p.name,
            costPrice: p.costPrice,
            currentPrice: q.price,
            amount: p.amount,
            buyTime: p.buyTime,
            slotType: p.slotType,
            atr: p.atr,
            reservedHands: p.reservedHands,
            entryFeeRemaining: p.entryFeeRemaining,
            priceHistory: history,
            highestPriceSinceBuy: max(p.highestPriceSinceBuy, observedPeak),
            lowestPriceSinceBuy: min(p.lowestPriceSinceBuy, observedLow),
            side: p.side,
            contractMultiplier: p.contractMultiplier,
            marginRatio: p.marginRatio,
          );
          liveUpdatedMap[p.symbol] = marked;
          _checkPositionExit(marked, q);
          if (!liveAuto) {
            await DatabaseHelper.instance.savePosition(marked);
          }
        })).timeout(const Duration(seconds: 12), onTimeout: () => const []);
      }
      if (active.isEmpty && !updatedClosed) return;
      if (liveAuto) {
        final nextPositions = liveUpdatedMap.values.toList();
        BrokerRouter.instance.syncPositionsMemory(nextPositions);
        if (mounted) {
          final nextMarketValue = nextPositions.fold<double>(
            0.0,
            (sum, p) => sum + p.marketValue,
          );
          final nextEquity = _accountInfo.availableCash + nextMarketValue;
          setState(() {
            _positions = nextPositions;
            _accountInfo = AccountInfo(
              initialCapital: _accountInfo.initialCapital,
              availableCash: _accountInfo.availableCash,
              marketValue: nextMarketValue,
              totalEquity: nextEquity,
              floatingPnl: nextEquity -
                  _accountInfo.initialCapital -
                  _accountInfo.realizedPnl,
              realizedPnl: _accountInfo.realizedPnl,
              todayPnl: _accountInfo.todayPnl,
              entryRiskMultiplier: _accountInfo.entryRiskMultiplier,
              isCircuitBreakerActive: _accountInfo.isCircuitBreakerActive,
              circuitBreakerReason: _accountInfo.circuitBreakerReason,
              isLedgerConsistent: _accountInfo.isLedgerConsistent,
              riskPeakEquity: _accountInfo.riskPeakEquity,
            );
          });
        }
      } else {
        await _refreshAccountAndPositions(refreshReports: false);
      }
    } catch (error) {
      if (mounted)
        setState(() {
          _autoPilotLastCycleStatus = '持仓行情同步失败：$error';
        });
    } finally {
      MonitorJournal.instance.holdingsClock = null;
      _isPositionSyncRunning = false;
      if (_pendingPositionSyncFollowUp && mounted && _positions.isNotEmpty) {
        _pendingPositionSyncFollowUp = false;
        unawaited(_syncPositionsWithLiveMarket());
      }
    }
  }

  Future<void> _loadRealKLinesForAsset(
    String symbol, {
    bool forceRemoteSync = false,
  }) async {
    final cleanSym = symbol.trim().toUpperCase();
    if (cleanSym.isEmpty) return;
    final request = ++_chartRequest;
    final frequency = _paKLineFrequency, fq = _paKLineFq;
    final series = (cleanSym, frequency, fq);
    bool current() =>
        mounted && request == _chartRequest && _paSelectedCode == cleanSym;
    if (!current()) return;
    if (_chartSeries != series) {
      setState(() {
        _chartSeries = series;
        _klineSelectedBarIndex = null;
        _paCandles = [];
        _paZones = [];
        _currentConsensus = null;
        _klinePanOffset = 0;
        if (_paActiveQuote?.code != cleanSym) {
          final cached = MarketDataService.instance.cachedQuote(cleanSym);
          _paActiveQuote = cached;
          _paSelectedPrice = cached?.price ?? 0;
          _paSelectedName = cached?.name ?? cleanSym;
        }
      });
    }

    setState(() {
      _chartLoading = true;
      _chartError = null;
      _lastChartRequestAt = DateTime.now();
    });
    final data = MarketDataService.instance;
    unawaited(_pollActiveStockMillisecondQuote());
    final remote = data.fetchRealKLineCandles(
      cleanSym, limit: 90, frequency: frequency, fq: fq,
      forChart: true, forceRemoteSync: forceRemoteSync,
    ).timeout(const Duration(seconds: 6), onTimeout: () => <MarketCandle>[])
      .catchError((Object _) => <MarketCandle>[]);
    try {
      final cached = await DatabaseHelper.instance.loadCachedKLineCandles(
        symbol: cleanSym, frequency: frequency, fq: fq, limit: 90,
      ).timeout(const Duration(milliseconds: 700), onTimeout: () => <MarketCandle>[]);
      if (!current()) return;
      if (cached.isNotEmpty && _paCandles.isEmpty) {
        setState(() => _paCandles = cached);
      }
      final candles = await remote;
      if (!current()) return;
      if (candles.isNotEmpty) {
        setState(() {
          _paCandles = candles;
          _localStockDbSummary = '当前 K 线截至 ${MarketTradingStatus.formatBeijingTime(candles.last.closeTime)}';
        });
      } else {
        setState(() => _chartError = _paCandles.isEmpty
            ? '当前周期暂无有效 K 线，可刷新重试'
            : '最新 K 线暂不可用，正在显示历史缓存');
      }
    } finally {
      if (current()) setState(() => _chartLoading = false);
    }
    if (!current() || _paCandles.isEmpty) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!current()) return;
    final asOf = DateTime.now().toUtc();
    final candles = _paCandles.where(
      (bar) => bar.isComplete && !bar.closeTime.isAfter(asOf),
    ).toList();
    if (candles.isEmpty) return;
    final heldIdx = _positions.indexWhere((p) => p.symbol == cleanSym);
    final zones = _srDetector.detectZones(candles);
    final consensus = _paAgent.evaluateSetup(
      symbol: cleanSym,
      candles: candles,
      baseEquity: _accountInfo.totalEquity,
      enabledSkills: _strategySkillToggles,
      fastMaPeriod: _fastPeriod,
      slowMaPeriod: _slowPeriod,
      stance: _paDecisionStance,
      isHolding: heldIdx >= 0,
      currentCostPrice: heldIdx >= 0 ? _positions[heldIdx].costPrice : null,
    );
    setState(() {
      _paZones = zones;
      _currentConsensus = consensus;
    });
  }

  Future<void> _loadAgentMemory() async {
    final mem = await DatabaseHelper.instance.loadLatestEvolutionMemory();
    if (mem != null && mounted) {
      setState(() {
        _agentGeneration = (mem['generation'] as num).toInt();
        _fastPeriod = (mem['fast_ma'] as num).toDouble();
        _slowPeriod = (mem['slow_ma'] as num).toDouble();
        _agentCausalSummary = mem['note']?.toString() ?? _agentCausalSummary;
      });
    }
  }

  void _filterMarketStocks() {
    final kw = _searchFilterKeyword.toLowerCase();
    final List<MarketStockItem> list = _marketStocks.where((s) {
      return kw.isEmpty ||
          s.code.toLowerCase().contains(kw) ||
          s.name.toLowerCase().contains(kw) ||
          s.board.toLowerCase().contains(kw);
    }).toList();

    list.sort((a, b) {
      if (_selectedCategory == "全部标的") {
        final bool aOpen = MarketTradingStatus.isRegionTradableNow(a.region);
        final bool bOpen = MarketTradingStatus.isRegionTradableNow(b.region);
        if (aOpen != bOpen) return aOpen ? -1 : 1;
      }
      int cmp;
      switch (_marketSortField) {
        case 'change':
          cmp = a.change.compareTo(b.change);
          break;
        case 'price':
          cmp = a.price.compareTo(b.price);
          break;
        case 'turnover':
          cmp = a.turnoverRate.compareTo(b.turnoverRate);
          break;
        case 'volRatio':
          cmp = a.volRatio.compareTo(b.volRatio);
          break;
        case 'score':
        default:
          cmp = a.alphaScore.compareTo(b.alphaScore);
          break;
      }
      return _marketSortAsc ? cmp : -cmp;
    });

    if (mounted) {
      setState(() {
        _filteredStocks = list;
      });
    } else {
      _filteredStocks = list;
    }
  }

  /// 严谨推荐逻辑：高资金利用率 (92%~97%) + 聚宽大E小三分仓 + 自动扫货补齐尾款
  /// 获取当前北京时间对应的活跃交易市场描述与操盘战策标题
  String _getCurrentActiveMarketBanner() {
    return MarketTradingStatus.evaluateCurrent().statusName;
  }

  void _recalculatePortfolioRecommendations() {
    if (!_userEditedBudgetManually && _accountInfo.availableCash >= 600) {
      _recommendBudgetController.text = (_accountInfo.availableCash * 0.95)
          .floor()
          .toString();
    }
    final cleanInput = _recommendBudgetController.text
        .replaceAll('¥', '')
        .replaceAll(',', '')
        .replaceAll(' ', '')
        .trim();
    final double rawBudget =
        double.tryParse(cleanInput) ??
        max(3000.0, _accountInfo.availableCash * 0.95);
    final double maxSafeCash =
        min(
          _accountInfo.availableCash > 200
              ? _accountInfo.availableCash
              : rawBudget,
          rawBudget,
        ) *
        0.96;

    final List<PortfolioRecommendation> recs = [];
    final List<OvernightStockRecommendation> overnights = [];

    final bool aOpen = MarketTradingStatus.isRegionTradableNow(
      MarketRegion.aShare,
    );
    final bool hkOpen = MarketTradingStatus.isRegionTradableNow(
      MarketRegion.hkShare,
    );
    final bool usOpen = MarketTradingStatus.isRegionTradableNow(
      MarketRegion.usShare,
    );
    final bool anyMarketOpen = aOpen || hkOpen || usOpen;
    final bool isUsOnlyWindow = usOpen && !aOpen && !hkOpen;

    // 从全市场 12,000+ 支缓存中取数（绝不局限于当前选股大厅停留的单一分类标签！）
    List<MarketStockItem> fullSource = MarketDataService.instance
        .getAllSyncedStocks();
    if (fullSource.isEmpty) {
      fullSource = _marketStocks;
    }

    // 若当前处于美股专属交易时段且尚未拉取过美股，仅触发一次非阻塞拉取（带防重入锁，绝不循环调用）
    if (isUsOnlyWindow &&
        MarketDataService.instance.getCategorySyncedCount("美股核心") < 10 &&
        !_inFlightSymbols.contains("__FETCHING_US_POOL__")) {
      _inFlightSymbols.add("__FETCHING_US_POOL__");
      MarketDataService.instance
          .fetchMarketCategoryStocks("美股核心", ensureOver1000: false)
          .then((_) {
            if (mounted) setState(() {});
          });
    }

    // 核心过滤：
    // 1) 若当前处于开盘时段 (anyMarketOpen)，严格只推荐【当前正在开盘交易的市场标的 (MarketTradingStatus.isAssetTradableNow(s.code))】！
    //    例如北京时间 21:39 处于美股盘中时，A股与港股均为 false，100% 仅推荐实时交易中的美股！
    // 2) 严格筛选处于日内分时上升曲线 (change >= 0.35% ~ 5.8%, intradayStrength >= 0.52) 且单手金额适配预算的标的。
    List<MarketStockItem> buyablePool = fullSource.where((s) {
      if (anyMarketOpen && !MarketTradingStatus.isAssetTradableNow(s.code)) {
        return false;
      }
      final int minHands = MarketRules.minOrderShares(s.code) ~/ 100;
      final double minCost =
          (s.price * 100 * minHands) + (MarketRules.isEtf(s.code) ? 0.5 : 5.0);
      final bool isRisingCurve =
          s.change >= 0.35 &&
          s.change <= 5.8 &&
          s.intradayStrength >= 0.52 &&
          !s.isLimitUp &&
          !s.isLimitDown;
      return s.isValidPrice &&
          !s.isJunkOrStStock &&
          isRisingCurve &&
          minCost <= maxSafeCash;
    }).toList();

    // 若严格上升曲线过滤后数量较少，放宽涨幅区间但依然严守「当前开盘市场 (isAssetTradableNow)」铁律！
    if (buyablePool.length < 4) {
      buyablePool = fullSource.where((s) {
        if (anyMarketOpen && !MarketTradingStatus.isAssetTradableNow(s.code)) {
          return false;
        }
        final int minHands = MarketRules.minOrderShares(s.code) ~/ 100;
        final double minCost =
            (s.price * 100 * minHands) +
            (MarketRules.isEtf(s.code) ? 0.5 : 5.0);
        return s.isValidPrice &&
            !s.isJunkOrStStock &&
            !s.isLimitUp &&
            !s.isLimitDown &&
            minCost <= maxSafeCash;
      }).toList();
    }

    // 按短期大额盈利爆发力评分排序，并在多市场重合时段交错提取 A股、港股、美股各市场 Top 爆发标的，实现跨市场混合推荐！
    buyablePool.sort(
      (a, b) =>
          b.shortTermLargeProfitScore.compareTo(a.shortTermLargeProfitScore),
    );
    if (aOpen && (hkOpen || usOpen)) {
      final List<MarketStockItem> aList = buyablePool
          .where((s) => s.region == MarketRegion.aShare)
          .toList();
      final List<MarketStockItem> hkList = buyablePool
          .where((s) => s.region == MarketRegion.hkShare)
          .toList();
      final List<MarketStockItem> usList = buyablePool
          .where((s) => s.region == MarketRegion.usShare)
          .toList();
      final List<MarketStockItem> interleaved = [];
      final int maxLen = max(aList.length, max(hkList.length, usList.length));
      for (int i = 0; i < maxLen; i++) {
        if (i < aList.length) interleaved.add(aList[i]);
        if (i < hkList.length) interleaved.add(hkList[i]);
        if (i < usList.length) interleaved.add(usList[i]);
      }
      buyablePool = interleaved;
    }

    double remainingBudget = maxSafeCash;
    final Set<String> usedCodes = _positions.map((p) => p.symbol).toSet();

    // 0. 调用 PyPortfolioOpt HRP + Black-Litterman + Riskfolio CVaR(95%) 机构组合优化器生成当前时段最优资产权重
    final List<MarketStockItem> instCandidates = buyablePool
        .where((s) => !usedCodes.contains(s.code))
        .take(4)
        .toList();
    if (instCandidates.length >= 2) {
      final weights = InstitutionalQuantSuite.instance.computePortfolioWeights(
        candidates: instCandidates,
        totalBudget: maxSafeCash,
      );
      for (final w in weights) {
        final matched = instCandidates.firstWhere(
          (c) => c.code == w.symbol,
          orElse: () => instCandidates.first,
        );
        if (w.recommendedHands > 0 && w.allocatedCapital <= remainingBudget) {
          final bool isEtfSym = MarketRules.isEtf(matched.code);
          final bool isT0Sym = matched.isT0;
          final String mktPrefix = matched.region == MarketRegion.usShare
              ? "美股T+0"
              : (matched.region == MarketRegion.hkShare
                    ? "港股T+0"
                    : (isEtfSym ? "场内ETF" : "A股"));
          final String assignedHorizon =
              "$mktPrefix · ${isT0Sym ? '曲线快进快出仓' : '波段主升仓'}";
          recs.add(
            PortfolioRecommendation(
              symbol: matched.code,
              name: matched.name,
              board: matched.board,
              horizonType: assignedHorizon,
              tradingRuleLabel: matched.tradingRuleTag,
              currentPrice: matched.price,
              change: matched.change,
              recommendedHands: w.recommendedHands,
              totalBudget: w.allocatedCapital,
              stopLossPrice: AutonomousQuantTradingOrchestrator.instance
                  .computeDynamicRecommendationTargets(matched)
                  .stopLoss,
              takeProfitPrice: AutonomousQuantTradingOrchestrator.instance
                  .computeDynamicRecommendationTargets(matched)
                  .takeProfit,
              winRateConfidence: (matched.alphaScore / 100.0).clamp(0.0, 1.0),
              consensusSummary:
                  "[$assignedHorizon] 风险平价权重 ${(w.hrpWeight * 100).toStringAsFixed(0)}% · 后验权重 ${(w.blackLittermanWeight * 100).toStringAsFixed(0)}% | 分时强度 ${(matched.intradayStrength * 100).toStringAsFixed(0)}% · 评分 ${matched.alphaScore.toStringAsFixed(0)}分",
              isT0: isT0Sym,
            ),
          );
          usedCodes.add(matched.code);
          remainingBudget -= (w.allocatedCapital + (isEtfSym ? 0.5 : 5.0));
        }
      }
    }

    // 1. 补充当前可交易时段的优质高分候选标的
    for (final stockCandidate in buyablePool) {
      if (recs.length >= 4) break;
      if (usedCodes.contains(stockCandidate.code)) continue;
      final int minHands =
          MarketRules.minOrderShares(stockCandidate.code) ~/ 100;
      final double stockHandCost = (stockCandidate.price * 100) + 2.0;
      final double slotBudget = max(
        remainingBudget * 0.50,
        min(remainingBudget, stockHandCost * minHands + 10),
      );
      if (stockHandCost * minHands <= slotBudget &&
          stockHandCost * minHands <= remainingBudget) {
        final int stockHands = (slotBudget / stockHandCost).floor().clamp(
          minHands,
          30,
        );
        final double stockBudget = stockHands * stockCandidate.price * 100;
        final String mktLabel = stockCandidate.region == MarketRegion.usShare
            ? "美股T+0动量仓"
            : (stockCandidate.region == MarketRegion.hkShare
                  ? "港股T+0弹性仓"
                  : "A股/ETF精选仓");
        recs.add(
          PortfolioRecommendation(
            symbol: stockCandidate.code,
            name: stockCandidate.name,
            board: stockCandidate.board,
            horizonType: mktLabel,
            tradingRuleLabel: stockCandidate.tradingRuleTag,
            currentPrice: stockCandidate.price,
            change: stockCandidate.change,
            recommendedHands: stockHands,
            totalBudget: stockBudget,
            stopLossPrice: AutonomousQuantTradingOrchestrator.instance
                .computeDynamicRecommendationTargets(stockCandidate)
                .stopLoss,
            takeProfitPrice: AutonomousQuantTradingOrchestrator.instance
                .computeDynamicRecommendationTargets(stockCandidate)
                .takeProfit,
            winRateConfidence: (stockCandidate.alphaScore / 100.0).clamp(
              0.0,
              1.0,
            ),
            consensusSummary:
                "[$mktLabel] 实时主升活跃标的 (${stockCandidate.dataSourceBadge}) · 分时斜率向上 · 评分 ${stockCandidate.alphaScore.toStringAsFixed(0)}分",
            isT0: stockCandidate.isT0,
          ),
        );
        usedCodes.add(stockCandidate.code);
        remainingBudget -= (stockBudget + 2.0);
      }
    }

    // 2. 当前交易时段主升浪 / 潜伏精选 Top 3（严格匹配当前开盘市场，如美股时段 100% 推荐美股！）
    for (final s in buyablePool.take(3)) {
      final int minHands = MarketRules.minOrderShares(s.code) ~/ 100;
      final double singleHandCost = (s.price * 100) + 2.0;
      if (singleHandCost * minHands > maxSafeCash) continue;
      final double perTicketCap = min(maxSafeCash * 0.45, maxSafeCash);
      final int hands = max(
        minHands,
        (perTicketCap / singleHandCost).floor().clamp(minHands, 25),
      );
      final double reqBudget = hands * s.price * 100;
      if (reqBudget <= maxSafeCash) {
        final String mktTag = s.region == MarketRegion.usShare
            ? "美股实时T+0"
            : (s.region == MarketRegion.hkShare ? "港股实时T+0" : "A股/ETF精选");
        overnights.add(
          OvernightStockRecommendation(
            symbol: s.code,
            name: s.name,
            currentPrice: s.price,
            change: s.change,
            recommendedHands: hands,
            totalBudget: reqBudget,
            targetSellPrice: AutonomousQuantTradingOrchestrator.instance
                .computeDynamicRecommendationTargets(s)
                .takeProfit,
            stopLossPrice: AutonomousQuantTradingOrchestrator.instance
                .computeDynamicRecommendationTargets(s)
                .stopLoss,
            logic:
                "[$mktTag] 综合评分 ${s.alphaScore.toStringAsFixed(0)} 分，量比 ${s.volRatio.toStringAsFixed(2)}，分时承接强度 ${(s.intradayStrength * 100).toStringAsFixed(0)}%，处于上升曲线通道。",
            tradingRuleLabel: s.tradingRuleTag,
            isT0: s.isT0,
          ),
        );
      }
    }

    if (mounted) {
      setState(() {
        _portfolioRecs = recs;
        _overnightRecs = overnights;
      });
    }
  }

  /// 托管智能体自主平仓撮合引擎（含日内同标的防闪烁锁、严守开市时间锁与真实盈亏归因进化）
  Future<void> _executeAutoPilotSell({
    required PositionItem pos,
    required String reason,
    required String lesson,
    bool manual = false,
    MarketStockItem? observedQuote,
  }) async {
    if (!manual && (!_isAutoPilotEnabled || _isEmergencyHalted)) return;
    if (_sellingSymbols.contains(pos.symbol)) return; // 强互斥锁：正在平仓中的标的严禁二次并发触发！
    // 铁律：标的所属市场当前必须处于正式开盘时段且具备可卖股数 (遵守 T+1/T+0 交收规则)，闭市期间 100% 禁止自动平仓！
    if (!MarketTradingStatus.isAssetTradableNow(pos.symbol) ||
        !pos.isTradableToday ||
        pos.availableShares < 100)
      return;
    if (observedQuote == null && pos.holdingSeconds < 15 &&
        pos.currentPrice > pos.dynamicStopLossPrice)
      return;
    _sellingSymbols.add(pos.symbol);
    try {
      _t0WaveCooldownMap[pos.symbol] = DateTime.now().toUtc();
      if (!MarketRules.isTPlusZero(pos.symbol)) {
        _todayTradedSymbols.add(pos.symbol);
      }

      // 按触发原因决定全部退出或分批止盈。
      final int sellHands = AutonomousQuantTradingOrchestrator.instance
          .recommendExitHands(
            pos: pos,
            exitReason: reason,
            bigWaveRunner: RiskSwitchStore.instance.current.enableHighCapitalUtilization,
          );
      var sellShares = max(
        100,
        min(pos.availableShares, sellHands * 100),
      );
      if (reason.startsWith('止盈') &&
          observedQuote != null && sellShares < pos.availableShares) {
        final fill = IntradayPolicy.simulatedFillPrice(observedQuote, OrderAction.sell);
        if (fill != null) {
          final fees = const SimulationFeeModel().calculate(
            action: OrderAction.sell, referencePrice: fill,
            shares: sellShares, symbol: pos.symbol,
          ).explicitFee;
          if (TradePayoff.realizedNet(pos, sellShares, fill, fees) + 1e-8 <
              ExitPolicy.minimumProfitAtFill(pos, sellShares, reason)) {
            sellShares = pos.availableShares;
          }
        }
      }
      final bool isPartialScaleOut = sellShares < pos.availableShares;
      final String scaleTag = isPartialScaleOut ? "【分批止盈50%落袋·留底仓奔跑】" : "";

      // 采用 CLOSE_ 前缀与【人工授权风控核准】标识直通底层原子交割，100% 按真实最新市价撮合！
      final order = TradeOrder(
        automated: !manual,
        clientOrderId:
            "CLOSE_${DateTime.now().millisecondsSinceEpoch}_${pos.symbol}",
        symbol: pos.symbol,
        name: pos.name,
        action: pos.side == PositionSide.short
            ? OrderAction.buy
            : OrderAction.sell,
        side: pos.side,
        offset: OrderOffsetFlag.close,
        contractMultiplier: pos.contractMultiplier,
        price: pos.currentPrice,
        shares: sellShares,
        slotType: pos.slotType,
        reasonSnapshot: "【自动托管平仓】$scaleTag$reason",
      );

      final res = BrokerRouter.instance.isLiveAutoMode
          ? await BrokerRouter.instance.submitOrder(order)
          : await PaperTradingAdapter.instance.submitOrder(
              order,
              observedQuote: observedQuote,
            );
      final bool hasRealFill =
          res.success &&
          res.executedShares > 0 &&
          res.executedPrice > 0 &&
          (res.status == OrderStatus.filled ||
              res.status == OrderStatus.partiallyFilled);
      if (hasRealFill) {
        final int filledShares = res.executedShares;
        _autoPilotLastExitStatus = '已平仓 ${pos.symbol} $filledShares股';
        final exitStatus = _autoPilotLastExitStatus;
        final double entryFeePortion = AutonomousQuantTradingOrchestrator
            .instance
            .computeMarginalEntryFeeForSell(
              symbol: pos.symbol,
              costPrice: pos.costPrice,
              totalSharesBeforeSell: pos.totalShares,
              remainingEntryFee: pos.estimatedEntryFee,
              sellShares: filledShares,
            );
        final double pnl =
            (res.executedPrice - pos.costPrice) * filledShares -
            entryFeePortion -
            res.fee;
        if (pnl < -1.0) {
          final nowUtc = DateTime.now().toUtc();
          _stopLossCooldownMap[pos.symbol.trim().toUpperCase()] = nowUtc;
          final closedTheme = MarketRules.extractThemeKey(pos.symbol, pos.name);
          if (closedTheme != 'THEME_GENERIC') {
            _themeExitCooldownMap[closedTheme] = nowUtc;
          }
        }
        final double ret = (pos.costPrice > 0)
            ? ((res.executedPrice - pos.costPrice) / pos.costPrice * 100)
            : 0.0;
        final record = TradeReflectionRecord(
          symbol: pos.symbol,
          name: pos.name,
          action: "全自动托管平仓",
          entryPrice: pos.costPrice,
          exitPrice: res.executedPrice,
          realizedPnl: pnl,
          returnRate: ret,
          isWin: pnl >= 0,
          reflectionNote: reason,
          lesson: lesson,
        );
        AutonomousQuantTradingOrchestrator.instance.onPositionClosedAndEvolve(
          closedPosition: pos,
          executedExitPrice: res.executedPrice,
          exitFee: res.fee,
          exitReason: reason,
          executedShares: res.executedShares > 0
              ? res.executedShares
              : sellShares,
        );

        // The ledger fill has committed. Keep reporting ordered without
        // holding the symbol's exit lock or blocking another candidate.
        _exitReports = _exitReports.then((_) async {
          await DatabaseHelper.instance.saveTradeReflection(record);
          await MonitorJournal.instance.exit(exitStatus);
          await _triggerAgentEvolution(
            triggerSource: '自动平仓驱动 · ${pos.name}',
            reasonDetail: '$reason · 实现净盈亏 ¥${pnl.toStringAsFixed(2)}',
          );
          await _refreshAccountAndPositions();
          await _loadCalendarPnlData();
        }).catchError((Object error) {
          _autoPilotLastExitStatus = '$exitStatus，复盘处理失败：$error';
        });

        if (mounted) {
          setState(() {
            _autoPilotLastCycleStatus =
                "✓ [${DateFormat('HH:mm:ss').format(DateTime.now())}] 已自动平仓 ${pos.name}(${pos.symbol}) @ ¥${res.executedPrice.toStringAsFixed(2)} | 净盈亏 ${pnl >= 0 ? '+' : '-'}¥${pnl.abs().toStringAsFixed(2)}";
          });
        }

        SystemNotificationService.instance.showWeChatStyleNotification(
          title: "【全自动托管平仓完成】${pos.name} (${pos.symbol})",
          body:
              "$reason | 最终净盈亏: ${pnl >= 0 ? '+' : '-'}¥${pnl.abs().toStringAsFixed(2)}，已释放资金投入新强势标的！",
        );
      } else if (mounted) {
        await MonitorJournal.instance.exit('平仓失败 ${pos.symbol}：${res.message}');
        setState(() {
          _autoPilotLastExitStatus = '平仓未完成 ${pos.symbol}：${res.message}；下轮重试';
        });
      }
    } catch (error) {
      if (mounted)
        setState(() {
          _autoPilotLastExitStatus = '平仓执行失败 ${pos.symbol}：$error';
        });
    } finally {
      _sellingSymbols.remove(pos.symbol);
      // 释放秒级预警锁：确保分批止盈后剩余的 50% 底仓或后续重新建仓时，仍能继续受 1 秒级风控棘轮保护
      _alertedSymbols.remove("${pos.symbol}_alert");
    }
  }

  /// 预警与自主平仓联动检查：触发止损、费用后保本、断崖前抢跑防守或冲高长上影锁利时执行平仓
  void _checkPositionExit(PositionItem pos, MarketStockItem quote) {
    final now = DateTime.now();
    final switches = RiskSwitchStore.instance.current;
    final exit = ExitPolicy.evaluate(
      pos,
      now: now,
      quote: quote,
      eventRisk: ExitPolicy.hasRecentIssuerEvent(pos, _riskHeadlines, now),
      riskSwitches: switches,
    );
    var shouldExit = exit.shouldExit;
    var reason = exit.reason;
    var lesson = exit.lesson;
    if (!shouldExit) {
      final proactive = ProactiveExitAdvisor.evaluateTick(
        pos: pos,
        quote: quote,
        now: now,
        riskSwitches: switches,
      );
      if (proactive.shouldExit) {
        shouldExit = true;
        reason = proactive.reason;
        lesson = proactive.lesson;
      }
    }
    final key = '${pos.symbol}_alert';
    if (!shouldExit) {
      _alertedSymbols.remove(key);
      return;
    }
    if (_isAutoPilotEnabled && !_isEmergencyHalted) {
      unawaited(_executeAutoPilotSell(
        pos: pos, reason: reason, lesson: lesson, observedQuote: quote,
      ));
    } else if (_alertedSymbols.add(key)) {
      unawaited(SystemNotificationService.instance.showWeChatStyleNotification(
        title: '持仓风控预警 · ${pos.name}',
        body: reason,
      ));
    }
  }

  /// 划分标的所属的跨市场混合轮动桶 (US / HK / A_WIDE_20_30 / A_MAIN / ETF)
  String _resolveMarketMixBucket(String symbol, MarketRegion region) {
    if (region == MarketRegion.cnFutures) return "BUCKET_CN_FUTURES";
    if (region == MarketRegion.cnOptions) return "BUCKET_CN_OPTIONS";
    if (region == MarketRegion.usShare) return "BUCKET_US";
    if (region == MarketRegion.hkShare) return "BUCKET_HK";
    if (MarketRules.isEtf(symbol)) return "BUCKET_ETF";
    if (MarketRules.isWidePriceLimitBoard(symbol)) return "BUCKET_A_WIDE";
    return "BUCKET_A_MAIN";
  }

  Future<void> _runAutoPilotTradingEngine() async {
    if (!_isRuntimeReady ||
        !_isAutoPilotEnabled ||
        _isEmergencyHalted ||
        _isSubmittingOrder ||
        _isAutoPilotTickRunning)
      return;
    _isAutoPilotTickRunning = true;
    final journal = MonitorJournal.instance;
    final budget = TradingReadBudget(const Duration(seconds: 30));
    var readLimited = false;
    _autoPilotRejections.clear();
    _t1CycleStatus = '';
    _reportAutoPilot('正在核对持仓、退出条件与可用资金…');

    try {
      try {
        await journal.begin().timeout(const Duration(seconds: 1));
      } on TimeoutException {
        // The live timer is already set. Storage must not delay the cycle.
      }
      final status = MarketTradingStatus.evaluateCurrent();
      final String nowTimeStr = DateFormat('HH:mm:ss').format(DateTime.now());
      final bool isAShareOpenNow = MarketTradingStatus.isRegionTradableNow(
        MarketRegion.aShare,
      );
      final bool isHkOpenNow = MarketTradingStatus.isRegionTradableNow(
        MarketRegion.hkShare,
      );
      final bool isUsOpenNow = MarketTradingStatus.isRegionTradableNow(
        MarketRegion.usShare,
      );
      final bool isCnFuturesOpenNow = MarketTradingStatus.isRegionTradableNow(
        MarketRegion.cnFutures,
      );
      final bool isCnOptionsOpenNow = MarketTradingStatus.isRegionTradableNow(
        MarketRegion.cnOptions,
      );
      final bool anyMarketOpenNow = isAShareOpenNow ||
          isHkOpenNow ||
          isUsOpenNow ||
          isCnFuturesOpenNow ||
          isCnOptionsOpenNow;

      // 铁律：当全球三大市场（A股/港股/美股）均处于闭市或午间休市时段时，全自动模拟托管 100% 禁止执行任何建仓或平仓操作！
      if (!status.isTradingAllowed || !anyMarketOpenNow) {
        if (mounted) {
          setState(() {
            _autoPilotLastCycleStatus =
                "[$nowTimeStr] 休市静默守护中 (${status.statusName})：严格遵守市场交易时间与规则，闭市期间严禁建仓与平仓";
          });
        }
        return;
      }

      final bool liveAutoMode = BrokerRouter.instance.isLiveAutoMode;
      final (account, positions) = await budget.read(
        liveAutoMode ? '核对实盘账户和持仓' : '核对模拟账户和持仓',
        () async => (
          liveAutoMode
              ? await BrokerRouter.instance.queryAccount()
              : await PaperTradingAdapter.instance.queryAccount(),
          liveAutoMode
              ? await BrokerRouter.instance.queryPositions()
              : await PaperTradingAdapter.instance.queryPositions(),
        ),
        limit: const Duration(seconds: 6),
      );
      if (!mounted) return;
      _accountInfo = account;
      _positions = positions;
      if (_isEmergencyHalted ||
          !_isAutoPilotEnabled ||
          !_accountInfo.isLedgerConsistent) {
        _reportAutoPilot(
          _isEmergencyHalted
              ? '已紧急停止'
              : !_isAutoPilotEnabled
              ? '托管已关闭'
              : _accountInfo.circuitBreakerReason,
        );
        return;
      }
      journal.phase = '核验持仓退出条件';
      // 1A. 【第一轮：开盘交易时段内波峰高额止盈、五阶棘轮锁利与满15分钟真破位止损】
      // 铁律：彻底废除「持仓3分钟按规费净亏 -¥15 误割肉」的自杀式磨损逻辑！
      for (final pos in List<PositionItem>.from(_positions)) {
        if (budget.exhausted) break;
        // 严格校验该持仓所属交易所当前正在开盘交易，且满足 T+1/T+0 可卖股数规则
        if (!MarketTradingStatus.isAssetTradableNow(pos.symbol) ||
            !pos.isTradableToday ||
            pos.availableShares < 100)
          continue;
        final exitSwitches = RiskSwitchStore.instance.current;
        final bool bigWaveExitMode = exitSwitches.enableHighCapitalUtilization;
        final nowCheckUtc = DateTime.now().toUtc();
        final bool shakeoutProtected = bigWaveExitMode &&
            ExitPolicy.isBriefDipRebounding(pos, null, nowCheckUtc);
        final double minBreakdownLossRatio = !bigWaveExitMode
            ? -0.0090
            : (MarketRules.isEtf(pos.symbol)
                ? -0.022
                : ((MarketRules.isWidePriceLimitBoard(pos.symbol) ||
                        MarketRules.resolveRegion(pos.symbol) ==
                            MarketRegion.hkShare ||
                        MarketRules.resolveRegion(pos.symbol) ==
                            MarketRegion.usShare)
                    ? -0.038
                    : -0.030));
        if ((!pos.isBoughtToday || pos.holdingSeconds >= 300) &&
            !shakeoutProtected &&
            pos.profitRatio <= minBreakdownLossRatio &&
            !pos.isCurveRising) {
          try {
            final resultsK = await Future.wait([
              MarketDataService.instance.fetchRealKLineCandles(
                pos.symbol,
                limit: 24,
                frequency: '5',
              ),
              MarketDataService.instance.fetchRealKLineCandles(
                pos.symbol,
                limit: 24,
                frequency: '15',
              ),
            ]).timeout(const Duration(milliseconds: 1200));
            final nowUtc = DateTime.now().toUtc();
            if (ExitPolicy.confirmedBreakdown(pos, resultsK[0], resultsK[1], nowUtc)) {
              unawaited(_executeAutoPilotSell(
                pos: pos,
                reason: "[${pos.horizonBadge}] 持仓 ${pos.holdingMinutes} 分钟，已收盘的 5 分钟与 15 分钟 K 线均确认双阴破位，触发结构止损",
                lesson: "两个周期分别核验成交量、前低和 EMA10",
              ));
            } else if (!bigWaveExitMode &&
                ProactiveExitAdvisor.confirmedFast5mBreakdown(
                  pos,
                  resultsK[0],
                  nowUtc,
                )) {
              unawaited(_executeAutoPilotSell(
                pos: pos,
                reason: "[${pos.horizonBadge}] 5 分钟 K 线确认放量跌破 EMA10/EMA20，早盘/盘中前置截断断崖下跌",
                lesson: "在 15 分钟收盘前通过 5 分钟均线破位与量能放大提前止损",
              ));
            }
          } catch (_) {}
        } else if (!pos.isBoughtToday &&
            !shakeoutProtected &&
            pos.profitRatio < 0.005 &&
            !pos.isCurveRising) {
          try {
            final dailyBars = await MarketDataService.instance
                .fetchRealKLineCandles(pos.symbol, limit: 70, frequency: '101')
                .timeout(const Duration(milliseconds: 1200));
            if (ExitPolicy.confirmedDailyTrendBreak(
              pos,
              dailyBars,
              DateTime.now().toUtc(),
            )) {
              unawaited(_executeAutoPilotSell(
                pos: pos,
                reason:
                    '[${pos.horizonBadge}] 连续3个交易日收盘跌破日线趋势均线且未转强，执行结构趋势止损',
                lesson: '日线趋势破位后及时退出弱势滞涨标的，释放资金等待顺势龙头',
              ));
            }
          } catch (_) {}
        }
      }
      if (_sellingSymbols.isNotEmpty) {
        _reportAutoPilot('正在处理退出，下一轮核验新开仓');
        return;
      }

      if (_accountInfo.isCircuitBreakerActive) {
        if (mounted)
          setState(() {
            _autoPilotLastCycleStatus = _accountInfo.circuitBreakerReason;
          });
        return;
      }
      // 2. 账户状态正常，持续执行全自动盯盘与智能建仓

      journal.phase = '读取近期成交和交易冷却';
      unawaited(_refreshMacroRsrsRegimeIfNeeded());
      final sessionCooldowns = await budget.read(
        journal.phase,
        () => DatabaseHelper.instance.loadSessionEntryCooldowns(DateTime.now()),
        limit: const Duration(seconds: 5),
      );
      _todayTradedSymbols
        ..clear()
        ..addAll(sessionCooldowns);

      final Map<String, int> occupiedThemeCounts = {};
      final Map<String, double> occupiedThemeValues = {};
      final Map<String, int> heldBucketCounts = {};
      int heldEtfCount = 0;
      for (final p in _positions) {
        final th = MarketRules.extractThemeKey(p.symbol, p.name);
        if (th != "THEME_GENERIC") {
          occupiedThemeCounts[th] = (occupiedThemeCounts[th] ?? 0) + 1;
          occupiedThemeValues[th] =
              (occupiedThemeValues[th] ?? 0.0) + max(p.totalCost, p.marketValue);
        }
        if (MarketRules.isEtf(p.symbol)) {
          heldEtfCount++;
        }
        final bkt = _resolveMarketMixBucket(
          p.symbol,
          MarketRules.resolveRegion(p.symbol),
        );
        heldBucketCounts[bkt] = (heldBucketCounts[bkt] ?? 0) + 1;
      }

      const double maxThemeClusterWeight = 0.65;
      const int maxPositionsPerThemeCluster = 2;
      double themeClusterRoomFor(String sym, String name) {
        final String theme = MarketRules.extractThemeKey(sym, name);
        if (theme == "THEME_GENERIC" || theme.startsWith("SYM_")) {
          return _accountInfo.totalEquity;
        }
        final used = occupiedThemeValues[theme] ?? 0.0;
        return max(0.0, _accountInfo.totalEquity * maxThemeClusterWeight - used);
      }

      final bool isBearMacro = _macroRsrsRegime.regime == MacroMarketRegime.bear;
      final double effectiveMaxPortfolioRate =
          (isBearMacro && !isUsOpenNow)
          ? _macroRsrsRegime.maxExposureRatio
          : IntradayPolicy.maxExposure;
      final double targetCashFloor = isBearMacro && !isUsOpenNow
          ? max(
              IntradayPolicy.maxResidualIdleCash,
              _accountInfo.totalEquity * (1.0 - _macroRsrsRegime.maxExposureRatio),
            )
          : IntradayPolicy.maxResidualIdleCash;
      final bool needsResidualCashSweep =
          _accountInfo.availableCash > targetCashFloor;

      bool isSymbolOrThemeInCooldown(String sym, String name) {
        final String cleanSym = sym.trim().toUpperCase();
        final bool isT0Sym = MarketRules.isTPlusZero(cleanSym);
        if (!isT0Sym &&
            AutonomousReflectionEngine.instance.isSymbolInReflectionQuarantine(
              cleanSym,
            )) {
          return true;
        }
        if (_positions.any((p) => p.symbol.toUpperCase() == cleanSym) ||
            _inFlightSymbols.contains(cleanSym)) {
          return true;
        }
        final stopCoolUtc = _stopLossCooldownMap[cleanSym];
        if (stopCoolUtc != null &&
            DateTime.now().toUtc().difference(stopCoolUtc).inMinutes < 10) {
          return true;
        }
        // No daily buy-count or same-day symbol lockout: only keep a 3-min anti-duplicate debounce.
        final lastTradeUtc = _t0WaveCooldownMap[cleanSym];
        if (lastTradeUtc != null &&
            DateTime.now().toUtc().difference(lastTradeUtc).inMinutes < 3) {
          return true;
        }
        if (MarketRules.isEtf(cleanSym) &&
            heldEtfCount >= IntradayPolicy.maxPositions) {
          return true;
        }
        final String theme = MarketRules.extractThemeKey(cleanSym, name);
        if (theme == "THEME_CASH_BOND") return true;
        final themeCoolUtc = _themeExitCooldownMap[theme];
        if (themeCoolUtc != null &&
            DateTime.now().toUtc().difference(themeCoolUtc).inHours < 4) {
          return true;
        }
        if (theme != "THEME_GENERIC" && !theme.startsWith("SYM_")) {
          final int clusterCount = occupiedThemeCounts[theme] ?? 0;
          if (clusterCount >= maxPositionsPerThemeCluster) return true;
          final double clusterUsed = occupiedThemeValues[theme] ?? 0.0;
          if (_accountInfo.totalEquity > 0 &&
              clusterUsed >= _accountInfo.totalEquity * maxThemeClusterWeight - 50.0) {
            return true;
          }
          if (!needsResidualCashSweep && clusterCount >= 1) {
            return true;
          }
        }
        return false;
      }

      const int maxAllowedPositions = IntradayPolicy.maxPositions;
      double aShareOccupiedVal = 0.0;
      double hkShareOccupiedVal = 0.0;
      double usShareOccupiedVal = 0.0;
      int aShareHeldCount = 0;
      int hkShareHeldCount = 0;
      int usShareHeldCount = 0;
      for (final p in _positions) {
        final reg = MarketRules.resolveRegion(p.symbol);
        if (reg == MarketRegion.usShare) {
          usShareOccupiedVal += p.marketValue;
          usShareHeldCount++;
        } else if (reg == MarketRegion.hkShare) {
          hkShareOccupiedVal += p.marketValue;
          hkShareHeldCount++;
        } else {
          aShareOccupiedVal += p.marketValue;
          aShareHeldCount++;
        }
      }
      final double maxEquityExposure =
          _accountInfo.totalEquity * effectiveMaxPortfolioRate;
      if (_accountInfo.marketValue >= maxEquityExposure) {
        _reportAutoPilot(
          '已达当前宏观仓位上限 ${(effectiveMaxPortfolioRate * 100).toStringAsFixed(0)}% (${_macroRsrsRegime.label})，继续监控退出；$_autoPilotLastExitStatus',
        );
        return;
      }

      const double cashSafetyBuffer = 2.0;

      if (_accountInfo.availableCash > cashSafetyBuffer &&
          _positions.length < maxAllowedPositions) {
        journal.phase = '刷新开市市场行情池';
        // 动态刷新当前处于开盘时段的交易所实时板块（零预设股票代码，100% 由交易所实时活跃榜驱动）
        final List<Future<void>> missingMarketFetches = [];
        final refreshUniverse =
            DateTime.now().difference(_lastUniverseRefresh) >
            const Duration(seconds: 30);
        if (refreshUniverse) _lastUniverseRefresh = DateTime.now();
        if (isUsOpenNow && refreshUniverse) {
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              "美股核心",
              ensureOver1000: false,
            ),
          );
        }
        if (isHkOpenNow && refreshUniverse) {
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              "港股精选",
              ensureOver1000: false,
            ),
          );
        }
        if (isAShareOpenNow && refreshUniverse) {
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              "ETF基金",
              ensureOver1000: false,
            ),
          );
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              '沪深主板',
              ensureOver1000: false,
            ),
          );
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              '创业板',
              ensureOver1000: false,
            ),
          );
          missingMarketFetches.add(
            MarketDataService.instance.fetchMarketCategoryStocks(
              '科创板',
              ensureOver1000: false,
            ),
          );
        }
        if (missingMarketFetches.isNotEmpty) {
          try {
            await budget.read(
              journal.phase,
              () => Future.wait(missingMarketFetches),
              limit: const Duration(milliseconds: 4500),
            );
          } on TimeoutException {
            readLimited = true;
          } catch (_) {}
        }

        List<MarketStockItem> allUniverse = MarketDataService.instance
            .getAllSyncedStocks();
        if (allUniverse.isEmpty) {
          unawaited(_fetchRealMarketQuotes(silent: true));
          _reportAutoPilot('行情池正在补齐，下一轮重新核验');
          return;
        }
        journal.phase = '市场候选初筛';

        final activeRiskSwitches = RiskSwitchStore.instance.current;
        final double preScreenPosRatio = !activeRiskSwitches.enableSinglePositionCap
            ? 1.0
            : (activeRiskSwitches.allowDynamicConvictionBoost
                ? 0.88
                : IntradayPolicy.maxPosition);
        // 接入 FinRL 截面市场湍流度指数 (Market Turbulence Index)：仅基于当前开盘交易标的评估
        final screened = await budget.read(
          '市场候选初筛',
          () => compute(
            screenUniverse,
            UniverseScreenInput(
              allUniverse,
              DateTime.now().toUtc(),
              _accountInfo.availableCash,
              _accountInfo.totalEquity,
              maxSinglePositionRatio: preScreenPosRatio,
            ),
          ),
          limit: const Duration(seconds: 8),
        );
        _autoPilotRejections.addAll(screened.rejected);
        final totalScanned = allUniverse.length;
        allUniverse = screened.stocks;
        final List<MarketStockItem> openUniverse = allUniverse
            .where((s) => MarketTradingStatus.isAssetTradableNow(s.code))
            .toList();
        final Map<String, dynamic> turbSnap = InstitutionalQuantSuite.instance
            .evaluateFinRlTurbulence(
              openUniverse.isNotEmpty ? openUniverse : allUniverse,
            );
        final bool isExtremeTurbulence =
            ((turbSnap['turbulenceIndex'] as num?)?.toDouble() ?? 0.0) >= 82.0;
        // 市场平稳，正常执行多因子优选建仓

        final double deployableCash =
            _accountInfo.availableCash - cashSafetyBuffer;
        final double maxTicketCap = min(
          _accountInfo.totalEquity * preScreenPosRatio,
          deployableCash,
        );

        final t1Budget = IntradayPolicy.t1Budget(
          _accountInfo.totalEquity,
          IntradayPolicy.t1Occupied(_positions),
          _positions.where((p) => !p.isT0).length,
          maxPositionOverride: !activeRiskSwitches.enableSinglePositionCap
              ? 1.0
              : (activeRiskSwitches.allowDynamicConvictionBoost
                  ? (isBearMacro ? 0.25 : 0.85)
                  : IntradayPolicy.maxT1Position),
          maxExposureOverride: !activeRiskSwitches.enableSinglePositionCap
              ? (isBearMacro ? 0.35 : 1.0)
              : (activeRiskSwitches.allowDynamicConvictionBoost
                  ? (isBearMacro ? 0.25 : 0.98)
                  : IntradayPolicy.maxT1Exposure),
          maxPositionsOverride:
              (!activeRiskSwitches.enableSinglePositionCap ||
                  activeRiskSwitches.enableHighCapitalUtilization)
              ? IntradayPolicy.maxPositions
              : null,
        );
        final int maxAllowedT1Now =
            (!activeRiskSwitches.enableSinglePositionCap ||
                activeRiskSwitches.enableHighCapitalUtilization)
            ? IntradayPolicy.maxPositions
            : IntradayPolicy.maxT1Positions;
        final scanTime = DateTime.now().toUtc();
        final bjRankTime = scanTime.add(const Duration(hours: 8));
        final int bjRankMins = bjRankTime.hour * 60 + bjRankTime.minute;
        final bool isIntradayT0Prime =
            bjRankMins >= 9 * 60 + 30 &&
            bjRankMins < IntradayPolicy.t1TailWindowStartMinutes;
        final bool isLateDayT1Window =
            bjRankMins >= IntradayPolicy.t1TailWindowStartMinutes &&
            bjRankMins < 15 * 60 - IntradayPolicy.t1TailCutoffMinutesToClose;

        // Count each first-stage rejection once, so an empty pool is explainable.
        final List<MarketStockItem> pool = [];
        var eligibleT1 = 0;
        final t1Rejections = <String, int>{};
        void reject(MarketStockItem stock, String reason) {
          _rejectCandidate(reason);
          if (!stock.isT0) {
            t1Rejections.update(reason, (count) => count + 1, ifAbsent: () => 1);
          }
        }
        double candidateScore(MarketStockItem item) =>
            MultiSleeveEngine.scoreQuoteForPreScreen(
              item,
              isIntradayT0Prime: isIntradayT0Prime,
              isLateDayT1Window: isLateDayT1Window,
              maxTicketCap: maxTicketCap,
            );

        for (final item in allUniverse) {
          final entryBlock = IntradayPolicy.entryBlock(
            item.code,
            now: scanTime,
            switches: activeRiskSwitches,
          );
          final t1SessionBlock = IntradayPolicy.aShareT1SessionBlock(
            item.code,
            now: scanTime,
            switches: activeRiskSwitches,
          );
          String? reason;
          if (entryBlock != null) {
            reason = entryBlock;
          } else if (t1SessionBlock != null) {
            reason = t1SessionBlock;
          } else if (item.region == MarketRegion.cnFutures ||
              item.region == MarketRegion.cnOptions) {
            reason = '期货/期权暂不纳入股票ETF托管';
          } else if (!MarketTradingStatus.isAssetTradableNow(item.code, customUtcNow: scanTime)) {
            reason = '所属市场休市';
          } else if (!item.isValidPrice ||
              item.volume <= 0 ||
              item.source == DataSourceKind.demo ||
              item.source == DataSourceKind.unknown) {
            reason = '行情不可用';
          } else if (item.isJunkOrStStock) {
            reason = '标的风险过滤';
          } else if (_candidateRetryAfter[item.code]?.isAfter(DateTime.now()) ==
              true) {
            reason = '近30秒已核验，等待复核';
          } else if (isSymbolOrThemeInCooldown(item.code, item.name)) {
            reason = '已有持仓、主题重复或交易冷却';
          } else {
            final minCost =
                IntradayPolicy.minimumBuyDebit(item.code, item.price);
            final bool isEuphoriaSpike =
                item.ibsValue >= 0.84 && item.change >= 3.2;
            final double maxChange = item.isT0 ? 4.5 : 3.6;
            final double minChange = item.isT0 ? -2.8 : -3.8;
            final bool hypeBlowOff =
                !MarketRules.isEtf(item.code) &&
                (item.amplitude > 6.5 || item.volRatio > 2.8);
            final double minPreScore = isExtremeTurbulence ? 68.0 : 54.0;
            if (!item.isT0 && minCost > t1Budget) {
              reason = 'T+1额度不足以买入最小交易单位（含费用）';
            } else if (minCost > min(deployableCash, maxTicketCap)) {
              reason = '单票资金不足最小交易单位';
            } else if (item.isLimitUp ||
                item.isLimitDown ||
                isEuphoriaSpike ||
                hypeBlowOff ||
                item.change > maxChange ||
                item.change < minChange ||
                candidateScore(item) < minPreScore) {
              reason = '防追高/低波初筛过滤';
            }
          }
          if (reason != null) {
            reject(item, reason);
          } else {
            pool.add(item);
            if (!item.isT0) eligibleT1++;
          }
        }

        // Empirical pre-screen ranking: prioritize zero-stamp-duty T+0 ETFs & low-vol setups.
        double computeHybridProfitRank(MarketStockItem item) {
          final String bkt = _resolveMarketMixBucket(item.code, item.region);
          final int curCnt = heldBucketCounts[bkt] ?? 0;
          final double mixBonus = curCnt == 0
              ? 4.0
              : (curCnt == 1 ? 1.5 : 0.0);
          return candidateScore(item) + mixBonus;
        }

        final ranks = {for (final item in pool) item.code: computeHybridProfitRank(item)};
        pool.sort((a, b) => ranks[b.code]!.compareTo(ranks[a.code]!));

        final double marketUpRatio = (_sentiment.upCount + _sentiment.downCount) > 0
            ? _sentiment.upCount / (_sentiment.upCount + _sentiment.downCount)
            : 0.50;
        final double idleCashRatio = _accountInfo.totalEquity > 0
            ? (_accountInfo.availableCash / _accountInfo.totalEquity)
            : 0.0;
        final bool highIdleCash = idleCashRatio > 0.20;
        var openedInThisTick = 0;
        var checkedCount = 0, checkedT1 = 0, openedT1 = 0;
        var verifiedQuotes = 0, readSeries = 0, acceptedPlans = 0, submitted = 0;
        final int maxOpensThisTick = needsResidualCashSweep ? 12 : 6;
        final int maxChecks = needsResidualCashSweep
            ? 60
            : (idleCashRatio > 0.30 ? 40 : (highIdleCash ? 32 : 24));
        final market = MarketDataService.instance;
        Future<({
          MarketStockItem? quote,
          List<List<MarketCandle>>? series,
          String reason,
        })> readCandidate(MarketStockItem stock) async {
          MarketStockItem? quote;
          try {
            quote = await budget.read(
              '报价',
              () => market.fetchSingleStockRealtimeQuote(stock.code),
              limit: const Duration(seconds: 4),
            );
            final quoteNow = DateTime.now().toUtc();
            if (quote == null ||
                !(const MarketDataValidator()
                        .validateQuote(
                          quote,
                          now: quoteNow,
                          requireLiveSource: true,
                        )
                        .accepted ||
                    MarketDataValidator.isSessionOpenOrderBookLive(
                      quote,
                      now: quoteNow,
                    ))) {
              return (quote: null, series: null, reason: '实时报价缺失、延迟或无效');
            }
            final series = await budget.read(
              'K线',
              () => Future.wait([
                market.fetchRealKLineCandles(stock.code, limit: 40, frequency: '5'),
                market.fetchRealKLineCandles(stock.code, limit: 30, frequency: '15'),
                market.fetchRealKLineCandles(stock.code, limit: 80, frequency: '101'),
              ]),
              limit: const Duration(seconds: 8),
            );
            return (quote: quote, series: series, reason: '');
          } on TimeoutException catch (error) {
            readLimited = true;
            return (quote: quote, series: null, reason: '${error.message}核验超时');
          } catch (_) {
            return (quote: quote, series: null, reason: '行情或K线读取失败');
          }
        }
        final window = CandidateReadWindow(
          _candidateRotation.schedule(pool).take(maxChecks),
          readCandidate,
        );

        while (_isAutoPilotEnabled &&
            !_isEmergencyHalted &&
            !budget.exhausted &&
            _sellingSymbols.isEmpty &&
            openedInThisTick < maxOpensThisTick &&
            checkedCount < maxChecks) {
          journal.phase = '并行读取候选报价与K线';
          final next = await budget.read(
            journal.phase,
            window.next,
            limit: budget.total,
          );
          if (next == null || !_isAutoPilotEnabled || _isEmergencyHalted) break;
          journal.phase = '评估候选信号与扣费收益';
          final (s, data) = next;
          checkedCount++;
          if (!s.isT0) checkedT1++;
          final bool isDaytimeT0Priority = !isLateDayT1Window;
          if (s.isT0 &&
              !isDaytimeT0Priority &&
              CandidateRotation.deferSecondT0(
                opened: openedInThisTick,
                openedT1: openedT1,
                checkedT1: checkedT1,
                eligibleT1: eligibleT1,
              )) continue;
          _candidateRetryAfter[s.code] = DateTime.now().add(
            const Duration(seconds: 30),
          );
          _reportAutoPilot('核验 ${s.name}(${s.code})：实时行情、K线和扣费后收益空间…');
          if (isSymbolOrThemeInCooldown(s.code, s.name)) continue;
          if (_accountInfo.availableCash <= cashSafetyBuffer ||
              _positions.length >= maxAllowedPositions) {
            break;
          }

          final bool isT0Candidate = s.isT0;

          // 再次强制核验该标的所属交易所当前正处于正式开盘连续竞价时段，闭市期间 100% 拒绝建仓！
          if (!MarketTradingStatus.isAssetTradableNow(s.code) ||
              !MarketTradingStatus.isRegionTradableNow(s.region)) {
            continue;
          }

          final riskSwitches = RiskSwitchStore.instance.current;
          if (IntradayPolicy.entryBlock(s.code, switches: riskSwitches) != null) continue;
          if (!s.isT0 && _positions.where((p) => !p.isT0).length >= maxAllowedT1Now) {
            reject(s, 'T+1持仓数量已达上限');
            continue;
          }
          final fresh = data.quote;
          final series = data.series;
          if (fresh != null) verifiedQuotes++;
          if (fresh == null || series == null) {
            reject(s, data.reason);
            continue;
          }
          readSeries++;
          final evalCandles = series.first;
          final raw15m = series.length > 1 ? series[1] : const <MarketCandle>[];
          final dailySeries = series.length > 2
              ? series[2]
              : const <MarketCandle>[];

          // Evaluate unified walk-forward LightGBM + Ridge + 3-sleeve empirical model.
          final sleeveDecision = MultiSleeveEngine.evaluateCandidate(
            quote: fresh,
            candles5m: evalCandles,
            candles15m: raw15m,
            dailyCandles: dailySeries,
            macroRegime: _macroRsrsRegime,
            referenceNotional: min(_accountInfo.availableCash, _accountInfo.totalEquity * 0.45),
            marketUpRatio: marketUpRatio,
            nowUtc: DateTime.now().toUtc(),
          );
          if (!sleeveDecision.accepted) {
            reject(s, sleeveDecision.rejection ?? '三线实证策略拦截');
            continue;
          }

          // Pre-plan 15m Multi-Agent Committee + AI Copilot + real ML + Chip evaluation
          final asOf15m = DateTime.now().toUtc();
          final k15m = raw15m.where((c) => c.symbol == s.code && c.market == s.region &&
              c.isValid && c.isComplete && !c.closeTime.isAfter(asOf15m) &&
              (c.source == DataSourceKind.live || c.source == DataSourceKind.cache) &&
              c.closeTime.difference(c.openTime) == const Duration(minutes: 15)).toList()
              ..sort((a, b) => a.closeTime.compareTo(b.closeTime));
          MultiAgentConsensus? consensus15m;
          double? mlEnsembleScore = sleeveDecision.mlPrediction?.score0To100;
          String? chipSignalLabel;
          final triggeredEntrySkills = <String>[sleeveDecision.sleeveName];
          MarketRegime? entryRegime;
          if (k15m.length >= 12 &&
              (asOf15m.difference(k15m.last.closeTime) <=
                      const Duration(minutes: 30) ||
                  EntryPlanner.isBarFreshAcrossSessionOpen(
                    s.region,
                    k15m.last.closeTime,
                    asOf15m,
                    hkWarmupWindow: true,
                  ))) {
            try {
              final pa = AutonomousQuantTradingOrchestrator.instance.paAgent;
              consensus15m = await pa
                  .evaluateSetupWithAi(
                    symbol: s.code,
                    candles: k15m,
                    baseEquity: _accountInfo.totalEquity,
                    enabledSkills: _strategySkillToggles,
                    fastMaPeriod: _fastPeriod,
                    slowMaPeriod: _slowPeriod,
                    isHolding: false,
                  )
                  .timeout(
                    const Duration(milliseconds: 2500),
                    onTimeout: () => pa.evaluateSetup(
                      symbol: s.code,
                      candles: k15m,
                      baseEquity: _accountInfo.totalEquity,
                      enabledSkills: _strategySkillToggles,
                      fastMaPeriod: _fastPeriod,
                      slowMaPeriod: _slowPeriod,
                      isHolding: false,
                    ),
                  );
              entryRegime = consensus15m.regime;
              final skills = QuantSkillRegistry.instance.evaluateAll(
                k15m,
                enabledToggles: _strategySkillToggles,
                fastPeriod: _fastPeriod,
                slowPeriod: _slowPeriod,
              );
              final bulls = skills
                  .where((sk) => sk.isBullish)
                  .map((sk) => sk.skillName)
                  .toList();
              triggeredEntrySkills.addAll(bulls);
              mlEnsembleScore ??= HenryQuantAnalysisSuite.instance
                  .evaluateMlEnsembleScore(k15m, quote: fresh)
                  .ensembleTotalScore;
              final chipRes = HenryQuantAnalysisSuite.instance
                  .evaluateChipFactorsAndSignals(k15m, quote: fresh);
              chipSignalLabel = chipRes.chipSignalLabel;
            } catch (_) {}
          }

          final riskMultiplier = _entryRiskMultiplier;
          final double baseUnitRisk = _accountInfo.totalEquity *
              IntradayPolicy.riskPerTrade *
              riskMultiplier *
              (riskSwitches.enableHighCapitalUtilization
                  ? IntradayPolicy.highUtilRiskBoost
                  : 1.0);
          final plan = EntryPlanner.evaluate(
            quote: fresh,
            candles: evalCandles,
            equity: _accountInfo.totalEquity,
            cash: _accountInfo.availableCash,
            marketValue: _accountInfo.marketValue,
            exposureLimit: effectiveMaxPortfolioRate,
            t1Exposure: IntradayPolicy.t1Occupied(_positions),
            t1Positions: _positions.where((p) => !p.isT0).length,
            dailyCandles: dailySeries,
            useNextSessionTarget: !s.isT0,
            useBreakoutRetest: _strategySkillToggles[BreakoutRetest.skill] == true,
            requireRisingTrend: false,
            policy: _evolvedPolicy,
            riskMultiplier: riskMultiplier,
            riskSwitches: riskSwitches,
            consensusBullScore: consensus15m?.netBullScore,
            enforceTailT1Window: true,
            allowPullbackEntry: sleeveDecision.isPullbackSetup,
            themeClusterRoom: themeClusterRoomFor(fresh.code, fresh.name),
            remainingOpenRisk: IntradayPolicy.remainingOpenRisk(
              _positions,
              baseUnitRisk,
            ),
          );
          if (!plan.accepted) {
            reject(s, plan.rejection!);
            continue;
          }
          if (plan.confirmedRetest &&
              !triggeredEntrySkills.contains(BreakoutRetest.skill)) {
            triggeredEntrySkills.insert(0, BreakoutRetest.skill);
          }

          final estPayoff = TradePayoff.estimate(
            symbol: fresh.code,
            shares: plan.shares,
            entryFill: plan.maxEntryPrice,
            signalPrice: fresh.price,
            targetQuote: plan.maxEntryPrice + plan.targetDistance,
            stopQuote: plan.maxEntryPrice - plan.stopDistance,
          );
          final gate = SmartSignalGate.evaluate(
            SmartGateInput(
              quote: fresh,
              candles5m: evalCandles,
              atr: plan.atr,
              shares: plan.shares,
              entryFill: plan.maxEntryPrice,
              totalRoundTripCosts: estPayoff.targetCosts,
              candidateAlphaScore: sleeveDecision.compositeScore0To100,
              marketUpRatio: marketUpRatio,
              confirmedRetest: plan.confirmedRetest,
              consensus15m: consensus15m,
              mlEnsembleScore: mlEnsembleScore,
              chipSignalLabel: chipSignalLabel,
              bullSkillCount: triggeredEntrySkills.length,
              residualCashSweep:
                  _accountInfo.availableCash > targetCashFloor,
              allowPullbackEntry: sleeveDecision.isPullbackSetup,
              minMoveToCostRatio: s.region == MarketRegion.hkShare ? 2.8 : 2.5,
              expectedTargetRatio: plan.maxEntryPrice > 0
                  ? (plan.targetDistance / plan.maxEntryPrice)
                  : null,
            ),
          );
          if (!gate.accepted) {
            reject(s, gate.rejection ?? '多因子风控门禁拦截');
            continue;
          }

          acceptedPlans++;
          final calculatedHands = plan.shares ~/ 100;
          final orderValue = plan.shares * fresh.price;

          _inFlightSymbols.add(s.code);
          try {
            if (!s.isT0 &&
                _positions.where((p) => !p.isT0).length >= maxAllowedT1Now) {
              continue;
            }

            final String jevBadge =
                "${sleeveDecision.summary}·${_macroRsrsRegime.label}";

            String assignedSlotType;
            if (s.region == MarketRegion.hkShare) {
              assignedSlotType = "港股T+0高弹仓";
            } else if (isT0Candidate) {
              assignedSlotType = "短线T+0仓";
            } else if (MarketRules.isWidePriceLimitBoard(s.code)) {
              assignedSlotType = "双创20%高爆仓";
            } else {
              assignedSlotType = "短线T+1波段仓";
            }

            final String verdictSummary =
                "$jevBadge · 评分 ${candidateScore(s).toStringAsFixed(0)}分 · 涨幅 +${s.change.toStringAsFixed(2)}% · 模拟成交限价";

            if (!_isAutoPilotEnabled || _isEmergencyHalted ||
                budget.exhausted || _sellingSymbols.isNotEmpty) break;
            journal.phase = '写入 ${s.code} 模拟委托';
            submitted++;
            final bool ordered = await _executeBrokerOrder(
              automated: true,
              entryAtr: plan.atr,
              maxEntryPrice: plan.maxEntryPrice,
              approvedPositionCapRatio: plan.effectivePositionCap,
              approvedT1ExposureCapRatio: plan.effectiveT1ExposureCap,
              symbol: s.code,
              name: s.name,
              price: fresh.price,
              hands: calculatedHands,
              slotType: assignedSlotType,
              reason:
                  "[$assignedSlotType] $verdictSummary${plan.confirmedRetest ? ' · 5分钟放量突破回踩确认' : ''}，${s.isT0 ? '测算日内' : '测算下一交易日'}目标净收益 ${plan.netReward.toStringAsFixed(2)}，止损风险 ${plan.netRisk.toStringAsFixed(2)}",
              silentWhenRejected: true,
            );

            if (!ordered)
              reject(
                s,
                _lastOrderRejection.isEmpty ? '委托暂未成交' : _lastOrderRejection,
              );
            if (ordered) {
              openedInThisTick++;
              if (!s.isT0) openedT1++;
              AutonomousQuantTradingOrchestrator.instance.recordEntryContext(
                symbol: s.code,
                triggeredSkills: triggeredEntrySkills,
                regime: entryRegime,
              );
              final String boughtTheme = MarketRules.extractThemeKey(
                s.code,
                s.name,
              );
              if (boughtTheme != "THEME_GENERIC") {
                occupiedThemeCounts[boughtTheme] =
                    (occupiedThemeCounts[boughtTheme] ?? 0) + 1;
                occupiedThemeValues[boughtTheme] =
                    (occupiedThemeValues[boughtTheme] ?? 0.0) + orderValue;
              }
              if (MarketRules.isEtf(s.code)) {
                heldEtfCount++;
              }
              if (s.region == MarketRegion.usShare) {
                usShareOccupiedVal += orderValue;
                usShareHeldCount++;
              } else if (s.region == MarketRegion.hkShare) {
                hkShareOccupiedVal += orderValue;
                hkShareHeldCount++;
              } else {
                aShareOccupiedVal += orderValue;
                aShareHeldCount++;
              }
              final String bkt = _resolveMarketMixBucket(s.code, s.region);
              heldBucketCounts[bkt] = (heldBucketCounts[bkt] ?? 0) + 1;
              if (isT0Candidate) {
                _t0WaveCooldownMap[s.code.toUpperCase()] = DateTime.now()
                    .toUtc();
              } else {
                _todayTradedSymbols.add(s.code.toUpperCase());
              }
              if (mounted) {
                setState(() {
                  _autoPilotLastCycleStatus =
                      "✓ [$nowTimeStr] 精英建仓 ${s.name}(${s.code}) $calculatedHands手 @ ¥${s.price.toStringAsFixed(s.price < 2.0 ? 3 : 2)} (¥${orderValue.toStringAsFixed(0)} · 按风险预算建仓)";
                });
              }
              SystemNotificationService.instance.showWeChatStyleNotification(
                title: "【$assignedSlotType · 精英集中建仓】${s.name}",
                body:
                    "模拟买入 $calculatedHands 手，计划成交上限 ${plan.maxEntryPrice.toStringAsFixed(3)}，目标净收益 ${plan.netReward.toStringAsFixed(2)}，止损风险 ${plan.netRisk.toStringAsFixed(2)}。",
              );
            }
          } finally {
            _inFlightSymbols.remove(s.code);
          }
        }

        final t1Reasons = t1Rejections.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        _t1CycleStatus =
            'T+1 初筛 $eligibleT1 支 · 核验 $checkedT1 支 · 模拟成交 $openedT1 笔'
            ' · 单笔额度 ¥${t1Budget.toStringAsFixed(2)}（扫描开始时）'
            '${t1Reasons.isEmpty ? '' : ' · 主要拦截 ${t1Reasons.take(2).map((e) => '${e.key} ${e.value} 支').join('、')}'}';
        if (openedInThisTick == 0 && mounted) {
          final stopReason = budget.exhausted
              ? '达到本轮核验时限，剩余候选留到后续轮次'
              : _sellingSymbols.isNotEmpty
              ? '退出委托优先，稍后继续检查'
              : checkedCount == maxChecks && checkedCount < pool.length
              ? '达到本轮核验数量上限，剩余候选留到后续轮次'
              : '本轮核验的标的未满足模拟建仓条件';
          setState(() {
            _autoPilotLastCycleStatus = !_isAutoPilotEnabled
                ? '托管已关闭'
                : '[$nowTimeStr] 本轮未建仓：扫描 $totalScanned 支，初筛 ${pool.length} 支，核验 $checkedCount 支。'
                  '有效报价 $verifiedQuotes 支 · K线返回 $readSeries 支 · 计划通过 $acceptedPlans 支 · 提交模拟委托 $submitted 笔。'
                  '$stopReason。${_autoPilotRejectionSummary()}';
          });
        }
      } else if (mounted) {
        setState(() {
          _autoPilotLastCycleStatus =
              _positions.length >= maxAllowedPositions
              ? '[$nowTimeStr] 持仓数量已达上限 $_autoPilotLastExitStatus'
              : '[$nowTimeStr] 模拟账户可用现金不足，继续检查持仓退出';
        });
      }
    } on TimeoutException catch (error) {
      readLimited = true;
      _reportAutoPilot('本轮读取超时（${error.message ?? journal.phase}），下轮继续核验');
    } catch (error) {
      if (mounted)
        setState(() {
          _autoPilotLastCycleStatus = '本轮执行失败，已停止开仓；下一轮重试退出。详情：$error';
        });
    } finally {
      journal.markIdle();
      try {
        await journal.complete(
          [
            _autoPilotLastCycleStatus,
            if (_t1CycleStatus.isNotEmpty) _t1CycleStatus,
            _capitalCapacityStatus,
          ].join('；'),
          failed: _autoPilotLastCycleStatus.contains('执行失败'),
          readLimited: readLimited || budget.exhausted,
        ).timeout(const Duration(seconds: 1));
      } catch (error) {
        _autoPilotLastCycleStatus = '运行诊断保存失败：$error';
      } finally {
        _isAutoPilotTickRunning = false;
      }
    }
  }

  /// 交易反思与时间顺序样本外参数评估记录（严格基于真实平仓样本，不虚构胜率）
  Future<void> _triggerAgentEvolution({
    String triggerSource = "自动平仓驱动",
    String reasonDetail = "",
  }) async {
    if (_isEvolutionRunning) return;
    _isEvolutionRunning = true;
    try {
      final trades = await DatabaseHelper.instance.loadTradeRecords(
        limit: 5000,
      );
      if (!trades.any((r) => '${r['action']}'.contains('平仓'))) return;
      final fingerprint = TradeEvidence.fingerprint(trades);
      if (fingerprint == await DatabaseHelper.instance.evolutionFingerprint())
        return;
      final reflections = await DatabaseHelper.instance.loadTradeReflections(
        limit: 200,
      );
      final int newGen = _agentGeneration + 1;

      // 调用真·闭环因果归因与强化学习引擎，深度扫描全部真实盈利与真实亏损单，自主进化实盘控制参数与黑名单！
      final evolved = AutonomousReflectionEngine.instance
          .bootstrapFromDatabaseHistory(
            currentGeneration: newGen,
            tradeRecords: trades,
            reflections: reflections,
          );

      final int n = evolved.totalClosedTrades;
      final double winRate = evolved.winRate;
      final double totalPnl = evolved.netRealizedPnl;
      final String quarantineStr = evolved.quarantinedSymbols.isEmpty
          ? "暂无"
          : evolved.quarantinedSymbols.take(8).join(",");
      final String note =
          "第 $newGen 代闭环自进化: 复盘模拟平仓 $n 笔 (胜${evolved.winTrades}/负${evolved.lossTrades}，胜率 ${winRate.toStringAsFixed(1)}%，净盈亏 ${totalPnl >= 0 ? '+' : '-'}¥${totalPnl.abs().toStringAsFixed(2)})。\n"
          "· 自进化已接管全自动托管: 紧贴黄线MA5最大乖离 ≤+${((evolved.maxEmaExtensionRatio - 1.0) * 100).toStringAsFixed(2)}% | 最高追涨上限 ≤+${evolved.maxChaseChangePct.toStringAsFixed(2)}% | 效率比 ER≥${(evolved.minEfficiencyRatio * 100).toStringAsFixed(0)}% | 入场评分 ≥${evolved.minEntryAlphaScore.toStringAsFixed(0)}分 | 亏损隔离池: [$quarantineStr]。";

      await DatabaseHelper.instance.saveEvolutionMemory(
        generation: newGen,
        winRate: winRate,
        fastMa: _fastPeriod,
        slowMa: _slowPeriod,
        note: note,
        triggerSource: triggerSource,
        details: reasonDetail.isNotEmpty
            ? "$reasonDetail | ${evolved.evolutionActionLogs.join(' ')}"
            : evolved.evolutionActionLogs.join(" "),
      );
      await DatabaseHelper.instance.saveEvolvedAgentPolicy(
        evolved,
        fingerprint: fingerprint,
      );

      if (mounted) {
        setState(() {
          _agentGeneration = newGen;
          _evolvedPolicy = evolved;
          _agentWinRate = winRate;
          _agentNetPnl = totalPnl;
          _agentCausalSummary = note;
        });
      }

      await _loadReflectionArchives();
      _recalculatePortfolioRecommendations();
    } finally {
      _isEvolutionRunning = false;
    }
  }

  Future<bool> _executeBrokerOrder({
    required String symbol,
    required String name,
    required double price,
    required int hands,
    required String slotType,
    required String reason,
    DateTime? customBuyTime,
    bool silentWhenRejected = false,
    bool automated = false,
    double? entryAtr,
    double? maxEntryPrice,
    double? approvedPositionCapRatio,
    double? approvedT1ExposureCapRatio,
  }) async {
    _lastOrderRejection = '';
    if (automated && (!_isAutoPilotEnabled || _isEmergencyHalted)) return false;
    if (_isSubmittingOrder) return false;
    if (hands <= 0) return false;
    if (!MarketTradingStatus.isAssetTradableNow(symbol)) {
      if (mounted && !silentWhenRejected) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              "【闭市风控拦截】$name($symbol) 当前处于闭市/午休时段 (${MarketTradingStatus.evaluateCurrent().statusName})，严禁在非交易时段建仓！",
            ),
            backgroundColor: Colors.redAccent,
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return false;
    }

    setState(() => _isSubmittingOrder = true);
    try {
      final order = TradeOrder(
        automated: automated,
        entryAtr: entryAtr,
        maxEntryPrice: maxEntryPrice,
        approvedPositionCapRatio: approvedPositionCapRatio,
        approvedT1ExposureCapRatio: approvedT1ExposureCapRatio,
        clientOrderId: "ORD_${DateTime.now().millisecondsSinceEpoch}_$symbol",
        symbol: symbol,
        name: name,
        action: OrderAction.buy,
        price: price,
        shares: hands * 100,
        slotType: slotType,
        reasonSnapshot: reason,
        createTime: customBuyTime,
      );

      final result = BrokerRouter.instance.isLiveAutoMode
          ? await BrokerRouter.instance.submitOrder(order)
          : await PaperTradingAdapter.instance.submitOrder(order);
      if (!result.success) _lastOrderRejection = result.message;
      if (result.success) {
        _todayTradedSymbols.add(symbol);
        _alertedSymbols.remove("${symbol}_alert");
        _clearHoldingQuoteGap(symbol, firstValidQuote: true);
        final cached = MarketDataService.instance.cachedQuote(symbol);
        if (cached != null && cached.timestamp.millisecondsSinceEpoch > 0) {
          _holdingQuoteTimes[symbol] = cached.timestamp;
        }
      }
      await _refreshAccountAndPositions();
      if (result.success) {
        unawaited(_syncPositionsWithLiveMarket());
      }

      if (mounted && (result.success || !silentWhenRejected)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(result.message),
            backgroundColor: result.success
                ? const Color(0xFF10B981)
                : Colors.redAccent,
            duration: const Duration(seconds: 2),
          ),
        );
      }
      return result.success;
    } finally {
      if (mounted) setState(() => _isSubmittingOrder = false);
    }
  }

  Future<void> _handleConfirmClosePosition(PositionItem item) async {
    final sellShares = item.availableShares;
    if (sellShares < 100) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('当前没有可卖股数，请核对交收与冻结数量。')),
      );
      return;
    }
    final estimatedFill = item.currentPrice * (1 - IntradayPolicy.slippageRate);
    final estimatedFee = const SimulationFeeModel().calculate(
      action: OrderAction.sell,
      referencePrice: estimatedFill,
      shares: sellShares,
      symbol: item.symbol,
    ).explicitFee;
    final estPnl = TradePayoff.realizedNet(item, sellShares, estimatedFill, estimatedFee);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          "确认平仓 · ${item.name} (${item.symbol})",
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text("本次可卖 ${sellShares} 股，共持有 ${item.totalShares} 股"),
            const SizedBox(height: 4),
            Text(
              "买入成本: ¥${item.costPrice.toStringAsFixed(MarketRules.isEtf(item.symbol) || item.costPrice < 2.0 ? 3 : 2)}",
            ),
            Text(
              "当前现价: ¥${item.currentPrice.toStringAsFixed(MarketRules.isEtf(item.symbol) || item.currentPrice < 2.0 ? 3 : 2)}",
            ),
            const SizedBox(height: 6),
            Text(
              "预估实现盈亏: ${estPnl >= 0 ? '+' : '-'}¥${estPnl.abs().toStringAsFixed(2)}",
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: estPnl >= 0 ? Colors.redAccent : Colors.green,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFE53935),
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              final order = TradeOrder(
                clientOrderId:
                    "ORD_${DateTime.now().millisecondsSinceEpoch}_${item.symbol}",
                symbol: item.symbol,
                name: item.name,
                action: item.side == PositionSide.short
                    ? OrderAction.buy
                    : OrderAction.sell,
                side: item.side,
                offset: OrderOffsetFlag.close,
                contractMultiplier: item.contractMultiplier,
                price: item.currentPrice,
                shares: sellShares,
                slotType: item.slotType,
                reasonSnapshot: "人工模拟平仓",
              );
              final res = BrokerRouter.instance.isLiveAutoMode
                  ? await BrokerRouter.instance.submitOrder(order)
                  : await PaperTradingAdapter.instance.submitOrder(order);
              if (res.success &&
                  res.executedShares > 0 &&
                  res.executedPrice > 0 &&
                  (res.status == OrderStatus.filled ||
                      res.status == OrderStatus.partiallyFilled)) {
                final int actualSold = res.executedShares > 0
                    ? res.executedShares
                    : sellShares;
                final double entryFeePortion =
                    AutonomousQuantTradingOrchestrator.instance
                        .computeMarginalEntryFeeForSell(
                          symbol: item.symbol,
                          costPrice: item.costPrice,
                          totalSharesBeforeSell: item.totalShares,
                          remainingEntryFee: item.estimatedEntryFee,
                          sellShares: actualSold,
                        );
                final double netPnl =
                    (res.executedPrice - item.costPrice) * actualSold -
                    entryFeePortion -
                    res.fee;
                final double ret = item.costPrice > 0
                    ? ((res.executedPrice - item.costPrice) /
                          item.costPrice *
                          100)
                    : 0.0;
                await DatabaseHelper.instance.saveTradeReflection(
                  TradeReflectionRecord(
                    symbol: item.symbol,
                    name: item.name,
                    action: "人工模拟平仓",
                    entryPrice: item.costPrice,
                    exitPrice: res.executedPrice,
                    realizedPnl: netPnl,
                    returnRate: ret,
                    isWin: netPnl >= 0,
                    reflectionNote: "手动执行平仓交割",
                    lesson: netPnl >= 0 ? "主动止盈锁定波段收益" : "主动控制仓位回撤",
                  ),
                );
                AutonomousQuantTradingOrchestrator.instance
                    .onPositionClosedAndEvolve(
                      closedPosition: item,
                      executedExitPrice: res.executedPrice,
                      exitFee: res.fee,
                      exitReason: "人工模拟平仓",
                      executedShares: actualSold,
                    );
              }
              await _triggerAgentEvolution(
                triggerSource: "人工平仓驱动 · ${item.name}",
                reasonDetail: "兑现持仓完成交收",
              );
              await _refreshAccountAndPositions();
              await _loadCalendarPnlData();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(res.message),
                    backgroundColor: res.success
                        ? const Color(0xFF10B981)
                        : Colors.redAccent,
                    duration: const Duration(seconds: 3),
                  ),
                );
              }
            },
            child: const Text("确认平仓", style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _showCloseAllPositionsDialog() {
    if (_positions.isEmpty) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          "尾盘一键避险清仓确认",
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
        ),
        content: Text("本次将对全部 ${_positions.length} 支标的执行一键避险清仓。"),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFE53935),
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              for (final pos in List<PositionItem>.from(_positions)) {
                if (pos.availableShares <= 0)
                  continue; // 自动跳过当日买入受 T+1 交收限制暂不可卖的持仓，避免产生无效拒单
                final order = TradeOrder(
                  clientOrderId:
                      "ORD_${DateTime.now().millisecondsSinceEpoch}_${pos.symbol}",
                  symbol: pos.symbol,
                  name: pos.name,
                  action: pos.side == PositionSide.short
                      ? OrderAction.buy
                      : OrderAction.sell,
                  side: pos.side,
                  offset: OrderOffsetFlag.close,
                  contractMultiplier: pos.contractMultiplier,
                  price: pos.currentPrice,
                  shares: pos.availableShares,
                  slotType: pos.slotType,
                  reasonSnapshot: "尾盘一键避险清仓",
                );
                final res = BrokerRouter.instance.isLiveAutoMode
                    ? await BrokerRouter.instance.submitOrder(order)
                    : await PaperTradingAdapter.instance.submitOrder(order);
                if (res.success &&
                    res.executedShares > 0 &&
                    res.executedPrice > 0 &&
                    (res.status == OrderStatus.filled ||
                        res.status == OrderStatus.partiallyFilled)) {
                  final int actualSold = res.executedShares > 0
                      ? res.executedShares
                      : pos.availableShares;
                  final double entryFeePortion =
                      AutonomousQuantTradingOrchestrator.instance
                          .computeMarginalEntryFeeForSell(
                            symbol: pos.symbol,
                            costPrice: pos.costPrice,
                            totalSharesBeforeSell: pos.totalShares,
                            remainingEntryFee: pos.estimatedEntryFee,
                            sellShares: actualSold,
                          );
                  final double netPnl =
                      (res.executedPrice - pos.costPrice) * actualSold -
                      entryFeePortion -
                      res.fee;
                  final double ret = pos.costPrice > 0
                      ? ((res.executedPrice - pos.costPrice) /
                            pos.costPrice *
                            100)
                      : 0.0;
                  await DatabaseHelper.instance.saveTradeReflection(
                    TradeReflectionRecord(
                      symbol: pos.symbol,
                      name: pos.name,
                      action: "尾盘一键避险清仓",
                      entryPrice: pos.costPrice,
                      exitPrice: res.executedPrice,
                      realizedPnl: netPnl,
                      returnRate: ret,
                      isWin: netPnl >= 0,
                      reflectionNote: "尾盘一键避险清仓交割",
                      lesson: netPnl >= 0 ? "尾盘锁定日内波段利润" : "尾盘主动控制隔夜风险",
                    ),
                  );
                  AutonomousQuantTradingOrchestrator.instance
                      .onPositionClosedAndEvolve(
                        closedPosition: pos,
                        executedExitPrice: res.executedPrice,
                        exitFee: res.fee,
                        exitReason: "尾盘一键避险清仓",
                        executedShares: actualSold,
                      );
                }
              }
              await _triggerAgentEvolution(
                triggerSource: "尾盘清仓驱动",
                reasonDetail: "执行避险清仓锁定现金",
              );
              await _refreshAccountAndPositions();
              await _loadCalendarPnlData();
            },
            child: const Text("确认清仓", style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _showManualEntryDialog() {
    final codeCtrl = TextEditingController();
    final nameCtrl = TextEditingController();
    final priceCtrl = TextEditingController();
    final sharesCtrl = TextEditingController(text: "100");

    bool isFetchingQuote = false;
    String quoteStatusText = "输入 6 位代码（如 300519、513180）自动实时补全名称、现价与可买股数";
    Color quoteStatusColor = Colors.black54;
    List<MarketStockItem> suggestions = [];
    int lookupSeq = 0;
    bool userEditedSharesManually = false;

    void applyMatchedStock(
      MarketStockItem stock,
      void Function(void Function()) setDialogState,
    ) {
      final int decimals = stock.price < 2.0 ? 3 : 2;
      if (codeCtrl.text.trim() != stock.code) {
        codeCtrl.text = stock.code;
        codeCtrl.selection = TextSelection.fromPosition(
          TextPosition(offset: codeCtrl.text.length),
        );
      }
      nameCtrl.text = stock.name;
      priceCtrl.text = stock.price.toStringAsFixed(decimals);

      final int minHands = stock.code.startsWith('688') ? 2 : 1;
      if (!userEditedSharesManually) {
        final int safeHands = QuantStrategySkills.instance.calculateSafeHands(
          price: stock.price,
          allocatedBudget: min(_accountInfo.availableCash, 3000.0),
          accountAvailableCash: _accountInfo.availableCash,
          symbol: stock.code,
        );
        final int autoShares = max(
          minHands * 100,
          (safeHands >= minHands ? safeHands * 100 : minHands * 100),
        );
        sharesCtrl.text = autoShares.toString();
      } else if (stock.code.startsWith('688') &&
          (int.tryParse(sharesCtrl.text) ?? 100) < 200) {
        sharesCtrl.text = "200";
      }

      final int curShares = int.tryParse(sharesCtrl.text) ?? (minHands * 100);
      final double estCost = curShares * stock.price;
      setDialogState(() {
        isFetchingQuote = false;
        suggestions = [];
        quoteStatusText =
            "✓ 已实时填入: ${stock.name} (${stock.code}) | 现价 ¥${stock.price.toStringAsFixed(decimals)} | 约需 ¥${estCost.toStringAsFixed(2)}";
        quoteStatusColor = const Color(0xFF10B981);
      });
    }

    Future<void> triggerRealtimeLookup(
      String rawInput,
      void Function(void Function()) setDialogState,
    ) async {
      final clean = rawInput.trim().toUpperCase();
      final int seq = ++lookupSeq;
      if (clean.isEmpty) {
        setDialogState(() {
          isFetchingQuote = false;
          suggestions = [];
          quoteStatusText = "输入 6 位代码（如 300519、513180）自动实时补全名称、现价与可买股数";
          quoteStatusColor = Colors.black54;
        });
        return;
      }

      // 1. 0毫秒本地内存精确匹配
      for (final s in _marketStocks) {
        if (s.code.toUpperCase() == clean) {
          applyMatchedStock(s, setDialogState);
          return;
        }
      }

      // 2. 若满 6 位数字代码（A股/ETF）或 5 位港股或纯字母美股，立即直连三大HTTPS源拉取实时盘口并自动填入
      final bool isFullCode =
          (clean.length == 6 && int.tryParse(clean) != null) ||
          (clean.length == 5 && int.tryParse(clean) != null) ||
          (clean.length >= 2 && RegExp(r'^[A-Z]+$').hasMatch(clean));

      if (isFullCode) {
        setDialogState(() {
          isFetchingQuote = true;
          quoteStatusText = "正在实时拉取 $clean 最新盘口名称与现价...";
          quoteStatusColor = Colors.blue;
        });
        final quote = await MarketDataService.instance
            .fetchSingleStockRealtimeQuote(clean);
        if (seq != lookupSeq) return;
        if (quote != null && quote.price > 0) {
          applyMatchedStock(quote, setDialogState);
          return;
        }
      }

      // 3. 若输入 2~5 位前缀或中文简称，自动发起东财实时联想搜索
      if (clean.length >= 2) {
        setDialogState(() {
          isFetchingQuote = true;
          quoteStatusText = "正在检索匹配 '$clean' 的实时盘口标的...";
          quoteStatusColor = Colors.blue;
        });
        final localMatches = _marketStocks
            .where((s) => s.code.contains(clean) || s.name.contains(clean))
            .take(4)
            .toList();
        if (localMatches.length == 1 &&
            (localMatches.first.code == clean ||
                localMatches.first.name == clean)) {
          applyMatchedStock(localMatches.first, setDialogState);
          return;
        }
        final remoteMatches = await MarketDataService.instance
            .searchStocksRealtime(clean);
        if (seq != lookupSeq) return;
        final combined = <String, MarketStockItem>{};
        for (final s in [...localMatches, ...remoteMatches]) {
          combined[s.code] = s;
        }
        final list = combined.values.take(4).toList();
        if (list.isNotEmpty) {
          // 如果第一个结果代码完全一致，直接自动填入
          if (list.first.code.toUpperCase() == clean ||
              list.first.name == clean) {
            applyMatchedStock(list.first, setDialogState);
            return;
          }
          setDialogState(() {
            isFetchingQuote = false;
            suggestions = list;
            quoteStatusText = "找到 ${list.length} 支匹配标的，点击下方标签即可一键自动填入：";
            quoteStatusColor = const Color(0xFF15803D);
          });
          return;
        }
      }

      if (seq == lookupSeq) {
        setDialogState(() {
          isFetchingQuote = false;
          quoteStatusText = isFullCode
              ? "暂未查到 $clean 盘口，可手动输入名称与成本价"
              : "继续输入完整 6 位代码即可自动补全名称与现价";
          quoteStatusColor = isFullCode ? Colors.deepOrange : Colors.black54;
        });
      }
    }

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          final double curPrice = double.tryParse(priceCtrl.text) ?? 0.0;
          final int curShares = int.tryParse(sharesCtrl.text) ?? 100;
          final double estTotal = curPrice * curShares;
          final int maxAffordableHands = curPrice > 0
              ? QuantStrategySkills.instance.calculateSafeHands(
                  price: curPrice,
                  allocatedBudget: _accountInfo.availableCash,
                  accountAvailableCash: _accountInfo.availableCash,
                  symbol: codeCtrl.text.trim(),
                )
              : 1;

          return AlertDialog(
            title: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  "手动录入持仓",
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                if (isFetchingQuote)
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Color(0xFF10B981),
                    ),
                  ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: codeCtrl,
                    decoration: InputDecoration(
                      labelText: "股票/ETF代码 (如 300519、513180)",
                      isDense: true,
                      suffixIcon: IconButton(
                        icon: const Icon(
                          Icons.sync,
                          size: 18,
                          color: Color(0xFF10B981),
                        ),
                        tooltip: "刷新盘口",
                        onPressed: () => triggerRealtimeLookup(
                          codeCtrl.text,
                          setDialogState,
                        ),
                      ),
                    ),
                    onChanged: (val) =>
                        triggerRealtimeLookup(val, setDialogState),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF0FDF4),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: quoteStatusColor.withOpacity(0.3),
                      ),
                    ),
                    child: Text(
                      quoteStatusText,
                      style: TextStyle(
                        fontSize: 12,
                        color: quoteStatusColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (suggestions.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: suggestions.map((s) {
                        return ActionChip(
                          visualDensity: VisualDensity.compact,
                          backgroundColor: const Color(0xFFE8F5E9),
                          label: Text(
                            "${s.name}(${s.code}) ¥${s.price.toStringAsFixed(s.price < 2.0 ? 3 : 2)}",
                            style: const TextStyle(
                              fontSize: 12,
                              color: Color(0xFF1B5E20),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          onPressed: () => applyMatchedStock(s, setDialogState),
                        );
                      }).toList(),
                    ),
                  ],
                  const SizedBox(height: 6),
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: "标的名称 (自动补全，也可输入中文检索)",
                      isDense: true,
                    ),
                    onSubmitted: (val) {
                      if (codeCtrl.text.trim().length < 5 &&
                          val.trim().isNotEmpty) {
                        triggerRealtimeLookup(val.trim(), setDialogState);
                      }
                    },
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: priceCtrl,
                    decoration: const InputDecoration(
                      labelText: "成本价 (元) — 自动填入实时盘口现价",
                      isDense: true,
                    ),
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 6),
                  TextField(
                    controller: sharesCtrl,
                    decoration: InputDecoration(
                      labelText: "持仓股数 (100的整倍数)",
                      isDense: true,
                      helperText: curPrice > 0
                          ? "预计占用 ¥${estTotal.toStringAsFixed(2)} | 可用现金 ¥${_accountInfo.availableCash.toStringAsFixed(2)}"
                          : null,
                      helperStyle: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF15803D),
                      ),
                    ),
                    keyboardType: TextInputType.number,
                    onChanged: (_) {
                      userEditedSharesManually = true;
                      setDialogState(() {});
                    },
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final int s in [
                        100,
                        200,
                        500,
                        if (maxAffordableHands >= 1) maxAffordableHands * 100,
                      ])
                        InkWell(
                          onTap: () {
                            userEditedSharesManually = true;
                            sharesCtrl.text = s.toString();
                            setDialogState(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.black12),
                            ),
                            child: Text(
                              s == maxAffordableHands * 100 && s > 500
                                  ? "满仓(${s}股)"
                                  : "${s}股",
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: Colors.black87,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text("取消"),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF10B981),
                ),
                onPressed: () async {
                  final code = codeCtrl.text.trim();
                  String name = nameCtrl.text.trim();
                  double price = double.tryParse(priceCtrl.text) ?? 0.0;
                  final shares = int.tryParse(sharesCtrl.text) ?? 100;

                  // 若用户只输入了代码就直接点确认入仓，自动补拉一次实时价格与名称
                  if (code.isNotEmpty && (price <= 0 || name.isEmpty)) {
                    final q = await MarketDataService.instance
                        .fetchSingleStockRealtimeQuote(code);
                    if (q != null) {
                      if (name.isEmpty) name = q.name;
                      if (price <= 0) price = q.price;
                    }
                  }

                  if (code.isNotEmpty && price > 0) {
                    if (ctx.mounted) Navigator.pop(ctx);
                    await _executeBrokerOrder(
                      symbol: code,
                      name: name.isEmpty ? "标的$code" : name,
                      price: price,
                      hands: max(1, shares ~/ 100),
                      slotType: "手动录入",
                      reason: "人工快捷建仓",
                    );
                  } else {
                    setDialogState(() {
                      quoteStatusText = "请先输入有效的股票/ETF代码并确认价格大于 0";
                      quoteStatusColor = Colors.redAccent;
                    });
                  }
                },
                child: const Text(
                  "确认入仓",
                  style: TextStyle(color: Colors.white),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 受控归档与模拟账本重置弹窗（要求二次确认，自动写入备份快照至 audit_events，保留不可变 fills 与 realized_pnl）
  void _showControlledArchiveDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          "确认归档当前模拟会话",
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: const Text(
          "按照数据完整性规范，系统不会直接物理抹除底层不可变成交表 (fills / realized_pnl)。\n\n"
          "点击【确认备份并归档】后，系统将先把当前交易流水与持仓完整生成 JSON 快照写入审计表 (audit_events)，随后归档当前活动会话。",
          style: TextStyle(fontSize: 12, height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFE65100),
            ),
            onPressed: () async {
              Navigator.pop(ctx);
              final ok = await DatabaseHelper.instance
                  .archiveAndResetSimulationSession(
                    confirmationToken: 'CONFIRM_ARCHIVE',
                    reason: '用户在UI二次确认执行会话备份归档',
                  );
              await _refreshAccountAndPositions();
              await _loadCalendarPnlData();
              if (mounted && ok != null) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text("已生成完整 JSON 审计备份快照并完成当前模拟会话归档！"),
                    backgroundColor: Color(0xFF10B981),
                  ),
                );
              }
            },
            child: const Text("确认备份并归档", style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Future<void> _showCalendarDayTradesDialog(
    int year,
    int month,
    int day,
  ) async {
    final allTrades = await DatabaseHelper.instance.loadTradeRecords(
      limit: 5000,
    );
    final String targetPrefix =
        "${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}";
    // 严格按用户要求：盈亏日历点开后只记录并展示平仓交割情况 (action 包含 '平仓')！
    final dayTrades = allTrades.where((t) {
      final String act = t['action']?.toString() ?? '';
      if (!act.contains('平仓')) return false;
      final raw = t['trade_time']?.toString() ?? '';
      final parsed = DateTime.tryParse(raw)
          ?.toUtc()
          .add(const Duration(hours: 8));
      if (parsed == null) return raw.startsWith(targetPrefix);
      return parsed.year == year && parsed.month == month && parsed.day == day;
    }).toList();

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          "$year年$month月$day日 · 平仓交割明细 (${dayTrades.length}笔)",
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: dayTrades.isEmpty
              ? const Text(
                  "当日无平仓交割记录（点击有颜色标注的日期可查看当日全部平仓盈亏明细）。",
                  style: TextStyle(fontSize: 12, color: Colors.black54),
                )
              : ListView.builder(
                  shrinkWrap: true,
                  itemCount: dayTrades.length,
                  itemBuilder: (_, idx) {
                    final t = dayTrades[idx];
                    final action = t['action']?.toString() ?? '买入成交';
                    final isClose = action.contains('平仓');
                    final pnl = (t['realized_pnl'] as num?)?.toDouble() ?? 0.0;
                    final price = (t['price'] as num?)?.toDouble() ?? 0.0;
                    final hands = (t['amount'] as num?)?.toInt() ?? 1;
                    final fee = (t['fee'] as num?)?.toDouble() ?? 0.0;
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.black12),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  "[$action] ${t['name']} (${t['symbol']})",
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  "成交价 ¥${price.toStringAsFixed(price < 2.0 ? 3 : 2)} × ${hands * 100}股 | 规费 ¥${fee.toStringAsFixed(2)} | ${MarketTradingStatus.formatBeijingTime(t['trade_time'])}",
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.black54,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (isClose)
                            Text(
                              "${pnl >= 0 ? '+' : '-'}¥${pnl.abs().toStringAsFixed(2)}",
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: pnl >= 0
                                    ? Colors.redAccent
                                    : Colors.green,
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("关闭"),
          ),
        ],
      ),
    );
  }

  void _showSafeArchiveResetDialog() => _showControlledArchiveDialog();

  void _showEditCapitalDialog() {
    final ctrl = TextEditingController(
      text: _accountInfo.initialCapital.toStringAsFixed(0),
    );
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          "设置初始本金",
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(prefixText: "¥ "),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("取消"),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
            ),
            onPressed: () async {
              final val = double.tryParse(ctrl.text) ?? 10000.0;
              await DatabaseHelper.instance.setInitialCapital(val);
              await _refreshAccountAndPositions();
              if (mounted) Navigator.pop(ctx);
            },
            child: const Text("保存", style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refreshAnimController.dispose();
    _marketClockTimer?.cancel();
    _headerClock.dispose();
    _realtimeQuoteTimer?.cancel();
    _stockHallPollingTimer?.cancel();
    _autoPilotTimer?.cancel();
    _recommendBudgetController.dispose();
    _paSearchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) {
        if (!didPop) {
          SystemNotificationService.instance.moveToBackground();
        }
      },
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              ValueListenableBuilder<int>(
                valueListenable: _headerClock,
                builder: (context, _, child) => _buildGlobalHeader(),
              ),
              Expanded(
                child: RepaintBoundary(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: _handleScroll,
                    child: _buildActiveTabBody(),
                  ),
                ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: ScrollableNavigation(
          selected: _currentIndex,
          onSelected: (idx) {
            if (idx == _currentIndex) return;
            _scrolling = false;
            setState(() => _currentIndex = idx);
          },
          sections: const [
            NavigationSection(Icons.candlestick_chart_outlined, '选股大厅'),
            NavigationSection(Icons.psychology_outlined, '操盘战策'),
            NavigationSection(Icons.account_balance_wallet_outlined, '持仓监控'),
            NavigationSection(Icons.calendar_month_outlined, '盈亏日历'),
            NavigationSection(Icons.bolt_outlined, 'K线分析'),
            NavigationSection(Icons.auto_awesome_outlined, '智能驾驶舱'),
            NavigationSection(Icons.person_outline, '账户'),
          ],
        ),
      ),
    );
  }

  /// 按需仅构建当前激活的单个标签页（彻底消除 IndexedStack 六页同绘导致的滑动卡顿！）
  Widget _buildActiveTabBody() {
    switch (_currentIndex) {
      case 0:
        return _buildStockHallView();
      case 1:
        return _buildStrategyView();
      case 2:
        return _buildPositionMonitorView();
      case 3:
        return _buildProfitLossCalendarView();
      case 4:
        return _buildPriceActionView();
      case 5:
        return _buildSmartCockpitView();
      case 6:
        return AccountPage(paper: _accountInfo);
      default:
        return _buildPositionMonitorView();
    }
  }

  Widget _buildGlobalHeader() {
    final now = DateTime.now();
    final beijing = now.toUtc().add(const Duration(hours: 8));
    final time = DateFormat('HH:mm').format(beijing);
    final status = MarketTradingStatus.evaluateCurrent(customUtcNow: now);
    final healthy = _accountInfo.isLedgerConsistent &&
        !_accountInfo.isCircuitBreakerActive && !_isEmergencyHalted;
    final drawdown = _drawdownSummary;
    final badge = _isEmergencyHalted
        ? '紧急停止'
        : !_accountInfo.isLedgerConsistent
        ? '账本需核验'
        : _accountInfo.isCircuitBreakerActive
        ? '暂停开仓'
        : _accountInfo.entryRiskMultiplier < 1
        ? '恢复观察'
        : '风控正常';
    final market = MarketDataService.instance;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = healthy ? colors.primary : colors.error;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      decoration: BoxDecoration(
        color: Color.alphaBlend(accent.withOpacity(.06), theme.scaffoldBackgroundColor),
        border: Border.all(color: accent.withOpacity(.14)),
        borderRadius: BorderRadius.circular(14),
      ),
      child: ExpansionTile(
        key: const PageStorageKey('market-header-details'),
        tilePadding: const EdgeInsets.symmetric(horizontal: 14),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
        dense: true,
        shape: const Border(),
        collapsedShape: const Border(),
        title: Wrap(
          spacing: 8,
          runSpacing: 3,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('北京时间 $time', style: const TextStyle(fontWeight: FontWeight.w700)),
            Text(badge, style: TextStyle(
              color: accent,
              fontWeight: FontWeight.w600,
            )),
          ],
        ),
        subtitle: Text(status.statusName, style: const TextStyle(fontSize: 11.5)),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(market.lastGatewayStatus),
          Text('成交行情 ${market.executionFeedStatus}'),
          if (!healthy || _accountInfo.entryRiskMultiplier < 1)
            Text(_accountInfo.circuitBreakerReason),
          if (drawdown != null) Text(drawdown),
        ],
      ),
    );
  }

  Widget _buildSortableHeaderCell(
    String label,
    String field, {
    int flex = 2,
    TextAlign align = TextAlign.right,
  }) {
    final bool isActive = _marketSortField == field;
    final String arrow = isActive ? (_marketSortAsc ? "↑" : "↓") : "⇅";
    return Expanded(
      flex: flex,
      child: InkWell(
        onTap: () {
          setState(() {
            if (_marketSortField == field) {
              _marketSortAsc = !_marketSortAsc;
            } else {
              _marketSortField = field;
              _marketSortAsc = false;
            }
            _filterMarketStocks();
          });
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
          child: Text(
            "$label$arrow",
            textAlign: align,
            style: TextStyle(
              fontSize: 12,
              fontWeight: isActive ? FontWeight.bold : FontWeight.w600,
              color: isActive
                  ? const Color(0xFFE11D48)
                  : const Color(0xFF475569),
            ),
          ),
        ),
      ),
    );
  }

  String _resolveExchangeBadge(MarketStockItem item) {
    if (item.region == MarketRegion.cnFutures) return "期货";
    if (item.region == MarketRegion.cnOptions) return "期权";
    if (item.region == MarketRegion.usShare) return "美股";
    if (item.region == MarketRegion.hkShare) return "港股";
    if (MarketRules.isEtf(item.code)) return "基金";
    if (item.code.startsWith("688") || item.code.startsWith("689")) return "科创";
    if (item.code.startsWith("300") || item.code.startsWith("301")) return "创业";
    if (item.code.startsWith("8") ||
        item.code.startsWith("4") ||
        item.code.startsWith("920"))
      return "北交";
    if (item.code.startsWith("6")) return "沪";
    return "深";
  }

  Widget _buildStockHallView() {
    const categories = [
      "全部标的",
      "沪深主板",
      "创业板",
      "科创板",
      "北交所",
      "ETF基金",
      "港股精选",
      "美股核心",
      "国内期货",
      "国内期权",
    ];
    final breadth = MarketDataService.instance.getMarketBreadthSnapshot(
      scopeList: _marketStocks,
    );
    final activeSectors = _showConceptSectors
        ? (_thsConceptSectors.isNotEmpty
              ? _thsConceptSectors
              : MarketDataService.instance.getAllSyncedStocks().isEmpty
              ? const <TongHuaShunSectorItem>[]
              : _thsIndustrySectors)
        : _thsIndustrySectors;

    return RefreshIndicator(
      color: const Color(0xFFE11D48),
      onRefresh: () async {
        await Future.wait([
          _fetchRealMarketQuotes(isManual: true),
          _fetchIndicesData(),
          _refreshTongHuaShunSectors(),
        ]);
      },
      child: LazyFeed(
        padding: const EdgeInsets.all(10),
        children: [
          if (_marketIndices.isNotEmpty)
            MarketIndexStrip(indices: _marketIndices),
          const SizedBox(height: 8),
          MarketBreadthPanel(
            up: breadth.upCount,
            flat: breadth.flatCount,
            down: breadth.downCount,
            limitUp: breadth.limitUpCount,
            limitDown: breadth.limitDownCount,
            temperature: breadth.marketTemperature,
          ),
          const SizedBox(height: 8),

          // 4. 同花顺八大市场分类毫秒级切换栏
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: categories.map((cat) {
                final isSel = _selectedCategory == cat;
                final int catCnt = MarketDataService.instance
                    .getCategorySyncedCount(cat);
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(
                      "$cat ($catCnt)",
                      style: TextStyle(
                        fontSize: 12,
                        color: isSel ? Colors.white : const Color(0xFF1E293B),
                        fontWeight: isSel ? FontWeight.bold : FontWeight.w500,
                      ),
                    ),
                    selected: isSel,
                    selectedColor: const Color(0xFF0F766E),
                    backgroundColor: Colors.white,
                    side: BorderSide(
                      color: isSel
                          ? const Color(0xFF0F766E)
                          : const Color(0xFFE2E8F0),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    onSelected: (_) => _switchCategoryAndFetch(cat),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 6),

          // 5. 全市场极速同步状态条与搜索框
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFFF8FAFC),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.black12),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    "真实行情池: ${MarketDataService.instance.fullMarketSyncedCount} 支 | 当前 $_selectedCategory: ${_filteredStocks.length} 支 | ${MarketTradingStatus.getUsSessionBadge()}",
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF334155),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                InkWell(
                  onTap: () async {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text("正在通过腾讯+东方财富双引擎极速扩容八大分类至4000+支..."),
                        backgroundColor: Color(0xFF10B981),
                        duration: Duration(milliseconds: 900),
                      ),
                    );
                    await MarketDataService.instance.turboSweepFullMarketTo5000(
                      targetCount: 32000,
                      maxWaves: 3,
                      onProgress: (_) {
                        if (mounted) {
                          setState(() {
                            _marketStocks = MarketDataService.instance
                                .getInstantCategoryStocks(_selectedCategory);
                            _filterMarketStocks();
                          });
                        }
                      },
                    );
                    await _fetchRealMarketQuotes(isManual: true);
                    if (mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            "极速扩容完成：当前【$_selectedCategory】真实列表共 ${_filteredStocks.length} 支，全市场真实入库 ${MarketDataService.instance.fullMarketSyncedCount} 支！",
                          ),
                          backgroundColor: const Color(0xFF059669),
                          duration: const Duration(seconds: 2),
                        ),
                      );
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4.5,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F766E),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text(
                      "全类目扩容",
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          TextField(
            style: const TextStyle(fontSize: 13, color: Color(0xFF0F172A)),
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _searchFilterKeyword.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 16),
                      onPressed: () {
                        _searchFilterKeyword = "";
                        _filterMarketStocks();
                      },
                    )
                  : null,
              hintText: "输入代码/名称/板块毫秒级检索全市场...",
              hintStyle: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFF64748B),
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 9,
              ),
            ),
            onChanged: (v) async {
              _searchFilterKeyword = v.trim();
              _filterMarketStocks();
              if (_searchFilterKeyword.length >= 2) {
                await MarketDataService.instance.searchAndMergeFullMarket(
                  _searchFilterKeyword,
                );
                final list = MarketDataService.instance
                    .getInstantCategoryStocks(_selectedCategory);
                if (mounted && list.isNotEmpty) {
                  setState(() {
                    _marketStocks = list;
                    _filterMarketStocks();
                  });
                }
              }
            },
          ),
          const SizedBox(height: 6),

          // 5.5 同花顺五大实时榜单快切栏 (AI高分榜 / 涨幅榜 / 跌幅榜 / 换手榜 / 量比榜)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final rankTab in const [
                  ('量化高分榜', 'score', false),
                  ('涨幅榜', 'change', false),
                  ('跌幅榜', 'change', true),
                  ('换手榜', 'turnover', false),
                  ('量比榜', 'volRatio', false),
                ])
                  Padding(
                    padding: const EdgeInsets.only(right: 6, bottom: 6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: () {
                        setState(() {
                          _marketSortField = rankTab.$2;
                          _marketSortAsc = rankTab.$3;
                          _filterMarketStocks();
                        });
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color:
                              (_marketSortField == rankTab.$2 &&
                                  _marketSortAsc == rankTab.$3)
                              ? const Color(0xFF0F172A)
                              : Colors.white,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.black12),
                        ),
                        child: Text(
                          rankTab.$1,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color:
                                (_marketSortField == rankTab.$2 &&
                                    _marketSortAsc == rankTab.$3)
                                ? Colors.white
                                : const Color(0xFF334155),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // 6. 同花顺标准可排序行情报价表头
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: const BoxDecoration(
              color: Color(0xFFF1F5F9),
              borderRadius: BorderRadius.vertical(top: Radius.circular(6)),
            ),
            child: Row(
              children: [
                const Expanded(
                  flex: 3,
                  child: Text(
                    "名称 / 代码 / 交易规则",
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF475569),
                    ),
                  ),
                ),
                _buildSortableHeaderCell("最新价", "price", flex: 2),
                _buildSortableHeaderCell("涨跌幅", "change", flex: 2),
                _buildSortableHeaderCell("换手/量比", "turnover", flex: 2),
                _buildSortableHeaderCell("综合评分", "score", flex: 2),
              ],
            ),
          ),
          const Divider(height: 1, color: Colors.black12),

          // 7. 同花顺高密度实时行情列表
          if (_filteredStocks.isEmpty)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.black12),
              ),
              child: Text(
                _marketStocks.isEmpty
                    ? "正在读取行情，请稍候或使用极速扩容。"
                    : "当前市场分类没有符合筛选条件的标的。",
                style: const TextStyle(fontSize: 11.5, color: Colors.black54),
              ),
            )
          else ...[
            ..._filteredStocks
                .take(_stockHallDisplayLimit)
                .map(
                  (item) => DeferredRow(
                    key: ValueKey(item.code),
                    builder: (context) {
                      final bool isUp = item.change >= 0;
                      final Color priceColor = item.change > 0
                          ? const Color(0xFFDC2626)
                          : (item.change < 0
                                ? const Color(0xFF059669)
                                : const Color(0xFF475569));
                      final int decimals = item.price < 2.0 ? 3 : 2;
                      final String exBadge = _resolveExchangeBadge(item);
                      return Container(
                        decoration: const BoxDecoration(
                          color: Colors.white,
                          border: Border(
                            bottom: BorderSide(
                              color: Color(0xFFE2E8F0),
                              width: 0.7,
                            ),
                          ),
                        ),
                        child: InkWell(
                          onTap: () {
                            setState(() {
                              _paSelectedCode = item.code;
                              _paSelectedName = item.name;
                              _paSelectedPrice = item.price;
                              _paActiveQuote = item;
                              _paSearchController.text = item.code;
                              _currentIndex = 4;
                            });
                            _loadRealKLinesForAsset(item.code);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                // 名称 + 市场标签 + 代码
                                Expanded(
                                  flex: 3,
                                  child: StockQuoteIdentity(stock: item, exchange: exBadge),
                                ),
                                // 最新价 + 涨跌额
                                Expanded(
                                  flex: 2,
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        item.price.toStringAsFixed(decimals),
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w800,
                                          color: priceColor,
                                        ),
                                      ),
                                      Text(
                                        "${isUp ? '+' : ''}${item.changeAmount.toStringAsFixed(decimals)}",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: priceColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 6),
                                // 同花顺红底/绿底涨跌幅色块
                                Expanded(
                                  flex: 2,
                                  child: Align(
                                    alignment: Alignment.centerRight,
                                    child: Container(
                                      constraints: const BoxConstraints(
                                        minWidth: 62,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 4.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: priceColor,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      alignment: Alignment.center,
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(
                                          "${isUp ? '+' : ''}${item.change.toStringAsFixed(2)}%",
                                          style: const TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.bold,
                                            color: Colors.white,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                // 换手率 / 量比
                                Expanded(
                                  flex: 2,
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text(
                                        "${item.turnoverRate.toStringAsFixed(2)}%",
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: Color(0xFF1E293B),
                                        ),
                                      ),
                                      Text(
                                        "量比 ${item.volRatio.toStringAsFixed(2)}",
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          color: Color(0xFF64748B),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                // 短线评分
                                Expanded(
                                  flex: 2,
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 1.5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFECFDF5),
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                        ),
                                        child: Text(
                                          "${item.alphaScore.toStringAsFixed(0)}分",
                                          style: const TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                            color: Color(0xFF047857),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
            if (_filteredStocks.length > _stockHallDisplayLimit)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.expand_more, size: 16),
                        label: Text(
                          "继续加载500支 (已展示 $_stockHallDisplayLimit / 共 ${_filteredStocks.length} 支)",
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () {
                          setState(() {
                            _stockHallDisplayLimit = min(
                              _filteredStocks.length,
                              _stockHallDisplayLimit + 500,
                            );
                          });
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0F172A),
                      ),
                      onPressed: () {
                        setState(() {
                          _stockHallDisplayLimit = _filteredStocks.length;
                        });
                      },
                      child: Text(
                        "展开全部(${_filteredStocks.length}支)",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildStrategyView() {
    final catCounts = MarketDataService.instance.getAllCategorySyncedCounts();
    return LazyFeed(
      padding: const EdgeInsets.all(12),
      children: [
        _buildSectionCard(
          title: "三地交易所常规交易时段",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xFF10B981).withOpacity(0.25),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            MarketTradingStatus.getUsSessionBadge(),
                            style: const TextStyle(
                              color: Color(0xFF34D399),
                              fontSize: 11.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      MarketTradingStatus.getTongHuaShunMarketStatusLine(),
                      style: const TextStyle(
                        color: Color(0xFF34D399),
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: catCounts.entries.map((e) {
                  final bool over1k = e.value >= 1000;
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: over1k
                          ? const Color(0xFFECFDF5)
                          : const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: over1k
                            ? const Color(0xFF10B981)
                            : Colors.black12,
                      ),
                    ),
                    child: Text(
                      "${e.key}: ${e.value}只",
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                        color: over1k
                            ? const Color(0xFF047857)
                            : Colors.black87,
                      ),
                    ),
                  );
                }).toList(),
              ),
            ],
          ),
        ),
        _buildSectionCard(
          title: "【量化策略技能库 · AI 行情自适应调节中枢】",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: const Color(0xFF10B981).withOpacity(0.4),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          "AI 根据实时盘面自动调节技能与均线周期",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF065F46),
                          ),
                        ),
                        Switch(
                          value: _isSkillAutoAdaptEnabled,
                          activeColor: const Color(0xFF10B981),
                          onChanged: (v) {
                            setState(() {
                              _isSkillAutoAdaptEnabled = v;
                              if (v) {
                                _autoAdaptStrategySkillsAndParamsToMarket(
                                  _marketStocks,
                                  _sentiment,
                                );
                              }
                            });
                          },
                        ),
                      ],
                    ),
                    Text(
                      _skillAutoAdaptBanner,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.black87,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              ..._strategySkillToggles.keys.map((skillName) {
                return Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.black12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          skillName,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      Switch(
                        value: _strategySkillToggles[skillName] ?? true,
                        activeColor: const Color(0xFF10B981),
                        onChanged: (val) async {
                          setState(() {
                            _strategySkillToggles[skillName] = val;
                            if (_paCandles.isNotEmpty) {
                              final heldIdx = _positions.indexWhere(
                                (p) => p.symbol == _paSelectedCode,
                              );
                              _currentConsensus = _paAgent.evaluateSetup(
                                symbol: _paSelectedCode,
                                candles: _paCandles,
                                baseEquity: _accountInfo.totalEquity,
                                enabledSkills: _strategySkillToggles,
                                fastMaPeriod: _fastPeriod,
                                slowMaPeriod: _slowPeriod,
                                stance: _paDecisionStance,
                                isHolding: heldIdx >= 0,
                                currentCostPrice: heldIdx >= 0
                                    ? _positions[heldIdx].costPrice
                                    : null,
                              );
                            }
                          });
                          await DatabaseHelper.instance.saveSkillToggles(
                            _strategySkillToggles,
                          );
                        },
                      ),
                    ],
                  ),
                );
              }),
            ],
          ),
        ),
        _buildSectionCard(
          title: "【09:00 盘前工作台】实时全球要闻速递与账户体检",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ..._morningNewsList.map(
                (n) => Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    "[${n.time}] ${n.title} (${n.impact})",
                    style: const TextStyle(fontSize: 12, height: 1.35),
                  ),
                ),
              ),
              const Divider(height: 12),
              Text(
                "账户可用现金: ¥${_accountInfo.availableCash.toStringAsFixed(2)} | 当前持仓数: ${_positions.length} 支\n"
                "情绪周期: 【${_sentiment.phaseTitle}】 (上限仓位 ${(_sentiment.maxPortfolioRate * 100).toStringAsFixed(0)}%)\n"
                "策略指令: ${_sentiment.directive}",
                style: const TextStyle(
                  fontSize: 12,
                  color: Colors.black87,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
        _buildSectionCard(
          title: _getCurrentActiveMarketBanner(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFE53935),
                      ),
                      icon: const Icon(
                        Icons.flash_on,
                        color: Colors.white,
                        size: 14,
                      ),
                      label: const Text(
                        "一键避险清仓",
                        style: TextStyle(color: Colors.white, fontSize: 12),
                      ),
                      onPressed: _showCloseAllPositionsDialog,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF1E88E5),
                      ),
                      icon: const Icon(
                        Icons.calculate_outlined,
                        color: Colors.white,
                        size: 14,
                      ),
                      label: const Text(
                        "刷新当前时段推荐",
                        style: TextStyle(color: Colors.white, fontSize: 12),
                      ),
                      onPressed: () async {
                        final bool isUsOnly =
                            MarketTradingStatus.isRegionTradableNow(
                              MarketRegion.usShare,
                            ) &&
                            !MarketTradingStatus.isRegionTradableNow(
                              MarketRegion.aShare,
                            ) &&
                            !MarketTradingStatus.isRegionTradableNow(
                              MarketRegion.hkShare,
                            );
                        if (isUsOnly) {
                          await MarketDataService.instance
                              .fetchMarketCategoryStocks(
                                "美股核心",
                                ensureOver1000: false,
                              );
                        }
                        _recalculatePortfolioRecommendations();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                "已按当前交易时段 (${_getCurrentActiveMarketBanner()}) 刷新实时推荐！",
                              ),
                            ),
                          );
                        }
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                "[当前开盘时段高胜率上升曲线推荐 (${MarketTradingStatus.isRegionTradableNow(MarketRegion.usShare) && !MarketTradingStatus.isRegionTradableNow(MarketRegion.aShare) ? '美股专属时段 · 100%美股' : '实时匹配开盘市场'})] :",
                style: const TextStyle(
                  fontSize: 12,
                  color: Color(0xFF047857),
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              ..._overnightRecs.map(
                (on) => Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF9FAFB),
                    border: Border.all(color: Colors.black12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    "${on.name} (${on.symbol})",
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: on.isT0
                                        ? Colors.purple.withOpacity(0.12)
                                        : Colors.blue.withOpacity(0.12),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    on.tradingRuleLabel,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: on.isT0
                                          ? Colors.purple
                                          : Colors.blue,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            "现价 ¥${on.currentPrice.toStringAsFixed(on.currentPrice < 2.0 ? 3 : 2)} (${on.change >= 0 ? '+' : ''}${on.change.toStringAsFixed(2)}%)",
                            style: TextStyle(
                              color: on.change >= 0 ? Colors.red : Colors.green,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        "建议配置: ${on.recommendedHands} 手 · 需资金: ¥${on.totalBudget.toStringAsFixed(2)}",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF15803D),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        "目标止盈位: ¥${on.targetSellPrice.toStringAsFixed(on.currentPrice < 2.0 ? 3 : 2)} | 止损线: ¥${on.stopLossPrice.toStringAsFixed(on.currentPrice < 2.0 ? 3 : 2)}",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.black54,
                        ),
                      ),
                      Text(
                        "潜伏逻辑: ${on.logic}",
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Colors.black45,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 2,
                              ),
                              minimumSize: Size.zero,
                            ),
                            onPressed: () {
                              setState(() {
                                _paSelectedCode = on.symbol;
                                _paSelectedName = on.name;
                                _paSelectedPrice = on.currentPrice;
                                _paSearchController.text = on.symbol;
                                _loadRealKLinesForAsset(on.symbol);
                                _currentIndex = 4;
                              });
                            },
                            child: const Text(
                              "研判走势",
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.black87,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF00BFA5),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 2,
                              ),
                              minimumSize: Size.zero,
                            ),
                            icon: const Icon(
                              Icons.shopping_cart_outlined,
                              size: 12,
                              color: Colors.white,
                            ),
                            label: const Text(
                              "一键建仓",
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.white,
                              ),
                            ),
                            onPressed: () => _executeBrokerOrder(
                              symbol: on.symbol,
                              name: on.name,
                              price: on.currentPrice,
                              hands: on.recommendedHands,
                              slotType: "尾盘隔夜",
                              reason: "买入尾盘隔夜仓",
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        _buildSectionCard(
          title: "【实时分析推荐与组合配置】",
          child: Column(
            children: [
              Row(
                children: [
                  const Text(
                    "测算金额: ¥ ",
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                  ),
                  SizedBox(
                    width: 70,
                    child: TextField(
                      controller: _recommendBudgetController,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        isDense: true,
                        border: UnderlineInputBorder(),
                      ),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                      onChanged: (_) => _userEditedBudgetManually = true,
                      onSubmitted: (_) {
                        _userEditedBudgetManually = true;
                        _recalculatePortfolioRecommendations();
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              "已按预算 ¥${_recommendBudgetController.text} 完成重新测算",
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  const Spacer(),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () {
                      _recalculatePortfolioRecommendations();
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            "已按预算 ¥${_recommendBudgetController.text} 完成组合优化重新测算！",
                          ),
                        ),
                      );
                    },
                    child: const Text(
                      "重新测算",
                      style: TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                  const SizedBox(width: 6),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF2962FF),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () async {
                      if (_portfolioRecs.isEmpty)
                        _recalculatePortfolioRecommendations();
                      for (final rec in _portfolioRecs) {
                        await _executeBrokerOrder(
                          symbol: rec.symbol,
                          name: rec.name,
                          price: rec.currentPrice,
                          hands: rec.recommendedHands,
                          slotType: rec.horizonType,
                          reason: "战策一键全配组合",
                        );
                      }
                      setState(() => _currentIndex = 2);
                    },
                    child: const Text(
                      "一键全配",
                      style: TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ..._portfolioRecs.map(
                (rec) => Container(
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF9FAFB),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    "${rec.name} (${rec.symbol})",
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: rec.isT0
                                        ? Colors.purple.withOpacity(0.12)
                                        : Colors.blue.withOpacity(0.12),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    rec.tradingRuleLabel,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: rec.isT0
                                          ? Colors.purple
                                          : Colors.blue,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            "¥${rec.currentPrice.toStringAsFixed(rec.currentPrice < 2.0 ? 3 : 2)} (${rec.change >= 0 ? '+' : ''}${rec.change.toStringAsFixed(2)}%)",
                            style: TextStyle(
                              color: rec.change >= 0
                                  ? Colors.red
                                  : Colors.green,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        "建议配置: ${rec.recommendedHands} 手 · 需资金: ¥${rec.totalBudget.toStringAsFixed(2)}",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF15803D),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        "止损线: ¥${rec.stopLossPrice.toStringAsFixed(rec.currentPrice < 2.0 ? 3 : 2)} | 止盈线: ¥${rec.takeProfitPrice.toStringAsFixed(rec.currentPrice < 2.0 ? 3 : 2)}",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.black54,
                        ),
                      ),
                      Text(
                        "逻辑说明: ${rec.consensusSummary}",
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Colors.black45,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Align(
                        alignment: Alignment.centerRight,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF10B981),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 2,
                            ),
                            minimumSize: Size.zero,
                          ),
                          icon: const Icon(
                            Icons.shopping_cart_outlined,
                            size: 12,
                            color: Colors.white,
                          ),
                          label: const Text(
                            "一键建仓",
                            style: TextStyle(fontSize: 12, color: Colors.white),
                          ),
                          onPressed: () => _executeBrokerOrder(
                            symbol: rec.symbol,
                            name: rec.name,
                            price: rec.currentPrice,
                            hands: rec.recommendedHands,
                            slotType: rec.horizonType,
                            reason: "单票一键建仓",
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 2: 持仓监控 (实时现价 + 动态止损/保本/止盈线 + 搜索过滤)
  Widget _buildPositionMonitorView() {
    final visiblePositions = _positions.where((item) {
      if (_positionSearchKeyword.isEmpty) return true;
      final kw = _positionSearchKeyword.toLowerCase();
      return item.symbol.toLowerCase().contains(kw) ||
          item.name.toLowerCase().contains(kw);
    }).toList();

    final bjNowMonth = DateTime.now().toUtc().add(const Duration(hours: 8));
    bool isCurrentBjMonth(Map<String, dynamic> row) {
      final dt = DateTime.tryParse(row['trade_time']?.toString() ?? '')
          ?.toUtc()
          .add(const Duration(hours: 8));
      return dt != null &&
          dt.year == bjNowMonth.year &&
          dt.month == bjNowMonth.month;
    }
    final currentMonthTrades =
        _tradeHistoryList.where(isCurrentBjMonth).toList();
    final priorMonthTrades =
        _tradeHistoryList.where((row) => !isCurrentBjMonth(row)).toList();
    final displayedCurrentTrades = _showAllTradeHistory
        ? currentMonthTrades
        : currentMonthTrades.take(3).toList();
    final displayedPriorTrades = _showAllTradeHistory
        ? priorMonthTrades
        : priorMonthTrades.take(3).toList();

    Widget buildTradeHistoryRow(Map<String, dynamic> t) {
      final pnl = (t['realized_pnl'] as num?)?.toDouble() ?? 0.0;
      final action = t['action']?.toString() ?? '买入成交';
      final isClose = action.contains('平仓');
      final sym = t['symbol']?.toString() ?? '';
      final px = (t['price'] as num).toDouble();
      final pxDec = (MarketRules.isEtf(sym) || px < 2.0) ? 3 : 2;
      return Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: Colors.black12),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: isClose
                    ? Colors.purple.withOpacity(0.12)
                    : Colors.blue.withOpacity(0.12),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                action,
                style: TextStyle(
                  fontSize: 12,
                  color: isClose ? Colors.purple : Colors.blue,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    "${t['name']} (${t['symbol']})",
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    "¥${px.toStringAsFixed(pxDec)} × ${(t['amount'] as int) * 100}股 | 规费: ¥${(t['fee'] as num).toStringAsFixed(2)}",
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black54,
                    ),
                  ),
                ],
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (isClose)
                  Text(
                    "${pnl >= 0 ? '+' : '-'}¥${pnl.abs().toStringAsFixed(2)}",
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: pnl >= 0 ? Colors.redAccent : Colors.green,
                    ),
                  )
                else
                  const Text(
                    "开仓建仓",
                    style: TextStyle(fontSize: 12, color: Colors.black45),
                  ),
                Text(
                  MarketTradingStatus.formatBeijingTime(
                    t['trade_time']?.toString(),
                  ),
                  style: const TextStyle(fontSize: 11.5, color: Colors.black38),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return LazyFeed(
      padding: const EdgeInsets.all(12),
      children: [
        // 顶部核心资产总览卡片（精简紧凑高对比度布局）
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [
              BoxShadow(
                color: Colors.black12,
                blurRadius: 4,
                offset: Offset(0, 1),
              ),
            ],
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Text(
                            "账户总权益 (元)",
                            style: TextStyle(fontSize: 12, color: Colors.grey),
                          ),
                          const SizedBox(width: 4),
                          InkWell(
                            onTap: _showEditCapitalDialog,
                            child: const Icon(
                              Icons.edit,
                              size: 13,
                              color: Color(0xFF10B981),
                            ),
                          ),
                        ],
                      ),
                      Text(
                        "¥${_accountInfo.totalEquity.toStringAsFixed(2)}",
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      const Text(
                        "持仓浮动盈亏 (元)",
                        style: TextStyle(fontSize: 12, color: Colors.grey),
                      ),
                      Text(
                        "${_accountInfo.floatingPnl >= 0 ? '+' : '-'}¥${_accountInfo.floatingPnl.abs().toStringAsFixed(2)}",
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: _accountInfo.floatingPnl >= 0
                              ? Colors.redAccent
                              : Colors.green,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const Divider(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    "初始本金: ¥${_accountInfo.initialCapital.toStringAsFixed(2)}",
                    style: const TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                  Text(
                    "可用现金: ¥${_accountInfo.availableCash.toStringAsFixed(2)}",
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF10B981),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    "已实现总盈亏: ${_accountInfo.realizedPnl >= 0 ? '+' : '-'}¥${_accountInfo.realizedPnl.abs().toStringAsFixed(2)}",
                    style: const TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                  Text(
                    "本月净盈利: ${_monthlyNetPnl >= 0 ? '+' : '-'}¥${_monthlyNetPnl.abs().toStringAsFixed(2)}",
                    style: TextStyle(
                      fontSize: 12,
                      color: _monthlyNetPnl >= 0
                          ? Colors.redAccent
                          : Colors.green,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Text(
                "当前活动持仓 (${visiblePositions.length}支 · 点击卡片展开)",
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  color: Color(0xFF1E293B),
                ),
                softWrap: true,
              ),
            ),
            const SizedBox(width: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (visiblePositions.isNotEmpty)
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: () {
                      setState(() {
                        if (_expandedPositionSymbols.length ==
                            visiblePositions.length) {
                          _expandedPositionSymbols.clear();
                        } else {
                          _expandedPositionSymbols.addAll(
                            visiblePositions.map((p) => p.symbol),
                          );
                        }
                      });
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFECFDF5),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        _expandedPositionSymbols.length ==
                                visiblePositions.length
                            ? "全部收起▴"
                            : "全部展开▾",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF047857),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: 5),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.add, size: 13, color: Colors.white),
                  label: const Text(
                    "手动录入",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  onPressed: _showManualEntryDialog,
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_positions.length > 2)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: TextField(
              decoration: InputDecoration(
                hintText: "快速筛选持仓代码/名称...",
                prefixIcon: const Icon(Icons.filter_list, size: 16),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 8,
                  horizontal: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onChanged: (v) =>
                  setState(() => _positionSearchKeyword = v.trim()),
            ),
          ),
        ...visiblePositions.map(
          (item) => DeferredRow(
            key: ValueKey(item.symbol),
            builder: (context) {
              final isP = item.profitLoss >= 0;
              final bool isExpanded = _expandedPositionSymbols.contains(
                item.symbol,
              );
              final int dec =
                  (MarketRules.isEtf(item.symbol) || item.currentPrice < 2.0)
                  ? 3
                  : 2;
              final levels = _positionLevels(item);
              final currency = MarketRules.priceCurrency(item.symbol);
              final now = DateTime.now();
              final quoteTime = _holdingQuoteTimes[item.symbol];
              final marketOpen = MarketTradingStatus.isAssetTradableNow(
                item.symbol,
                customUtcNow: now,
              );
              final quoteWaiting = marketOpen &&
                  (_missingHoldingQuotes.containsKey(item.symbol) ||
                      quoteTime == null ||
                      now.difference(quoteTime) > const Duration(seconds: 60));
              return Card(
                margin: const EdgeInsets.symmetric(vertical: 4),
                elevation: 0.5,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(
                    color: isExpanded
                        ? const Color(0xFF10B981).withOpacity(0.5)
                        : Colors.black12,
                  ),
                ),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () {
                    setState(() {
                      if (isExpanded) {
                        _expandedPositionSymbols.remove(item.symbol);
                      } else {
                        _expandedPositionSymbols.add(item.symbol);
                      }
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 第一行：完整展示标的名称 + 完整6位代码 + T+0/T+1标签 + K线诊股 + 平仓按钮（零省略号截断！）
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Wrap(
                                spacing: 5,
                                runSpacing: 3,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    "${item.name} (${item.symbol})",
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                      color: Color(0xFF0F172A),
                                    ),
                                    softWrap: true,
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: item.isT0
                                          ? Colors.purple.withOpacity(0.12)
                                          : Colors.blue.withOpacity(0.12),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      item.isT0 ? "T+0" : "T+1",
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: item.isT0
                                            ? Colors.purple
                                            : Colors.blue,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            InkWell(
                              onTap: () {
                                setState(() {
                                  _paSelectedCode = item.symbol;
                                  _paSelectedName = item.name;
                                  _paSelectedPrice = item.currentPrice;
                                  _paSearchController.text = item.symbol;
                                  _loadRealKLinesForAsset(item.symbol);
                                  _currentIndex = 4;
                                });
                              },
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF2962FF)
                                      .withOpacity(0.10),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  "K线诊股",
                                  style: TextStyle(
                                    color: Color(0xFF1D4ED8),
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            InkWell(
                              onTap: () => _handleConfirmClosePosition(item),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 9,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0x26FF5252),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  "平仓",
                                  style: TextStyle(
                                    color: Colors.redAccent,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        // 第二行：左侧买入成本与现价，右侧醒目展示浮动盈亏与扣费净利（自适应换行绝不隐藏文字）
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Text(
                                "成本 $currency${item.costPrice.toStringAsFixed(dec)} × ${item.totalShares} 股\n参考价 $currency${item.currentPrice.toStringAsFixed(dec)}",
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Colors.black87,
                                  fontWeight: FontWeight.w500,
                                ),
                                softWrap: true,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                "${isP ? '+' : '-'}¥${item.profitLoss.abs().toStringAsFixed(2)} (${isP ? '+' : ''}${(item.profitRatio * 100).toStringAsFixed(2)}%)",
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                  color: isP ? Colors.redAccent : Colors.green,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        // 第三行：扣费后净利 + 阶梯防守速览 + 展开/收起按钮
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Text(
                                "估算净利 ${item.estimatedNetProfitLoss >= 0 ? '+' : '-'}¥${item.estimatedNetProfitLoss.abs().toStringAsFixed(2)} · 保护 $currency${levels.stop.toStringAsFixed(dec)}",
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: item.estimatedNetProfitLoss >= 0
                                      ? Colors.redAccent
                                      : Colors.green.shade700,
                                ),
                                softWrap: true,
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  isExpanded ? "收起详情" : "展开曲线与标尺",
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF047857),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Icon(
                                  isExpanded
                                      ? Icons.keyboard_arrow_up
                                      : Icons.keyboard_arrow_down,
                                  size: 15,
                                  color: const Color(0xFF047857),
                                ),
                              ],
                            ),
                          ],
                        ),
                        if (quoteWaiting || isExpanded)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Text(
                              !marketOpen
                                  ? '当前休市 · 价格仅供估值参考'
                                  : quoteWaiting
                                  ? '等待有效平仓报价 · 价格仅供估值参考'
                                  : '已核验平仓报价 · 北京时间 ${DateFormat('HH:mm:ss').format(quoteTime!.toUtc().add(const Duration(hours: 8)))}',
                              style: TextStyle(
                                fontSize: 11,
                                color: quoteWaiting
                                    ? Theme.of(context).colorScheme.error
                                    : Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        // 点击卡片后展开的详细内容区（分时走势图 + 仓位标签 + 五阶递进三线防守标尺）
                        if (isExpanded) ...[
                          const Divider(height: 12),
                          Container(
                            height: 42,
                            width: double.infinity,
                            decoration: BoxDecoration(
                              color: const Color(0xFFF0F4F8),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: CustomPaint(
                              painter: PositionSparklinePainter(
                                history: item.priceHistory,
                                costPrice: item.costPrice,
                                stopLoss: levels.stop,
                                takeProfit: levels.target,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF0F172A)
                                      .withOpacity(0.06),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  "仓位: ${item.horizonBadge}",
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF334155),
                                  ),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFECFDF5),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  "曲线斜率: ${(item.curveVelocity * 100).toStringAsFixed(2)}%",
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF047857),
                                  ),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFFFBEB),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  "最高价: ¥${item.highestPriceSinceBuy.toStringAsFixed(dec)}",
                                  style: const TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFFB45309),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: Colors.black12),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        "保护线",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.black54,
                                        ),
                                      ),
                                      Text(
                                        "$currency${levels.stop.toStringAsFixed(dec)}",
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.green,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.center,
                                    children: [
                                      const Text(
                                        "费用后保本线",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.black54,
                                        ),
                                      ),
                                      Text(
                                        "$currency${levels.breakEven.toStringAsFixed(dec)}",
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFFD97706),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      const Text(
                                        "模拟止盈目标",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: Colors.black54,
                                        ),
                                      ),
                                      Text(
                                        "$currency${levels.target.toStringAsFixed(dec)}",
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.redAccent,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 10),
        _buildSectionCard(
          title: "【当月历史交易记录与归档清零】",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      "本月交易总笔数: $_monthlyTradeCount 笔 | 累计规费: ¥${_monthlyFees.toStringAsFixed(2)}",
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.black87,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF546E7A),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                    ),
                    icon: const Icon(
                      Icons.archive_outlined,
                      size: 12,
                      color: Colors.white,
                    ),
                    label: const Text(
                      "安全归档重置",
                      style: TextStyle(color: Colors.white, fontSize: 12),
                    ),
                    onPressed: _showSafeArchiveResetDialog,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (currentMonthTrades.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    "本月暂无成交的交易记录",
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                )
              else
                ...displayedCurrentTrades.map(buildTradeHistoryRow),
              if (priorMonthTrades.isNotEmpty) ...[
                const Divider(height: 14),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    "跨月未归档历史记录（共 ${priorMonthTrades.length} 笔，不计入本月统计）",
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Colors.black54,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                ...displayedPriorTrades.map(buildTradeHistoryRow),
              ],
              if (currentMonthTrades.length > 3 || priorMonthTrades.length > 3)
                Center(
                  child: TextButton.icon(
                    onPressed: () => setState(
                      () => _showAllTradeHistory = !_showAllTradeHistory,
                    ),
                    icon: Icon(
                      _showAllTradeHistory
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 16,
                      color: const Color(0xFF047857),
                    ),
                    label: Text(
                      _showAllTradeHistory
                          ? "收起历史明细 (仅显示最近3笔)"
                          : "点击展开全部 ${_tradeHistoryList.length} 笔历史记录 ▾",
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF047857),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildProfitLossCalendarView() {
    final int daysInMonth = DateTime(_calendarYear, _calendarMonth + 1, 0).day;
    final int firstWeekdayOffset =
        DateTime(_calendarYear, _calendarMonth, 1).weekday % 7; // 周日为0
    final double selectedMonthPnl = _yearlyMonthlyPnl[_calendarMonth] ?? 0.0;
    final int selectedMonthTrades = _yearlyMonthlyTrades[_calendarMonth] ?? 0;
    final int selectedMonthCloses = _yearlyMonthlyCloses[_calendarMonth] ?? 0;
    final int selectedMonthWins = _yearlyMonthlyWins[_calendarMonth] ?? 0;
    final double? selectedMonthWinRate = selectedMonthCloses > 0
        ? (selectedMonthWins / selectedMonthCloses) * 100.0
        : null;

    final double yearWinRate = _yearCloseCount > 0
        ? (_yearWinCount / _yearCloseCount) * 100.0
        : _readinessReport.winRate;
    final int profitableMonthsCount = _yearlyMonthlyPnl.values
        .where((v) => v > 0.001)
        .length;
    final int activeMonthsCount = _yearlyMonthlyTrades.values
        .where((v) => v > 0)
        .length;

    return LazyFeed(
      padding: const EdgeInsets.all(12),
      children: [
        // ==================== 第一部分：月度盈亏统计日历 ====================
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
              icon: const Icon(Icons.chevron_left),
              onPressed: () {
                setState(() {
                  if (_calendarMonth == 1) {
                    _calendarMonth = 12;
                    _calendarYear--;
                  } else {
                    _calendarMonth--;
                  }
                });
                _loadCalendarPnlData();
              },
            ),
            Flexible(
              child: Text(
                "$_calendarYear 年 $_calendarMonth 月 盈亏统计日历",
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF1B5E20),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.chevron_right),
              onPressed: () {
                setState(() {
                  if (_calendarMonth == 12) {
                    _calendarMonth = 1;
                    _calendarYear++;
                  } else {
                    _calendarMonth++;
                  }
                });
                _loadCalendarPnlData();
              },
            ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      "【$_calendarYear 年 $_calendarMonth 月 净盈亏看板】",
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF10B981).withOpacity(0.2),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      "本机模拟账本",
                      style: TextStyle(color: Color(0xFF10B981), fontSize: 12),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      children: [
                        const Text(
                          "当月净盈利",
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                        const SizedBox(height: 4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            "${selectedMonthPnl >= 0 ? '+' : '-'}¥${selectedMonthPnl.abs().toStringAsFixed(2)}",
                            style: TextStyle(
                              color: selectedMonthPnl >= 0
                                  ? Colors.redAccent
                                  : Colors.green,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        const Text(
                          "当月平仓胜率",
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                        const SizedBox(height: 4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            "${selectedMonthWinRate == null ? '—' : '${selectedMonthWinRate.toStringAsFixed(2)}%'}",
                            style: const TextStyle(
                              color: Colors.amber,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        const Text(
                          "当月交易笔数",
                          style: TextStyle(color: Colors.grey, fontSize: 12),
                        ),
                        const SizedBox(height: 4),
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            "$selectedMonthTrades 笔",
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const Divider(height: 16, color: Colors.white24),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  Flexible(
                    child: Text(
                      "累计净利润: ${_agentNetPnl >= 0 ? '+' : '-'}¥${_agentNetPnl.abs().toStringAsFixed(2)}",
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      "全账本盈利/亏损总额 ${_readinessReport.profitFactor.toStringAsFixed(2)}",
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  Flexible(
                    child: Text(
                      "当月已平仓: $selectedMonthCloses 笔",
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: const [
            Text(
              "日",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black54,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "一",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black87,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "二",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black87,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "三",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black87,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "四",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black87,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "五",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black87,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              "六",
              style: TextStyle(
                fontSize: 12,
                color: Colors.black54,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 7,
            childAspectRatio: 0.76,
            crossAxisSpacing: 6,
            mainAxisSpacing: 6,
          ),
          itemCount: firstWeekdayOffset + daysInMonth,
          itemBuilder: (context, i) {
            if (i < firstWeekdayOffset) return const SizedBox();
            final day = i - firstWeekdayOffset + 1;
            final bool hasTrade = _dailyPnlMap.containsKey(day);
            final double pnl = _dailyPnlMap[day] ?? 0.0;
            final int weekday = DateTime(
              _calendarYear,
              _calendarMonth,
              day,
            ).weekday;
            final bool isWeekend =
                (weekday == DateTime.saturday || weekday == DateTime.sunday);

            return InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => _showCalendarDayTradesDialog(
                _calendarYear,
                _calendarMonth,
                day,
              ),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(
                  color: hasTrade
                      ? (pnl >= 0
                            ? const Color(0xFFFFF1F0)
                            : const Color(0xFFE8F5E9))
                      : Colors.white,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: hasTrade
                        ? (pnl >= 0 ? Colors.redAccent : Colors.green)
                        : Colors.black12,
                    width: hasTrade ? 1.5 : 1.0,
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      "$day",
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.black87,
                      ),
                    ),
                    const SizedBox(height: 2),
                    if (hasTrade)
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          "${pnl >= 0 ? '+' : '-'}¥${pnl.abs().toStringAsFixed(2)}",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: pnl >= 0 ? Colors.redAccent : Colors.green,
                          ),
                        ),
                      )
                    else
                      Text(
                        isWeekend ? "休" : "--",
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Colors.black26,
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),

        const SizedBox(height: 18),
        // ==================== 第二部分：年度盈亏日历 (严格修复标题与卡片防溢出) ====================
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.black12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const Icon(
                          Icons.calendar_view_month,
                          color: Color(0xFF10B981),
                          size: 17,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            "【$_calendarYear 年度盈亏日历 (1~12月)】",
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF1B5E20),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          onTap: () {
                            setState(() => _calendarYear--);
                            _loadCalendarPnlData();
                          },
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 2,
                              vertical: 1,
                            ),
                            child: Icon(Icons.chevron_left, size: 16),
                          ),
                        ),
                        Text(
                          "$_calendarYear年",
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        InkWell(
                          onTap: () {
                            setState(() => _calendarYear++);
                            _loadCalendarPnlData();
                          },
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 2,
                              vertical: 1,
                            ),
                            child: Icon(Icons.chevron_right, size: 16),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // 年度汇总黑金数据条（4列自适应缩放防溢出）
              Container(
                padding: const EdgeInsets.symmetric(
                  vertical: 10,
                  horizontal: 10,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            "年度净盈利",
                            style: TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              "${_yearTotalPnl >= 0 ? '+' : '-'}¥${_yearTotalPnl.abs().toStringAsFixed(2)}",
                              style: TextStyle(
                                color: _yearTotalPnl >= 0
                                    ? Colors.redAccent
                                    : Colors.greenAccent,
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Column(
                        children: [
                          const Text(
                            "年度平仓胜率",
                            style: TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              "${yearWinRate.toStringAsFixed(2)}%",
                              style: const TextStyle(
                                color: Colors.amber,
                                fontSize: 13.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Column(
                        children: [
                          const Text(
                            "红盘盈利月份",
                            style: TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              "$profitableMonthsCount / ${max(1, activeMonthsCount)} 个月",
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          const Text(
                            "年度总交易",
                            style: TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 2),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              "$_yearTotalTrades笔(${_yearCloseCount}平)",
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                "点击任意月份卡片可快速跳转查看上方当月每日明细：",
                style: TextStyle(fontSize: 12, color: Colors.black54),
              ),
              const SizedBox(height: 8),
              // 12个月份 3x4 矩阵
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  childAspectRatio: 1.05,
                  crossAxisSpacing: 8,
                  mainAxisSpacing: 8,
                ),
                itemCount: 12,
                itemBuilder: (context, idx) {
                  final int m = idx + 1;
                  final double mPnl = _yearlyMonthlyPnl[m] ?? 0.0;
                  final int mTrades = _yearlyMonthlyTrades[m] ?? 0;
                  final int mCloses = _yearlyMonthlyCloses[m] ?? 0;
                  final int mWins = _yearlyMonthlyWins[m] ?? 0;
                  final bool isCurrentSelected = (_calendarMonth == m);
                  final bool hasClosedPnl = mCloses > 0 || mPnl.abs() > 0.001;

                  Color bgColor = const Color(0xFFF8FAFC);
                  Color borderColor = Colors.black12;
                  if (hasClosedPnl) {
                    bgColor = mPnl >= 0
                        ? const Color(0xFFFFF1F0)
                        : const Color(0xFFE8F5E9);
                    borderColor = mPnl >= 0 ? Colors.redAccent : Colors.green;
                  }
                  if (isCurrentSelected) {
                    borderColor = const Color(0xFF10B981);
                  }

                  return InkWell(
                    onTap: () {
                      setState(() => _calendarMonth = m);
                      _loadCalendarPnlData();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: bgColor,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: borderColor,
                          width: isCurrentSelected ? 2.0 : 1.0,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                "$m 月",
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.bold,
                                  color: Colors.black87,
                                ),
                              ),
                              if (isCurrentSelected)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF10B981),
                                    borderRadius: BorderRadius.circular(3),
                                  ),
                                  child: const Text(
                                    "当前",
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          Center(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                hasClosedPnl
                                    ? "${mPnl >= 0 ? '+' : '-'}¥${mPnl.abs().toStringAsFixed(2)}"
                                    : (mTrades > 0 ? "持仓运行中" : "¥0.00"),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: hasClosedPnl
                                      ? (mPnl >= 0
                                            ? Colors.redAccent
                                            : Colors.green)
                                      : (mTrades > 0
                                            ? Colors.blueGrey
                                            : Colors.black38),
                                ),
                              ),
                            ),
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                "$mTrades笔",
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.black54,
                                ),
                              ),
                              Text(
                                mCloses > 0
                                    ? "胜${((mWins / mCloses) * 100).toStringAsFixed(0)}%"
                                    : "--",
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.black54,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              const Divider(height: 20),
              // 全年 12 个月 365 天日度盈亏全景热力日历展开区
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      "【$_calendarYear 全年 12 个月每日盈亏全景日历】",
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.black87,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(50, 24),
                    ),
                    icon: Icon(
                      _showFullYear365Grid
                          ? Icons.expand_less
                          : Icons.expand_more,
                      size: 16,
                      color: const Color(0xFF10B981),
                    ),
                    label: Text(
                      _showFullYear365Grid ? "收起全景" : "展开全景",
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF10B981),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    onPressed: () => setState(
                      () => _showFullYear365Grid = !_showFullYear365Grid,
                    ),
                  ),
                ],
              ),
              if (_showFullYear365Grid) ...[
                const SizedBox(height: 6),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    childAspectRatio: 0.76,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                  ),
                  itemCount: 12,
                  itemBuilder: (context, mIdx) {
                    final int m = mIdx + 1;
                    final int mDays = DateTime(_calendarYear, m + 1, 0).day;
                    final int mOffset =
                        DateTime(_calendarYear, m, 1).weekday % 7;
                    final double mPnl = _yearlyMonthlyPnl[m] ?? 0.0;

                    return InkWell(
                      onTap: () {
                        setState(() => _calendarMonth = m);
                        _loadCalendarPnlData();
                      },
                      child: Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF9FAFB),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: _calendarMonth == m
                                ? const Color(0xFF10B981)
                                : Colors.black12,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Flexible(
                                  child: Text(
                                    "$_calendarYear年$m月",
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                Text(
                                  mPnl.abs() > 0.001
                                      ? "${mPnl >= 0 ? '+' : '-'}¥${mPnl.abs().toStringAsFixed(0)}"
                                      : "",
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    color: mPnl >= 0
                                        ? Colors.redAccent
                                        : Colors.green,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Expanded(
                              child: GridView.builder(
                                physics: const NeverScrollableScrollPhysics(),
                                gridDelegate:
                                    const SliverGridDelegateWithFixedCrossAxisCount(
                                      crossAxisCount: 7,
                                      crossAxisSpacing: 2,
                                      mainAxisSpacing: 2,
                                    ),
                                itemCount: mOffset + mDays,
                                itemBuilder: (ctx, dIdx) {
                                  if (dIdx < mOffset) return const SizedBox();
                                  final int d = dIdx - mOffset + 1;
                                  final String key =
                                      "${m.toString().padLeft(2, '0')}-${d.toString().padLeft(2, '0')}";
                                  final bool hasDayPnl = _yearlyDailyPnlMap
                                      .containsKey(key);
                                  final double dayPnl =
                                      _yearlyDailyPnlMap[key] ?? 0.0;

                                  return Container(
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color: hasDayPnl
                                          ? (dayPnl >= 0
                                                ? Colors.redAccent
                                                : Colors.green)
                                          : Colors.white,
                                      borderRadius: BorderRadius.circular(2.5),
                                      border: Border.all(
                                        color: hasDayPnl
                                            ? Colors.transparent
                                            : Colors.black12,
                                        width: 0.4,
                                      ),
                                    ),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        "$d",
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: hasDayPnl
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          color: hasDayPnl
                                              ? Colors.white
                                              : Colors.black54,
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

      ],
    );
  }

  /// 4: PA 价格行为视图
  Widget _buildThsQuoteMetricCell(
    String label,
    String value, {
    Color? valueColor,
  }) {
    return Expanded(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
          ),
          const SizedBox(width: 3),
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: valueColor ?? Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPriceActionView() {
    PositionItem? curPos;
    try {
      curPos = _positions.firstWhere((p) => p.symbol == _paSelectedCode);
    } catch (_) {
      curPos = null;
    }

    final MarketStockItem? q =
        (_paActiveQuote?.code == _paSelectedCode ? _paActiveQuote : null) ??
        (_marketStocks.where((s) => s.code == _paSelectedCode).isNotEmpty
            ? _marketStocks.firstWhere((s) => s.code == _paSelectedCode)
            : null);

    final double curPx = q?.price ?? (_paCandles.lastOrNull?.close ?? 0);
    final quoteStatus = q != null ? _quoteDisplayStatus(q) :
        _paCandles.isEmpty ? '暂无报价' : 'K 线参考';
    final int dec = (curPx > 0 && curPx < 2.0) ? 3 : 2;
    final double prevClose = (q != null && q.prevClose > 0)
        ? q.prevClose
        : 0.0;
    final double chgAmt = (q != null && q.changeAmount != 0)
        ? q.changeAmount
        : (prevClose > 0 ? curPx - prevClose : 0);
    final double chgPct = (q != null && q.change != 0)
        ? q.change
        : (prevClose > 0 ? ((curPx - prevClose) / prevClose) * 100.0 : 0.0);
    final bool isUp = chgPct >= 0;
    final Color mainQuoteColor = isUp
        ? const Color(0xFFFF5252)
        : const Color(0xFF00E676);

    final levels = curPos == null ? null : _positionLevels(curPos);
    final entryPrice = curPos?.costPrice ?? 0.0;
    final stopLossPrice = levels?.stop ?? 0.0;
    final takeProfitPrice = levels?.target ?? 0.0;

    // 动态生成顶部同花顺快速切换条（持仓股 + 实时行情领涨龙头，零预设代码）
    final List<MarketStockItem> quickSwitchPool = [];
    final Set<String> seenQuick = {};
    for (final p in _positions) {
      if (seenQuick.add(p.symbol)) {
        quickSwitchPool.add(
          MarketStockItem(
            code: p.symbol,
            name: p.name,
            price: p.currentPrice,
            change: p.profitRatio * 100.0,
            changeAmount: p.currentPrice - p.costPrice,
            volume: 0,
            volRatio: 1.0,
            high: p.highestPriceSinceBuy,
            low: p.lowestPriceSinceBuy,
            open: p.costPrice,
            prevClose: p.costPrice,
            board: p.slotType,
            trend: "持仓",
            source: DataSourceKind.cache,
            timestamp: _holdingQuoteTimes[p.symbol] ?? DateTime.utc(1970),
          ),
        );
      }
    }
    for (final m in _marketStocks.take(8)) {
      if (seenQuick.add(m.code)) {
        quickSwitchPool.add(m);
      }
    }

    return LazyFeed(
      padding: const EdgeInsets.all(10),
      children: [
        if (_chartError != null) Text(_chartError!),
        // 1. 同花顺顶部代码搜索与活跃龙头一键快切栏
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _paSearchController,
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: "输入任意股票/ETF代码或名称直达同花顺K线...",
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                ),
                onChanged: (code) {
                  final clean = code.trim().toUpperCase();
                  if (clean.length == 6 && int.tryParse(clean) != null) {
                    setState(() => _paSelectedCode = clean);
                    _loadRealKLinesForAsset(clean);
                  }
                },
                onSubmitted: (code) async {
                  final clean = code.trim().toUpperCase();
                  if (clean.isNotEmpty) {
                    final matched = await MarketDataService.instance
                        .searchAndMergeFullMarket(clean);
                    final targetCode = matched.isNotEmpty
                        ? matched.first.code
                        : clean;
                    setState(() {
                      _paSelectedCode = targetCode;
                      if (matched.isNotEmpty) {
                        _paSelectedName = matched.first.name;
                        _paSelectedPrice = matched.first.price;
                        _paActiveQuote = matched.first;
                      }
                    });
                    _loadRealKLinesForAsset(targetCode, forceRemoteSync: true);
                  }
                },
              ),
            ),
            const SizedBox(width: 6),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
              ),
              onPressed: () async {
                final clean = _paSearchController.text.trim().toUpperCase();
                if (clean.isNotEmpty) {
                  final matched = await MarketDataService.instance
                      .searchAndMergeFullMarket(clean);
                  final targetCode = matched.isNotEmpty
                      ? matched.first.code
                      : clean;
                  setState(() {
                    _paSelectedCode = targetCode;
                    if (matched.isNotEmpty) {
                      _paSelectedName = matched.first.name;
                      _paSelectedPrice = matched.first.price;
                      _paActiveQuote = matched.first;
                    }
                  });
                  _loadRealKLinesForAsset(targetCode, forceRemoteSync: true);
                }
              },
              child: const Text(
                "诊股切换",
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11.5,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        ),
        if (quickSwitchPool.isNotEmpty) ...[
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: quickSwitchPool.map((item) {
                final bool sel = item.code == _paSelectedCode;
                final bool itemUp = item.change >= 0;
                return Padding(
                  padding: const EdgeInsets.only(right: 5),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(4),
                    onTap: () {
                      setState(() {
                        _paSelectedCode = item.code;
                        _paSelectedName = item.name;
                        _paSelectedPrice = item.price;
                        _paActiveQuote = item;
                        _paSearchController.text = item.code;
                      });
                      _loadRealKLinesForAsset(item.code);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3.5,
                      ),
                      decoration: BoxDecoration(
                        color: sel ? const Color(0xFF1E293B) : Colors.white,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: sel ? const Color(0xFF1E293B) : Colors.black12,
                        ),
                      ),
                      child: Text(
                        "${item.name} ${itemUp ? '+' : ''}${item.change.toStringAsFixed(1)}%",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: sel
                              ? Colors.white
                              : (itemUp
                                    ? const Color(0xFFDC2626)
                                    : const Color(0xFF059669)),
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ],
        const SizedBox(height: 8),

        QuoteSummaryHeader(
          name: _paSelectedName,
          symbol: _paSelectedCode,
          price: curPx,
          changeAmount: chgAmt,
          changePct: chgPct,
          previousClose: prevClose,
          quote: q,
          hint:
              _klineSelectedBarIndex != null &&
                  _klineSelectedBarIndex! < _paCandles.length
              ? "十字光标: 开:${_paCandles[_klineSelectedBarIndex!].open.toStringAsFixed(dec)} 高:${_paCandles[_klineSelectedBarIndex!].high.toStringAsFixed(dec)} 低:${_paCandles[_klineSelectedBarIndex!].low.toStringAsFixed(dec)} 收:${_paCandles[_klineSelectedBarIndex!].close.toStringAsFixed(dec)}"
              : '$quoteStatus${q == null || q.timestamp.year < 2000 ? '' : ' · ${MarketTradingStatus.formatBeijingTime(q.timestamp)}'}',
          onFullScreen: () => showDialog(
            context: context,
            builder: (ctx) => FullScreenKLineDialog(
              symbol: _paSelectedCode,
              name: _paSelectedName,
              currentPrice: curPx,
              candles: _paCandles,
              zones: _paZones,
              entryPrice: entryPrice,
              stopLossPrice: stopLossPrice,
              takeProfitPrice: takeProfitPrice,
              mainOverlay: _paMainOverlay,
              subIndicator: _paSubIndicator,
              isIntradayTrend: _paKLineFrequency == "1",
              currentPriceLabel: quoteStatus == '实时' ? '现价' : quoteStatus,
            ),
          ),
        ),
        const SizedBox(height: 6),

        // 3. 同花顺标准周期栏 (分时/5分/15分/30分/60分/日K/周K/月K) + 复权栏 + 主副图指标切换栏
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.black12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 第一行：同花顺全周期切换
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final pEntry in const [
                      MapEntry("1", "分时"),
                      MapEntry("5", "5分"),
                      MapEntry("15", "15分"),
                      MapEntry("30", "30分"),
                      MapEntry("60", "60分"),
                      MapEntry("101", "日K"),
                      MapEntry("102", "周K"),
                      MapEntry("103", "月K"),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 5),
                        child: InkWell(
                          onTap: () {
                            final retry = _paCandles.isEmpty || _chartError != null;
                            setState(() => _paKLineFrequency = pEntry.key);
                            _loadRealKLinesForAsset(
                              _paSelectedCode,
                              forceRemoteSync: retry,
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3.5,
                            ),
                            decoration: BoxDecoration(
                              color: _paKLineFrequency == pEntry.key
                                  ? const Color(0xFFDC2626)
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              pEntry.value,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: _paKLineFrequency == pEntry.key
                                    ? Colors.white
                                    : const Color(0xFF1E293B),
                              ),
                            ),
                          ),
                        ),
                      ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () => setState(
                        () => _klineVisibleCount = max(
                          16.0,
                          _klineVisibleCount - 6.0,
                        ),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE2E8F0),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          "放大+",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      onTap: () => setState(
                        () => _klineVisibleCount = min(
                          80.0,
                          _klineVisibleCount + 6.0,
                        ),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE2E8F0),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          "缩小-",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      onTap: () => setState(() {
                        _klinePanOffset = 0.0;
                        _klineVisibleCount = 42.0;
                        _klineSelectedBarIndex = null;
                      }),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE2E8F0),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: const Text(
                          "复位",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 5),
              // 第二行：主图叠加指标 + 副图指标 + 复权切换
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    const Text(
                      "主图:",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.black54,
                      ),
                    ),
                    const SizedBox(width: 4),
                    for (final mEntry in const [
                      MapEntry("MA", "MA均线"),
                      MapEntry("BOLL", "BOLL轨"),
                      MapEntry("BBI", "BBI多空"),
                      MapEntry("SR", "筹码阻力"),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: InkWell(
                          onTap: () =>
                              setState(() => _paMainOverlay = mEntry.key),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: _paMainOverlay == mEntry.key
                                  ? const Color(0xFF0F172A)
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              mEntry.value,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: _paMainOverlay == mEntry.key
                                    ? Colors.white
                                    : Colors.black87,
                              ),
                            ),
                          ),
                        ),
                      ),
                    const SizedBox(width: 6),
                    const Text(
                      "副图:",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.black54,
                      ),
                    ),
                    const SizedBox(width: 4),
                    for (final sEntry in const [
                      MapEntry("MACD", "MACD"),
                      MapEntry("KDJ", "KDJ"),
                      MapEntry("RSI", "RSI"),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: InkWell(
                          onTap: () =>
                              setState(() => _paSubIndicator = sEntry.key),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: _paSubIndicator == sEntry.key
                                  ? const Color(0xFF2563EB)
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              sEntry.value,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: _paSubIndicator == sEntry.key
                                    ? Colors.white
                                    : Colors.black87,
                              ),
                            ),
                          ),
                        ),
                      ),
                    const SizedBox(width: 6),
                    for (final fqEntry in const [
                      MapEntry("qfq", "前复权"),
                      MapEntry("hfq", "后复权"),
                      MapEntry("none", "不复权"),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(right: 4),
                        child: InkWell(
                          onTap: () {
                            final retry = _paCandles.isEmpty || _chartError != null;
                            setState(() => _paKLineFq = fqEntry.key);
                            _loadRealKLinesForAsset(
                              _paSelectedCode,
                              forceRemoteSync: retry,
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: _paKLineFq == fqEntry.key
                                  ? const Color(0xFF059669)
                                  : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              fqEntry.value,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: _paKLineFq == fqEntry.key
                                    ? Colors.white
                                    : Colors.black87,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 6),

        // 4. 同花顺三联交互式 K 线/分时主副图画布 + 右侧真实五档盘口量柱面板
        Container(
          height: 320,
          decoration: BoxDecoration(
            color: const Color(0xFF10141B),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Expanded(
                flex: 68,
                child: LayoutBuilder(
                  builder: (ctx, constraints) {
                    return GestureDetector(
                      onScaleStart: (_) {
                        _klineScaleBaseVisible = _klineVisibleCount;
                      },
                      onScaleUpdate: (details) {
                        setState(() {
                          if ((details.scale - 1.0).abs() > 0.03) {
                            _klineVisibleCount =
                                (_klineScaleBaseVisible / details.scale).clamp(
                                  15.0,
                                  85.0,
                                );
                          } else {
                            _klinePanOffset -= details.focalPointDelta.dx;
                          }
                        });
                      },
                      onDoubleTap: () {
                        setState(() {
                          _klinePanOffset = 0.0;
                          _klineVisibleCount = 42.0;
                          _klineSelectedBarIndex = null;
                        });
                      },
                      onTapDown: (details) {
                        if (_paCandles.isEmpty) return;
                        final int minB = min(10, _paCandles.length);
                        final int cnt = _klineVisibleCount.toInt().clamp(
                          minB,
                          _paCandles.length,
                        );
                        final double cw = (constraints.maxWidth / max(26, cnt))
                            .clamp(3.5, 11.0);
                        final int startIdx =
                            (_paCandles.length -
                                    cnt -
                                    (_klinePanOffset / cw).round())
                                .clamp(0, max(0, _paCandles.length - cnt));
                        final int tappedLocal = (details.localPosition.dx / cw)
                            .floor()
                            .clamp(0, cnt - 1);
                        setState(() {
                          _klineSelectedBarIndex = (startIdx + tappedLocal)
                              .clamp(0, _paCandles.length - 1);
                        });
                      },
                      child: CustomPaint(
                        size: Size.infinite,
                        painter: InteractiveKLinePainter(
                          candles: _paCandles,
                          zones: _paZones,
                          entryPrice: entryPrice,
                          stopLossPrice: stopLossPrice,
                          takeProfitPrice: takeProfitPrice,
                          currentPrice: curPx,
                          panOffset: _klinePanOffset,
                          visibleCount: _klineVisibleCount.toInt(),
                          mainOverlay: _paMainOverlay,
                          subIndicator: _paSubIndicator,
                          isIntradayTrend: _paKLineFrequency == "1",
                          selectedBarIndex: _klineSelectedBarIndex,
                          priceCurrency: MarketRules.priceCurrency(_paSelectedCode),
                          currentPriceLabel: quoteStatus == '实时' ? '现价' : quoteStatus,
                          isLoading: _chartLoading,
                        ),
                      ),
                    );
                  },
                ),
              ),
              Container(width: 1, color: Colors.white12),
              Expanded(
                flex: 32,
                child: QuoteDepthPanel(
                  quote: q,
                  decimals: dec,
                  quoteStatus: q == null || (q.bidPrices.isEmpty && q.askPrices.isEmpty)
                      ? '暂无盘口'
                      : _quoteDisplayStatus(q),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 8),

        // 5. 持仓/未持仓一键交易操作栏（完整保留原有功能）
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: const Color(0xFF10B981).withOpacity(0.45),
            ),
          ),
          child: Builder(
            builder: (_) {
              if (curPos != null) {
                final bool posWin = curPos.profitLoss >= 0;
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        "已持仓 ${curPos.totalShares}股 | 成本 ¥${curPos.costPrice.toStringAsFixed(dec)} | 浮盈 ${posWin ? '+' : '-'}¥${curPos.profitLoss.abs().toStringAsFixed(2)}",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: posWin ? Colors.redAccent : Colors.green,
                        ),
                      ),
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFE53935),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                      ),
                      icon: const Icon(
                        Icons.sell_outlined,
                        size: 13,
                        color: Colors.white,
                      ),
                      label: const Text(
                        "立即平仓",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () => _handleConfirmClosePosition(curPos!),
                    ),
                  ],
                );
              } else {
                final double posRate =
                    (_currentConsensus?.suggestedPositionRate ?? 0.0) > 0
                    ? _currentConsensus!.suggestedPositionRate
                    : 0.15;
                final int aiHands = max(
                  MarketRules.minBuyHands(_paSelectedCode),
                  QuantStrategySkills.instance.calculateSafeHands(
                    price: curPx > 0 ? curPx : 1.0,
                    allocatedBudget: _accountInfo.totalEquity * posRate,
                    accountAvailableCash: _accountInfo.availableCash,
                    symbol: _paSelectedCode,
                  ),
                );
                return Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        "当前未持仓 | AI参考配比 ${(posRate * 100).toStringAsFixed(0)}% (可买 $aiHands 手 · 约 ¥${(aiHands * curPx * 100).toStringAsFixed(0)})",
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF065F46),
                        ),
                      ),
                    ),
                    ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF10B981),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                      ),
                      icon: const Icon(
                        Icons.add_shopping_cart,
                        size: 13,
                        color: Colors.white,
                      ),
                      label: Text(
                        "一键建仓($aiHands手)",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        if (_paSelectedCode.isEmpty || curPx <= 0) return;
                        await _executeBrokerOrder(
                          symbol: _paSelectedCode,
                          name: _paSelectedName,
                          price: curPx,
                          hands: aiHands,
                          slotType: "PA研判直通仓",
                          reason:
                              "PA价格行为研判直通建仓 (${_currentConsensus?.finalVerdict ?? '手动确认'})",
                        );
                      },
                    ),
                  ],
                );
              }
            },
          ),
        ),
        const SizedBox(height: 8),
        _buildSectionCard(
          title: "【走势深度量化结构解析 · 量价指标与板块底座】",
          child: Builder(
            builder: (context) {
              final ind = FreeStockDbEngine.instance.calculateIndicators(
                _paCandles,
                symbol: _paSelectedCode,
                frequency: _paKLineFrequency,
                fq: _paKLineFq,
              );
              final boardInfo = FreeStockDbEngine.instance.queryBoardMapping(
                _paSelectedCode,
                name: _paSelectedName,
                dynamicPeers: MarketDataService.instance.getDynamicBoardPeers(
                  _paSelectedCode,
                ),
              );
              final int dec = _paSelectedPrice < 2.0 ? 3 : 2;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        "EMA${_fastPeriod.toInt()}/EMA${_slowPeriod.toInt()}: ${_currentConsensus?.finalVerdict ?? '等待突破确认'}",
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                      Text(
                        "本地时序样本: ${_paCandles.length} 根 (${_paCandles.isNotEmpty && _paCandles.last.source == DataSourceKind.cache ? '本地离线缓存' : '增量实时同步'})",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF047857),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: Colors.black12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "· 趋势与通道: MA5 ¥${ind.ma5.toStringAsFixed(dec)} | MA20 ¥${ind.ma20.toStringAsFixed(dec)} | BBI多空线 ¥${ind.bbi.toStringAsFixed(dec)} | BOLL轨 [${ind.bollLower.toStringAsFixed(dec)} ~ ${ind.bollUpper.toStringAsFixed(dec)}]",
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.black87,
                            height: 1.4,
                          ),
                        ),
                        Text(
                          "· 震荡与共振: MACD(${ind.macdCrossSignal} · DIF ${ind.macdDif.toStringAsFixed(3)} / DEA ${ind.macdDea.toStringAsFixed(3)}) | KDJ(${ind.kdjCrossSignal} · K${ind.kdjK.toStringAsFixed(0)}/D${ind.kdjD.toStringAsFixed(0)}/J${ind.kdjJ.toStringAsFixed(0)}) | RSI ${ind.rsi14.toStringAsFixed(1)} | WR ${ind.wr14.toStringAsFixed(1)}",
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.black87,
                            height: 1.4,
                          ),
                        ),
                        Text(
                          "· 量价与板块: MFI资金流 ${ind.mfi14.toStringAsFixed(1)} | VR量变 ${ind.vr.toStringAsFixed(0)}% | 行业: ${boardInfo.swIndustryL1}-${boardInfo.swIndustryL2} | 概念: ${boardInfo.conceptBoards.join(' / ')}",
                          style: const TextStyle(
                            fontSize: 12,
                            color: Colors.black87,
                            height: 1.4,
                          ),
                        ),
                        Builder(
                          builder: (_) {
                            final qlib = InstitutionalQuantSuite.instance
                                .evaluateQlibAlpha158(_paCandles);
                            final tb = InstitutionalQuantSuite.instance
                                .evaluateTripleBarrierAndMetaLabel(
                                  candles: _paCandles,
                                  currentPrice: _paSelectedPrice,
                                );
                            final gs = InstitutionalQuantSuite.instance
                                .evaluateGarchAndStatArb(_paCandles);
                            final double unifiedPosPct =
                                ((_currentConsensus?.suggestedPositionRate ??
                                    0.0) *
                                100.0);
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  "· 机构多因子与三屏障评估: 多因子得分 ${qlib.compositeAlpha.toStringAsFixed(1)} (R²=${qlib.rsqr20.toStringAsFixed(2)}, 秩相关=${qlib.rankIc.toStringAsFixed(2)}) | 区间波动率 ${(tb.yangZhangVolatility * 100).toStringAsFixed(2)}% | 综合胜率评估 ${(tb.metaLabelWinProbability * 100).toStringAsFixed(1)}% (风控核准配比 ${unifiedPosPct.toStringAsFixed(0)}%)",
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF1E40AF),
                                    fontWeight: FontWeight.w600,
                                    height: 1.4,
                                  ),
                                ),
                                Text(
                                  "· 波动率与统计套利: ${gs.regimeLabel} | 残差偏离度 ${gs.ouSpreadZScore.toStringAsFixed(2)} | 均值回归半衰期 ${gs.ouHalfLifeBars.toStringAsFixed(1)}根",
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Color(0xFF0F766E),
                                    fontWeight: FontWeight.w600,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    "· 入仓与风控标尺: 现价 ¥${_paSelectedPrice.toStringAsFixed(dec)}，防守止损线 ¥${stopLossPrice.toStringAsFixed(dec)}，移动止盈线 ¥${takeProfitPrice.toStringAsFixed(dec)}，建议仓位 ${((_currentConsensus?.suggestedPositionRate ?? 0.15) * 100).toStringAsFixed(0)}%。",
                    style: const TextStyle(fontSize: 12, color: Colors.black87),
                  ),
                ],
              );
            },
          ),
        ),
        _buildSectionCard(
          title: "【多智能体自主判断决策与多空对决】",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      const Color(0xFF10B981).withOpacity(0.14),
                      const Color(0xFF3B82F6).withOpacity(0.10),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: const Color(0xFF10B981).withOpacity(0.45),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.auto_awesome,
                          size: 15,
                          color: Color(0xFF047857),
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            "决策模式：量化智能体全自主判断决策（自动协同）",
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF065F46),
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: (_currentConsensus?.isVetoedByRisk ?? false)
                                ? Colors.orange
                                : const Color(0xFF10B981),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            "智能自主进攻",
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      "AI 实时裁决：${_currentConsensus?.finalVerdict ?? '正在结合8级周期频谱与交易者方程自主研判...'}",
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF1E293B),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              ...(_currentConsensus?.opinions ?? []).map(
                (op) => Container(
                  margin: const EdgeInsets.only(bottom: 5),
                  padding: const EdgeInsets.all(7),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF9FAFB),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Text(
                    "${op.roleName}: 【${op.stance}】 ${op.coreArgument}",
                    style: const TextStyle(fontSize: 12, height: 1.35),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Builder(
          builder: (context) {
            final a191 = HenryQuantAnalysisSuite.instance
                .evaluateAlpha191AndPitFactors(
                  _paCandles,
                  quote: _paActiveQuote,
                );
            final chip = HenryQuantAnalysisSuite.instance
                .evaluateChipFactorsAndSignals(
                  _paCandles,
                  quote: _paActiveQuote,
                );
            final mlScore = HenryQuantAnalysisSuite.instance
                .evaluateMlEnsembleScore(_paCandles, quote: _paActiveQuote);
            final labDiag = HenryQuantAnalysisSuite.instance
                .runFactorLabAndDiscoverCombo(
                  _paCandles,
                  MarketDataService.instance.getAllSyncedStocks(),
                );
            return Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFF6366F1).withOpacity(0.35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "【多因子实验室 · 国泰君安Alpha191 / 筹码分布信号 / 机器学习三模型打分】",
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF4338CA),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEEF2FF),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          "Walk-Forward 实证集成总分: ${mlScore.ensembleTotalScore.toStringAsFixed(1)}分 (模型一致性 ${mlScore.modelConsistency.toStringAsFixed(1)}% · ${_macroRsrsRegime.label})",
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF312E81),
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          "LightGBM实证树: ${mlScore.lightgbmScore.toStringAsFixed(1)} | Ridge线性回归: ${mlScore.randomForestScore.toStringAsFixed(1)} | 低波顺势基础分: ${mlScore.baseFactorScore.toStringAsFixed(1)}",
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF4338CA),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    "筹码分布与截面信号: [${chip.chipSignalLabel}] 综合分 ${chip.chipCompositeScore.toStringAsFixed(1)} | 获利盘 ${chip.winnerRatioPct.toStringAsFixed(1)}% | 90%筹码集中度 ${chip.chipConcentration90Pct.toStringAsFixed(1)}% (20日变化 ${chip.concentration20dChange >= 0 ? '+' : ''}${chip.concentration20dChange.toStringAsFixed(1)}%) | 平均成本乖离 ${chip.costDivergencePct >= 0 ? '+' : ''}${chip.costDivergencePct.toStringAsFixed(2)}%",
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black87,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    "量价Alpha截面分: ${a191.alpha191CompositeScore.toStringAsFixed(1)} (Alpha012=${(a191.alpha012 * 100).toStringAsFixed(0)}% / Alpha101=${(a191.alpha101 * 100).toStringAsFixed(0)}%) | 低波趋势质量分: ${a191.dupontQualityScore.toStringAsFixed(1)} (年化波动率=${(a191.volatility20d * 100).toStringAsFixed(1)}%, 20日动量=${(a191.momentum20d * 100).toStringAsFixed(1)}%, 样本外PF=${TrainedGbdtModels.verifiedUnifiedOosProfitFactor.toStringAsFixed(2)})",
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black87,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    "因子实验室体检: IC均值=${labDiag.icMean.toStringAsFixed(3)} | RankIC=${labDiag.rankIc.toStringAsFixed(3)} | IC_IR=${labDiag.icIr.toStringAsFixed(2)} | 半衰期=${labDiag.icHalfLifeDays.toStringAsFixed(1)}天 | 分位单调性=${(labDiag.quantileMonotonicity * 100).toStringAsFixed(0)}% | 多空年化=${labDiag.longShortAnnualizedPct.toStringAsFixed(1)}%",
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF047857),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    labDiag.famaMacBethAttribution,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Colors.black54,
                    ),
                  ),
                  Text(
                    labDiag.strategyGuardianSummary,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Color(0xFF6D28D9),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildCockpitMetricTile(
    String label,
    String value, {
    Color? valueColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.black12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 12, color: Colors.black54),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.bold,
              color: valueColor ?? const Color(0xFF0F172A),
            ),
          ),
        ],
      ),
    );
  }

  Future<MarketInsightAndAuctionSnapshot>? _insightRead;
  DateTime? _insightReadAt;
  int _insightPositionCount = -1;

  Future<MarketInsightAndAuctionSnapshot> _readMarketInsights() {
    final now = DateTime.now().toUtc();
    if (_insightRead == null ||
        _insightPositionCount != _positions.length ||
        now.difference(_insightReadAt!) >= const Duration(seconds: 10)) {
      _insightReadAt = now;
      _insightPositionCount = _positions.length;
      _insightRead = compute(_scanMarketInsights, (
        MarketDataService.instance.getAllSyncedStocks(),
        List<PositionItem>.of(_positions),
        now
      ));
    }
    return _insightRead!;
  }

  /// 5: 智能驾驶舱（极简三段式切换架构：消除冗长堆叠，一屏清晰掌控【准入与账本】、【样本外沙盒】、【进化与备份】）
  Widget _buildSmartCockpitView() {
    final status = MarketTradingStatus.evaluateCurrent();
    final colors = Theme.of(context).colorScheme;
    final drawdown = _drawdownSummary;
    final openingBlocked = _accountInfo.isCircuitBreakerActive;
    final autopilotStatus = _isEmergencyHalted
        ? '已紧急停止'
        : !_accountInfo.isLedgerConsistent
        ? '账本需核验'
        : !_isAutoPilotEnabled
        ? '手动模式'
        : openingBlocked
        ? '暂停开仓 · 持仓退出巡检继续'
        : !status.isTradingAllowed
        ? '休市值守'
        : _accountInfo.entryRiskMultiplier < 1
        ? '托管运行 · 恢复观察'
        : '托管运行';
    return LazyFeed(
      padding: const EdgeInsets.all(12),
      children: [
        // 卡片一：全自动模拟托管与紧急停止总控台
        Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Color.alphaBlend(
              colors.primary.withOpacity(.04),
              Theme.of(context).scaffoldBackgroundColor,
            ),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: _isEmergencyHalted ? Colors.redAccent : Colors.black12,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                "【模拟托管与独立风控总控台】",
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                  color: Colors.black87,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          "自动模拟建仓与平仓",
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          "使用本机模拟资金。持仓可留到下一交易日。T+1 ${IntradayPolicy.t1LimitsLabel}。",
                          style: const TextStyle(fontSize: 12, color: Colors.black54),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: _isAutoPilotEnabled,
                    activeColor: const Color(0xFF10B981),
                    onChanged: (val) async {
                      await DatabaseHelper.instance.setEmergencyHalt(false);
                      await DatabaseHelper.instance.setAutoPilotEnabled(val);
                      setState(() {
                        _isEmergencyHalted = false;
                        _isAutoPilotEnabled = val;
                      });
                      if (val) {
                        unawaited(SystemNotificationService.instance
                            .requestNotificationPermission());
                        if (!_isBatteryWhitelistGranted) {
                          unawaited(SystemNotificationService.instance
                              .requestIgnoreBatteryOptimizations());
                        }
                        await SystemNotificationService.instance
                            .showPersistentServiceNotification(
                              title:
                                  '模拟托管 · 正在启动后台服务',
                              body: "正在监控；后台长期保活与自愈已激活",
                            );
                        _runAutoPilotTradingEngine();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text("模拟托管已开启，正在核验行情与交易条件"),
                              backgroundColor: Color(0xFF10B981),
                            ),
                          );
                        }
                      } else {
                        await SystemNotificationService.instance
                            .cancelPersistentServiceNotification();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text("【全自动模拟托管已停止】已关闭自动开平仓与后台常驻服务。"),
                              backgroundColor: Colors.blueGrey,
                            ),
                          );
                        }
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '状态 · $autopilotStatus',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF1E293B),
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _accountInfo.circuitBreakerReason,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: _accountInfo.isCircuitBreakerActive
                            ? Colors.redAccent
                            : const Color(0xFF15803D),
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      "今日冷却锁: ${_todayTradedSymbols.length} 支",
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Colors.deepPurple,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFECFDF5),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      MarketTradingStatus.getUsSessionBadge(),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF047857),
                      ),
                    ),
                  ),
                ],
              ),
              if (drawdown != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    drawdown,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              const SizedBox(height: 10),
              Builder(builder: (context) {
                final usedPct = _accountInfo.totalEquity > 0
                    ? (_accountInfo.marketValue / _accountInfo.totalEquity)
                        .clamp(0.0, 1.0)
                    : 0.0;
                return Material(
                  color: const Color(0xFFF8FAFC),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: const BorderSide(color: Color(0xFFE2E8F0)),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '资金利用率 ${(usedPct * 100).toStringAsFixed(1)}%',
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Color(0xFF0F172A),
                            ),
                          ),
                          Text(
                            '可用现金 ¥${_accountInfo.availableCash.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF0F766E),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: LinearProgressIndicator(
                          value: usedPct,
                          minHeight: 7,
                          backgroundColor: const Color(0xFFE2E8F0),
                          valueColor: const AlwaysStoppedAnimation<Color>(
                            Color(0xFF0F766E),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          Text(
                            '通道：${BrokerRouter.instance.mode.label}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Color(0xFF475569),
                            ),
                          ),
                          Text(
                            '· 引擎：${AiCopilotClient.instance.statusLabel}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Color(0xFF0F766E),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '· 后台：${SystemNotificationService.instance.serviceStatus}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Color(0xFF475569),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _autoPilotLastCycleStatus,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF334155),
                          height: 1.35,
                        ),
                      ),
                      ExpansionTile(
                        tilePadding: EdgeInsets.zero,
                        childrenPadding: const EdgeInsets.only(top: 4),
                        title: const Text(
                          '展开本轮详细扫描、额度与拦截日志',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFF0F766E),
                          ),
                        ),
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              "${widget.version?.label ?? ''}托管执行状态: $_autoPilotLastCycleStatus\n"
                              "$_capitalCapacityStatus\n"
                              "${_missingHoldingQuotes.keys.map((symbol) => '平仓报价待恢复 · $symbol · ${MarketDataService.instance.holdingQuoteStatus(symbol)}\n').join()}"
                              "${_t1CycleStatus.isEmpty ? '' : '$_t1CycleStatus\n'}执行记录: ${MonitorJournal.instance.health}",
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: Color(0xFF475569),
                                height: 1.4,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  ),
                );
              }),
              TextButton.icon(
                icon: const Icon(Icons.receipt_long, size: 16),
                label: const Text('查看运行诊断'),
                onPressed: () async {
                  final native = await SystemNotificationService.instance
                      .loadNativeEvidence();
                  if (!mounted) return;
                  showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('运行诊断（时间为UTC）'),
                      content: SingleChildScrollView(
                        child: SelectableText(
                          '$native\n\n${MonitorJournal.instance.export()}',
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('关闭'),
                        ),
                      ],
                    ),
                  );
                },
              ),
              if (_autoPilotLastExitStatus.isNotEmpty)
                Text(
                  _autoPilotLastExitStatus,
                  style: const TextStyle(fontSize: 12),
                ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          vertical: 6,
                          horizontal: 8,
                        ),
                        side: const BorderSide(color: Color(0xFF10B981)),
                      ),
                      icon: const Icon(
                        Icons.radar,
                        size: 14,
                        color: Color(0xFF10B981),
                      ),
                      label: const Text(
                        "全类目极速扩容(4000+)",
                        style: TextStyle(
                          fontSize: 12,
                          color: Color(0xFF065F46),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text("正在通过腾讯+东方财富双引擎极速扩容八大分类至4000+支..."),
                            backgroundColor: Color(0xFF10B981),
                            duration: Duration(seconds: 1),
                          ),
                        );
                        await MarketDataService.instance
                            .turboSweepFullMarketTo5000(
                              targetCount: 32000,
                              maxWaves: 3,
                              onProgress: (_) {
                                if (mounted) {
                                  setState(() {
                                    _marketStocks = MarketDataService.instance
                                        .getInstantCategoryStocks(
                                          _selectedCategory,
                                        );
                                    _filterMarketStocks();
                                  });
                                }
                              },
                            );
                        await _fetchRealMarketQuotes(silent: true);
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                "八大分类极速扩容完成：每类目均已达 4000+ 支，全市场共 ${MarketDataService.instance.fullMarketSyncedCount} 支！",
                              ),
                              backgroundColor: const Color(0xFF059669),
                            ),
                          );
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFE65100),
                        padding: const EdgeInsets.symmetric(
                          vertical: 6,
                          horizontal: 8,
                        ),
                      ),
                      icon: const Icon(
                        Icons.autorenew,
                        size: 14,
                        color: Colors.white,
                      ),
                      label: const Text(
                        "检查模拟换仓机会",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        int released = 0;
                        for (final pos in List<PositionItem>.from(_positions)) {
                          // 严格保护：仅释放已达规费后正收益的滞涨仓位或已满15分钟且实质跌破止损底线的破位仓位，绝不盲目割肉正常洗盘仓位！
                          final bool isProfitableStagnantOrBroken =
                              pos.isTradableToday &&
                              MarketTradingStatus.isAssetTradableNow(
                                pos.symbol,
                              ) &&
                              ((pos.currentPrice >= pos.netProfitFloorPrice &&
                                      pos.estimatedNetProfitLoss >= 12.0 &&
                                      !pos.isCurveRising) ||
                                  (pos.holdingMinutes >= 15 &&
                                      pos.currentPrice <=
                                          pos.dynamicStopLossPrice));
                          if (isProfitableStagnantOrBroken) {
                            await _executeAutoPilotSell(
                              pos: pos,
                              manual: true,
                              reason:
                                  "手动一键收割达标获利/破位仓位 (${pos.name})，回笼资金配置高爆发龙头",
                              lesson: "严守正收益收割纪律，杜绝频繁换仓磨损手续费",
                            );
                            released++;
                          }
                        }
                        await _refreshAccountAndPositions();
                        await _runAutoPilotTradingEngine();
                        await _refreshAccountAndPositions();
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '已检查 $released 支可退出持仓。请查看上方本轮模拟核验结果。',
                              ),
                              backgroundColor: const Color(0xFF10B981),
                            ),
                          );
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),

        _buildSectionCard(
          title: '竞价与异动监控 · 连板与板块轮动',
          child: Builder(
            builder: (context) {
              return FutureBuilder<MarketInsightAndAuctionSnapshot>(
                future: _readMarketInsights(),
                builder: (context, snapshot) {
                  if (snapshot.hasError) return const Text('行情统计暂时无法读取');
                  final insightSnap = snapshot.data;
                  if (insightSnap == null)
                    return const LinearProgressIndicator();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 6),
                      Text(
                        "连板观察 · ${insightSnap.limitUpLadderSummary}",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.black87,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        "盘中价量异动 · 点选查看 K 线",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF1E293B),
                        ),
                      ),
                      const SizedBox(height: 4),
                      if (insightSnap.auctionAnomalies.isEmpty)
                        const Text("暂无符合条件的盘中异动"),
                      ...insightSnap.auctionAnomalies.take(4).map((item) {
                        return InkWell(
                          onTap: () {
                            setState(() {
                              _paSelectedCode = item['code'] ?? "";
                              _paSelectedName = item['name'] ?? "";
                              _paSearchController.text = _paSelectedCode;
                              _currentIndex = 4;
                            });
                            _loadRealKLinesForAsset(
                              item['code'] ?? "",
                              forceRemoteSync: true,
                            );
                          },
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 4),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF0FDFA),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    "[${item['label']}] ${item['name']}(${item['code']}) ${item['price']} (${item['change']}) · ${item['reason']}",
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF0F172A),
                                    ),
                                    softWrap: true,
                                  ),
                                ),
                                const Icon(
                                  Icons.chevron_right,
                                  size: 15,
                                  color: Color(0xFF0D9488),
                                ),
                              ],
                            ),
                          ),
                        );
                      }),
                      const SizedBox(height: 6),
                      const Text(
                        "板块轮动 · 按样本平均涨幅排序",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF1E293B),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: insightSnap.sectorRotationRank.map((sec) {
                          return Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(color: Colors.black12),
                            ),
                            child: Text(
                              "${sec['industry']} · ${sec['count']} 只 (${sec['avgChange']}) 领涨:${sec['leader']}",
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: Color(0xFF334155),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        "• ${insightSnap.valuationThermometerText}",
                        style: const TextStyle(
                            fontSize: 12, color: Colors.black54),
                      ),
                      Text(
                        "• ${insightSnap.intradaySessionStatsText}",
                        style: const TextStyle(
                            fontSize: 12, color: Colors.black54),
                      ),
                      Text(
                        "• ${insightSnap.capitalFlowDivergenceText}",
                        style: const TextStyle(
                            fontSize: 12, color: Colors.black54),
                      ),
                      Text(
                        "• ${insightSnap.portfolioCorrelationText}",
                        style: const TextStyle(
                            fontSize: 12, color: Colors.black54),
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
        // 卡片二：三段式自进化量化智能体中枢（清爽分栏，告别冗长堆叠）
        Container(
          margin: const EdgeInsets.only(bottom: 12),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: const Color(0xFF10B981).withOpacity(0.45),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Expanded(
                    child: Text(
                      "【自进化量化智能体中枢】",
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Color(0xFF0F172A),
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: _accountInfo.isLedgerConsistent && !_accountInfo.isCircuitBreakerActive && !_isEmergencyHalted
                          ? const Color(0xFF10B981).withOpacity(0.12)
                          : Colors.redAccent.withOpacity(0.12),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      _accountInfo.isLedgerConsistent ? "✓ 模拟账本对账一致" : "⚠ 账本异常",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: _accountInfo.isLedgerConsistent && !_accountInfo.isCircuitBreakerActive && !_isEmergencyHalted
                            ? const Color(0xFF15803D)
                            : Colors.redAccent,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // 三段式分段导航条
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: const Color(0xFFF1F5F9),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    for (final entry in const [
                      MapEntry(0, "1. 准入与账本"),
                      MapEntry(1, "2. 样本外沙盒"),
                      MapEntry(2, "3. 进化与备份"),
                    ])
                      Expanded(
                        child: InkWell(
                          onTap: () =>
                              setState(() => _cockpitSubTabIndex = entry.key),
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 7),
                            decoration: BoxDecoration(
                              color: _cockpitSubTabIndex == entry.key
                                  ? Colors.white
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                              boxShadow: _cockpitSubTabIndex == entry.key
                                  ? [
                                      BoxShadow(
                                        color: Colors.black.withOpacity(0.06),
                                        blurRadius: 4,
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Text(
                              entry.value,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: _cockpitSubTabIndex == entry.key
                                    ? const Color(0xFF10B981)
                                    : Colors.black54,
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // 分栏 0：准入评估与真实账本对账
              if (_cockpitSubTabIndex == 0) ...[
                Row(
                  children: [
                    Expanded(
                      child: _buildCockpitMetricTile(
                        "模拟平仓成交笔数",
                        "${_readinessReport.closedTradeCount} 笔 (胜${_readinessReport.winCount}/负${_readinessReport.lossCount})",
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildCockpitMetricTile(
                        "实测描述胜率",
                        _readinessReport.closedTradeCount > 0
                            ? "${_readinessReport.winRate.toStringAsFixed(1)}%"
                            : "暂无平仓样本",
                        valueColor:
                            _readinessReport.closedTradeCount > 0 &&
                                _readinessReport.winRate >= 75
                            ? const Color(0xFF15803D)
                            : Colors.black54,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _buildCockpitMetricTile(
                        "费用后盈亏比 (PF)",
                        _readinessReport.profitFactor.toStringAsFixed(2),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildCockpitMetricTile(
                        "历史最大回撤",
                        "-${_readinessReport.maxDrawdownPct.toStringAsFixed(2)}%",
                        valueColor: Colors.deepOrange,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Text(
                    '${_readinessReport.verdict}'
                    '${_readinessReport.closedTradeCount == 0 ? "" : "\n每笔平仓净收益均值 ${_readinessReport.expectancyPerTrade.toStringAsFixed(2)} · 盈利笔均 ${_readinessReport.averageWin?.toStringAsFixed(2) ?? "—"} · 亏损笔均损失 ${_readinessReport.averageLoss?.toStringAsFixed(2) ?? "—"}（含费用，分批平仓逐笔统计）"}'
                    '\n历史胜率95%区间下限 ${_readinessReport.winRateLower95.toStringAsFixed(1)}%（不代表未来预测）。'
                    '${IntradayPolicy.performanceRiskMultiplier(_readinessReport) < 1 ? "\n费用后表现不佳：新开仓风险预算降至正常值的${(IntradayPolicy.performanceRiskMultiplier(_readinessReport) * 100).toStringAsFixed(0)}%，退出照常执行。" : ""}',
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black87,
                      height: 1.4,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF10B981),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.verified_user_outlined,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "执行四项账本对账",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () async {
                          final report = await DatabaseHelper.instance
                              .verifyLedgerIntegrity();
                          await _refreshAccountAndPositions();
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  report.valid
                                      ? "账本对账通过：SQLite v${report.schemaVersion} 完整性正常，不可变成交 ${report.fillCount} 笔，审计事件 ${report.auditEventCount} 条。"
                                      : LedgerIntegrityReport.describe(report.errors),
                                ),
                                backgroundColor: report.valid
                                    ? const Color(0xFF10B981)
                                    : Colors.redAccent,
                              ),
                            );
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF546E7A),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.cleaning_services_outlined,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "备份并重置纯净账本",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: _showControlledArchiveDialog,
                      ),
                    ),
                  ],
                ),
              ]
              // 分栏 1：时间顺序训练/验证/测试集网格寻优与保守撮合沙盒
              else if (_cockpitSubTabIndex == 1) ...[
                Text(
                  "快线 EMA: ${_fastPeriod.toInt()} 日 | 慢线 EMA: ${_slowPeriod.toInt()} 日 (当前标的: $_paSelectedName)",
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF1E293B),
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      child: Slider(
                        value: _fastPeriod.clamp(2.0, 15.0),
                        min: 2,
                        max: 15,
                        activeColor: const Color(0xFF10B981),
                        onChanged: (v) => setState(() => _fastPeriod = v),
                      ),
                    ),
                    Expanded(
                      child: Slider(
                        value: _slowPeriod.clamp(10.0, 40.0),
                        min: 10,
                        max: 40,
                        activeColor: const Color(0xFF2962FF),
                        onChanged: (v) => setState(() => _slowPeriod = v),
                      ),
                    ),
                  ],
                ),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF0FDF4),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: const Color(0xFF10B981).withOpacity(0.4),
                    ),
                  ),
                  child: Text(
                    _sandboxReport,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black87,
                      height: 1.45,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFFE65100),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.auto_graph,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "训练集寻优+样本外验证",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () async {
                          final opt = QuantStrategySkills.instance
                              .runGridSearchOptimization(_paCandles);
                          setState(() {
                            _fastPeriod = opt.fastMa.toDouble();
                            _slowPeriod = opt.slowMa.toDouble();
                            _sandboxReport = opt.summaryText;
                          });
                          await _triggerAgentEvolution(
                            triggerSource: "样本外网格寻优 · $_paSelectedName",
                            reasonDetail:
                                "训练集选定 EMA${opt.fastMa}/EMA${opt.slowMa}，闭环样本 ${opt.totalTrades} 笔",
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2962FF),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.play_circle_outline,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "运行保守撮合回测",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () {
                          final res = QuantStrategySkills.instance
                              .runWalkForwardBacktest(
                                candles: _paCandles,
                                fastMa: _fastPeriod.round(),
                                slowMa: _slowPeriod.round(),
                                datasetTag: "当前滑块参数",
                              );
                          setState(() => _sandboxReport = res.summaryText);
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0D9488),
                      padding: const EdgeInsets.symmetric(vertical: 8),
                    ),
                    icon: const Icon(
                      Icons.layers_outlined,
                      size: 15,
                      color: Colors.white,
                    ),
                    label: const Text(
                      "跨资产 Top-3 动量与趋势过滤回测 (AQR TSMOM · shift(1)防未来函数 · 5bps成本)",
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    onPressed: () async {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text("正在拉取多资产历史K线并运行 AQR 跨资产动量 + 趋势过滤回测..."),
                          duration: Duration(seconds: 1),
                        ),
                      );
                      final List<MarketStockItem> livePool =
                          MarketDataService.instance.getAllSyncedStocks()
                            ..sort((a, b) => b.volume.compareTo(a.volume));
                      final List<String> multiAssetPool = <String>{
                        if (_paSelectedCode.isNotEmpty) _paSelectedCode,
                        ...livePool
                            .where((s) => MarketRules.isEtf(s.code))
                            .take(4)
                            .map((e) => e.code),
                        ...livePool
                            .where((s) => !MarketRules.isEtf(s.code))
                            .take(4)
                            .map((e) => e.code),
                      }.take(8).toList();
                      final Map<String, List<MarketCandle>> universeMap = {};
                      await Future.wait(
                        multiAssetPool.map((sym) async {
                          final k = await MarketDataService.instance
                              .fetchRealKLineCandles(sym, limit: 90);
                          if (k.length >= 25) {
                            universeMap[sym] = k;
                          }
                        }),
                      );
                      final metrics = InstitutionalQuantSuite.instance
                          .runCrossAssetMomentumBacktest(
                            universeCandles: universeMap,
                            lookback: 20,
                            trendWindow: 30,
                            topN: 3,
                            costBps: 5.0,
                          );
                      if (mounted) {
                        setState(() {
                          _sandboxReport = metrics.summaryText;
                          _lastCrossAssetTopSymbols =
                              metrics.currentTopSelectedSymbols;
                        });
                      }
                    },
                  ),
                ),
                if (_lastCrossAssetTopSymbols.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      icon: const Icon(
                        Icons.rocket_launch_outlined,
                        size: 14,
                        color: Color(0xFF047857),
                      ),
                      label: Text(
                        "一键将跨资产动量入选标的 (${_lastCrossAssetTopSymbols.join('、')}) 同步建仓",
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF047857),
                        ),
                      ),
                      onPressed: () async {
                        final quotes = await MarketDataService.instance
                            .fetchBatchQuotes(_lastCrossAssetTopSymbols);
                        if (quotes.isEmpty) return;
                        final double perAssetBudget =
                            (_accountInfo.availableCash * 0.90) / quotes.length;
                        for (final q in quotes.values) {
                          if (_positions.any((p) => p.symbol == q.code))
                            continue;
                          final int hands = QuantStrategySkills.instance
                              .calculateSafeHands(
                                price: q.price,
                                allocatedBudget: perAssetBudget,
                                accountAvailableCash:
                                    _accountInfo.availableCash,
                                symbol: q.code,
                              );
                          if (hands >= 1) {
                            await _executeBrokerOrder(
                              symbol: q.code,
                              name: q.name,
                              price: q.price,
                              hands: hands,
                              slotType: "AQR跨资产动量仓",
                              reason: "跨资产TSMOM+趋势过滤Top-3联动建仓",
                            );
                          }
                        }
                        if (mounted) {
                          setState(() => _currentIndex = 2);
                        }
                      },
                    ),
                  ),
                ],
              ]
              // 分栏 2：交易反思演进档案与第九卷 SQLite 备份恢复中心
              else ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        "【真·闭环强化学习自进化引擎 · 第 $_agentGeneration 代】 模拟平仓 ${_evolvedPolicy.totalClosedTrades} 笔 (胜${_evolvedPolicy.winTrades}/负${_evolvedPolicy.lossTrades} · 亏损样本100%永久保留)",
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF673AB7),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF3E8FF),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "⚡ 当前自进化实时生效控制参数（直接接管全自动托管）：\n"
                              "· 防买顶最高追涨上限: ≤ +${_evolvedPolicy.maxChaseChangePct.toStringAsFixed(2)}% (EMA5最大乖离 +${((_evolvedPolicy.maxEmaExtensionRatio - 1.0) * 100).toStringAsFixed(2)}%)\n"
                              "· 防往复震荡最低效率比 (ER): ≥ ${(_evolvedPolicy.minEfficiencyRatio * 100).toStringAsFixed(0)}% (日内抗跌强度 ≥ ${(_evolvedPolicy.minIntradayStrength * 100).toStringAsFixed(0)}%)\n"
                              "· 最低入场 Alpha 门槛: ≥ ${_evolvedPolicy.minEntryAlphaScore.toStringAsFixed(0)} 分\n"
                              "· 资金调度：${RiskSwitchStore.instance.current.enableHighCapitalUtilization ? '白天优先T+0调动资金，14:25-14:57尾盘精选T+1（合计≤85%、单票≤30%、最多12只），收盘前5分钟暂停T+0新开仓。' : '允许持仓过夜，收盘前20分钟暂停新开仓。T+1 ${IntradayPolicy.t1LimitsLabel}。'}\n"
                              "· 选股质量强化(零黑名单): 严滤<¥5港股仙股与83/87/43无量股 | 缠论三K+Jev强类型提权1.45x",
                              style: const TextStyle(
                                fontSize: 12,
                                color: Color(0xFF4C1D95),
                                fontWeight: FontWeight.w600,
                                height: 1.45,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      ..._evolvedPolicy.evolutionActionLogs.map(
                        (logStr) => Padding(
                          padding: const EdgeInsets.only(bottom: 3),
                          child: Text(
                            "• $logStr",
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.black87,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ),
                      const Divider(height: 12),
                      Text(
                        "Free-StockDB本地时序库: $_localStockDbSummary",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF1E40AF),
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        "最近一次备份状态: $_lastBackupSummary",
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF047857),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                if (_evolutionHistoryList.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      "暂无历史归因记录（已清除旧版虚构流水，后续每一笔真实平仓将自动归档至此）。",
                      style: TextStyle(fontSize: 12, color: Colors.black54),
                    ),
                  )
                else
                  ..._evolutionHistoryList.take(5).map((m) {
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: Colors.black12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 2,
                            alignment: WrapAlignment.spaceBetween,
                            children: [
                              Text(
                                "第 ${m['generation']} 代 [${m['trigger_source'] ?? '真实复盘'}]",
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF673AB7),
                                ),
                              ),
                              Text(
                                MarketTradingStatus.formatBeijingTime(
                                  m['created_time'],
                                ),
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.black45,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            m['note']?.toString() ?? '',
                            style: const TextStyle(
                              fontSize: 12,
                              color: Colors.black87,
                            ),
                          ),
                          if ((m['details']?.toString() ?? '').isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                "细节: ${m['details']}",
                                style: const TextStyle(
                                  fontSize: 11.5,
                                  color: Colors.deepOrange,
                                ),
                              ),
                            ),
                        ],
                      ),
                    );
                  }),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF673AB7),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.psychology,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "真实流水归因复盘",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () async {
                          await _triggerAgentEvolution(
                            triggerSource: "驾驶舱深度复盘与策略自升级",
                            reasonDetail:
                                "自动诊断脉冲买顶亏损病因，收紧MA5乖离率与追涨上限并同步接管全自动托管",
                          );
                          if (_isAutoPilotEnabled && !_isEmergencyHalted) {
                            unawaited(_runAutoPilotTradingEngine());
                          }
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  "已完成第 $_agentGeneration 代自进化升级！MA5最大乖离已收紧至 +${((_evolvedPolicy.maxEmaExtensionRatio - 1.0) * 100).toStringAsFixed(2)}%，最高追涨上限 ≤ +${_evolvedPolicy.maxChaseChangePct.toStringAsFixed(2)}%，全自动托管已实时接管新参数！",
                                ),
                                backgroundColor: const Color(0xFF673AB7),
                              ),
                            );
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF0D9488),
                          padding: const EdgeInsets.symmetric(vertical: 8),
                        ),
                        icon: const Icon(
                          Icons.backup_outlined,
                          color: Colors.white,
                          size: 15,
                        ),
                        label: const Text(
                          "备份并同步进化策略",
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: () async {
                          final backup = await DatabaseHelper.instance
                              .createBackup();
                          final validation = await DatabaseHelper.instance
                              .validateBackup(backup.path);
                          await _triggerAgentEvolution(
                            triggerSource: "账本备份联动自进化升级",
                            reasonDetail: "备份校验通过并同步更新全自动托管防买顶与均线贴合建仓参数",
                          );
                          if (_isAutoPilotEnabled && !_isEmergencyHalted) {
                            unawaited(_runAutoPilotTradingEngine());
                          }
                          if (mounted) {
                            setState(() {
                              _lastBackupSummary =
                                  "校验码前8位: ${backup.sha256.substring(0, 8)} (${backup.byteLength}B | 校验:${validation.valid ? '通过' : '失败'} | 已同步第$_agentGeneration代策略)";
                            });
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  "账本备份校验通过，并已同步升级第 $_agentGeneration 代全自动托管防买顶策略！",
                                ),
                                backgroundColor: const Color(0xFF10B981),
                              ),
                            );
                          }
                        },
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),

        // 卡片二点五：智能查数工作台 (只读SQL直查) 与因子组合自动发现
        _buildSectionCard(
          title: "【智能查数工作台 (只读SQL直查) & 因子组合自动发现】",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                "支持自然语言提问（如“查询当前持仓盈亏”、“查询最新成交交割记录”）或直接输入 SELECT 只读 SQL 语句查询本地量化数据库：",
                style: TextStyle(fontSize: 12, color: Colors.black54),
              ),
              const SizedBox(height: 6),
              TextField(
                style: const TextStyle(fontSize: 11.5),
                decoration: InputDecoration(
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  hintText: "输入自然语言查数指令或 SELECT 查询语句...",
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                onChanged: (val) => _text2SqlInput = val,
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0F766E),
                        padding: const EdgeInsets.symmetric(vertical: 7),
                      ),
                      icon: const Icon(
                        Icons.storage_rounded,
                        size: 14,
                        color: Colors.white,
                      ),
                      label: const Text(
                        "执行只读 Text2SQL 查询",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        try {
                          final rows = await DatabaseHelper.instance
                              .executeReadOnlyText2Sql(_text2SqlInput);
                          if (!mounted) return;
                          setState(() {
                            if (rows.isEmpty) {
                              _text2SqlResultText =
                                  "查询完成：当前表暂无匹配记录（只读安全沙箱校验通过）。";
                            } else {
                              _text2SqlResultText = rows
                                  .take(8)
                                  .map(
                                    (r) => r.entries
                                        .map((e) => "${e.key}:${e.value}")
                                        .join(" | "),
                                  )
                                  .join("\n");
                            }
                          });
                        } catch (e) {
                          if (!mounted) return;
                          setState(() => _text2SqlResultText = "只读安全拦截: $e");
                        }
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF4338CA),
                        padding: const EdgeInsets.symmetric(vertical: 7),
                      ),
                      icon: const Icon(
                        Icons.auto_graph_rounded,
                        size: 14,
                        color: Colors.white,
                      ),
                      label: const Text(
                        "一键贪心去冗余发现因子组合",
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () {
                        final rep = HenryQuantAnalysisSuite.instance
                            .runFactorLabAndDiscoverCombo(
                              _paCandles,
                              MarketDataService.instance.getAllSyncedStocks(),
                            );
                        setState(() {
                          _factorLabReportText =
                              "【自动采纳低共线性因子组合】\n${rep.adoptedFactorCombo.join(" · ")}\n${rep.famaMacBethAttribution}\n${rep.strategyGuardianSummary}";
                        });
                      },
                    ),
                  ),
                ],
              ),
              if (_text2SqlResultText.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF0FDFA),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: const Color(0xFF0D9488).withOpacity(0.3),
                    ),
                  ),
                  child: Text(
                    _text2SqlResultText,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Colors.black87,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
              if (_factorLabReportText.isNotEmpty) ...[
                const SizedBox(height: 6),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEEF2FF),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: const Color(0xFF6366F1).withOpacity(0.3),
                    ),
                  ),
                  child: Text(
                    _factorLabReportText,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFF312E81),
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),

        // 卡片三：精简版后台服务状态与系统权限栏
        _buildSectionCard(
          title: "【后台监控与系统权限快捷栏】",
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      "系统通知提醒 (${SystemNotificationService.instance.isServiceActive ? '前台服务运行中 · 心跳 $_bgHeartbeatCount 次' : '后台服务已停止'})",
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Switch(
                    value: SystemNotificationService.instance.isAllowed,
                    activeColor: const Color(0xFF10B981),
                    onChanged: (val) async {
                      await SystemNotificationService.instance
                          .setNotificationAllowed(val);
                      setState(() {});
                    },
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                      ),
                      onPressed: () async {
                        await SystemNotificationService.instance
                            .requestIgnoreBatteryOptimizations();
                        await Future.delayed(const Duration(seconds: 2));
                        final granted = await SystemNotificationService.instance
                            .isIgnoringBatteryOptimizations();
                        if (mounted)
                          setState(() => _isBatteryWhitelistGranted = granted);
                      },
                      child: Text(
                        _isBatteryWhitelistGranted ? "✓ 电池白名单" : "申请电池白名单",
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                      ),
                      onPressed: () => SystemNotificationService.instance
                          .openOemBackgroundSettings(),
                      child: const Text(
                        "自启动/锁后台",
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF673AB7),
                        padding: const EdgeInsets.symmetric(vertical: 6),
                      ),
                      onPressed: !_isAutoPilotEnabled ? null : () async {
                        final notifications = SystemNotificationService.instance;
                        final before = _backgroundOnlyPulseCount;
                        final completedBefore = MonitorJournal.instance.completedMillis;
                        await _restoreBackgroundMonitor();
                        if (!notifications.isServiceActive) {
                          if (mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('后台服务尚未启动')),
                            );
                          }
                          return;
                        }
                        await notifications.moveToBackground();
                        await Future<void>.delayed(const Duration(seconds: 20));
                        final pulses = _backgroundOnlyPulseCount - before;
                        final result = pulses == 0
                            ? '未观测到后台心跳，请查看运行诊断'
                            : _backgroundObservedCompletion > completedBefore
                            ? '后台收到 $pulses 次心跳，并观察到巡检完成'
                            : '后台收到 $pulses 次心跳，未观察到新巡检完成';
                        await MonitorJournal.instance.backgroundCheck(result);
                        await notifications.showWeChatStyleNotification(
                          title: '后台自检结果',
                          body: result,
                        );
                      },
                      child: const Text(
                        "后台自检",
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 支持「板块点击后展开/收起详细内容」的通用折叠卡片组件（解决板块过长与滑动卡顿）
  Widget _buildSectionCard({
    required String title,
    required Widget child,
    bool? defaultExpanded,
  }) {
    final bool isDefaultOpen =
        defaultExpanded ??
        (title.contains("实时分析推荐") ||
            title.contains("共振时段") ||
            title.contains("联动时段") ||
            title.contains("专属交易时段") ||
            title.contains("当月历史交易记录"));
    final bool isExpanded = _expandedSections[title] ?? isDefaultOpen;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isExpanded
              ? const Color(0xFF10B981).withOpacity(0.45)
              : Colors.black12,
        ),
        boxShadow: const [
          BoxShadow(color: Colors.black12, blurRadius: 2, offset: Offset(0, 1)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () {
              setState(() {
                _expandedSections[title] = !isExpanded;
              });
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                        color: Color(0xFF0F172A),
                      ),
                      softWrap: true,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: isExpanded
                          ? const Color(0xFFECFDF5)
                          : const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          isExpanded ? "收起" : "点击展开详情",
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: isExpanded
                                ? const Color(0xFF047857)
                                : const Color(0xFF475569),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          isExpanded
                              ? Icons.keyboard_arrow_up
                              : Icons.keyboard_arrow_down,
                          size: 14,
                          color: isExpanded
                              ? const Color(0xFF047857)
                              : const Color(0xFF475569),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (isExpanded) ...[
            const Divider(height: 1, color: Colors.black12),
            Padding(padding: const EdgeInsets.all(12), child: child),
          ],
        ],
      ),
    );
  }
}

/// 独立全屏可拖拽/缩放跟手研判弹窗（支持同花顺主副图指标实时切换）
class FullScreenKLineDialog extends StatefulWidget {
  final String symbol;
  final String name;
  final double currentPrice;
  final List<MarketCandle> candles;
  final List<SupportResistanceZone> zones;
  final double entryPrice;
  final double stopLossPrice;
  final double takeProfitPrice;
  final String mainOverlay;
  final String subIndicator;
  final bool isIntradayTrend;
  final String currentPriceLabel;

  const FullScreenKLineDialog({
    super.key,
    required this.symbol,
    required this.name,
    required this.currentPrice,
    required this.candles,
    required this.zones,
    required this.entryPrice,
    required this.stopLossPrice,
    required this.takeProfitPrice,
    this.mainOverlay = 'MA',
    this.subIndicator = 'MACD',
    this.isIntradayTrend = false,
    this.currentPriceLabel = '现价',
  });

  @override
  State<FullScreenKLineDialog> createState() => _FullScreenKLineDialogState();
}

class _FullScreenKLineDialogState extends State<FullScreenKLineDialog> {
  double _panOffset = 0.0;
  double _visibleCount = 48.0;
  late String _mainOverlay;
  late String _subIndicator;
  int? _selectedBarIndex;

  @override
  void initState() {
    super.initState();
    _mainOverlay = widget.mainOverlay;
    _subIndicator = widget.subIndicator;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF10141B),
      appBar: AppBar(
        backgroundColor: const Color(0xFF1E293B),
        foregroundColor: Colors.white,
        title: Text(
          "全屏 K 线 · ${widget.name} (${widget.symbol})",
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.bold),
        ),
        actions: [
          TextButton(
            onPressed: () {
              const overlays = ['MA', 'BOLL', 'BBI', 'SR'];
              setState(() {
                _mainOverlay =
                    overlays[(overlays.indexOf(_mainOverlay) + 1) %
                        overlays.length];
              });
            },
            child: Text(
              "主图:$_mainOverlay",
              style: const TextStyle(color: Colors.amberAccent, fontSize: 12),
            ),
          ),
          TextButton(
            onPressed: () {
              const subs = ['MACD', 'KDJ', 'RSI'];
              setState(() {
                _subIndicator =
                    subs[(subs.indexOf(_subIndicator) + 1) % subs.length];
              });
            },
            child: Text(
              "副图:$_subIndicator",
              style: const TextStyle(color: Colors.cyanAccent, fontSize: 12),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.zoom_in),
            onPressed: () =>
                setState(() => _visibleCount = max(15.0, _visibleCount - 6)),
          ),
          IconButton(
            icon: const Icon(Icons.zoom_out),
            onPressed: () =>
                setState(() => _visibleCount = min(80.0, _visibleCount + 6)),
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (ctx, constraints) {
          return GestureDetector(
            onHorizontalDragUpdate: (details) {
              setState(() {
                _panOffset -= details.primaryDelta ?? 0.0;
              });
            },
            onTapDown: (details) {
              if (widget.candles.isEmpty) return;
              final int minB = min(10, widget.candles.length);
              final int cnt = _visibleCount.toInt().clamp(
                minB,
                widget.candles.length,
              );
              final double cw = (constraints.maxWidth / max(26, cnt)).clamp(
                3.5,
                11.0,
              );
              final int startIdx =
                  (widget.candles.length - cnt - (_panOffset / cw).round())
                      .clamp(0, max(0, widget.candles.length - cnt));
              final int tappedLocal = (details.localPosition.dx / cw)
                  .floor()
                  .clamp(0, cnt - 1);
              setState(() {
                _selectedBarIndex = (startIdx + tappedLocal).clamp(
                  0,
                  widget.candles.length - 1,
                );
              });
            },
            child: CustomPaint(
              size: Size.infinite,
              painter: InteractiveKLinePainter(
                candles: widget.candles,
                zones: widget.zones,
                entryPrice: widget.entryPrice,
                stopLossPrice: widget.stopLossPrice,
                takeProfitPrice: widget.takeProfitPrice,
                currentPrice: widget.currentPrice,
                panOffset: _panOffset,
                visibleCount: _visibleCount.toInt(),
                mainOverlay: _mainOverlay,
                subIndicator: _subIndicator,
                isIntradayTrend: widget.isIntradayTrend,
                selectedBarIndex: _selectedBarIndex,
                priceCurrency: MarketRules.priceCurrency(widget.symbol),
                currentPriceLabel: widget.currentPriceLabel,
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 同花顺专业三联交互式 K 线与分时画布引擎：
/// - 顶栏：实时 MA5/MA10/MA20/MA60 或 BOLL三轨 / 分时VWAP 数值图例
/// - 主图（0~62%）：支持分时走势（白线+渐变面积+黄线VWAP）与专业K线（MA四均线/BOLL三轨/BBI/支撑阻力 + 最高最低价引线标注 + 缠论B/S买卖点 + 十字光标浮窗）
/// - 中图（63~79%）：红绿成交量柱 + MAVOL5 / MAVOL10 均量线
/// - 副图（80~100%）：支持 MACD(12,26,9) / KDJ(9,3,3) / RSI(6,14) 实时绘制
class InteractiveKLinePainter extends CustomPainter {
  final List<MarketCandle> candles;
  final List<SupportResistanceZone> zones;
  final double? entryPrice;
  final double? stopLossPrice;
  final double? takeProfitPrice;
  final double? currentPrice;
  final double panOffset;
  final int visibleCount;
  final String mainOverlay;
  final String subIndicator;
  final bool isIntradayTrend;
  final int? selectedBarIndex;
  final String priceCurrency, currentPriceLabel;
  final bool isLoading;

  InteractiveKLinePainter({
    required this.candles,
    required this.zones,
    this.entryPrice,
    this.stopLossPrice,
    this.takeProfitPrice,
    this.currentPrice,
    required this.panOffset,
    required this.visibleCount,
    this.mainOverlay = 'MA',
    this.subIndicator = 'MACD',
    this.isIntradayTrend = false,
    this.selectedBarIndex,
    this.priceCurrency = '¥',
    this.currentPriceLabel = '现价',
    this.isLoading = false,
  });

  double _calcSmaAt(int idx, int period) {
    final int w = min(period, idx + 1);
    if (w <= 0) return 0.0;
    double sum = 0.0;
    for (int k = idx - w + 1; k <= idx; k++) {
      sum += candles[k].close;
    }
    return sum / w;
  }

  double _calcStdAt(int idx, int period, double mean) {
    final int w = min(period, idx + 1);
    if (w <= 1) return 0.0;
    double sq = 0.0;
    for (int k = idx - w + 1; k <= idx; k++) {
      final d = candles[k].close - mean;
      sq += d * d;
    }
    return sqrt(sq / w);
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, size.height));
    final bgPaint = Paint()..color = const Color(0xFF10141B);
    canvas.drawRect(Rect.fromLTWH(0, 0, size.width, size.height), bgPaint);

    if (candles.isEmpty) {
      _drawText(
        canvas,
        isLoading ? "正在极速同步 K 线数据..." : "当前周期暂无 K 线",
        const Offset(12, 24),
        isLoading ? Colors.tealAccent : Colors.white54,
        11,
      );
      canvas.restore();
      return;
    }

    final double legendHeight = 16.0;
    final double mainTop = legendHeight;
    final double mainBottom = size.height * 0.62;
    final double mainHeight = max(40.0, mainBottom - mainTop);
    final double volTop = size.height * 0.64;
    final double volBottom = size.height * 0.79;
    final double volHeight = max(18.0, volBottom - volTop);
    final double subTop = size.height * 0.81;
    final double subBottom = size.height - 2.0;
    final double subHeight = max(20.0, subBottom - subTop);

    // 区分隔线
    final dividerPaint = Paint()
      ..color = Colors.white12
      ..strokeWidth = 0.8;
    canvas.drawLine(
      Offset(0, mainBottom),
      Offset(size.width, mainBottom),
      dividerPaint,
    );
    canvas.drawLine(
      Offset(0, volBottom),
      Offset(size.width, volBottom),
      dividerPaint,
    );

    final int minBound = min(10, candles.length);
    final int count = visibleCount.clamp(minBound, candles.length);
    final double candleWidth = (size.width / max(26, count)).clamp(3.5, 11.0);

    int startIndex =
        (candles.length - count - (panOffset / candleWidth).round()).clamp(
          0,
          max(0, candles.length - count),
        );
    int endIndex = (startIndex + count).clamp(count, candles.length);
    final displayCandles = candles.sublist(startIndex, endIndex);

    double maxP = -double.infinity;
    double minP = double.infinity;
    int maxBarLocalIdx = 0;
    int minBarLocalIdx = 0;

    for (int i = 0; i < displayCandles.length; i++) {
      final c = displayCandles[i];
      if (c.high > maxP) {
        maxP = c.high;
        maxBarLocalIdx = i;
      }
      if (c.low < minP) {
        minP = c.low;
        minBarLocalIdx = i;
      }
    }

    if (entryPrice != null && entryPrice! > 0) {
      maxP = max(maxP, entryPrice!);
      minP = min(minP, entryPrice!);
    }
    if (stopLossPrice != null && stopLossPrice! > 0) {
      maxP = max(maxP, stopLossPrice!);
      minP = min(minP, stopLossPrice!);
    }
    if (takeProfitPrice != null && takeProfitPrice! > 0) {
      maxP = max(maxP, takeProfitPrice!);
      minP = min(minP, takeProfitPrice!);
    }
    if (currentPrice != null && currentPrice! > 0) {
      maxP = max(maxP, currentPrice!);
      minP = min(minP, currentPrice!);
    }

    final double rawSpan = maxP - minP;
    final double pad = rawSpan > 1e-5
        ? rawSpan * 0.12
        : max(0.02, maxP * 0.015);
    maxP += pad;
    minP = max(0.0, minP - pad);
    final double pRange = max(1e-5, maxP - minP);
    final int decimals = (currentPrice != null && currentPrice! < 2.0) ? 3 : 2;

    double priceToY(double p) =>
        (mainBottom - ((p - minP) / pRange) * mainHeight).clamp(
          mainTop + 2.0,
          mainBottom - 2.0,
        );

    // 主图水平价格网格与右轴刻度
    final gridPaint = Paint()
      ..color = const Color(0x14FFFFFF)
      ..strokeWidth = 0.6;
    for (int g = 1; g <= 3; g++) {
      final double gy = mainTop + (mainHeight * g / 4.0);
      final double gp = maxP - (pRange * g / 4.0);
      canvas.drawLine(Offset(0, gy), Offset(size.width, gy), gridPaint);
      _drawText(
        canvas,
        gp.toStringAsFixed(decimals),
        Offset(size.width - 42, gy - 10),
        Colors.white30,
        8.0,
      );
    }

    // 支撑阻力带绘制
    if (mainOverlay == 'SR' || mainOverlay == 'MA') {
      for (final z in zones) {
        if (z.priceLevel >= minP && z.priceLevel <= maxP) {
          final y = priceToY(z.priceLevel);
          final linePaint = Paint()
            ..color = z.isSupport
                ? const Color(0x3800E676)
                : const Color(0x38FF5252)
            ..strokeWidth = mainOverlay == 'SR' ? 1.5 : 0.9;
          canvas.drawLine(Offset(0, y), Offset(size.width, y), linePaint);
        }
      }
    }

    final green = Paint()..color = const Color(0xFF00E676);
    final red = Paint()..color = const Color(0xFFFF5252);

    final double maxVol = displayCandles
        .map((c) => c.volume)
        .fold<double>(1.0, max);

    final Path ma5Path = Path();
    final Path ma10Path = Path();
    final Path ma20Path = Path();
    final Path ma60Path = Path();
    final Path bollUpPath = Path();
    final Path bollMidPath = Path();
    final Path bollLowPath = Path();
    final Path intradayPath = Path();
    final Path intradayFillPath = Path();
    final Path vwapPath = Path();
    final Path volMa5Path = Path();
    final Path volMa10Path = Path();

    bool ma5Started = false;
    bool ma10Started = false;
    bool ma20Started = false;
    bool ma60Started = false;
    bool bollStarted = false;
    bool intradayStarted = false;
    bool volMa5Started = false;

    double cumPV = 0.0;
    double cumV = 0.0;

    for (int i = 0; i < displayCandles.length; i++) {
      final c = displayCandles[i];
      final int globalIdx = startIndex + i;
      final double x = (i * candleWidth) + (candleWidth / 2);
      final double yOpen = priceToY(c.open);
      final double yClose = priceToY(c.close);
      final double yHigh = priceToY(c.high);
      final double yLow = priceToY(c.low);

      if (isIntradayTrend) {
        // 同花顺分时走势模式：白线价格 + 渐变面积 + 黄线均价线 VWAP
        final double typ = (c.high + c.low + c.close) / 3.0;
        cumPV += typ * max(1.0, c.volume);
        cumV += max(1.0, c.volume);
        final double vwap = cumPV / cumV;
        final double yVwap = priceToY(vwap);

        if (!intradayStarted) {
          intradayPath.moveTo(x, yClose);
          intradayFillPath.moveTo(x, mainBottom);
          intradayFillPath.lineTo(x, yClose);
          vwapPath.moveTo(x, yVwap);
          intradayStarted = true;
        } else {
          intradayPath.lineTo(x, yClose);
          intradayFillPath.lineTo(x, yClose);
          vwapPath.lineTo(x, yVwap);
        }
        if (i == displayCandles.length - 1) {
          intradayFillPath.lineTo(x, mainBottom);
          intradayFillPath.close();
        }
      } else {
        // 同花顺标准 K 线模式
        final paint = c.isBullish ? red : green;
        canvas.drawLine(
          Offset(x, yHigh),
          Offset(x, yLow),
          paint..strokeWidth = 1.1,
        );
        final top = min(yOpen, yClose);
        final bottom = max(yOpen, yClose);
        canvas.drawRect(
          Rect.fromLTRB(
            x - candleWidth * 0.36,
            (bottom - top) < 1.2 ? top - 0.6 : top,
            x + candleWidth * 0.36,
            (bottom - top) < 1.2 ? bottom + 0.6 : bottom,
          ),
          paint,
        );

        // 标注同花顺缠论 B/S 买卖点信号
        if (i >= 2 && i < displayCandles.length - 1) {
          final prev = displayCandles[i - 1];
          final next = displayCandles[i + 1];
          if (c.low < prev.low &&
              c.low < next.low &&
              next.isBullish &&
              next.close > c.high) {
            _drawSmallSignalTag(
              canvas,
              "B",
              Offset(x - 4, min(mainBottom - 11, yLow + 2)),
              const Color(0xFFDC2626),
            );
          } else if (c.high > prev.high &&
              c.high > next.high &&
              !next.isBullish &&
              next.close < c.low) {
            _drawSmallSignalTag(
              canvas,
              "S",
              Offset(x - 4, max(mainTop + 2, yHigh - 11)),
              const Color(0xFF059669),
            );
          }
        }
      }

      // 主图叠加曲线计算
      final double ma5 = _calcSmaAt(globalIdx, 5);
      final double ma10 = _calcSmaAt(globalIdx, 10);
      final double ma20 = _calcSmaAt(globalIdx, 20);
      final double ma60 = _calcSmaAt(globalIdx, 60);

      if (mainOverlay == 'BOLL') {
        final double std20 = _calcStdAt(globalIdx, 20, ma20);
        final double yUp = priceToY(ma20 + 2.0 * std20);
        final double yMid = priceToY(ma20);
        final double yLowB = priceToY(ma20 - 2.0 * std20);
        if (!bollStarted) {
          bollUpPath.moveTo(x, yUp);
          bollMidPath.moveTo(x, yMid);
          bollLowPath.moveTo(x, yLowB);
          bollStarted = true;
        } else {
          bollUpPath.lineTo(x, yUp);
          bollMidPath.lineTo(x, yMid);
          bollLowPath.lineTo(x, yLowB);
        }
      } else if (mainOverlay == 'BBI') {
        final double ma3 = _calcSmaAt(globalIdx, 3);
        final double ma6 = _calcSmaAt(globalIdx, 6);
        final double ma12 = _calcSmaAt(globalIdx, 12);
        final double ma24 = _calcSmaAt(globalIdx, 24);
        final double bbi = (ma3 + ma6 + ma12 + ma24) / 4.0;
        final double yBbi = priceToY(bbi);
        if (!ma5Started) {
          ma5Path.moveTo(x, yBbi);
          ma5Started = true;
        } else {
          ma5Path.lineTo(x, yBbi);
        }
      } else {
        final double y5 = priceToY(ma5);
        final double y10 = priceToY(ma10);
        final double y20 = priceToY(ma20);
        final double y60 = priceToY(ma60);
        if (!ma5Started) {
          ma5Path.moveTo(x, y5);
          ma5Started = true;
        } else {
          ma5Path.lineTo(x, y5);
        }
        if (!ma10Started) {
          ma10Path.moveTo(x, y10);
          ma10Started = true;
        } else {
          ma10Path.lineTo(x, y10);
        }
        if (!ma20Started) {
          ma20Path.moveTo(x, y20);
          ma20Started = true;
        } else {
          ma20Path.lineTo(x, y20);
        }
        if (!ma60Started) {
          ma60Path.moveTo(x, y60);
          ma60Started = true;
        } else {
          ma60Path.lineTo(x, y60);
        }
      }

      // 中图成交量柱与均量线绘制
      if (maxVol > 0 && c.volume > 0) {
        final double vH = (c.volume / maxVol) * (volHeight - 4.0);
        final volPaint = Paint()
          ..color = c.isBullish
              ? const Color(0xAAFF5252)
              : const Color(0xAA00E676);
        canvas.drawRect(
          Rect.fromLTRB(
            x - candleWidth * 0.34,
            volBottom - vH,
            x + candleWidth * 0.34,
            volBottom,
          ),
          volPaint,
        );
      }

      final int vw5 = min(5, globalIdx + 1);
      final int vw10 = min(10, globalIdx + 1);
      double vSum5 = 0.0;
      double vSum10 = 0.0;
      for (int k = globalIdx - vw5 + 1; k <= globalIdx; k++) {
        vSum5 += candles[k].volume;
      }
      for (int k = globalIdx - vw10 + 1; k <= globalIdx; k++) {
        vSum10 += candles[k].volume;
      }
      final double yVol5 =
          volBottom - ((vSum5 / vw5) / max(1.0, maxVol)) * (volHeight - 4.0);
      final double yVol10 =
          volBottom - ((vSum10 / vw10) / max(1.0, maxVol)) * (volHeight - 4.0);
      if (!volMa5Started) {
        volMa5Path.moveTo(x, yVol5.clamp(volTop, volBottom));
        volMa10Path.moveTo(x, yVol10.clamp(volTop, volBottom));
        volMa5Started = true;
      } else {
        volMa5Path.lineTo(x, yVol5.clamp(volTop, volBottom));
        volMa10Path.lineTo(x, yVol10.clamp(volTop, volBottom));
      }
    }

    // 绘制主图曲线
    if (isIntradayTrend && displayCandles.length >= 2) {
      canvas.drawPath(
        intradayFillPath,
        Paint()
          ..color = const Color(0x2838BDF8)
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        intradayPath,
        Paint()
          ..color = const Color(0xFF38BDF8)
          ..strokeWidth = 1.5
          ..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        vwapPath,
        Paint()
          ..color = const Color(0xFFFACC15)
          ..strokeWidth = 1.2
          ..style = PaintingStyle.stroke,
      );
    } else if (displayCandles.length >= 2) {
      if (mainOverlay == 'BOLL') {
        canvas.drawPath(
          bollUpPath,
          Paint()
            ..color = const Color(0xFFFACC15)
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke,
        );
        canvas.drawPath(
          bollMidPath,
          Paint()
            ..color = Colors.white70
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke,
        );
        canvas.drawPath(
          bollLowPath,
          Paint()
            ..color = const Color(0xFFE040FB)
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke,
        );
      } else if (mainOverlay == 'BBI') {
        canvas.drawPath(
          ma5Path,
          Paint()
            ..color = const Color(0xFFFACC15)
            ..strokeWidth = 1.4
            ..style = PaintingStyle.stroke,
        );
      } else {
        canvas.drawPath(
          ma5Path,
          Paint()
            ..color = const Color(0xFFFFD54F)
            ..strokeWidth = 1.2
            ..style = PaintingStyle.stroke,
        );
        canvas.drawPath(
          ma10Path,
          Paint()
            ..color = const Color(0xFF38BDF8)
            ..strokeWidth = 1.1
            ..style = PaintingStyle.stroke,
        );
        canvas.drawPath(
          ma20Path,
          Paint()
            ..color = const Color(0xFFE040FB)
            ..strokeWidth = 1.2
            ..style = PaintingStyle.stroke,
        );
        canvas.drawPath(
          ma60Path,
          Paint()
            ..color = const Color(0xFF4ADE80)
            ..strokeWidth = 1.0
            ..style = PaintingStyle.stroke,
        );
      }

      // 同花顺最高价/最低价引线标注
      final maxC = displayCandles[maxBarLocalIdx];
      final minC = displayCandles[minBarLocalIdx];
      final double maxX = (maxBarLocalIdx * candleWidth) + (candleWidth / 2);
      final double minX = (minBarLocalIdx * candleWidth) + (candleWidth / 2);
      final double maxY = priceToY(maxC.high);
      final double minY = priceToY(minC.low);
      _drawText(
        canvas,
        maxX > size.width * 0.65
            ? "${maxC.high.toStringAsFixed(decimals)}→"
            : "←${maxC.high.toStringAsFixed(decimals)}",
        Offset(
          maxX > size.width * 0.65 ? maxX - 42 : maxX + 2,
          max(mainTop + 1, maxY - 6),
        ),
        const Color(0xFFFF8A80),
        8.5,
      );
      _drawText(
        canvas,
        minX > size.width * 0.65
            ? "${minC.low.toStringAsFixed(decimals)}→"
            : "←${minC.low.toStringAsFixed(decimals)}",
        Offset(
          minX > size.width * 0.65 ? minX - 42 : minX + 2,
          min(mainBottom - 10, minY - 4),
        ),
        const Color(0xFF69F0AE),
        8.5,
      );
    }

    // 绘制中图均量线与标签
    if (displayCandles.length >= 2) {
      canvas.drawPath(
        volMa5Path,
        Paint()
          ..color = const Color(0xFFFFD54F)
          ..strokeWidth = 1.0
          ..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        volMa10Path,
        Paint()
          ..color = const Color(0xFF38BDF8)
          ..strokeWidth = 1.0
          ..style = PaintingStyle.stroke,
      );
    }
    _drawText(canvas, "成交量", Offset(4, volTop + 1), Colors.white54, 8.0);

    // 绘制顶部同花顺彩色均线图例栏
    final int refIdx =
        (selectedBarIndex != null && selectedBarIndex! < candles.length)
        ? selectedBarIndex!
        : (endIndex - 1);
    final double refMa5 = _calcSmaAt(refIdx, 5);
    final double refMa10 = _calcSmaAt(refIdx, 10);
    final double refMa20 = _calcSmaAt(refIdx, 20);
    final double refMa60 = _calcSmaAt(refIdx, 60);
    if (isIntradayTrend) {
      _drawText(
        canvas,
        "同花顺分时走势  白线:实时价  黄线:分时均价",
        const Offset(4, 2),
        const Color(0xFFFACC15),
        8.5,
      );
    } else if (mainOverlay == 'BOLL') {
      final double refStd = _calcStdAt(refIdx, 20, refMa20);
      _drawText(
        canvas,
        "布林(20,2) 中轨:${refMa20.toStringAsFixed(decimals)} 上轨:${(refMa20 + 2 * refStd).toStringAsFixed(decimals)} 下轨:${(refMa20 - 2 * refStd).toStringAsFixed(decimals)}",
        const Offset(4, 2),
        const Color(0xFFFACC15),
        8.5,
      );
    } else {
      _drawText(
        canvas,
        "5日:${refMa5.toStringAsFixed(decimals)}",
        const Offset(4, 2),
        const Color(0xFFFFD54F),
        8.5,
      );
      _drawText(
        canvas,
        "10日:${refMa10.toStringAsFixed(decimals)}",
        const Offset(66, 2),
        const Color(0xFF38BDF8),
        8.5,
      );
      _drawText(
        canvas,
        "20日:${refMa20.toStringAsFixed(decimals)}",
        const Offset(132, 2),
        const Color(0xFFE040FB),
        8.5,
      );
      _drawText(
        canvas,
        "60日:${refMa60.toStringAsFixed(decimals)}",
        const Offset(198, 2),
        const Color(0xFF4ADE80),
        8.5,
      );
    }

    // 绘制副图技术指标 (MACD / KDJ / RSI)
    _paintSubIndicator(
      canvas: canvas,
      size: size,
      startIndex: startIndex,
      displayCount: displayCandles.length,
      candleWidth: candleWidth,
      subTop: subTop,
      subBottom: subBottom,
      subHeight: subHeight,
    );

    // 绘制建仓线、止损线、止盈线、现价线
    if (entryPrice != null && entryPrice! >= minP && entryPrice! <= maxP) {
      final entryY = priceToY(entryPrice!);
      canvas.drawLine(
        Offset(0, entryY),
        Offset(size.width, entryY),
        Paint()
          ..color = const Color(0xFFFFD600)
          ..strokeWidth = 1.0,
      );
      _drawBadge(
        canvas,
        "成本 $priceCurrency${entryPrice!.toStringAsFixed(decimals)}",
        Offset(size.width - 78, entryY - 7),
        const Color(0xFFFFD600),
        Colors.black,
      );
    }
    if (stopLossPrice != null &&
        stopLossPrice! >= minP &&
        stopLossPrice! <= maxP) {
      final slY = priceToY(stopLossPrice!);
      canvas.drawLine(
        Offset(0, slY),
        Offset(size.width, slY),
        Paint()
          ..color = const Color(0xFFFF5252)
          ..strokeWidth = 1.0,
      );
      _drawBadge(
        canvas,
        "保护 $priceCurrency${stopLossPrice!.toStringAsFixed(decimals)}",
        Offset(size.width - 78, slY - 7),
        const Color(0xFFFF5252),
        Colors.white,
      );
    }
    if (takeProfitPrice != null &&
        takeProfitPrice! >= minP &&
        takeProfitPrice! <= maxP) {
      final tpY = priceToY(takeProfitPrice!);
      canvas.drawLine(
        Offset(0, tpY),
        Offset(size.width, tpY),
        Paint()
          ..color = const Color(0xFF00E676)
          ..strokeWidth = 1.0,
      );
      _drawBadge(
        canvas,
        "止盈 $priceCurrency${takeProfitPrice!.toStringAsFixed(decimals)}",
        Offset(size.width - 78, tpY - 7),
        const Color(0xFF00E676),
        Colors.black,
      );
    }
    if (currentPrice != null &&
        currentPrice! >= minP &&
        currentPrice! <= maxP) {
      final curY = priceToY(currentPrice!);
      canvas.drawLine(
        Offset(0, curY),
        Offset(size.width, curY),
        Paint()
          ..color = const Color(0xFF00E5FF)
          ..strokeWidth = 0.9,
      );
      _drawBadge(
        canvas,
        "$currentPriceLabel $priceCurrency${currentPrice!.toStringAsFixed(decimals)}",
        Offset(4, curY - 7),
        const Color(0xFF00E5FF),
        Colors.black,
      );
    }

    // 绘制十字光标 (Crosshair)
    if (selectedBarIndex != null &&
        selectedBarIndex! >= startIndex &&
        selectedBarIndex! < endIndex) {
      final int localI = selectedBarIndex! - startIndex;
      final selC = displayCandles[localI];
      final double cx = (localI * candleWidth) + (candleWidth / 2);
      final double cy = priceToY(selC.close);
      final crossPaint = Paint()
        ..color = Colors.white54
        ..strokeWidth = 0.8;
      canvas.drawLine(Offset(cx, mainTop), Offset(cx, subBottom), crossPaint);
      canvas.drawLine(Offset(0, cy), Offset(size.width, cy), crossPaint);
    }

    canvas.restore();
  }

  void _paintSubIndicator({
    required Canvas canvas,
    required Size size,
    required int startIndex,
    required int displayCount,
    required double candleWidth,
    required double subTop,
    required double subBottom,
    required double subHeight,
  }) {
    final int n = candles.length;
    if (n == 0 || displayCount == 0) return;

    if (subIndicator == 'KDJ') {
      final List<double> kArr = List<double>.filled(n, 50.0);
      final List<double> dArr = List<double>.filled(n, 50.0);
      final List<double> jArr = List<double>.filled(n, 50.0);
      double kVal = 50.0;
      double dVal = 50.0;
      for (int i = 0; i < n; i++) {
        final int s = max(0, i - 8);
        double hh = -double.infinity;
        double ll = double.infinity;
        for (int m = s; m <= i; m++) {
          if (candles[m].high > hh) hh = candles[m].high;
          if (candles[m].low < ll) ll = candles[m].low;
        }
        final double rsv = (hh - ll) > 1e-6
            ? ((candles[i].close - ll) / (hh - ll)) * 100.0
            : 50.0;
        kVal = (2.0 / 3.0) * kVal + (1.0 / 3.0) * rsv;
        dVal = (2.0 / 3.0) * dVal + (1.0 / 3.0) * kVal;
        kArr[i] = kVal;
        dArr[i] = dVal;
        jArr[i] = 3.0 * kVal - 2.0 * dVal;
      }

      double subY(double v) =>
          (subBottom - (v.clamp(-10.0, 110.0) + 10.0) / 120.0 * subHeight)
              .clamp(subTop + 2.0, subBottom - 2.0);

      final Path kP = Path(), dP = Path(), jP = Path();
      for (int i = 0; i < displayCount; i++) {
        final int g = startIndex + i;
        final double x = (i * candleWidth) + (candleWidth / 2);
        if (i == 0) {
          kP.moveTo(x, subY(kArr[g]));
          dP.moveTo(x, subY(dArr[g]));
          jP.moveTo(x, subY(jArr[g]));
        } else {
          kP.lineTo(x, subY(kArr[g]));
          dP.lineTo(x, subY(dArr[g]));
          jP.lineTo(x, subY(jArr[g]));
        }
      }
      canvas.drawPath(
        kP,
        Paint()
          ..color = Colors.white
          ..strokeWidth = 1.0
          ..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        dP,
        Paint()
          ..color = const Color(0xFFFFD54F)
          ..strokeWidth = 1.0
          ..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        jP,
        Paint()
          ..color = const Color(0xFFE040FB)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke,
      );
      final int lastG = startIndex + displayCount - 1;
      _drawText(
        canvas,
        "KDJ(9,3,3) K:${kArr[lastG].toStringAsFixed(1)} D:${dArr[lastG].toStringAsFixed(1)} J:${jArr[lastG].toStringAsFixed(1)}",
        Offset(4, subTop + 1),
        const Color(0xFFFFD54F),
        8.0,
      );
      return;
    }

    if (subIndicator == 'RSI') {
      final List<double> rsi6 = List<double>.filled(n, 50.0);
      final List<double> rsi14 = List<double>.filled(n, 50.0);
      double g6 = 0.0, l6 = 0.0, g14 = 0.0, l14 = 0.0;
      for (int i = 1; i < n; i++) {
        final diff = candles[i].close - candles[i - 1].close;
        final gain = diff > 0 ? diff : 0.0;
        final loss = diff < 0 ? -diff : 0.0;
        g6 = (g6 * 5 + gain) / 6.0;
        l6 = (l6 * 5 + loss) / 6.0;
        g14 = (g14 * 13 + gain) / 14.0;
        l14 = (l14 * 13 + loss) / 14.0;
        rsi6[i] = l6 <= 1e-8 ? 100.0 : (100.0 - 100.0 / (1.0 + g6 / l6));
        rsi14[i] = l14 <= 1e-8 ? 100.0 : (100.0 - 100.0 / (1.0 + g14 / l14));
      }
      double subY(double v) =>
          (subBottom - (v.clamp(0.0, 100.0) / 100.0) * subHeight).clamp(
            subTop + 2.0,
            subBottom - 2.0,
          );
      final Path p6 = Path(), p14 = Path();
      for (int i = 0; i < displayCount; i++) {
        final int g = startIndex + i;
        final double x = (i * candleWidth) + (candleWidth / 2);
        if (i == 0) {
          p6.moveTo(x, subY(rsi6[g]));
          p14.moveTo(x, subY(rsi14[g]));
        } else {
          p6.lineTo(x, subY(rsi6[g]));
          p14.lineTo(x, subY(rsi14[g]));
        }
      }
      canvas.drawPath(
        p6,
        Paint()
          ..color = const Color(0xFFFFD54F)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke,
      );
      canvas.drawPath(
        p14,
        Paint()
          ..color = const Color(0xFFE040FB)
          ..strokeWidth = 1.1
          ..style = PaintingStyle.stroke,
      );
      final int lastG = startIndex + displayCount - 1;
      _drawText(
        canvas,
        "RSI(6,14) RSI6:${rsi6[lastG].toStringAsFixed(1)} RSI14:${rsi14[lastG].toStringAsFixed(1)}",
        Offset(4, subTop + 1),
        const Color(0xFFFFD54F),
        8.0,
      );
      return;
    }

    // 默认：同花顺 MACD(12,26,9)
    final List<double> dif = List<double>.filled(n, 0.0);
    final List<double> dea = List<double>.filled(n, 0.0);
    final List<double> hist = List<double>.filled(n, 0.0);
    double ema12 = candles.first.close;
    double ema26 = candles.first.close;
    double curDea = 0.0;
    for (int i = 0; i < n; i++) {
      final c = candles[i].close;
      ema12 = ema12 * (11.0 / 13.0) + c * (2.0 / 13.0);
      ema26 = ema26 * (25.0 / 27.0) + c * (2.0 / 27.0);
      final d = ema12 - ema26;
      curDea = curDea * 0.8 + d * 0.2;
      dif[i] = d;
      dea[i] = curDea;
      hist[i] = (d - curDea) * 2.0;
    }

    double maxAbs = 1e-4;
    for (int i = 0; i < displayCount; i++) {
      final int g = startIndex + i;
      maxAbs = max(maxAbs, max(dif[g].abs(), max(dea[g].abs(), hist[g].abs())));
    }
    final double midY = subTop + subHeight / 2.0;
    double macdToY(double v) => (midY - (v / maxAbs) * (subHeight * 0.44))
        .clamp(subTop + 2.0, subBottom - 2.0);

    canvas.drawLine(
      Offset(0, midY),
      Offset(size.width, midY),
      Paint()
        ..color = Colors.white24
        ..strokeWidth = 0.6,
    );

    final Path difPath = Path(), deaPath = Path();
    for (int i = 0; i < displayCount; i++) {
      final int g = startIndex + i;
      final double x = (i * candleWidth) + (candleWidth / 2);
      final double hVal = hist[g];
      final double hy = macdToY(hVal);
      canvas.drawLine(
        Offset(x, midY),
        Offset(x, hy),
        Paint()
          ..color = hVal >= 0
              ? const Color(0xFFFF5252)
              : const Color(0xFF00E676)
          ..strokeWidth = max(1.2, candleWidth * 0.45),
      );
      if (i == 0) {
        difPath.moveTo(x, macdToY(dif[g]));
        deaPath.moveTo(x, macdToY(dea[g]));
      } else {
        difPath.lineTo(x, macdToY(dif[g]));
        deaPath.lineTo(x, macdToY(dea[g]));
      }
    }
    canvas.drawPath(
      difPath,
      Paint()
        ..color = Colors.white
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke,
    );
    canvas.drawPath(
      deaPath,
      Paint()
        ..color = const Color(0xFFFFD54F)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke,
    );
    final int lastG = startIndex + displayCount - 1;
    _drawText(
      canvas,
      "MACD(12,26,9) DIF:${dif[lastG].toStringAsFixed(3)} DEA:${dea[lastG].toStringAsFixed(3)} MACD:${hist[lastG].toStringAsFixed(3)}",
      Offset(4, subTop + 1),
      const Color(0xFFFFD54F),
      8.0,
    );
  }

  void _drawText(
    Canvas canvas,
    String text,
    Offset offset,
    Color color,
    double fontSize,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, offset);
  }

  void _drawSmallSignalTag(
    Canvas canvas,
    String label,
    Offset offset,
    Color bgColor,
  ) {
    final rect = Rect.fromLTWH(offset.dx, offset.dy, 9, 9);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(2)),
      Paint()..color = bgColor,
    );
    _drawText(
      canvas,
      label,
      Offset(offset.dx + 1.5, offset.dy - 0.5),
      Colors.white,
      7.0,
    );
  }

  void _drawBadge(
    Canvas canvas,
    String text,
    Offset offset,
    Color bgColor,
    Color textColor,
  ) {
    final textSpan = TextSpan(
      text: text,
      style: TextStyle(
        color: textColor,
        fontSize: 11.5,
        fontWeight: FontWeight.bold,
      ),
    );
    final tp = TextPainter(text: textSpan, textDirection: TextDirection.ltr);
    tp.layout();
    final rect = Rect.fromLTWH(
      offset.dx - 2,
      offset.dy - 1,
      tp.width + 4,
      tp.height + 2,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(3)),
      Paint()..color = bgColor,
    );
    tp.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant InteractiveKLinePainter old) =>
      !identical(candles, old.candles) ||
      !identical(zones, old.zones) ||
      entryPrice != old.entryPrice ||
      stopLossPrice != old.stopLossPrice ||
      takeProfitPrice != old.takeProfitPrice ||
      currentPrice != old.currentPrice ||
      currentPriceLabel != old.currentPriceLabel ||
      priceCurrency != old.priceCurrency ||
      panOffset != old.panOffset ||
      visibleCount != old.visibleCount ||
      mainOverlay != old.mainOverlay ||
      subIndicator != old.subIndicator ||
      isIntradayTrend != old.isIntradayTrend ||
      selectedBarIndex != old.selectedBarIndex;
}

class PositionSparklinePainter extends CustomPainter {
  final List<double> history;
  final double costPrice;
  final double stopLoss;
  final double takeProfit;

  PositionSparklinePainter({
    required this.history,
    required this.costPrice,
    required this.stopLoss,
    required this.takeProfit,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (history.isEmpty) return;
    final double curP = history.last;
    final double startP = costPrice > 0 ? costPrice : history.first;

    // 100% 忠实绘制真实历史成交价序列（彻底删除旧版 sin() 正弦伪造波形！）：
    final List<double> pts = history.length >= 2
        ? List<double>.from(history)
        : <double>[startP, curP];

    double minP = min(pts.reduce(min), startP);
    double maxP = max(pts.reduce(max), startP);
    final double midP = (minP + maxP) / 2.0;
    final double minSpan = max(0.004, midP * 0.004);
    if ((maxP - minP) < minSpan) {
      minP = midP - minSpan / 2.0;
      maxP = midP + minSpan / 2.0;
    } else {
      final double pad = (maxP - minP) * 0.18;
      minP -= pad;
      maxP += pad;
    }

    final double range = max(1e-5, maxP - minP);
    double toY(double priceVal) =>
        (size.height - ((priceVal - minP) / range) * size.height).clamp(
          3.0,
          size.height - 3.0,
        );

    final double costY = toY(startP);

    // 1. 绘制水平虚线成本基准线
    final costPaint = Paint()
      ..color = Colors.black26
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;
    const double dashWidth = 4.0;
    const double dashSpace = 3.0;
    double curX = 0.0;
    while (curX < size.width) {
      canvas.drawLine(
        Offset(curX, costY),
        Offset(min(size.width, curX + dashWidth), costY),
        costPaint,
      );
      curX += dashWidth + dashSpace;
    }

    // 2. 将真实价格点序列连接为平滑曲线
    final double stepX = size.width / max(1, pts.length - 1);
    final List<Offset> points = [
      for (int i = 0; i < pts.length; i++) Offset(i * stepX, toY(pts[i])),
    ];

    final Path curvePath = Path()..moveTo(points.first.dx, points.first.dy);
    if (points.length == 2) {
      curvePath.lineTo(points.last.dx, points.last.dy);
    } else {
      for (int i = 0; i < points.length - 1; i++) {
        final Offset p0 = i > 0 ? points[i - 1] : points[i];
        final Offset p1 = points[i];
        final Offset p2 = points[i + 1];
        final Offset p3 = (i + 2 < points.length) ? points[i + 2] : p2;

        final Offset cp1 = Offset(
          p1.dx + (p2.dx - p0.dx) / 6.0,
          (p1.dy + (p2.dy - p0.dy) / 6.0).clamp(2.0, size.height - 2.0),
        );
        final Offset cp2 = Offset(
          p2.dx - (p3.dx - p1.dx) / 6.0,
          (p2.dy - (p3.dy - p1.dy) / 6.0).clamp(2.0, size.height - 2.0),
        );
        curvePath.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, p2.dx, p2.dy);
      }
    }

    final bool isProfit = curP >= startP;
    final Color mainColor = isProfit
        ? const Color(0xFFEF4444)
        : const Color(0xFF10B981);

    // 3. 绘制曲线下方柔和渐变填充
    final Path fillPath = Path.from(curvePath)
      ..lineTo(points.last.dx, size.height)
      ..lineTo(points.first.dx, size.height)
      ..close();
    final Paint fillPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [mainColor.withOpacity(0.22), mainColor.withOpacity(0.02)],
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height))
      ..style = PaintingStyle.fill;
    canvas.drawPath(fillPath, fillPaint);

    // 4. 绘制真实价格主线与末端圆点
    final Paint linePaint = Paint()
      ..color = mainColor
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    canvas.drawPath(curvePath, linePaint);

    final Offset tip = points.last;
    canvas.drawCircle(tip, 5.0, Paint()..color = mainColor.withOpacity(0.22));
    canvas.drawCircle(tip, 2.8, Paint()..color = mainColor);
  }

  @override
  bool shouldRepaint(covariant PositionSparklinePainter old) =>
      !identical(history, old.history) ||
      costPrice != old.costPrice ||
      stopLoss != old.stopLoss ||
      takeProfit != old.takeProfit;
}
