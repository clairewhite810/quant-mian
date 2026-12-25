import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../account/local_broker_controller.dart';
import '../broker_adapter.dart';
import '../market_models.dart';
import 'live_api_broker_adapter.dart';
import 'local_auto_broker_adapter.dart';

const String kExecutionModePrefsKey = 'quant_execution_mode_v1';

enum TradingExecutionMode {
  paper,
  semiAutoLocal,
  fullAutoLiveApi,
  fullAutoLocalApp;

  String get label => switch (this) {
        TradingExecutionMode.paper => '模拟盘演练',
        TradingExecutionMode.semiAutoLocal => '半自动本地同花顺草稿',
        TradingExecutionMode.fullAutoLiveApi => '全自动实盘API直连',
        TradingExecutionMode.fullAutoLocalApp => '全自动本机同花顺托管',
      };

  static TradingExecutionMode fromStorage(String? raw) {
    for (final mode in TradingExecutionMode.values) {
      if (mode.name == raw) return mode;
    }
    return TradingExecutionMode.paper;
  }
}

class BrokerRouter implements BaseBrokerAdapter {
  static final BrokerRouter instance = BrokerRouter._();

  final BaseBrokerAdapter _paperAdapter;
  final LiveApiBrokerAdapter _liveApiAdapter;
  final LocalAutoBrokerAdapter _localAutoAdapter;
  final LocalBrokerController _localController;

  final ValueNotifier<TradingExecutionMode> modeNotifier;

  BrokerRouter._({
    BaseBrokerAdapter? paperAdapter,
    LiveApiBrokerAdapter? liveApiAdapter,
    LocalAutoBrokerAdapter? localAutoAdapter,
    LocalBrokerController? localController,
    TradingExecutionMode initialMode = TradingExecutionMode.paper,
  }) : this._internal(
          paperAdapter: paperAdapter ?? PaperTradingAdapter.instance,
          liveApiAdapter: liveApiAdapter ?? LiveApiBrokerAdapter(),
          localController: localController ??
              localAutoAdapter?.controller ??
              LocalBrokerController(),
          localAutoAdapter: localAutoAdapter,
          initialMode: initialMode,
        );

  BrokerRouter._internal({
    required BaseBrokerAdapter paperAdapter,
    required LiveApiBrokerAdapter liveApiAdapter,
    required LocalBrokerController localController,
    LocalAutoBrokerAdapter? localAutoAdapter,
    required TradingExecutionMode initialMode,
  })  : _paperAdapter = paperAdapter,
        _liveApiAdapter = liveApiAdapter,
        _localController = localController,
        _localAutoAdapter = localAutoAdapter ??
            LocalAutoBrokerAdapter(controller: localController),
        modeNotifier = ValueNotifier<TradingExecutionMode>(initialMode);

  BrokerRouter.forTesting({
    required BaseBrokerAdapter paperAdapter,
    required LiveApiBrokerAdapter liveApiAdapter,
    required LocalAutoBrokerAdapter localAutoAdapter,
    LocalBrokerController? localController,
    TradingExecutionMode initialMode = TradingExecutionMode.paper,
  })  : _paperAdapter = paperAdapter,
        _liveApiAdapter = liveApiAdapter,
        _localAutoAdapter = localAutoAdapter,
        _localController = localController ?? localAutoAdapter.controller,
        modeNotifier = ValueNotifier<TradingExecutionMode>(initialMode);

  TradingExecutionMode get mode => modeNotifier.value;

  LiveApiBrokerAdapter get liveApiAdapter => _liveApiAdapter;
  LocalAutoBrokerAdapter get localAutoAdapter => _localAutoAdapter;
  LocalBrokerController get localController => _localController;

  bool get isLiveAutoMode =>
      mode == TradingExecutionMode.fullAutoLiveApi ||
      mode == TradingExecutionMode.fullAutoLocalApp;

  Future<TradingExecutionMode> loadMode() async {
    final prefs = await SharedPreferences.getInstance();
    final loaded =
        TradingExecutionMode.fromStorage(prefs.getString(kExecutionModePrefsKey));
    modeNotifier.value = loaded;
    await _liveApiAdapter.loadConfig();
    return loaded;
  }

  Future<void> setMode(TradingExecutionMode next) async {
    modeNotifier.value = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kExecutionModePrefsKey, next.name);
  }

  BaseBrokerAdapter get _activeAdapter {
    switch (mode) {
      case TradingExecutionMode.paper:
      case TradingExecutionMode.semiAutoLocal:
        return _paperAdapter;
      case TradingExecutionMode.fullAutoLiveApi:
        return _liveApiAdapter;
      case TradingExecutionMode.fullAutoLocalApp:
        return _localAutoAdapter;
    }
  }

  @override
  Future<OrderResult> submitOrder(TradeOrder order) async {
    if (mode == TradingExecutionMode.semiAutoLocal) {
      final side = order.action == OrderAction.buy ? 'buy' : 'sell';
      try {
        await _localController.prepareDraft(
          symbol: order.symbol,
          side: side,
          shares: order.shares,
          price: order.price,
        );
        return OrderResult(
          success: true,
          clientOrderId: order.clientOrderId,
          status: OrderStatus.pending,
          message: '半自动草稿已填单至同花顺，等待人工核对提交',
          executedPrice: 0,
          executedShares: 0,
          fee: 0,
        );
      } catch (error) {
        return OrderResult(
          success: false,
          clientOrderId: order.clientOrderId,
          status: OrderStatus.rejected,
          message: '半自动草稿生成失败: $error',
          executedPrice: 0,
          executedShares: 0,
          fee: 0,
        );
      }
    }
    return _activeAdapter.submitOrder(order);
  }

  @override
  Future<List<PositionItem>> queryPositions() => _activeAdapter.queryPositions();

  @override
  Future<AccountInfo> queryAccount() => _activeAdapter.queryAccount();

  @override
  Future<bool> isCircuitBreakerTriggered() =>
      _activeAdapter.isCircuitBreakerTriggered();

  @override
  void syncPositionsMemory(List<PositionItem> positions) {
    _activeAdapter.syncPositionsMemory(positions);
  }

  Future<Map<String, dynamic>> emergencyCancelAll() async {
    switch (mode) {
      case TradingExecutionMode.fullAutoLiveApi:
        return _liveApiAdapter.cancelAllOrders();
      case TradingExecutionMode.fullAutoLocalApp:
      case TradingExecutionMode.semiAutoLocal:
        return _localAutoAdapter.cancelAllOrders();
      case TradingExecutionMode.paper:
        return {'status': 'ok', 'cancelled_count': 0, 'mode': 'paper'};
    }
  }
}
