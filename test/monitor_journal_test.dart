import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quant_app/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:quant_app/runtime/monitor_journal.dart';
import 'package:quant_app/runtime/trading_read_budget.dart';
import 'package:quant_app/runtime/candidate_read_window.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a ready candidate can bypass slower reads within the window', () async {
    final pending = List.generate(4, (_) => Completer<int>());
    final started = <int>[];
    final reads = CandidateReadWindow([0, 1, 2, 3], (int index) {
      started.add(index);
      return pending[index].future;
    });
    final first = reads.next();
    expect(started, [0, 1, 2]);
    pending[1].complete(10);
    expect(await first, (1, 10));
    final next = reads.next();
    expect(started, [0, 1, 2, 3]);
    pending[3].complete(30);
    expect(await next, (3, 30));
    pending[0].complete(0);
    pending[2].complete(20);
    expect(
      [(await reads.next())?.$2, (await reads.next())?.$2],
      unorderedEquals([0, 20]),
    );
    expect(await reads.next(), isNull);
  });
  test(
    'native pulses acknowledge immediately while a single scan is pending',
    () async {
      SharedPreferences.setMockInitialValues({});
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const platformNotifications = MethodChannel(
        'dexterous.com/flutter/local_notifications',
      );
      final pluginReady = Completer<bool>();
      messenger.setMockMethodCallHandler(
        platformNotifications,
        (_) => pluginReady.future,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(platformNotifications, null),
      );
      final notifications = SystemNotificationService.instance;
      final journal = MonitorJournal.instance;
      await journal.initialize();
      final release = Completer<void>();
      var started = 0;
      Future<Map<Object?, Object?>> pulse() async {
        const codec = StandardMethodCodec();
        final answer = Completer<ByteData?>();
        await messenger.handlePlatformMessage(
          'com.quant.terminal/keep_alive',
          codec.encodeMethodCall(const MethodCall('onNativeBackgroundTick')),
          answer.complete,
        );
        return codec.decodeEnvelope((await answer.future)!)
            as Map<Object?, Object?>;
      }

      final initialization = notifications.initialize();
      expect((await pulse())['completedMs'], 0);
      pluginReady.complete(true);
      await initialization;
      notifications.registerBackgroundTickHandler(() async {
        started++;
        await release.future;
      });
      expect((await pulse())['completedMs'], 0);
      expect((await pulse())['completedMs'], 0);
      await Future<void>.delayed(Duration.zero);
      expect(started, 1);
      release.complete();
      await Future<void>.delayed(Duration.zero);
      expect((await pulse())['completedMs'], 0);
      await journal.begin();
      await journal.complete('未成交');
      expect((await pulse())['completedMs'], greaterThan(0));
    },
  );
  test('a suspended process does not inherit an active trading timer', () async {
    final previous = DateTime.utc(2026, 11, 20);
    SharedPreferences.setMockInitialValues({
      'monitor_cycle_start': previous.toIso8601String(),
    });
    final journal = MonitorJournal(clock: () => previous.add(const Duration(hours: 2)));
    await journal.initialize();
    expect(journal.runningMillis, 0);
    expect(journal.export(), contains('恢复'));
  });
  test('a late read cannot consume more than the remaining round budget', () async {
    const duration = Duration(milliseconds: 100);
    final budget = TradingReadBudget(
      duration, elapsed: () => const Duration(milliseconds: 90),
    );
    final response = Completer<int>();
    await expectLater(
      budget.read('报价', () => response.future, limit: const Duration(seconds: 10)),
      throwsA(isA<TimeoutException>().having((error) => error.message, 'source', '报价')),
    );
    response.complete(123);
    final next = TradingReadBudget(duration);
    expect(await next.read('报价', () async => 124, limit: duration), 124);
  });
  test('a slow candidate does not abort the remaining checks', () async {
    final budget = TradingReadBudget(const Duration(seconds: 1));
    final slow = Completer<int>();
    var timeouts = 0;
    expect(
      await budget.readCandidate(
        'first K line',
        () => slow.future,
        limit: const Duration(milliseconds: 5),
        onTimeout: () => timeouts++,
      ),
      isNull,
    );
    slow.complete(10);
    expect(
      await budget.readCandidate(
        'next K line',
        () async => 20,
        limit: const Duration(milliseconds: 50),
        onTimeout: () => timeouts++,
      ),
      20,
    );
    expect(timeouts, 1);
  });
  test('discards a ready response after a suspended round passes its budget', () async {
    var elapsed = Duration.zero;
    final budget = TradingReadBudget(
      const Duration(seconds: 30),
      elapsed: () => elapsed,
    );
    expect(
      await budget.readCandidate(
        'K线',
        () async {
          elapsed = const Duration(seconds: 61);
          return 42;
        },
        limit: const Duration(seconds: 8),
        onTimeout: () {},
      ),
      isNull,
    );
  });
  test(
    'no-trade cycles are recorded and restart gaps survive recreation',
    () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026, 11, 12, 17, 44);
      final before = MonitorJournal(clock: () => now);
      await before.initialize();
      await before.begin();
      await before.complete('未成交：行情延迟15分钟');
      now = now.add(const Duration(hours: 3));
      final after = MonitorJournal(clock: () => now);
      await after.initialize();
      expect(after.export(), contains('行情延迟15分钟'));
      expect(after.export(), contains('恢复'));
      expect(after.export(), contains('10800秒'));
    },
  );
  test(
    'an alive native heartbeat cannot hide an unfinished trading cycle',
    () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026, 11, 12, 17, 44);
      var elapsed = Duration.zero;
      final journal = MonitorJournal(clock: () => now, elapsed: () => elapsed);
      await journal.initialize();
      await journal.begin();
      now = now.subtract(const Duration(hours: 1));
      elapsed = const Duration(seconds: 61);
      expect(journal.health, contains('未完成'));
      await journal.complete('行情不可用', readLimited: true);
      expect(journal.health, contains('执行完成'));
      expect(journal.lastCycleHadReadLimits, isTrue);
      await journal.begin();
      await journal.complete('行情恢复');
      expect(journal.lastCycleHadReadLimits, isFalse);
    },
  );
}
