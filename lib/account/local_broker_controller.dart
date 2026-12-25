import 'package:flutter/services.dart';

import '../market_models.dart';
import '../market_data_service.dart';

class LocalBrokerController {
  final MethodChannel channel;
  final DateTime Function() clock;
  final Future<MarketStockItem?> Function(String) quoteProvider;
  Map<String, dynamic> state = {};
  LocalBrokerController({
    this.channel = const MethodChannel('com.quant.terminal/keep_alive'),
    DateTime Function()? clock,
    Future<MarketStockItem?> Function(String)? quoteProvider,
  })  : clock = clock ?? DateTime.now,
        quoteProvider = quoteProvider ??
            MarketDataService.instance.fetchSingleStockRealtimeQuote;
  String get status => state['status']?.toString() ?? '等待本机检测';
  bool get connected => state['accessibilityConnected'] == true;
  bool get installed => state['installed'] == true;
  bool get monitoring => state['monitoring'] == true;
  bool get autoMode => state['autoMode'] == true;
  bool hasField(String side, String role) {
    final fields = state['fields'];
    return fields is List && fields.contains('${side}_$role');
  }

  bool readyFor(String side) =>
      monitoring &&
      connected &&
      ['code', 'price', 'quantity'].every((role) => hasField(side, role));

  bool fullAutoReadyFor(String side) =>
      autoMode && readyFor(side) && hasField(side, 'submit');

  Future<void> refresh() async {
    try {
      state = Map<String, dynamic>.from(
        await channel.invokeMethod<Map>('localBrokerState') ?? {},
      );
    } on MissingPluginException {
      state = {'status': '本地协同仅支持安装后的Android版本'};
    }
  }

  Future<void> command(String method, [Map<String, dynamic>? args]) async {
    await channel.invokeMethod<Object>('localBroker$method', args);
    await refresh();
  }

  Future<void> bind(String role, String side) =>
      command('Bind', {'role': role, 'side': side});

  Future<void> setAutoMode(bool enabled) =>
      command('SetAutoMode', {'enabled': enabled});

  Future<bool> cancelPendingOrder() async {
    try {
      final result =
          await channel.invokeMethod<bool>('localBrokerCancelPending');
      await refresh();
      return result == true;
    } on MissingPluginException {
      return false;
    }
  }

  Future<Map<String, dynamic>> readAccountSnapshot() async {
    try {
      final raw =
          await channel.invokeMethod<Map>('localBrokerReadSnapshot') ?? {};
      return Map<String, dynamic>.from(raw);
    } on MissingPluginException {
      return {
        'availableCashText': '',
        'timestamp': clock().millisecondsSinceEpoch,
        'status': '本地协同仅支持安装后的Android版本',
      };
    }
  }

  static bool _isSupportedSymbol(String symbol) {
    if (RegExp(r'^[036]\d{5}$').hasMatch(symbol)) return true;
    return RegExp(r'^[15]\d{5}$').hasMatch(symbol) &&
        (symbol.startsWith('51') ||
            symbol.startsWith('159') ||
            symbol.startsWith('588') ||
            symbol.startsWith('56') ||
            symbol.startsWith('15'));
  }

  void _validateOrderArgs({
    required String symbol,
    required String side,
    required int shares,
    required double price,
    double? maxNotional,
  }) {
    if (!_isSupportedSymbol(symbol) ||
        !['buy', 'sell'].contains(side) ||
        shares <= 0 ||
        shares % 100 != 0 ||
        !price.isFinite ||
        price <= 0 ||
        (maxNotional != null &&
            (!maxNotional.isFinite ||
                maxNotional <= 0 ||
                price * shares > maxNotional)) ||
        (side == 'buy' && symbol.startsWith('688') && shares < 200)) {
      throw StateError('代码、方向、手数或单笔金额上限不符合要求');
    }
  }

  Future<void> _validateLiveMarketWindow({
    required String symbol,
    required String side,
    required double price,
  }) async {
    if (!_allowsDraft(symbol, side)) {
      throw StateError('市场休市或已进入收盘前暂停新开仓时段');
    }
    final quote = await quoteProvider(symbol);
    if (quote == null ||
        quote.code != symbol ||
        !const MarketDataValidator()
            .validateQuote(
              quote,
              now: clock(),
              requireLiveSource: true,
              maxAge: const Duration(seconds: 60),
            )
            .accepted ||
        (price / quote.price - 1).abs() > .015) {
      throw StateError('行情过期或限价偏离现价超过1.5%，请重新核对');
    }
    if (!_allowsDraft(symbol, side)) {
      throw StateError('行情返回时已进入休市或尾盘窗口，草稿已取消');
    }
  }

  Future<void> prepareDraft({
    required String symbol,
    required String side,
    required int shares,
    required double price,
    double? maxNotional,
  }) async {
    _validateOrderArgs(
      symbol: symbol,
      side: side,
      shares: shares,
      price: price,
      maxNotional: maxNotional,
    );
    await _validateLiveMarketWindow(symbol: symbol, side: side, price: price);
    await command('Prepare', {
      'id': 'DRAFT_${clock().microsecondsSinceEpoch}',
      'symbol': symbol,
      'side': side,
      'shares': shares,
      'price': price.toString(),
      'maxNotional': maxNotional?.toString() ?? 'UNLIMITED',
    });
  }

  Future<void> submitAutoOrder({
    required String clientOrderId,
    required String symbol,
    required String side,
    required int shares,
    required double price,
    double? maxNotional,
  }) async {
    if (clientOrderId.trim().isEmpty) {
      throw StateError('委托编号不能为空');
    }
    _validateOrderArgs(
      symbol: symbol,
      side: side,
      shares: shares,
      price: price,
      maxNotional: maxNotional,
    );
    await _validateLiveMarketWindow(symbol: symbol, side: side, price: price);
    await command('AutoSubmit', {
      'id': clientOrderId.trim(),
      'symbol': symbol,
      'side': side,
      'shares': shares,
      'price': price.toString(),
      'maxNotional': maxNotional?.toString() ?? 'UNLIMITED',
      'autoSubmit': true,
    });
  }

  bool _allowsDraft(String symbol, String side) {
    final session = MarketTradingStatus.sessionFor(
      MarketRules.resolveRegion(symbol),
      now: clock(),
    );
    return session.open &&
        (side != 'buy' || session.minutesToClose > IntradayPolicy.stopOpeningMinutes);
  }
}
