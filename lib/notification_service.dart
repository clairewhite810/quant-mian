import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'runtime/monitor_journal.dart';

class SystemNotificationService {
  static final SystemNotificationService instance =
      SystemNotificationService._init();
  SystemNotificationService._init();

  final FlutterLocalNotificationsPlugin _notificationsPlugin =
      FlutterLocalNotificationsPlugin();
  static const MethodChannel _keepAliveChannel = MethodChannel(
    'com.quant.terminal/keep_alive',
  );

  bool _isAllowed = true;
  bool _isServiceActive = false;
  bool _isTickExecuting = false;
  final _heartbeatDelay = Stopwatch();
  bool _receivedHeartbeat = false;
  bool get needsHeartbeatFallback => _isServiceActive &&
      _heartbeatDelay.elapsed >= const Duration(seconds: 12);
  String nativeEvidence = '';
  String? _serviceFailure;
  String get serviceStatus =>
      _serviceFailure ??
      (!_isServiceActive
          ? "后台服务未运行"
          : _heartbeatDelay.elapsed >= const Duration(seconds: 60)
          ? 'Android 心跳超时'
          : needsHeartbeatFallback
          ? 'Android 心跳延迟，应用尝试继续巡检'
          : !_receivedHeartbeat
          ? "后台服务启动中，等待心跳"
          : MonitorJournal.instance.holdingsMillis > 60000
          ? "后台任务执行超过60秒，检查行情请求与退出状态"
          : MonitorJournal.instance.runningMillis > 60000
          ? '模拟巡检超时（${MonitorJournal.instance.phase}）'
          : MonitorJournal.instance.completedMillis == 0
          ? '后台有心跳，等待执行完成'
          : MonitorJournal.instance.lastCycleFailed
          ? '最近一轮巡检失败'
          : MonitorJournal.instance.lastCycleHadReadLimits
          ? '巡检读取受限，下轮继续'
          : "后台执行正常");
  Future<void> Function()? _onBackgroundTickCallback;

  bool get isAllowed => _isAllowed;
  bool get isServiceActive => _isServiceActive;

  Future<void> initialize() async {
    // Install the heartbeat before optional Android plugin initialization.
    _keepAliveChannel.setMethodCallHandler((call) async {
      if (call.method == 'onBackgroundServiceStopped') {
        _isServiceActive = false;
        _heartbeatDelay.stop();
        _serviceFailure = call.arguments?.toString() ?? '后台服务已停止';
        await showWeChatStyleNotification(
          title: '后台监控已停止',
          body: '${_serviceFailure!}。请打开应用检查持仓与监控状态。',
        );
        return true;
      }
      if (call.method == 'onNativeBackgroundTick') {
        _receivedHeartbeat = true;
        _heartbeatDelay
          ..reset()
          ..start();
        _isServiceActive = true;
        if (!_isTickExecuting && _onBackgroundTickCallback != null) {
          _isTickExecuting = true;
          Timer.run(() => unawaited(_runBackgroundCycle()));
        }
        return {
          'busyMs': MonitorJournal.instance.holdingsMillis,
          'completedMs': MonitorJournal.instance.completedMillis,
          'tradingLoopMs': MonitorJournal.instance.runningMillis,
          'stage': MonitorJournal.instance.phase,
        };
      }
      return true;
    });
    final prefs = await SharedPreferences.getInstance();
    _isAllowed = prefs.getBool('allow_system_notifications') ?? true;
    const initSettings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
    );
    await _notificationsPlugin.initialize(initSettings);
  }

  Future<void> _runBackgroundCycle() async {
    try {
      if (!_isServiceActive) return;
      await _onBackgroundTickCallback!();
      if (!_isServiceActive) return;
      _serviceFailure = null;
    } catch (error) {
      if (_isServiceActive) _serviceFailure = '后台监控执行失败：$error';
    } finally {
      _isTickExecuting = false;
    }
  }

  Future<void> requestNotificationPermission() async {
    if (!_isAllowed || !Platform.isAndroid) return;
    try {
      await _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.requestNotificationsPermission();
    } catch (_) {}
  }

  void registerBackgroundTickHandler(Future<void> Function() callback) {
    _onBackgroundTickCallback = callback;
  }

  Future<String> loadNativeEvidence() async {
    if (!Platform.isAndroid) return '当前平台无Android服务';
    try {
      final result = await _keepAliveChannel.invokeMapMethod<String, dynamic>(
        'getRuntimeDiagnostics',
      );
      nativeEvidence =
          result?.entries.map((e) => '${e.key}: ${e.value}').join('\n') ??
          '暂无原生记录';
    } catch (_) {
      nativeEvidence = '暂时无法读取 Android 运行诊断';
    }
    return nativeEvidence;
  }

  Future<void> setNotificationAllowed(bool allowed) async {
    _isAllowed = allowed;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('allow_system_notifications', allowed);
    if (allowed && Platform.isAndroid) {
      final androidImplementation = _notificationsPlugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await androidImplementation?.requestNotificationsPermission();
    }
  }

  /// 发送标准交易与风控提醒（已按架构规范移除全屏来电式 fullScreenIntent 与 CATEGORY_CALL 配置）
  Future<void> showWeChatStyleNotification({
    required String title,
    required String body,
    int? alertId,
  }) async {
    if (!_isAllowed) return;

    if (Platform.isAndroid) {
      try {
        await _keepAliveChannel.invokeMethod('triggerNativeHeadsUpAlert', {
          'title': title,
          'body': body,
          if (alertId != null) 'id': alertId,
        });
        return;
      } catch (_) {}
    }

    const androidDetails = AndroidNotificationDetails(
      'quant_high_alert_v3',
      '量化交易与风控状态提醒',
      channelDescription: '建仓、平仓与风控熔断横幅提醒',
      importance: Importance.high,
      priority: Priority.high,
      ticker: '量化终端提醒',
      enableVibration: true,
      playSound: true,
      fullScreenIntent: false,
      category: AndroidNotificationCategory.status,
      visibility: NotificationVisibility.public,
    );

    const notificationDetails = NotificationDetails(android: androidDetails);
    final id = alertId ?? (DateTime.now().millisecondsSinceEpoch ~/ 1000) % 100000;
    await _notificationsPlugin.show(id, title, body, notificationDetails);
  }

  static int holdingQuoteAlertId(String symbol) {
    var hash = 0;
    for (final unit in symbol.codeUnits) {
      hash = (31 * hash + unit) & 0x1fffffff;
    }
    return 0x20000000 + hash;
  }

  Future<void> cancelAlert(int id) async {
    if (Platform.isAndroid) {
      try {
        await _keepAliveChannel.invokeMethod('cancelNativeHeadsUpAlert', {'id': id});
        return;
      } catch (_) {}
    }
    try {
      await _notificationsPlugin.cancel(id);
    } catch (_) {}
  }

  /// 显式开启前台监控服务（受用户自动托管开关控制）
  Future<void> showPersistentServiceNotification({
    required String title,
    required String body,
  }) async {
    _serviceFailure = null;
    if (Platform.isAndroid) {
      try {
        final started = await _keepAliveChannel.invokeMethod<bool>(
          'startKeepAliveService',
          {'title': title, 'body': body},
        );
        _isServiceActive = started == true;
        if (!_isServiceActive) {
          _serviceFailure = '后台服务启动失败，请保持前台';
          return;
        }
        _receivedHeartbeat = false;
        _heartbeatDelay
          ..reset()
          ..start();
        await _keepAliveChannel.invokeMethod('updateKeepAliveNotification', {
          'title': title,
          'body': body,
        });
        return;
      } catch (_) {
        _isServiceActive = false;
        _serviceFailure = '后台服务不可用，请保持前台';
        return;
      }
    }

    if (!_isAllowed) return;
    const androidDetails = AndroidNotificationDetails(
      'quant_fg_service_v3',
      '量化后台监控服务',
      channelDescription: '用于托管开启期间的后台行情监控（受系统省电策略约束）',
      importance: Importance.low,
      priority: Priority.low,
      ongoing: true,
      autoCancel: false,
      enableVibration: false,
      playSound: false,
      visibility: NotificationVisibility.public,
    );

    const notificationDetails = NotificationDetails(android: androidDetails);
    await _notificationsPlugin.show(888, title, body, notificationDetails);
  }

  Future<void> updatePersistentNotificationContent({
    required String title,
    required String body,
  }) async {
    if (!_isServiceActive) return;
    if (Platform.isAndroid) {
      try {
        await _keepAliveChannel.invokeMethod('updateKeepAliveNotification', {
          'title': title,
          'body': body,
        });
      } catch (_) {}
    }
  }

  /// 停止后台监控服务并清除常驻通知（确保关闭托管后原生服务确实停止并释放 WakeLock）
  Future<void> cancelPersistentServiceNotification() async {
    _isServiceActive = false;
    _heartbeatDelay.stop();
    if (Platform.isAndroid) {
      try {
        await _keepAliveChannel.invokeMethod('stopKeepAliveService');
      } catch (_) {}
    }
    try {
      await _notificationsPlugin.cancel(888);
    } catch (_) {}
  }

  /// 查询原生后台服务真实运行状态
  Future<bool> queryNativeServiceRunning() async {
    if (!Platform.isAndroid) return _isServiceActive;
    try {
      final res = await _keepAliveChannel.invokeMethod<bool>(
        'isKeepAliveServiceRunning',
      );
      _isServiceActive = res ?? false;
      if (_isServiceActive && !_heartbeatDelay.isRunning) {
        _receivedHeartbeat = false;
        _heartbeatDelay
          ..reset()
          ..start();
      }
      if (!_isServiceActive) _heartbeatDelay.stop();
      return _isServiceActive;
    } catch (_) {
      _isServiceActive = false;
      return false;
    }
  }

  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!Platform.isAndroid) return true;
    try {
      final res = await _keepAliveChannel.invokeMethod<bool>(
        'isIgnoringBatteryOptimizations',
      );
      return res ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (!Platform.isAndroid) return;
    try {
      await _keepAliveChannel.invokeMethod('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }

  Future<void> openNotificationSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _keepAliveChannel.invokeMethod('openNotificationSettings');
    } catch (_) {}
  }

  Future<void> openOemBackgroundSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _keepAliveChannel.invokeMethod('openOemBackgroundSettings');
    } catch (_) {}
  }

  Future<void> moveToBackground() async {
    if (!Platform.isAndroid) return;
    try {
      await _keepAliveChannel.invokeMethod('moveToBackground');
    } catch (_) {}
  }
}
