import '../account/local_broker_controller.dart';
import '../broker_adapter.dart';
import '../market_models.dart';

class LocalAutoBrokerAdapter implements BaseBrokerAdapter {
  final LocalBrokerController controller;
  final List<PositionItem> _memoryPositions = [];
  final Set<String> _submittedOrderIds = {};
  double _lastKnownCash = 0.0;

  LocalAutoBrokerAdapter({LocalBrokerController? controller})
      : controller = controller ?? LocalBrokerController();

  @override
  Future<OrderResult> submitOrder(TradeOrder order) async {
    if (!order.isValid) {
      return OrderResult(
        success: false,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.rejected,
        message: '本机全自动委托参数无效',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    }
    if (_submittedOrderIds.contains(order.clientOrderId)) {
      return OrderResult(
        success: true,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.submitted,
        message: '该委托编号已提交（幂等拦截重复下单）',
        executedPrice: order.price,
        executedShares: order.shares,
        fee: 0,
      );
    }
    final side = order.action == OrderAction.buy ? 'buy' : 'sell';
    try {
      await controller.submitAutoOrder(
        clientOrderId: order.clientOrderId,
        symbol: order.symbol,
        side: side,
        shares: order.shares,
        price: order.price,
      );
      _submittedOrderIds.add(order.clientOrderId);
      return OrderResult(
        success: true,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.submitted,
        message: controller.status,
        executedPrice: order.price,
        executedShares: order.shares,
        fee: 0,
      );
    } catch (error) {
      return OrderResult(
        success: false,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.rejected,
        message: '本机全自动执行失败: $error',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    }
  }

  Future<Map<String, dynamic>> cancelAllOrders() async {
    final ok = await controller.cancelPendingOrder();
    return {
      'status': ok ? 'ok' : 'not_triggered',
      'cancelled': ok,
      'message': controller.status,
    };
  }

  Future<Map<String, dynamic>> readSnapshot() =>
      controller.readAccountSnapshot();

  static double? _parseCashText(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^0-9.\-]'), '');
    if (cleaned.isEmpty) return null;
    final value = double.tryParse(cleaned);
    if (value == null || !value.isFinite || value < 0) return null;
    return value;
  }

  @override
  Future<AccountInfo> queryAccount() async {
    final snap = await controller.readAccountSnapshot();
    final cashText = snap['availableCashText']?.toString() ?? '';
    final parsedCash = _parseCashText(cashText);
    if (parsedCash != null) {
      _lastKnownCash = parsedCash;
    }
    final marketValue = _memoryPositions.fold<double>(
      0.0,
      (sum, item) => sum + item.marketValue,
    );
    final equity = _lastKnownCash + marketValue;
    return AccountInfo(
      initialCapital: equity,
      availableCash: _lastKnownCash,
      marketValue: marketValue,
      totalEquity: equity,
      floatingPnl: 0.0,
      realizedPnl: 0.0,
      todayPnl: 0.0,
      isCircuitBreakerActive: false,
      circuitBreakerReason: snap['status']?.toString() ?? '本机同花顺协同',
      isLedgerConsistent: true,
    );
  }

  @override
  Future<List<PositionItem>> queryPositions() async =>
      List<PositionItem>.from(_memoryPositions);

  @override
  Future<bool> isCircuitBreakerTriggered() async => false;

  @override
  void syncPositionsMemory(List<PositionItem> positions) {
    _memoryPositions
      ..clear()
      ..addAll(positions);
  }
}
