package com.quant.terminal.quant_mobile_app;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;
import android.os.PowerManager;
import java.util.HashMap;
import java.util.Map;

/** Native evidence remains available even when the Dart monitor stops responding. */
final class RuntimeEvidence {
    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences("quant_runtime_evidence", Context.MODE_PRIVATE);
    }
    static void mark(Context context, String key) {
        SharedPreferences store = prefs(context);
        SharedPreferences.Editor edit = store.edit();
        if (key.equals("service_created_utc_ms")) {
            edit.putLong("previous_native_pulse_utc_ms", store.getLong("native_pulse_utc_ms", 0));
            edit.putLong("previous_dart_ack_utc_ms", store.getLong("dart_cycle_ack_utc_ms", 0));
        }
        edit.putLong(key, System.currentTimeMillis()).apply();
    }
    static Map<String, Object> snapshot(Context context) {
        Map<String, Object> result = new HashMap<>();
        for (Map.Entry<String, ?> entry : prefs(context).getAll().entrySet()) {
            result.put(entry.getKey(), entry.getValue());
        }
        return result;
    }

    static void capturePowerState(Context context) {
        PowerManager power = context.getSystemService(PowerManager.class);
        if (power == null) return;
        SharedPreferences.Editor editor = prefs(context).edit();
        editor.putBoolean("screen_interactive_at_gap", power.isInteractive());
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            editor.putBoolean("device_idle_at_gap", power.isDeviceIdleMode());
            editor.putBoolean("battery_exempt_at_gap",
                power.isIgnoringBatteryOptimizations(context.getPackageName()));
        }
        editor.apply();
    }
}
