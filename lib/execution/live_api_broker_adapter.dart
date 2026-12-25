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
  final List<PositionItem> _memoryPositions = [];
  AccountInfo? _lastAccount;
  bool _circuitBreakerActive = false;

  LiveApiBrokerAdapter({
    LiveApiBrokerConfig? config,
    http.Client? client,
    DateTime Function()? clock,
  })  : _config = config ?? const LiveApiBrokerConfig(),
        _client = client ?? http.Client(),
        _clock = clock ?? DateTime.now;

  LiveApiBrokerConfig get config => _config;
  List<PositionItem> get cachedPositions => List.unmodifiable(_memoryPositions);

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
    final payload = '$timestamp:${method.toUpperCase()}:$path:$body';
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
          message: '实盘网关拒绝(${response.statusCode}): ${response.body}',
          executedPrice: 0,
          executedShares: 0,
          fee: 0,
        );
      }
      final data = Map<String, dynamic>.from(jsonDecode(response.body) as Map);
      final status = _parseStatus(data['status']?.toString());
      final ok = status == OrderStatus.filled ||
          status == OrderStatus.submitted ||
          status == OrderStatus.partiallyFilled;
      return OrderResult(
        success: ok,
        clientOrderId:
            data['client_order_id']?.toString() ?? order.clientOrderId,
        status: status,
        message: data['message']?.toString() ?? status.name,
        executedPrice: (data['executed_price'] as num?)?.toDouble() ?? 0.0,
        executedShares: (data['executed_shares'] as num?)?.toInt() ?? 0,
        fee: (data['fee'] as num?)?.toDouble() ?? 0.0,
      );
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

  @override
  Future<List<PositionItem>> queryPositions() async {
    const path = '/v1/broker/positions';
    final response = await _client
        .get(_uri(path), headers: _signedHeaders('GET', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('查询实盘持仓失败(${response.statusCode})');
    }
    final decoded = jsonDecode(response.body);
    final list = decoded is List ? decoded : const [];
    final now = _clock();
    final positions = <PositionItem>[];
    for (final item in list) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      final shares = (map['shares'] as num?)?.toInt() ?? 0;
      if (shares <= 0) continue;
      final availableShares = (map['available_shares'] as num?)?.toInt() ?? shares;
      final hands = (shares / 100).round().clamp(1, 1 << 30);
      final reservedHands =
          ((shares - availableShares).clamp(0, shares) / 100).floor();
      final costPrice = (map['cost_price'] as num?)?.toDouble() ?? 0.0;
      final currentPrice = (map['current_price'] as num?)?.toDouble() ?? costPrice;
      final symbol = map['symbol']?.toString() ?? '';
      final name = map['name']?.toString().isNotEmpty == true
          ? map['name'].toString()
          : symbol;
      final side = map['side']?.toString() ?? 'long';
      positions.add(
        PositionItem(
          symbol: symbol,
          name: name,
          costPrice: costPrice,
          currentPrice: currentPrice,
          amount: hands,
          reservedHands: reservedHands,
          buyTime: now,
          slotType: side == 'short' ? '实盘空头仓' : '实盘直连仓',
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
    final data = Map<String, dynamic>.from(jsonDecode(response.body) as Map);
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
      throw StateError('撤单失败(${response.statusCode}): ${response.body}');
    }
    return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
  }

  Future<Map<String, dynamic>> cancelAllOrders() async {
    const path = '/v1/broker/cancel-all';
    final response = await _client
        .post(_uri(path), headers: _signedHeaders('POST', path))
        .timeout(_timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw StateError('一键全撤失败(${response.statusCode}): ${response.body}');
    }
    return Map<String, dynamic>.from(jsonDecode(response.body) as Map);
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
      'reconciledAt': _clock().toUtc().toIso8601String(),
      'totalEquity': account.totalEquity,
      'availableCash': account.availableCash,
      'marketValue': account.marketValue,
      'positionCount': positions.length,
    };
  }
}
