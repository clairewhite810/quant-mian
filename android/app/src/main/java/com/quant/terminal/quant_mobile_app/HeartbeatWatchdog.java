package com.quant.terminal.quant_mobile_app;

/** Tracks one current request per engine. Expired replies cannot acknowledge a newer probe. */
final class HeartbeatWatchdog {
    private static final long RETRY_MS = 12000;
    private static final long SCHEDULER_GAP_MS = 18000;
    private static final long DEFAULT_UNRESPONSIVE_MS = 60000;
    private static final long WAKEUP_NUDGE_MS = 15000;
    private final long unresponsiveMs;
    private long previousTick = -1;
    private long responseWindowStart;
    private long pendingSince;
    private long pendingToken;
    private long nextToken;

    HeartbeatWatchdog() {
        this(DEFAULT_UNRESPONSIVE_MS);
    }

    HeartbeatWatchdog(long unresponsiveMs) {
        this.unresponsiveMs = unresponsiveMs > 0 ? unresponsiveMs : DEFAULT_UNRESPONSIVE_MS;
    }

    boolean tick(long now) {
        boolean suspended = previousTick >= 0 && now - previousTick > SCHEDULER_GAP_MS;
        if (previousTick < 0 || suspended) {
            responseWindowStart = now;
            pendingToken = 0;
        }
        previousTick = now;
        return suspended;
    }

    long request(long now) {
        if (pendingToken != 0 && now - pendingSince < RETRY_MS) return 0;
        pendingSince = now;
        return pendingToken = ++nextToken;
    }

    boolean finish(long token, long now, boolean acknowledged) {
        if (token != pendingToken) return false;
        pendingToken = 0;
        if (acknowledged) responseWindowStart = now;
        return true;
    }

    boolean needsWakeupNudge(long now) {
        return pendingToken != 0 && now - responseWindowStart >= WAKEUP_NUDGE_MS;
    }

    boolean unresponsive(long now) {
        return now - responseWindowStart >= unresponsiveMs;
    }
}
