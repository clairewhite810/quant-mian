import 'dart:math';

import 'risk_switch_config.dart';

/// Persistent entry circuit. Lifetime peak is evidence, not an impossible
/// recovery condition for a flat account. Exits never consult this latch.
class AccountRiskState {
  final Map<String, dynamic> data;
  const AccountRiskState(this.data);
  double get start => (data['start'] as num).toDouble();
  double get peak => (data['peak'] as num).toDouble();
  bool get halted => data['halted'] == true;
  double get riskMultiplier => data['recovery'] == true ? .25 : 1;
  String get reason => data['reason']?.toString() ?? '正常';

  static String cycleAt(DateTime now) => now
      .toUtc()
      .subtract(const Duration(hours: 8))
      .toIso8601String()
      .substring(0, 10);

  static AccountRiskState advance({
    required Map<String, dynamic> previous,
    required double equity,
    required double capital,
    required bool flat,
    required DateTime now,
    RiskSwitchConfig switches = const RiskSwitchConfig(),
    bool forceClearCooldown = false,
  }) {
    if (![equity, capital].every((v) => v.isFinite && v > 0)) {
      throw StateError('账户净值或本金无效，不能更新风控基线');
    }
    final utc = now.toUtc();
    final cycle = cycleAt(utc);
    final old = previous['capital'] == capital ? previous : <String, dynamic>{};
    double number(String key, double fallback) {
      final v = old[key];
      return v is num && v.isFinite && v > 0 ? v.toDouble() : fallback;
    }

    final sameCycle = old['cycle'] == cycle;
    var start = sameCycle ? number('start', equity) : equity;
    var peak = max(equity, number('peak', capital));
    final lifetimePeak = max(peak, number('lifetimePeak', peak));
    var recovery = old['recovery'] == true;
    var recoveryStart = number('recoveryStart', equity);
    if (recovery && !sameCycle && equity >= recoveryStart) recovery = false;
    var kind = old['kind']?.toString() ?? '';
    var until = DateTime.tryParse(old['until']?.toString() ?? '')?.toUtc();
    var halted = old['halted'] == true;

    if (forceClearCooldown) {
      halted = false;
      kind = '';
      until = null;
      recovery = false;
      start = equity;
      peak = equity;
      recoveryStart = equity;
    } else {
      // Legacy v1 persisted only a bool. Infer the type but never skip a genuine
      // deep-drawdown cooldown merely because this is the first upgraded launch.
      if (halted && kind.isEmpty) {
        kind = equity <= peak * .92 ? 'drawdown' : 'daily';
      }
      if (halted && kind == 'daily' && !switches.enableDailyLossLock) {
        halted = false;
        kind = '';
        until = null;
      }
      if (halted &&
          kind == 'drawdown' &&
          !switches.enableDrawdownCircuitBreaker) {
        halted = false;
        kind = '';
        until = null;
      }
      if (halted && kind == 'daily' && !sameCycle) halted = false;
      if (halted && kind == 'drawdown') {
        until ??= utc.add(const Duration(hours: 24));
        if (!utc.isBefore(until) && flat) {
          halted = false;
          recovery = true;
          recoveryStart = equity;
          start = equity;
          peak = equity;
        }
      }
      if (switches.enableDrawdownCircuitBreaker &&
          (!halted || kind == 'daily') &&
          equity <= peak * .92) {
        halted = true;
        kind = 'drawdown';
        until = utc.add(const Duration(hours: 24));
      } else if (switches.enableDailyLossLock &&
          !halted &&
          equity <= start * .97) {
        halted = true;
        kind = 'daily';
      }
      if (halted && kind == 'daily') {
        until = DateTime.parse(
          '${cycle}T08:00:00Z',
        ).add(const Duration(days: 1));
      }
    }
    final resume = until
        ?.add(const Duration(hours: 8))
        .toIso8601String()
        .substring(0, 19)
        .replaceFirst('T', ' ');
    final cooling = until != null && utc.isBefore(until);
    final reason = halted
        ? kind == 'drawdown'
              ? cooling
                    ? '已触发8%回撤保护。冷却至北京时间 $resume。'
                          '届时须空仓且账本一致，开仓风险额度最高恢复至25%。'
                    : '8%回撤冷却已结束。待持仓全部退出且账本一致后，'
                          '开仓风险额度最高恢复至25%。'
              : '周期亏损达到3%：北京时间 $resume 后自动重新评估；退出照常'
        : recovery
        ? '恢复观察：新开仓风险预算25%，退出照常'
        : '正常';
    return AccountRiskState({
      'version': 2,
      'capital': capital,
      'cycle': cycle,
      'start': start,
      'peak': peak,
      'equity': equity,
      'lifetimePeak': lifetimePeak,
      'halted': halted,
      'kind': halted ? kind : '',
      'until': halted ? until?.toIso8601String() : null,
      'recovery': recovery,
      'recoveryStart': recoveryStart,
      'reason': reason,
      'updatedAt': utc.toIso8601String(),
    });
  }
}
