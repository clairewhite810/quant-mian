import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// AI 协同风控与信号增强配置（持久化于 SharedPreferences）
class AiCopilotConfig {
  final bool enabled;
  final String apiEndpoint;
  final String apiKey;
  final String modelName;
  final int timeoutMs;

  const AiCopilotConfig({
    this.enabled = false,
    this.apiEndpoint = '',
    this.apiKey = '',
    this.modelName = 'deepseek-chat',
    this.timeoutMs = 3500,
  });

  bool get isConfigured =>
      enabled && apiEndpoint.trim().isNotEmpty && apiKey.trim().isNotEmpty;

  AiCopilotConfig copyWith({
    bool? enabled,
    String? apiEndpoint,
    String? apiKey,
    String? modelName,
    int? timeoutMs,
  }) {
    return AiCopilotConfig(
      enabled: enabled ?? this.enabled,
      apiEndpoint: apiEndpoint ?? this.apiEndpoint,
      apiKey: apiKey ?? this.apiKey,
      modelName: modelName ?? this.modelName,
      timeoutMs: timeoutMs ?? this.timeoutMs,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'enabled': enabled,
      'apiEndpoint': apiEndpoint,
      'apiKey': apiKey,
      'modelName': modelName,
      'timeoutMs': timeoutMs,
    };
  }

  factory AiCopilotConfig.fromJson(Map<String, dynamic> json) {
    final rawTimeout = (json['timeoutMs'] as num?)?.toInt() ?? 3500;
    return AiCopilotConfig(
      enabled: json['enabled'] == true,
      apiEndpoint: (json['apiEndpoint'] ?? '').toString().trim(),
      apiKey: (json['apiKey'] ?? '').toString().trim(),
      modelName: (json['modelName'] ?? 'deepseek-chat').toString().trim(),
      timeoutMs: rawTimeout.clamp(10, 30000),
    );
  }
}

/// 远程 AI 对量化候选交易结构的协同评估结果（所有数值严格钳位）
class AiSetupAdvice {
  final bool usedRemoteAi;
  final double convictionDelta;
  final bool riskVeto;
  final String vetoReason;
  final String comment;
  final double suggestedStopScale;
  final int latencyMs;

  AiSetupAdvice({
    required this.usedRemoteAi,
    double convictionDelta = 0.0,
    this.riskVeto = false,
    this.vetoReason = '',
    this.comment = '',
    double suggestedStopScale = 1.0,
    int latencyMs = 0,
  }) : convictionDelta = convictionDelta.isFinite
           ? convictionDelta.clamp(-0.25, 0.25).toDouble()
           : 0.0,
       suggestedStopScale = suggestedStopScale.isFinite
           ? suggestedStopScale.clamp(0.7, 1.5).toDouble()
           : 1.0,
       latencyMs = latencyMs < 0 ? 0 : latencyMs;

  factory AiSetupAdvice.localFallback({
    String reason = '本地确定性内核独立运行',
    int latencyMs = 0,
  }) {
    return AiSetupAdvice(
      usedRemoteAi: false,
      convictionDelta: 0.0,
      riskVeto: false,
      vetoReason: '',
      comment: reason,
      suggestedStopScale: 1.0,
      latencyMs: latencyMs,
    );
  }
}

/// AI + 量化双擎协同客户端
///
/// 支持 OpenAI 兼容 (`/chat/completions`) 与 Gemini REST (`generateContent`) 协议，
/// 内置严格超时控制与零异常本地确定性降级，绝不阻塞或中断主量化策略链路。
class AiCopilotClient {
  static const String storageKey = 'quant_ai_copilot_config_v1';

  static final AiCopilotClient instance = AiCopilotClient._internal();

  final http.Client _httpClient;
  AiCopilotConfig _config;
  bool _lastCallSucceeded = false;
  String _lastStatusDetail = '本地确定性内核独立运行';

  AiCopilotClient._internal()
    : _httpClient = http.Client(),
      _config = const AiCopilotConfig();

  /// 仅供单元测试注入自定义 [http.Client] 与初始配置
  AiCopilotClient.forTesting({
    http.Client? httpClient,
    AiCopilotConfig? initialConfig,
  }) : _httpClient = httpClient ?? http.Client(),
       _config = initialConfig ?? const AiCopilotConfig();

  AiCopilotConfig get config => _config;

  bool get lastCallSucceeded => _lastCallSucceeded;

  String get lastStatusDetail => _lastStatusDetail;

  /// 双擎运行状态标签
  String get statusLabel =>
      _config.isConfigured && _lastCallSucceeded
          ? 'AI+量化双擎在线'
          : '本地确定性内核独立运行';

  /// 仅在内存中更新配置（供测试或瞬时切换）
  void setConfig(AiCopilotConfig nextConfig) {
    _config = nextConfig;
    if (!_config.isConfigured) {
      _lastCallSucceeded = false;
      _lastStatusDetail = '本地确定性内核独立运行';
    }
  }

  /// 从 SharedPreferences 加载持久化配置（零异常）
  Future<AiCopilotConfig> loadConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw != null && raw.trim().isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _config = AiCopilotConfig.fromJson(decoded);
        } else if (decoded is Map) {
          _config = AiCopilotConfig.fromJson(
            decoded.map((k, v) => MapEntry(k.toString(), v)),
          );
        }
      }
    } catch (_) {
      // 忽略本地存储异常，保持当前默认配置
    }
    if (!_config.isConfigured) {
      _lastCallSucceeded = false;
      _lastStatusDetail = '本地确定性内核独立运行';
    }
    return _config;
  }

  /// 持久化配置到 SharedPreferences（零异常）
  Future<void> saveConfig(AiCopilotConfig nextConfig) async {
    setConfig(nextConfig);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, jsonEncode(nextConfig.toJson()));
    } catch (_) {
      // 持久化失败不影响内存配置与本地确定性运行
    }
  }

  /// 对量化候选交易结构发起远程 AI 协同复核；任何未启用/未配置/超时/异常均立即返回确定性本地降级结果
  Future<AiSetupAdvice> evaluateSetup({
    required String symbol,
    required double currentPrice,
    required String proposedAction,
    required double deterministicScore,
    required double stopLossPrice,
    required double takeProfitPrice,
    String marketRegime = 'rangeBound',
    Map<String, dynamic>? factorSummary,
    AiCopilotConfig? configOverride,
  }) async {
    final cfg = configOverride ?? _config;
    if (!cfg.enabled) {
      return _recordFallback('AI 协同未启用，本地确定性内核独立运行');
    }

    final cleanEndpoint = cfg.apiEndpoint.trim();
    final cleanKey = cfg.apiKey
        .replaceAll('"', '')
        .replaceAll("'", '')
        .trim();
    if (cleanKey.isEmpty || cleanEndpoint.isEmpty) {
      return _recordFallback('AI 接口或密钥未配置，本地确定性内核独立运行');
    }

    final stopwatch = Stopwatch()..start();
    final int effectiveTimeoutMs = cfg.timeoutMs.clamp(10, 30000);

    try {
      final bool isGemini = _isGeminiEndpoint(cleanEndpoint);
      final String model = cfg.modelName.trim().isEmpty
          ? (isGemini ? 'gemini-2.5-flash' : 'deepseek-chat')
          : cfg.modelName.trim();
      final Uri? uri = _resolveEndpointUri(
        endpoint: cleanEndpoint,
        apiKey: cleanKey,
        modelName: model,
        isGemini: isGemini,
      );
      if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
        return _recordFallback(
          'AI 接口地址无效，已降级本地确定性内核',
          latencyMs: stopwatch.elapsedMilliseconds,
        );
      }

      final String prompt = _buildEvaluationPrompt(
        symbol: symbol,
        currentPrice: currentPrice,
        proposedAction: proposedAction,
        deterministicScore: deterministicScore,
        stopLossPrice: stopLossPrice,
        takeProfitPrice: takeProfitPrice,
        marketRegime: marketRegime,
        factorSummary: factorSummary,
      );

      final Map<String, String> headers = isGemini
          ? const {'Content-Type': 'application/json'}
          : {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $cleanKey',
            };

      final Map<String, dynamic> requestBody = isGemini
          ? {
              'contents': [
                {
                  'parts': [
                    {'text': prompt},
                  ],
                },
              ],
              'generationConfig': {
                'temperature': 0.1,
                'maxOutputTokens': 256,
                'responseMimeType': 'application/json',
              },
            }
          : {
              'model': model,
              'messages': [
                {
                  'role': 'system',
                  'content':
                      '你是机构量化风控协同引擎。请仅输出严格JSON对象，包含字段: '
                      'convictionDelta(-0.25到0.25浮点数), riskVeto(布尔值), '
                      'vetoReason(字符串), comment(简短中文研判), suggestedStopScale(0.7到1.5浮点数)。',
                },
                {'role': 'user', 'content': prompt},
              ],
              'temperature': 0.1,
              'max_tokens': 256,
            };

      final response = await _httpClient
          .post(uri, headers: headers, body: jsonEncode(requestBody))
          .timeout(Duration(milliseconds: effectiveTimeoutMs));

      final int elapsedMs = stopwatch.elapsedMilliseconds;
      if (response.statusCode != 200) {
        return _recordFallback(
          'AI 服务响应异常(HTTP ${response.statusCode})，已降级本地内核',
          latencyMs: elapsedMs,
        );
      }

      final Map<String, dynamic>? parsedAdvice = _parseAdvicePayload(
        response.bodyBytes,
      );
      if (parsedAdvice == null) {
        return _recordFallback(
          'AI 返回结构化JSON解析失败，已降级本地内核',
          latencyMs: elapsedMs,
        );
      }

      final double convictionDelta =
          (parsedAdvice['convictionDelta'] as num?)?.toDouble() ?? 0.0;
      final bool riskVeto = parsedAdvice['riskVeto'] == true;
      final String vetoReason =
          (parsedAdvice['vetoReason'] ?? '').toString().trim();
      final String comment = (parsedAdvice['comment'] ?? '').toString().trim();
      final double suggestedStopScale =
          (parsedAdvice['suggestedStopScale'] as num?)?.toDouble() ?? 1.0;

      _lastCallSucceeded = true;
      _lastStatusDetail = 'AI+量化双擎在线 (${elapsedMs}ms)';
      return AiSetupAdvice(
        usedRemoteAi: true,
        convictionDelta: convictionDelta,
        riskVeto: riskVeto,
        vetoReason: vetoReason,
        comment: comment,
        suggestedStopScale: suggestedStopScale,
        latencyMs: elapsedMs,
      );
    } on TimeoutException {
      return _recordFallback(
        'AI 协同超时(${effectiveTimeoutMs}ms)，已降级本地内核',
        latencyMs: stopwatch.elapsedMilliseconds,
      );
    } catch (_) {
      return _recordFallback(
        'AI 协同网络或解析异常，已降级本地内核',
        latencyMs: stopwatch.elapsedMilliseconds,
      );
    }
  }

  AiSetupAdvice _recordFallback(String reason, {int latencyMs = 0}) {
    _lastCallSucceeded = false;
    _lastStatusDetail = reason;
    return AiSetupAdvice.localFallback(reason: reason, latencyMs: latencyMs);
  }

  bool _isGeminiEndpoint(String endpoint) {
    final lower = endpoint.toLowerCase();
    return lower.contains('generatecontent') ||
        lower.contains('generativelanguage.googleapis.com');
  }

  Uri? _resolveEndpointUri({
    required String endpoint,
    required String apiKey,
    required String modelName,
    required bool isGemini,
  }) {
    final trimmed = endpoint.trim().replaceAll(RegExp(r'/+$'), '');
    if (isGemini) {
      String target = trimmed;
      if (!target.toLowerCase().contains('generatecontent')) {
        if (target.toLowerCase().contains('/models/')) {
          target = '$target:generateContent';
        } else {
          target = '$target/models/$modelName:generateContent';
        }
      }
      final baseUri = Uri.tryParse(target);
      if (baseUri == null) return null;
      if (baseUri.queryParameters.containsKey('key')) {
        return baseUri;
      }
      final mergedParams = Map<String, String>.from(baseUri.queryParameters);
      mergedParams['key'] = apiKey;
      return baseUri.replace(queryParameters: mergedParams);
    }

    final target = trimmed.toLowerCase().endsWith('/chat/completions')
        ? trimmed
        : '$trimmed/chat/completions';
    return Uri.tryParse(target);
  }

  String _buildEvaluationPrompt({
    required String symbol,
    required double currentPrice,
    required String proposedAction,
    required double deterministicScore,
    required double stopLossPrice,
    required double takeProfitPrice,
    required String marketRegime,
    Map<String, dynamic>? factorSummary,
  }) {
    final payload = <String, dynamic>{
      'symbol': symbol,
      'currentPrice': currentPrice,
      'proposedAction': proposedAction,
      'deterministicScore': deterministicScore,
      'stopLossPrice': stopLossPrice,
      'takeProfitPrice': takeProfitPrice,
      'marketRegime': marketRegime,
      if (factorSummary != null && factorSummary.isNotEmpty)
        'factors': factorSummary,
    };
    return '请复核以下量化交易候选信号，仅返回JSON对象 '
        '{"convictionDelta":number,"riskVeto":boolean,"vetoReason":string,'
        '"comment":string,"suggestedStopScale":number}。\n'
        '其中 convictionDelta 为对当前 proposedAction 方向的置信度微调[-0.25,0.25]；'
        'suggestedStopScale 为止损宽度缩放[0.7,1.5]。\n'
        '输入数据: ${jsonEncode(payload)}';
  }

  Map<String, dynamic>? _parseAdvicePayload(List<int> bodyBytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bodyBytes));
      if (decoded is! Map) return null;
      final root = decoded.map((k, v) => MapEntry(k.toString(), v));

      // 1. OpenAI 兼容格式: choices[0].message.content
      final choices = root['choices'];
      if (choices is List && choices.isNotEmpty) {
        final first = choices.first;
        if (first is Map && first['message'] is Map) {
          final content = (first['message'] as Map)['content'];
          return _extractAdviceMap(content);
        }
      }

      // 2. Gemini REST 格式: candidates[0].content.parts[0].text
      final candidates = root['candidates'];
      if (candidates is List && candidates.isNotEmpty) {
        final first = candidates.first;
        if (first is Map && first['content'] is Map) {
          final parts = (first['content'] as Map)['parts'];
          if (parts is List && parts.isNotEmpty && parts.first is Map) {
            final text = (parts.first as Map)['text'];
            return _extractAdviceMap(text);
          }
        }
      }

      // 3. 兼容直接返回扁平 JSON 的代理服务
      if (_hasAdviceKeys(root)) {
        return root;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? _extractAdviceMap(Object? content) {
    if (content is Map) {
      final map = content.map((k, v) => MapEntry(k.toString(), v));
      return _hasAdviceKeys(map) ? map : null;
    }
    if (content is! String) return null;
    String text = content.trim();
    if (text.isEmpty) return null;

    // 去除 Markdown 代码块围栏
    text = text
        .replaceFirst(RegExp(r'^```(?:json)?\s*', caseSensitive: false), '')
        .replaceFirst(RegExp(r'\s*```$'), '')
        .trim();

    Map<String, dynamic>? parsed = _tryDecodeJsonMap(text);
    if (parsed != null && _hasAdviceKeys(parsed)) {
      return parsed;
    }

    final int start = text.indexOf('{');
    final int end = text.lastIndexOf('}');
    if (start >= 0 && end > start) {
      parsed = _tryDecodeJsonMap(text.substring(start, end + 1));
      if (parsed != null && _hasAdviceKeys(parsed)) {
        return parsed;
      }
    }
    return null;
  }

  Map<String, dynamic>? _tryDecodeJsonMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry(k.toString(), v));
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  bool _hasAdviceKeys(Map<String, dynamic> map) {
    return map.containsKey('convictionDelta') ||
        map.containsKey('riskVeto') ||
        map.containsKey('comment') ||
        map.containsKey('suggestedStopScale') ||
        map.containsKey('vetoReason');
  }
}
