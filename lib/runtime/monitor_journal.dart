import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Operational evidence is independent of whether the strategy makes a trade.
class MonitorJournal {
  static final instance = MonitorJournal();
  final DateTime Function() clock;
  final Duration Function() _elapsed;
  MonitorJournal({DateTime Function()? clock, Duration Function()? elapsed})
    : clock = clock ?? DateTime.now,
      _elapsed = elapsed ?? _monotonicClock();

  static Duration Function() _monotonicClock() {
    final timer = Stopwatch()..start();
    return () => timer.elapsed;
  }
  String summary = '运行记录载入中';
  SharedPreferences? _prefs;
  DateTime? _lastEvent;
  Duration? _startedAt;
  DateTime? _completedAt;
  bool lastCycleHadReadLimits = false;
  bool lastCycleFailed = false;
  String phase = '';
  Stopwatch? holdingsClock;
  int get holdingsMillis => holdingsClock?.elapsedMilliseconds ?? 0;
  int get runningMillis =>
      _startedAt == null ? 0 : (_elapsed() - _startedAt!).inMilliseconds;
  int get completedMillis => _completedAt?.millisecondsSinceEpoch ?? 0;
  String get health =>
      runningMillis > 60000 ? '交易循环超过60秒未完成（$phase）' : summary;

  Future<void> initialize() async {
    _prefs = await SharedPreferences.getInstance();
    final last = _prefs!.getString('monitor_cycle_end');
    final start = _prefs!.getString('monitor_cycle_start');
    final time = DateTime.tryParse(last ?? start ?? '');
    // A persisted start belongs to a terminated process.
    _startedAt = null;
    _completedAt = null;
    summary = time == null
        ? '暂无历史执行记录'
        : '上次执行${last == null ? "开始" : "完成"}（北京时间）：${time.toUtc().add(const Duration(hours: 8)).toIso8601String().substring(0, 19).replaceFirst('T', ' ')}';
    if (time != null &&
        clock().toUtc().difference(time) > const Duration(minutes: 1)) {
      await _event(
        '恢复',
        '距上次执行${clock().toUtc().difference(time).inSeconds}秒；检查未退出持仓',
      );
    }
  }

  Future<void> begin() async {
    final prefs = _prefs;
    if (prefs == null) return;
    _startedAt = _elapsed();
    phase = '核对账本与持仓';
    await prefs.setString('monitor_cycle_start', clock().toUtc().toIso8601String());
  }

  void markIdle() {
    _startedAt = null;
    phase = '';
  }

  Future<void> complete(
    String status, {
    bool failed = false,
    bool readLimited = false,
  }) async {
    _startedAt = null;
    phase = '';
    final prefs = _prefs;
    if (prefs == null) return;
    final now = clock().toUtc();
    _completedAt = now;
    lastCycleFailed = failed;
    lastCycleHadReadLimits = readLimited;
    summary =
        '${failed ? "执行失败" : "执行完成"} ${now.add(const Duration(hours: 8)).toIso8601String().substring(11, 19)}：$status';
    await prefs.setString('monitor_cycle_end', now.toIso8601String());
    await prefs.setString('monitor_cycle_status', status);
    if (failed ||
        _lastEvent == null ||
        now.difference(_lastEvent!) >= const Duration(minutes: 1)) {
      _lastEvent = now;
      await _event(failed ? '失败' : readLimited ? '行情受限' : '周期', status);
    }
  }

  Future<void> _event(String stage, String detail) async {
    final prefs = _prefs;
    if (prefs == null) return;
    final events = prefs.getStringList('monitor_events') ?? [];
    events.add(
      jsonEncode({
        'utc': clock().toUtc().toIso8601String(),
        'stage': stage,
        'detail': detail,
      }),
    );
    if (events.length > 1440) events.removeRange(0, events.length - 1440);
    await prefs.setStringList('monitor_events', events);
  }

  String export() => (_prefs?.getStringList('monitor_events') ?? []).join('\n');

  Future<void> exit(String status) => _event('退出', status);
  Future<void> backgroundCheck(String status) => _event('后台自检', status);
}
