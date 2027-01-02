import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../broker_adapter.dart';
import '../market_models.dart';

const String kLiveApiBrokerConfigPrefsKey = 'quant_live_api_broker_config_v1';

class LiveApiBrokerConfig {
  final String baseUrl;
  final String apiKey;
  final String apiSecret;
  final int timeoutSeconds;
  final int autoCancelTimeoutSeconds;
  final String channelLabel;

  const LiveApiBrokerConfig({
    this.baseUrl = '',
    this.apiKey = '',
    this.apiSecret = '',
    this.timeoutSeconds = 10,
    this.autoCancelTimeoutSeconds = 15,
    this.channelLabel = 'QMT/PTrade/IBKR/CTP',
  });

  bool get isConfigured => baseUrl.trim().isNotEmpty;

  String get normalizedBaseUrl {
    final trimmed = baseUrl.trim();
    if (trimmed.endsWith('/')) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  LiveApiBrokerConfig copyWith({
    String? baseUrl,
    String? apiKey,
    String? apiSecret,
    int? timeoutSeconds,
    int? autoCancelTimeoutSeconds,
    String? channelLabel,
  }) {
    return LiveApiBrokerConfig(
      baseUrl: baseUrl ?? this.baseUrl,
      apiKey: apiKey ?? this.apiKey,
      apiSecret: apiSecret ?? this.apiSecret,
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      autoCancelTimeoutSeconds:
          autoCancelTimeoutSeconds ?? this.autoCancelTimeoutSeconds,
      channelLabel: channelLabel ?? this.channelLabel,
    );
  }

  Map<String, dynamic> toJson() => {
        'baseUrl': baseUrl,
        'apiKey': apiKey,
        'apiSecret': apiSecret,
        'timeoutSeconds': timeoutSeconds,
        'autoCancelTimeoutSeconds': autoCancelTimeoutSeconds,
        'channelLabel': channelLabel,
      };

  factory LiveApiBrokerConfig.fromJson(Map<String, dynamic> json) {
    return LiveApiBrokerConfig(
      baseUrl: json['baseUrl']?.toString() ?? '',
      apiKey: json['apiKey']?.toString() ?? '',
      apiSecret: json['apiSecret']?.toString() ?? '',
      timeoutSeconds: (json['timeoutSeconds'] as num?)?.toInt() ?? 10,
      autoCancelTimeoutSeconds:
          (json['autoCancelTimeoutSeconds'] as num?)?.toInt() ?? 15,
      channelLabel: json['channelLabel']?.toString().isNotEmpty == true
          ? json['channelLabel'].toString()
          : 'QMT/PTrade/IBKR/CTP',
    );
  }

  static Future<LiveApiBrokerConfig> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kLiveApiBrokerConfigPrefsKey);
    if (raw == null || raw.trim().isEmpty) {
      return const LiveApiBrokerConfig();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return LiveApiBrokerConfig.fromJson(decoded);
      }
      if (decoded is Map) {
        return LiveApiBrokerConfig.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {
      // Fallback to default config if persisted data is malformed.
    }
    return const LiveApiBrokerConfig();
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kLiveApiBrokerConfigPrefsKey, jsonEncode(toJson()));
  }
}

class LiveApiBrokerAdapter implements BaseBrokerAdapter {
  LiveApiBrokerConfig _config;
  final http.Client _client;
  final DateTime Function() _clock;
  final Duration _pollInterval;
  final List<PositionItem> _memoryPositions = [];
  AccountInfo? _lastAccount;
  bool _circuitBreakerActive = false;
  String _gatewayMode = 'unknown';
  bool _isGatewayRealBroker = false;

  LiveApiBrokerAdapter({
    LiveApiBrokerConfig? config,
    http.Client? client,
    DateTime Function()? clock,
    Duration pollInterval = const Duration(seconds: 1),
  })  : _config = config ?? const LiveApiBrokerConfig(),
        _client = client ?? http.Client(),
        _clock = clock ?? DateTime.now,
        _pollInterval = pollInterval;

  LiveApiBrokerConfig get config => _config;
  List<PositionItem> get cachedPositions => List.unmodifiable(_memoryPositions);
  String get gatewayMode => _gatewayMode;
  bool get isGatewayRealBroker => _isGatewayRealBroker;

  void updateConfig(LiveApiBrokerConfig next) {
    _config = next;
  }

  Future<LiveApiBrokerConfig> loadConfig() async {
    _config = await LiveApiBrokerConfig.load();
    return _config;
  }

  Future<void> saveConfig(LiveApiBrokerConfig next) async {
    _config = next;
    await next.save();
  }

  Map<String, String> _signedHeaders(
    String method,
    String path, {
    String body = '',
  }) {
    final timestamp = (_clock().toUtc().millisecondsSinceEpoch ~/ 1000).toString();
    final signedPath = _uri(path).path;
    final payload = '$timestamp:${method.toUpperCase()}:$signedPath:$body';
    final keyBytes = utf8.encode(_config.apiSecret);
    final signature =
        Hmac(sha256, keyBytes).convert(utf8.encode(payload)).toString();
    return {
      'Content-Type': 'application/json',
      'X-API-Key': _config.apiKey,
      'X-Quant-Timestamp': timestamp,
      'X-Quant-Signature': signature,
    };
  }

  Uri _uri(String path) {
    if (!_config.isConfigured) {
      throw StateError('实盘 API 网关地址未配置');
    }
    return Uri.parse('${_config.normalizedBaseUrl}$path');
  }

  Duration get _timeout => Duration(
        seconds: _config.timeoutSeconds > 0 ? _config.timeoutSeconds : 10,
      );

  static OrderStatus _parseStatus(String? raw) {
    switch ((raw ?? '').toLowerCase()) {
      case 'filled':
        return OrderStatus.filled;
      case 'partially_filled':
      case 'partiallyfilled':
        return OrderStatus.partiallyFilled;
      case 'submitted':
      case 'accepted':
        return OrderStatus.submitted;
      case 'pending':
        return OrderStatus.pending;
      case 'cancelled':
      case 'canceled':
        return OrderStatus.cancelled;
      default:
        return OrderStatus.rejected;
    }
  }

  static String _decodeBody(http.Response response) =>
      utf8.decode(response.bodyBytes, allowMalformed: true);

  @override
  Future<OrderResult> submitOrder(TradeOrder order) async {
    if (!order.isValid) {
      return OrderResult(
        success: false,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.rejected,
        message: '无效的实盘委托参数',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    }
    const path = '/v1/broker/orders';
    final isBuy = order.action == OrderAction.buy;
    final isOpenOffset = order.offset == OrderOffsetFlag.open;
    final validPair =
        (order.side == PositionSide.long &&
            ((isOpenOffset && isBuy) || (!isOpenOffset && !isBuy))) ||
        (order.side == PositionSide.short &&
            ((isOpenOffset && !isBuy) || (!isOpenOffset && isBuy)));
    if (!validPair) {
      return OrderResult(
        success: false,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.rejected,
        message:
            '实盘委托方向与开平标志冲突(${order.action.name}/${order.side.name}/${order.offset.name})',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    }
    final bodyMap = {
      'client_order_id': order.clientOrderId,
      'symbol': order.symbol,
      'name': order.name,
      'action': isBuy ? 'buy' : 'sell',
      'side': order.side == PositionSide.short ? 'short' : 'long',
      'offset': order.offset == OrderOffsetFlag.closeToday
          ? 'close_today'
          : order.offset.name,
      'price': order.price,
      'shares': order.shares,
      'contract_multiplier': order.contractMultiplier,
      'conviction_tier': order.slotType,
      'reason': order.reasonSnapshot,
    };
    final body = jsonEncode(bodyMap);
    try {
      final response = await _client
          .post(
            _uri(path),
            headers: _signedHeaders('POST', path, body: body),
            body: body,
          )
          .timeout(_timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return OrderResult(
          success: false,
          clientOrderId: order.clientOrderId,
          status: OrderStatus.rejected,
          message: '实盘网关拒绝(${response.statusCode}): ${_decodeBody(response)}',
          executedPrice: 0,
          executedShares: 0,
          fee: 0,
        );
      }
      final data =
          Map<String, dynamic>.from(jsonDecode(_decodeBody(response)) as Map);
      final orderId = data['order_id']?.toString() ?? '';
      var result = _resultFromOrderPayload(data, order.clientOrderId);
      if ((result.status == OrderStatus.submitted ||
              result.status == OrderStatus.pending ||
              result.status == OrderStatus.partiallyFilled) &&
          orderId.isNotEmpty) {
        result = await _awaitFillOrAutoCancel(
          orderId: orderId,
          clientOrderId: result.clientOrderId,
          initial: result,
        );
      }
      return result;
    } catch (error) {
      return OrderResult(
        success: false,
        clientOrderId: order.clientOrderId,
        status: OrderStatus.rejected,
        message: '实盘委托请求异常: $error',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    }
  }

  OrderResult _resultFromOrderPayload(
    Map<String, dynamic> data,
    String fallbackClientOrderId,
  ) {
    final status = _parseStatus(data['status']?.toString());
    final executedPrice = (data['executed_price'] as num?)?.toDouble() ?? 0.0;
    final executedShares = (data['executed_shares'] as num?)?.toInt() ?? 0;
    final fee = (data['fee'] as num?)?.toDouble() ?? 0.0;
    final filledOk = (status == OrderStatus.filled ||
            status == OrderStatus.partiallyFilled) &&
        executedShares > 0 &&
        executedPrice > 0;
    return OrderResult(
      success: filledOk,
      clientOrderId:
          data['client_order_id']?.toString() ?? fallbackClientOrderId,
      status: status,
      message: data['message']?.toString() ?? status.name,
      executedPrice: executedPrice,
      executedShares: executedShares,
      fee: fee,
    );
  }

  Future<OrderResult> queryOrder(
    String orderId, {
    String fallbackClientOrderId = '',
  }) async {
    final path = '/v1/broker/orders/${Uri.encodeComponent(orderId)}';
    final response = await _client
        .get(_uri(path), headers: _signedHeaders('GET', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('查询实盘委托状态失败(${response.statusCode})');
    }
    final data =
        Map<String, dynamic>.from(jsonDecode(_decodeBody(response)) as Map);
    return _resultFromOrderPayload(data, fallbackClientOrderId);
  }

  Future<OrderResult> _awaitFillOrAutoCancel({
    required String orderId,
    required String clientOrderId,
    required OrderResult initial,
  }) async {
    final timeoutSecs = _config.autoCancelTimeoutSeconds > 0
        ? _config.autoCancelTimeoutSeconds
        : 15;
    final maxPolls =
        (_pollInterval.inMilliseconds > 0
                ? (timeoutSecs * 1000) ~/ _pollInterval.inMilliseconds
                : 15)
            .clamp(1, 30);
    var latest = initial;
    for (int i = 0; i < maxPolls; i++) {
      if (_pollInterval > Duration.zero) {
        await Future<void>.delayed(_pollInterval);
      }
      try {
        latest = await queryOrder(
          orderId,
          fallbackClientOrderId: clientOrderId,
        );
      } catch (_) {
        continue;
      }
      if (latest.status == OrderStatus.filled) {
        return latest;
      }
      if (latest.status == OrderStatus.cancelled ||
          latest.status == OrderStatus.rejected) {
        if (latest.executedShares > 0 && latest.executedPrice > 0) {
          return OrderResult(
            success: true,
            clientOrderId: latest.clientOrderId,
            status: OrderStatus.partiallyFilled,
            message: latest.message,
            executedPrice: latest.executedPrice,
            executedShares: latest.executedShares,
            fee: latest.fee,
          );
        }
        return latest;
      }
    }
    try {
      final cancelData = await cancelOrder(orderId);
      var reconciled = _resultFromOrderPayload(cancelData, clientOrderId);
      if (reconciled.status == OrderStatus.filled &&
          reconciled.executedShares > 0 &&
          reconciled.executedPrice > 0) {
        return reconciled;
      }
      if (reconciled.executedShares <= 0 && latest.executedShares > 0) {
        try {
          reconciled = await queryOrder(
            orderId,
            fallbackClientOrderId: clientOrderId,
          );
        } catch (_) {
          reconciled = latest;
        }
      }
      final best = reconciled.executedShares >= latest.executedShares
          ? reconciled
          : latest;
      if (best.status == OrderStatus.filled &&
          best.executedShares > 0 &&
          best.executedPrice > 0) {
        return best;
      }
      if (best.executedShares > 0 && best.executedPrice > 0) {
        return OrderResult(
          success: true,
          clientOrderId: clientOrderId,
          status: OrderStatus.partiallyFilled,
          message: '委托超时已撤余单，部分成交 ${best.executedShares} 股',
          executedPrice: best.executedPrice,
          executedShares: best.executedShares,
          fee: best.fee,
        );
      }
      return OrderResult(
        success: false,
        clientOrderId: clientOrderId,
        status: OrderStatus.cancelled,
        message: '委托超时未成交（${timeoutSecs}秒），已自动撤单',
        executedPrice: 0,
        executedShares: 0,
        fee: 0,
      );
    } catch (error) {
      // Broker may reject cancel because the order filled during the cancel race.
      try {
        final finalState = await queryOrder(
          orderId,
          fallbackClientOrderId: clientOrderId,
        );
        if (finalState.status == OrderStatus.filled &&
            finalState.executedShares > 0 &&
            finalState.executedPrice > 0) {
          return finalState;
        }
        if (finalState.executedShares > latest.executedShares) {
          latest = finalState;
        }
      } catch (_) {}
      final hasPartial = latest.executedShares > 0 && latest.executedPrice > 0;
      return OrderResult(
        success: hasPartial,
        clientOrderId: clientOrderId,
        status: hasPartial ? OrderStatus.partiallyFilled : OrderStatus.submitted,
        message: hasPartial
            ? '部分成交 ${latest.executedShares} 股但余单撤单异常，请人工核对券商端: $error'
            : '委托挂单超时且自动撤单异常，请人工核对券商端: $error',
        executedPrice: hasPartial ? latest.executedPrice : 0,
        executedShares: hasPartial ? latest.executedShares : 0,
        fee: hasPartial ? latest.fee : 0,
      );
    }
  }

  @override
  Future<List<PositionItem>> queryPositions() async {
    const path = '/v1/broker/positions';
    final response = await _client
        .get(_uri(path), headers: _signedHeaders('GET', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('查询实盘持仓失败(${response.statusCode})');
    }
    final decoded = jsonDecode(_decodeBody(response));
    final list = decoded is List
        ? decoded
        : (decoded is Map && decoded['positions'] is List
              ? decoded['positions'] as List
              : const []);
    final now = _clock();
    final previousBySymbol = {
      for (final p in _memoryPositions) p.symbol.toUpperCase(): p,
    };
    final positions = <PositionItem>[];
    for (final item in list) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final shares = (map['shares'] as num?)?.toInt() ?? 0;
      if (shares <= 0) continue;
      final symbol = map['symbol']?.toString() ?? '';
      final isDeriv = MarketRules.isDerivative(symbol);
      final availableShares = (map['available_shares'] as num?)?.toInt() ?? shares;
      final hands = isDeriv ? shares : (shares / 100).round().clamp(1, 1 << 30);
      final reservedHands = isDeriv
          ? (shares - availableShares).clamp(0, shares)
          : ((shares - availableShares).clamp(0, shares) / 100).floor();
      final costPrice = (map['cost_price'] as num?)?.toDouble() ?? 0.0;
      final prev = previousBySymbol[symbol.toUpperCase()];
      final rawCurrent = (map['current_price'] as num?)?.toDouble();
      final currentPrice = (rawCurrent != null && rawCurrent > 0)
          ? rawCurrent
          : (prev != null && prev.currentPrice > 0 ? prev.currentPrice : costPrice);
      final name = map['name']?.toString().isNotEmpty == true
          ? map['name'].toString()
          : symbol;
      final sideStr = map['side']?.toString() ?? 'long';
      final posSide = sideStr == 'short' ? PositionSide.short : PositionSide.long;
      final multiplier =
          (map['contract_multiplier'] as num?)?.toDouble() ??
          prev?.contractMultiplier ??
          1.0;
      final remoteAtr = (map['atr'] as num?)?.toDouble();
      final preservedAtr =
          (remoteAtr != null && remoteAtr > 0) ? remoteAtr : (prev?.atr ?? 0.0);
      final parsedBuyTime = DateTime.tryParse(
        map['buy_time']?.toString() ?? map['open_time']?.toString() ?? '',
      );
      final DateTime preservedBuyTime;
      if (parsedBuyTime != null) {
        preservedBuyTime = parsedBuyTime.toUtc();
      } else if (prev != null) {
        preservedBuyTime = prev.buyTime;
      } else if (availableShares >= shares && !MarketRules.isTPlusZero(symbol)) {
        // Broker reports T+1 shares already sellable today -> bought on prior session.
        preservedBuyTime = now.toUtc().subtract(const Duration(days: 1));
      } else {
        preservedBuyTime = now.toUtc();
      }
      final prevHigh = prev?.highestPriceSinceBuy ?? currentPrice;
      final prevLow = prev?.lowestPriceSinceBuy ?? currentPrice;
      final remoteHigh = (map['highest_price'] as num?)?.toDouble();
      final highest = [
        currentPrice,
        prevHigh,
        if (remoteHigh != null && remoteHigh > 0) remoteHigh,
      ].reduce((a, b) => a > b ? a : b);
      final lowest = currentPrice < prevLow ? currentPrice : prevLow;
      final history = List<double>.from(prev?.priceHistory ?? const []);
      if (currentPrice > 0 && (history.isEmpty || history.last != currentPrice)) {
        history.add(currentPrice);
        if (history.length > 40) history.removeRange(0, history.length - 40);
      }
      positions.add(
        PositionItem(
          symbol: symbol,
          name: name,
          costPrice: costPrice,
          currentPrice: currentPrice,
          amount: hands,
          reservedHands: reservedHands,
          entryFeeRemaining: prev?.entryFeeRemaining,
          buyTime: preservedBuyTime,
          atr: preservedAtr,
          highestPriceSinceBuy: highest,
          lowestPriceSinceBuy: lowest,
          priceHistory: history,
          side: posSide,
          contractMultiplier: multiplier > 0 ? multiplier : 1.0,
          slotType: posSide == PositionSide.short ? '实盘空头仓' : '实盘直连仓',
        ),
      );
    }
    syncPositionsMemory(positions);
    return positions;
  }

  @override
  Future<AccountInfo> queryAccount() async {
    const path = '/v1/broker/account';
    final response = await _client
        .get(_uri(path), headers: _signedHeaders('GET', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('查询实盘账户失败(${response.statusCode})');
    }
    final data =
        Map<String, dynamic>.from(jsonDecode(_decodeBody(response)) as Map);
    _gatewayMode = data['gateway_mode']?.toString() ?? 'unknown';
    _isGatewayRealBroker = data['is_live_broker'] == true;
    final initialCapital = (data['initial_capital'] as num?)?.toDouble() ?? 0.0;
    final availableCash = (data['available_cash'] as num?)?.toDouble() ?? 0.0;
    final marketValue = (data['market_value'] as num?)?.toDouble() ?? 0.0;
    final totalEquity =
        (data['total_equity'] as num?)?.toDouble() ?? (availableCash + marketValue);
    final realizedPnl = (data['realized_pnl'] as num?)?.toDouble() ?? 0.0;
    final todayPnl = (data['today_pnl'] as num?)?.toDouble() ?? 0.0;
    final floatingPnl = totalEquity - initialCapital - realizedPnl;
    final account = AccountInfo(
      initialCapital: initialCapital,
      availableCash: availableCash,
      marketValue: marketValue,
      totalEquity: totalEquity,
      floatingPnl: floatingPnl,
      realizedPnl: realizedPnl,
      todayPnl: todayPnl,
      isCircuitBreakerActive: _circuitBreakerActive,
      circuitBreakerReason: _circuitBreakerActive ? '实盘熔断已触发' : '正常',
      isLedgerConsistent: true,
    );
    _lastAccount = account;
    return account;
  }

  void resetCircuitBreaker() {
    _circuitBreakerActive = false;
  }

  @override
  Future<bool> isCircuitBreakerTriggered() async {
    if (_circuitBreakerActive) return true;
    final account = _lastAccount;
    if (account != null && account.initialCapital > 0) {
      final dailyLossPct = account.todayPnl / account.initialCapital;
      if (dailyLossPct <= -0.05) {
        _circuitBreakerActive = true;
        return true;
      }
    }
    return false;
  }

  @override
  void syncPositionsMemory(List<PositionItem> positions) {
    _memoryPositions
      ..clear()
      ..addAll(positions);
  }

  Future<Map<String, dynamic>> cancelOrder(String orderId) async {
    final path = '/v1/broker/orders/${Uri.encodeComponent(orderId)}/cancel';
    final response = await _client
        .post(_uri(path), headers: _signedHeaders('POST', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('撤单失败(${response.statusCode}): ${_decodeBody(response)}');
    }
    return Map<String, dynamic>.from(jsonDecode(_decodeBody(response)) as Map);
  }

  Future<Map<String, dynamic>> cancelAllOrders() async {
    const path = '/v1/broker/cancel-all';
    final response = await _client
        .post(_uri(path), headers: _signedHeaders('POST', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('一键全撤失败(${response.statusCode}): ${_decodeBody(response)}');
    }
    return Map<String, dynamic>.from(jsonDecode(_decodeBody(response)) as Map);
  }

  Future<bool> testConnection() async {
    if (!_config.isConfigured) return false;
    try {
      const healthPath = '/health';
      final healthResp = await _client
          .get(_uri(healthPath), headers: _signedHeaders('GET', healthPath))
          .timeout(_timeout);
      if (healthResp.statusCode < 200 || healthResp.statusCode >= 300) {
        return false;
      }
      await queryAccount();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> reconcileWithBroker() async {
    final account = await queryAccount();
    final positions = await queryPositions();
    return {
      'channel': _config.channelLabel,
      'gatewayMode': _gatewayMode,
      'isLiveBroker': _isGatewayRealBroker,
      'reconciledAt': _clock().toUtc().toIso8601String(),
      'totalEquity': account.totalEquity,
      'availableCash': account.availableCash,
      'marketValue': account.marketValue,
      'positionCount': positions.length,
    };
  }
}
