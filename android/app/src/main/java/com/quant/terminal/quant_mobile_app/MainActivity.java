package com.quant.terminal.quant_mobile_app;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.media.AudioAttributes;
import android.media.RingtoneManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.provider.Settings;
import androidx.annotation.NonNull;
import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;
import java.net.InetAddress;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;

public class MainActivity extends FlutterActivity {
    private static final String CHANNEL = "com.quant.terminal/keep_alive";
    private static final String KEEP_ALIVE_PREFS = "quant_keep_alive_prefs";
    private static final String KEY_KEEP_ALIVE_DESIRED = "keep_alive_desired";
    private static final String KEY_KEEP_ALIVE_TITLE = "keep_alive_title";
    private static final String KEY_KEEP_ALIVE_BODY = "keep_alive_body";
    public static final String ACTION_KEEP_ALIVE_ALARM =
        "com.quant.terminal.quant_mobile_app.ACTION_KEEP_ALIVE_ALARM";
    public static final String SERVICE_CHANNEL_ID = "quant_fg_service_v3";
    public static final String ALERT_CHANNEL_ID = "quant_high_alert_v3";
    public static MethodChannel sharedMethodChannel;
    public static FlutterEngine sharedFlutterEngine;
    private static volatile boolean isServiceRunning = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        createNotificationChannels(this);
    }

    @Override
    public FlutterEngine provideFlutterEngine(@NonNull Context context) {
        return QuantRuntime.getEngine(context);
    }

    @Override
    public boolean shouldDestroyEngineWithHost() {
        return false;
    }

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);
        installChannel(this, flutterEngine);
    }

    static void installChannel(Context context, FlutterEngine flutterEngine) {
        if (sharedFlutterEngine != flutterEngine || sharedMethodChannel == null) {
            sharedMethodChannel = new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL);
        }
        sharedFlutterEngine = flutterEngine;
        sharedMethodChannel.setMethodCallHandler((call, result) -> {
            if (call.method.startsWith("localBroker")) {
                LocalBrokerAssist.handle(context, call, result);
                return;
            }
            switch (call.method) {
                case "getInstalledVersion": {
                    try {
                        PackageInfo info = context.getPackageManager().getPackageInfo(context.getPackageName(), 0);
                        long code = Build.VERSION.SDK_INT >= 28 ? info.getLongVersionCode() : info.versionCode;
                        java.util.Map<String, Object> version = new java.util.HashMap<>();
                        version.put("name", info.versionName);
                        version.put("code", code);
                        result.success(version);
                    } catch (PackageManager.NameNotFoundException error) {
                        result.error("APP_VERSION", "Unable to read installed package version", null);
                    }
                    break;
                }
                case "startKeepAliveService": {
                    String title = call.argument("title");
                    String body = call.argument("body");
                    boolean started = startQuantKeepAliveService(
                        context,
                        title != null ? title : "【量化模拟监控服务】运行中",
                        body != null ? body : "后台行情监控已开启（受系统省电与网络状态约束）"
                    );
                    result.success(started);
                    break;
                }
                case "stopKeepAliveService": {
                    stopQuantKeepAliveService(context);
                    result.success(true);
                    break;
                }
                case "isKeepAliveServiceRunning": {
                    result.success(isServiceRunning);
                    break;
                }
                case "getRuntimeDiagnostics": {
                    result.success(RuntimeEvidence.snapshot(context));
                    break;
                }
                case "updateKeepAliveNotification": {
                    String title = call.argument("title");
                    String body = call.argument("body");
                    if (isServiceRunning) {
                        QuantKeepAliveService.updateForegroundNotification(
                            context,
                            title != null ? title : "【量化模拟监控服务】运行中",
                            body != null ? body : "后台监控正常运转中"
                        );
                    }
                    result.success(true);
                    break;
                }
                case "triggerNativeHeadsUpAlert": {
                    String title = call.argument("title");
                    String body = call.argument("body");
                    Integer alertId = call.argument("id");
                    sendNativeHeadsUpNotification(
                        context,
                        title != null ? title : "【量化终端提醒】",
                        body != null ? body : "模拟交易或风控状态已更新",
                        alertId != null ? alertId :
                            (int) (System.currentTimeMillis() % 100000) + 1000
                    );
                    result.success(true);
                    break;
                }
                case "cancelNativeHeadsUpAlert": {
                    Integer alertId = call.argument("id");
                    NotificationManager manager =
                        (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
                    if (manager != null && alertId != null) manager.cancel(alertId);
                    result.success(true);
                    break;
                }
                case "isIgnoringBatteryOptimizations": {
                    result.success(checkBatteryOptimizationIgnored(context));
                    break;
                }
                case "requestIgnoreBatteryOptimizations": {
                    requestIgnoreBatteryOptimizations(context);
                    result.success(true);
                    break;
                }
                case "openNotificationSettings": {
                    openAppNotificationSettings(context);
                    result.success(true);
                    break;
                }
                case "openOemBackgroundSettings": {
                    openOemBackgroundSettings(context);
                    result.success(true);
                    break;
                }
                case "moveToBackground": {
                    if (context instanceof MainActivity) ((MainActivity) context).moveTaskToBack(true);
                    result.success(true);
                    break;
                }
                default:
                    result.notImplemented();
                    break;
            }
        });
    }

    @Override
    public void onBackPressed() {
        moveTaskToBack(true);
    }

    @Override
    protected void onPause() {
        super.onPause();
        if (isServiceRunning || isKeepAliveDesired(getApplicationContext())) {
            QuantRuntime.ensureEngineResumed(getApplicationContext());
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        if (isServiceRunning || isKeepAliveDesired(getApplicationContext())) {
            QuantRuntime.ensureEngineResumed(getApplicationContext());
        }
    }

    @Override
    protected void onDestroy() {
        // Do not retain a destroyed Activity in the process-owned channel handler.
        Context appContext = getApplicationContext();
        if (sharedFlutterEngine != null) installChannel(appContext, sharedFlutterEngine);
        super.onDestroy();
        if (isServiceRunning || isKeepAliveDesired(appContext)) {
            QuantRuntime.ensureEngineResumed(appContext);
            scheduleKeepAliveAlarm(appContext, 3000L);
        }
    }

    public static void setKeepAliveDesired(Context context, boolean desired, String title, String body) {
        try {
            SharedPreferences prefs = context.getApplicationContext()
                .getSharedPreferences(KEEP_ALIVE_PREFS, Context.MODE_PRIVATE);
            SharedPreferences.Editor editor = prefs.edit().putBoolean(KEY_KEEP_ALIVE_DESIRED, desired);
            if (title != null) editor.putString(KEY_KEEP_ALIVE_TITLE, title);
            if (body != null) editor.putString(KEY_KEEP_ALIVE_BODY, body);
            editor.apply();
        } catch (Exception ignored) {
        }
    }

    public static boolean isKeepAliveRunning() {
        return isServiceRunning;
    }

    public static boolean isKeepAliveDesired(Context context) {
        try {
            SharedPreferences prefs = context.getApplicationContext()
                .getSharedPreferences(KEEP_ALIVE_PREFS, Context.MODE_PRIVATE);
            return prefs.getBoolean(KEY_KEEP_ALIVE_DESIRED, false);
        } catch (Exception ignored) {
            return false;
        }
    }

    public static String getSavedKeepAliveTitle(Context context) {
        try {
            SharedPreferences prefs = context.getApplicationContext()
                .getSharedPreferences(KEEP_ALIVE_PREFS, Context.MODE_PRIVATE);
            return prefs.getString(KEY_KEEP_ALIVE_TITLE, "智能量化托管 · 后台运行中");
        } catch (Exception ignored) {
            return "智能量化托管 · 后台运行中";
        }
    }

    public static String getSavedKeepAliveBody(Context context) {
        try {
            SharedPreferences prefs = context.getApplicationContext()
                .getSharedPreferences(KEEP_ALIVE_PREFS, Context.MODE_PRIVATE);
            return prefs.getString(KEY_KEEP_ALIVE_BODY, "后台行情监控与风控守护持续运行中");
        } catch (Exception ignored) {
            return "后台行情监控与风控守护持续运行中";
        }
    }

    public static void scheduleKeepAliveAlarm(Context context, long delayMs) {
        try {
            Context appContext = context.getApplicationContext();
            if (!isKeepAliveDesired(appContext)) return;
            AlarmManager am = (AlarmManager) appContext.getSystemService(Context.ALARM_SERVICE);
            if (am == null) return;
            Intent intent = new Intent(appContext, QuantKeepAliveReceiver.class);
            intent.setAction(ACTION_KEEP_ALIVE_ALARM);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                flags |= PendingIntent.FLAG_IMMUTABLE;
            }
            PendingIntent pi = PendingIntent.getBroadcast(appContext, 9901, intent, flags);
            long triggerAt = SystemClock.elapsedRealtime() + Math.max(1500L, delayMs);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                if (am.canScheduleExactAlarms()) {
                    am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi);
                } else {
                    am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi);
                }
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi);
            } else {
                am.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pi);
            }
        } catch (Exception ignored) {
        }
    }

    public static void cancelKeepAliveAlarm(Context context) {
        try {
            Context appContext = context.getApplicationContext();
            AlarmManager am = (AlarmManager) appContext.getSystemService(Context.ALARM_SERVICE);
            if (am == null) return;
            Intent intent = new Intent(appContext, QuantKeepAliveReceiver.class);
            intent.setAction(ACTION_KEEP_ALIVE_ALARM);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                flags |= PendingIntent.FLAG_IMMUTABLE;
            }
            PendingIntent pi = PendingIntent.getBroadcast(appContext, 9901, intent, flags);
            am.cancel(pi);
        } catch (Exception ignored) {
        }
    }

    public static void openOemBackgroundSettings(Context context) {
        Intent[] oemIntents = new Intent[] {
            new Intent().setComponent(new ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart.AutoStartManagementActivity")),
            new Intent().setComponent(new ComponentName(
                "com.huawei.systemmanager",
                "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity")),
            new Intent().setComponent(new ComponentName(
                "com.hihonor.systemmanager",
                "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity")),
            new Intent().setComponent(new ComponentName(
                "com.coloros.safecenter",
                "com.coloros.safecenter.permission.startup.StartupAppListActivity")),
            new Intent().setComponent(new ComponentName(
                "com.oplus.safecenter",
                "com.oplus.safecenter.permission.startup.StartupAppListActivity")),
            new Intent().setComponent(new ComponentName(
                "com.iqoo.secure",
                "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager")),
            new Intent().setComponent(new ComponentName(
                "com.vivo.permissionmanager",
                "com.vivo.permissionmanager.activity.BgStartUpManagerActivity")),
        };
        for (Intent candidate : oemIntents) {
            try {
                candidate.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                if (context.getPackageManager().resolveActivity(candidate, 0) != null) {
                    context.startActivity(candidate);
                    return;
                }
            } catch (Exception ignored) {
            }
        }
        try {
            Intent fallback = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS);
            fallback.setData(Uri.parse("package:" + context.getPackageName()));
            fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(fallback);
        } catch (Exception ignored) {
        }
    }

    public static void createNotificationChannels(Context context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
            if (manager == null) return;

            NotificationChannel serviceChannel = new NotificationChannel(
                SERVICE_CHANNEL_ID,
                "量化后台监控常驻服务",
                NotificationManager.IMPORTANCE_LOW
            );
            serviceChannel.setDescription("在用户开启自动模拟托管期间维持后台监控状态");
            serviceChannel.setShowBadge(false);
            manager.createNotificationChannel(serviceChannel);

            NotificationChannel alertChannel = new NotificationChannel(
                ALERT_CHANNEL_ID,
                "量化交易与风控提醒",
                NotificationManager.IMPORTANCE_HIGH
            );
            alertChannel.setDescription("模拟成交、止盈止损与风控熔断横幅通知");
            alertChannel.enableVibration(true);
            alertChannel.setVibrationPattern(new long[]{0, 250, 120, 250});
            alertChannel.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            Uri soundUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION);
            AudioAttributes audioAttributes = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build();
            alertChannel.setSound(soundUri, audioAttributes);
            manager.createNotificationChannel(alertChannel);
        }
    }

    public static boolean startQuantKeepAliveService(Context context, String title, String body) {
        try {
            setKeepAliveDesired(context, true, title, body);
            Intent serviceIntent = new Intent(context, QuantKeepAliveService.class);
            serviceIntent.putExtra("title", title);
            serviceIntent.putExtra("body", body);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent);
            } else {
                context.startService(serviceIntent);
            }
            scheduleKeepAliveAlarm(context, 60000L);
            return true;
        } catch (Exception ignored) {
            try {
                QuantRuntime.ensureEngineResumed(context.getApplicationContext());
                scheduleKeepAliveAlarm(context, 60000L);
            } catch (Exception innerIgnored) {
            }
            return false;
        }
    }

    public static void stopQuantKeepAliveService(Context context) {
        try {
            setKeepAliveDesired(context, false, null, null);
            cancelKeepAliveAlarm(context);
            isServiceRunning = false;
            Intent stopIntent = new Intent(context, QuantKeepAliveService.class);
            context.stopService(stopIntent);
            NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
            if (manager != null) {
                manager.cancel(QuantKeepAliveService.FG_NOTIFICATION_ID);
            }
        } catch (Exception ignored) {
        }
    }

    public static void sendNativeHeadsUpNotification(Context context, String title, String body) {
        int notificationId = (int) (System.currentTimeMillis() % 100000) + 1000;
        sendNativeHeadsUpNotification(context, title, body, notificationId);
    }

    private static void sendNativeHeadsUpNotification(Context context, String title, String body, int notificationId) {
        try {
            createNotificationChannels(context);
            NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
            if (manager == null) return;

            Intent launchIntent = new Intent(context, MainActivity.class);
            launchIntent.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            int flags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                flags |= PendingIntent.FLAG_IMMUTABLE;
            }
            PendingIntent pendingIntent = PendingIntent.getActivity(context, 101, launchIntent, flags);

            Notification.Builder builder;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                builder = new Notification.Builder(context, ALERT_CHANNEL_ID);
            } else {
                builder = new Notification.Builder(context);
                builder.setPriority(Notification.PRIORITY_HIGH);
                builder.setDefaults(Notification.DEFAULT_ALL);
            }

            builder.setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(title)
                .setContentText(body)
                .setStyle(new Notification.BigTextStyle().bigText(body))
                .setAutoCancel(true)
                .setContentIntent(pendingIntent);

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                builder.setCategory(Notification.CATEGORY_STATUS);
                builder.setVisibility(Notification.VISIBILITY_PUBLIC);
            }

            manager.notify(notificationId, builder.build());
        } catch (Exception ignored) {
        }
    }

    public static boolean checkBatteryOptimizationIgnored(Context context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                return pm.isIgnoringBatteryOptimizations(context.getPackageName());
            }
        }
        return true;
    }

    public static void requestIgnoreBatteryOptimizations(Context context) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
                if (pm != null && !pm.isIgnoringBatteryOptimizations(context.getPackageName())) {
                    Intent intent = new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS);
                    intent.setData(Uri.parse("package:" + context.getPackageName()));
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    context.startActivity(intent);
                    return;
                }
            }
            Intent fallback = new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS);
            fallback.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(fallback);
        } catch (Exception ignored) {
        }
    }

    public static void openAppNotificationSettings(Context context) {
        try {
            Intent intent = new Intent();
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                intent.setAction(Settings.ACTION_APP_NOTIFICATION_SETTINGS);
                intent.putExtra(Settings.EXTRA_APP_PACKAGE, context.getPackageName());
            } else {
                intent.setAction(Settings.ACTION_APPLICATION_DETAILS_SETTINGS);
                intent.setData(Uri.parse("package:" + context.getPackageName()));
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            context.startActivity(intent);
        } catch (Exception ignored) {
        }
    }

    /**
     * 受用户显式托管开关控制的 Android 前台服务（带超时保护的 WakeLock 与安全生命周期释放）
     */
    public static class QuantKeepAliveService extends Service {
        private PowerManager.WakeLock wakeLock;
        private WifiManager.WifiLock wifiLock;
        private ConnectivityManager connectivityManager;
        private ConnectivityManager.NetworkCallback networkCallback;
        private final Handler mainHandler = new Handler(Looper.getMainLooper());
        private ScheduledExecutorService workerExecutor;
        private long lastEvidenceWrite;
        private long lastAlarmScheduleAt;
        private HeartbeatWatchdog watchdog = new HeartbeatWatchdog(120000);
        private long lastCompletedCycle;
        private boolean stallReported;
        private boolean workStallReported;
        private static boolean monitorWarningActive;
        private MethodChannel heartbeatChannel;
        private long wakeLockRenewAt;
        public static final int FG_NOTIFICATION_ID = 888;
        private static final int MONITOR_ALERT_ID = 889;
        private static final long CYCLE_OVERDUE_MS = 120000L;
        private static final long WAKELOCK_LEASE_MS = 12 * 60 * 60 * 1000L; // 12小时长效租约，覆盖整晚美股 21:30 - 05:00 全程

        private void executeHeartbeatPulse() {
            if (!isServiceRunning) return;
            try {
                acquireLocksWithLease();
                long elapsed = android.os.SystemClock.elapsedRealtime();
                final MethodChannel channel = sharedMethodChannel;
                if (heartbeatChannel != channel) {
                    heartbeatChannel = channel;
                    watchdog = new HeartbeatWatchdog(120000);
                    stallReported = false;
                }
                final HeartbeatWatchdog probe = watchdog;
                if (probe.tick(elapsed)) {
                    RuntimeEvidence.mark(this, "native_scheduler_gap_utc_ms");
                    RuntimeEvidence.capturePowerState(this);
                }
                if (elapsed - lastEvidenceWrite >= 30000) {
                    lastEvidenceWrite = elapsed;
                    RuntimeEvidence.mark(this, "native_pulse_utc_ms");
                }
                if (elapsed - lastAlarmScheduleAt >= 55000) {
                    lastAlarmScheduleAt = elapsed;
                    scheduleKeepAliveAlarm(this, 60000L);
                }
                if (probe.needsWakeupNudge(elapsed) && sharedFlutterEngine != null) {
                    QuantRuntime.ensureEngineResumed(getApplicationContext());
                }
                if (probe.unresponsive(elapsed) && !stallReported) {
                    stallReported = true;
                    RuntimeEvidence.mark(this, "dart_unresponsive_utc_ms");
                    reportMonitorStall("量化监控后台自愈中",
                        "系统省电策略延迟了后台响应，服务正在自动唤醒引擎，打开应用可立即刷新。");
                }

                final long token = channel == null ? 0 : probe.request(elapsed);
                if (token != 0) {
                    channel.invokeMethod("onNativeBackgroundTick", System.currentTimeMillis(), new MethodChannel.Result() {
                        @Override public void success(Object value) {
                            if (watchdog != probe || !probe.finish(token, android.os.SystemClock.elapsedRealtime(), value instanceof java.util.Map)) return;
                            if (!(value instanceof java.util.Map)) return;
                            boolean wasUnresponsive = stallReported;
                            stallReported = false;
                            java.util.Map<?, ?> progress = (java.util.Map<?, ?>) value;
                            Object completed = progress.get("completedMs");
                            if (completed instanceof Number && ((Number) completed).longValue() > lastCompletedCycle) {
                                lastCompletedCycle = ((Number) completed).longValue();
                                RuntimeEvidence.mark(QuantKeepAliveService.this, "dart_cycle_ack_utc_ms");
                            }
                            Object busy = progress.get("busyMs");
                            Object trading = progress.get("tradingLoopMs");
                            boolean holdingsOverdue = busy instanceof Number && ((Number) busy).longValue() > CYCLE_OVERDUE_MS;
                            boolean tradingOverdue = trading instanceof Number && ((Number) trading).longValue() > CYCLE_OVERDUE_MS;
                            boolean overdue = holdingsOverdue || tradingOverdue;
                            if (overdue && (!workStallReported || wasUnresponsive)) {
                                RuntimeEvidence.mark(QuantKeepAliveService.this, "dart_cycle_overdue_utc_ms");
                                Object stage = progress.get("stage");
                                String detail = tradingOverdue && stage instanceof String && !((String) stage).isEmpty()
                                    ? "当前阶段：" + stage + "。"
                                    : "";
                                reportMonitorStall(holdingsOverdue ? "行情巡检耗时偏长" : "策略扫描耗时偏长",
                                    "后台网络响应较慢，正在自动重试。" + detail);
                            } else if (!overdue && monitorWarningActive) {
                                NotificationManager manager = getSystemService(NotificationManager.class);
                                if (manager != null) manager.cancel(MONITOR_ALERT_ID);
                                monitorWarningActive = false;
                                updateForegroundNotification(QuantKeepAliveService.this,
                                    "智能量化托管 · 运行正常", "后台行情与持仓风控已恢复正常。");
                            }
                            workStallReported = overdue;
                        }
                        @Override public void error(String code, String message, Object details) {
                            if (watchdog != probe || !probe.finish(token, android.os.SystemClock.elapsedRealtime(), false)) return;
                            RuntimeEvidence.mark(QuantKeepAliveService.this, "dart_error_utc_ms");
                        }
                        @Override public void notImplemented() {
                            if (watchdog != probe || !probe.finish(token, android.os.SystemClock.elapsedRealtime(), false)) return;
                            RuntimeEvidence.mark(QuantKeepAliveService.this, "dart_not_ready_utc_ms");
                        }
                    });
                }
            } catch (Exception ignored) {
            }
        }

        private void reportMonitorStall(String title, String body) {
            monitorWarningActive = true;
            NotificationManager manager = getSystemService(NotificationManager.class);
            if (manager != null) {
                manager.cancel(MONITOR_ALERT_ID);
                manager.notify(FG_NOTIFICATION_ID, buildForegroundNotification(this, title, body));
            }
        }

        private final Runnable heartbeatRunnable = new Runnable() {
            @Override
            public void run() {
                if (!isServiceRunning) return;
                mainHandler.post(QuantKeepAliveService.this::executeHeartbeatPulse);
            }
        };

        private final Runnable networkProbeRunnable = new Runnable() {
            @Override
            public void run() {
                if (!isServiceRunning) return;
                try {
                    InetAddress.getByName("qt.gtimg.cn");
                } catch (Exception ignored) {
                }
            }
        };

        private void registerNetworkKeepAliveCallback() {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return;
            try {
                connectivityManager = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
                if (connectivityManager == null) return;
                networkCallback = new ConnectivityManager.NetworkCallback() {
                    @Override
                    public void onAvailable(@NonNull Network network) {
                        if (!isServiceRunning) return;
                        mainHandler.post(() -> {
                            QuantRuntime.ensureEngineResumed(getApplicationContext());
                            executeHeartbeatPulse();
                        });
                    }

                    @Override
                    public void onCapabilitiesChanged(@NonNull Network network, @NonNull NetworkCapabilities caps) {
                        if (!isServiceRunning) return;
                        if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                            RuntimeEvidence.mark(QuantKeepAliveService.this, "network_ready_utc_ms");
                        }
                    }
                };
                connectivityManager.registerDefaultNetworkCallback(networkCallback);
            } catch (Exception ignored) {
            }
        }

        @Override
        public void onCreate() {
            super.onCreate();
            RuntimeEvidence.mark(this, "service_created_utc_ms");
            isServiceRunning = true;
            createNotificationChannels(this);
            acquireLocksWithLease();
            registerNetworkKeepAliveCallback();
            workerExecutor = Executors.newSingleThreadScheduledExecutor(r -> {
                Thread t = new Thread(r, "QuantKeepAliveExecutor");
                t.setDaemon(true);
                return t;
            });
            workerExecutor.scheduleAtFixedRate(heartbeatRunnable, 3000L, 3000L, TimeUnit.MILLISECONDS);
            workerExecutor.scheduleAtFixedRate(networkProbeRunnable, 15000L, 25000L, TimeUnit.MILLISECONDS);
        }

        @Override
        public int onStartCommand(Intent intent, int flags, int startId) {
            RuntimeEvidence.mark(this, intent == null ? "service_restored_utc_ms" : "service_started_utc_ms");
            isServiceRunning = true;
            String title = intent != null ? intent.getStringExtra("title") : null;
            String body = intent != null ? intent.getStringExtra("body") : null;
            Notification notification = buildForegroundNotification(
                this,
                title != null ? title : "【量化模拟监控服务】运行中",
                body != null ? body : "后台监控已开启（受系统省电策略与网络状态约束）"
            );
            try {
                if (Build.VERSION.SDK_INT >= 34) {
                    startForeground(FG_NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
                } else {
                    startForeground(FG_NOTIFICATION_ID, notification);
                }
            } catch (Exception ignored) {
                isServiceRunning = false;
                if (sharedMethodChannel != null) sharedMethodChannel.invokeMethod("onBackgroundServiceStopped", "后台服务启动失败");
                stopSelf();
                return START_NOT_STICKY;
            }
            acquireLocksWithLease();

            // Recreate the same persisted Dart runtime after an OS process restart.
            QuantRuntime.ensureEngineResumed(this);
            scheduleKeepAliveAlarm(this, 60000L);
            return START_STICKY;
        }

        private void acquireLocksWithLease() {
            try {
                if (wakeLock == null) {
                    PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
                    if (pm != null) {
                        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "QuantApp::KeepAliveWakeLock");
                        wakeLock.setReferenceCounted(false);
                    }
                }
                long now = android.os.SystemClock.elapsedRealtime();
                if (wakeLock != null && (!wakeLock.isHeld() || now >= wakeLockRenewAt)) {
                    wakeLock.acquire(WAKELOCK_LEASE_MS);
                    wakeLockRenewAt = now + WAKELOCK_LEASE_MS / 2;
                }
            } catch (Exception ignored) {
            }

            try {
                if (wifiLock == null) {
                    WifiManager wm = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
                    if (wm != null) {
                        int wifiMode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                            ? WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                            : WifiManager.WIFI_MODE_FULL_HIGH_PERF;
                        wifiLock = wm.createWifiLock(wifiMode, "QuantApp::KeepAliveWifiLock");
                        wifiLock.setReferenceCounted(false);
                    }
                }
                if (wifiLock != null && !wifiLock.isHeld()) {
                    wifiLock.acquire();
                }
            } catch (Exception ignored) {
            }
        }

        public static Notification buildForegroundNotification(Context context, String title, String body) {
            Intent launchIntent = new Intent(context, MainActivity.class);
            launchIntent.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            int pFlags = PendingIntent.FLAG_UPDATE_CURRENT;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                pFlags |= PendingIntent.FLAG_IMMUTABLE;
            }
            PendingIntent pendingIntent = PendingIntent.getActivity(context, 888, launchIntent, pFlags);

            Notification.Builder builder;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                builder = new Notification.Builder(context, SERVICE_CHANNEL_ID);
            } else {
                builder = new Notification.Builder(context);
            }
            builder.setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(title)
                .setContentText(body)
                .setOngoing(true)
                .setContentIntent(pendingIntent);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                builder.setVisibility(Notification.VISIBILITY_PUBLIC);
            }
            return builder.build();
        }

        public static void updateForegroundNotification(Context context, String title, String body) {
            if (monitorWarningActive) return;
            try {
                NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
                if (manager != null) {
                    manager.notify(FG_NOTIFICATION_ID, buildForegroundNotification(context, title, body));
                }
            } catch (Exception ignored) {
            }
        }

        @Override
        public void onTimeout(int startId, int fgsType) {
            RuntimeEvidence.mark(this, "service_timeout_utc_ms");
            isServiceRunning = false;
            if (isKeepAliveDesired(this)) {
                scheduleKeepAliveAlarm(this, 2000L);
            } else if (sharedMethodChannel != null) {
                sharedMethodChannel.invokeMethod("onBackgroundServiceStopped", "系统后台时限已到，请打开应用继续监控");
            }
            stopForeground(STOP_FOREGROUND_REMOVE);
            stopSelf();
        }

        @Override
        public void onTaskRemoved(Intent rootIntent) {
            RuntimeEvidence.mark(this, "task_removed_utc_ms");
            if (isKeepAliveDesired(this)) {
                acquireLocksWithLease();
                QuantRuntime.ensureEngineResumed(getApplicationContext());
                scheduleKeepAliveAlarm(this, 1500L);
            }
            super.onTaskRemoved(rootIntent);
        }

        @Override
        public void onDestroy() {
            monitorWarningActive = false;
            RuntimeEvidence.mark(this, "service_destroyed_utc_ms");
            isServiceRunning = false;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && connectivityManager != null && networkCallback != null) {
                try {
                    connectivityManager.unregisterNetworkCallback(networkCallback);
                } catch (Exception ignored) {
                }
                networkCallback = null;
            }
            if (workerExecutor != null) {
                workerExecutor.shutdownNow();
                workerExecutor = null;
            }
            mainHandler.removeCallbacksAndMessages(null);
            NotificationManager manager = getSystemService(NotificationManager.class);
            if (manager != null) manager.cancel(MONITOR_ALERT_ID);
            try {
                if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
            } catch (Exception ignored) {
            }
            try {
                if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
            } catch (Exception ignored) {
            }
            if (isKeepAliveDesired(this)) {
                scheduleKeepAliveAlarm(this, 2000L);
            }
            super.onDestroy();
        }

        @Override
        public IBinder onBind(Intent intent) {
            return null;
        }
    }
}
