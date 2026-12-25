package com.quant.terminal.quant_mobile_app;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.PowerManager;

/**
 * Doze-proof wakeup and boot receiver that restores QuantKeepAliveService
 * whenever the user has enabled continuous autonomous trading/monitoring.
 */
public class QuantKeepAliveReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        if (context == null) return;
        Context appContext = context.getApplicationContext();
        if (!MainActivity.isKeepAliveDesired(appContext)) return;
        PowerManager.WakeLock handoffLock = null;
        try {
            PowerManager pm = (PowerManager) appContext.getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                handoffLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "QuantApp::ReceiverHandOffLock");
                handoffLock.setReferenceCounted(false);
                handoffLock.acquire(15000L);
            }
            String title = MainActivity.getSavedKeepAliveTitle(appContext);
            String body = MainActivity.getSavedKeepAliveBody(appContext);
            MainActivity.startQuantKeepAliveService(appContext, title, body);
            QuantRuntime.ensureEngineResumed(appContext);
            MainActivity.scheduleKeepAliveAlarm(appContext, 60000L);
        } catch (Exception ignored) {
        } finally {
            try {
                if (handoffLock != null && handoffLock.isHeld()) {
                    handoffLock.release();
                }
            } catch (Exception ignored) {
            }
        }
    }
}
