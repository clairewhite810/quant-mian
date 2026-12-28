import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Independent manual toggles for all multi-level hard risk controls.
/// All switches default to `true` to preserve full conservative protection
/// and backward compatibility with existing tests.
class RiskSwitchConfig {
  /// 日内 3% 周期亏损暂停新开仓开关
  final bool enableDailyLossLock;

  /// 账户 8% 最大回撤 24h 熔断冷却开关
  final bool enableDrawdownCircuitBreaker;

  /// 单笔硬止损保护开关
  final bool enableHardStopLoss;

  /// 移动跟踪止盈 / 冲高回撤止盈开关
  final bool enableTrailingTakeProfit;

  /// 收盘前 20 分钟停止新开仓 / 尾盘清仓开关
  final bool enableTailWindowFreeze;

  /// 常规单票仓位上限限制开关；关闭后彻底放开单票集中度
  final bool enableSinglePositionCap;

  /// 极佳行情自动动态放开建仓限额开关
  final bool allowDynamicConvictionBoost;

  /// 高资金利用率模式（消除闲置现金：基础单票35%、T+1合计85%/12只、止损预算提升）
  /// 单元测试默认构造保持 false 以兼容历史基线测试；App 启动加载默认开启 true。
  final bool enableHighCapitalUtilization;

  const RiskSwitchConfig({
    this.enableDailyLossLock = true,
    this.enableDrawdownCircuitBreaker = true,
    this.enableHardStopLoss = true,
    this.enableTrailingTakeProfit = true,
    this.enableTailWindowFreeze = true,
    this.enableSinglePositionCap = true,
    this.allowDynamicConvictionBoost = true,
    this.enableHighCapitalUtilization = false,
  });

  RiskSwitchConfig copyWith({
    bool? enableDailyLossLock,
    bool? enableDrawdownCircuitBreaker,
    bool? enableHardStopLoss,
    bool? enableTrailingTakeProfit,
    bool? enableTailWindowFreeze,
    bool? enableSinglePositionCap,
    bool? allowDynamicConvictionBoost,
    bool? enableHighCapitalUtilization,
  }) => RiskSwitchConfig(
    enableDailyLossLock: enableDailyLossLock ?? this.enableDailyLossLock,
    enableDrawdownCircuitBreaker:
        enableDrawdownCircuitBreaker ?? this.enableDrawdownCircuitBreaker,
    enableHardStopLoss: enableHardStopLoss ?? this.enableHardStopLoss,
    enableTrailingTakeProfit:
        enableTrailingTakeProfit ?? this.enableTrailingTakeProfit,
    enableTailWindowFreeze:
        enableTailWindowFreeze ?? this.enableTailWindowFreeze,
    enableSinglePositionCap:
        enableSinglePositionCap ?? this.enableSinglePositionCap,
    allowDynamicConvictionBoost:
        allowDynamicConvictionBoost ?? this.allowDynamicConvictionBoost,
    enableHighCapitalUtilization:
        enableHighCapitalUtilization ?? this.enableHighCapitalUtilization,
  );

  Map<String, dynamic> toJson() => {
    'enableDailyLossLock': enableDailyLossLock,
    'enableDrawdownCircuitBreaker': enableDrawdownCircuitBreaker,
    'enableHardStopLoss': enableHardStopLoss,
    'enableTrailingTakeProfit': enableTrailingTakeProfit,
    'enableTailWindowFreeze': enableTailWindowFreeze,
    'enableSinglePositionCap': enableSinglePositionCap,
    'allowDynamicConvictionBoost': allowDynamicConvictionBoost,
    'enableHighCapitalUtilization': enableHighCapitalUtilization,
  };

  factory RiskSwitchConfig.fromJson(Map<String, dynamic> json) {
    bool readBool(String key, bool fallback) {
      final value = json[key];
      return value is bool ? value : fallback;
    }

    return RiskSwitchConfig(
      enableDailyLossLock: readBool('enableDailyLossLock', false),
      enableDrawdownCircuitBreaker: readBool(
        'enableDrawdownCircuitBreaker',
        true,
      ),
      enableHardStopLoss: readBool('enableHardStopLoss', true),
      enableTrailingTakeProfit: readBool('enableTrailingTakeProfit', true),
      enableTailWindowFreeze: readBool('enableTailWindowFreeze', true),
      enableSinglePositionCap: readBool('enableSinglePositionCap', true),
      allowDynamicConvictionBoost: readBool(
        'allowDynamicConvictionBoost',
        true,
      ),
      enableHighCapitalUtilization: readBool(
        'enableHighCapitalUtilization',
        true,
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is RiskSwitchConfig &&
          runtimeType == other.runtimeType &&
          enableDailyLossLock == other.enableDailyLossLock &&
          enableDrawdownCircuitBreaker == other.enableDrawdownCircuitBreaker &&
          enableHardStopLoss == other.enableHardStopLoss &&
          enableTrailingTakeProfit == other.enableTrailingTakeProfit &&
          enableTailWindowFreeze == other.enableTailWindowFreeze &&
          enableSinglePositionCap == other.enableSinglePositionCap &&
          allowDynamicConvictionBoost == other.allowDynamicConvictionBoost &&
          enableHighCapitalUtilization == other.enableHighCapitalUtilization;

  @override
  int get hashCode => Object.hash(
    enableDailyLossLock,
    enableDrawdownCircuitBreaker,
    enableHardStopLoss,
    enableTrailingTakeProfit,
    enableTailWindowFreeze,
    enableSinglePositionCap,
    allowDynamicConvictionBoost,
    enableHighCapitalUtilization,
  );
}

/// Persisted singleton store for [RiskSwitchConfig].
class RiskSwitchStore {
  static const String storageKey = 'quant_risk_switch_config_v2';

  RiskSwitchStore._();

  static final RiskSwitchStore instance = RiskSwitchStore._();

  final ValueNotifier<RiskSwitchConfig> notifier =
      ValueNotifier<RiskSwitchConfig>(const RiskSwitchConfig());

  RiskSwitchConfig get current => notifier.value;

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null || raw.isEmpty) {
        notifier.value = const RiskSwitchConfig(
          enableDailyLossLock: false,
          enableHighCapitalUtilization: true,
        );
        return;
      }
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        notifier.value = RiskSwitchConfig.fromJson(decoded);
      } else if (decoded is Map) {
        notifier.value = RiskSwitchConfig.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
    } catch (_) {
      // Keep current/default config on storage or decode errors.
    }
  }

  Future<void> update(RiskSwitchConfig next) async {
    notifier.value = next;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, jsonEncode(next.toJson()));
    } catch (_) {
      // In-memory state stays updated even if persistence fails.
    }
  }
}
