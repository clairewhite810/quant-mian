package com.quant.terminal.quant_mobile_app;

public final class HeartbeatWatchdogTest {
    public static void main(String[] args) {
        HeartbeatWatchdog watchdog = new HeartbeatWatchdog();
        watchdog.tick(0);
        long first = watchdog.request(0);
        assert first > 0;
        assert watchdog.request(3000) == 0;
        long retry = watchdog.request(12000);
        assert retry > first;
        assert !watchdog.finish(first, 13000, true);
        assert watchdog.finish(retry, 13001, true);

        assert watchdog.tick(90000);
        assert !watchdog.unresponsive(90000);
        for (long now = 93000; now <= 150000; now += 3000) {
            assert !watchdog.tick(now);
            watchdog.request(now);
        }
        assert watchdog.unresponsive(150000);
        long recovered = watchdog.request(151000);
        if (recovered == 0) recovered = watchdog.request(162000);
        assert watchdog.finish(recovered, 162001, true);
        assert !watchdog.unresponsive(162001);

        HeartbeatWatchdog extended = new HeartbeatWatchdog(120000);
        extended.tick(0);
        extended.request(0);
        assert extended.needsWakeupNudge(15000);
        assert !extended.unresponsive(60000);
        assert extended.unresponsive(120000);
        System.out.println("Heartbeat recovery checks passed.");
    }
}
