package com.quant.terminal.quant_mobile_app;

import android.accessibilityservice.AccessibilityService;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInfo;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/** User-enabled, package-scoped local form assistance with opt-in full-auto loop. */
public final class LocalBrokerAssist extends AccessibilityService {
    public static final String TARGET = "com.hexin.plat.android";
    private static LocalBrokerAssist active;
    private static String status = "本地协同尚未启用";
    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean monitoring, writing, autoExecuteMode;
    private String bindingRole, bindingSide;
    private long bindingExpires;
    private LocalOrderSafety pending;
    private String completedId;
    private final Set<String> submittedIds = new HashSet<>();
    private long lastKeepAliveNudgeMs = 0L;
    private SharedPreferences prefs() { return getSharedPreferences("local_ths_fields", MODE_PRIVATE); }

    private void nudgeQuantKeepAliveIfDesired() {
        long now = SystemClock.elapsedRealtime();
        if (now - lastKeepAliveNudgeMs < 25000L) return;
        lastKeepAliveNudgeMs = now;
        try {
            Context appContext = getApplicationContext();
            if (!MainActivity.isKeepAliveDesired(appContext)) return;
            QuantRuntime.ensureEngineResumed(appContext);
            if (!MainActivity.isKeepAliveRunning()) {
                MainActivity.startQuantKeepAliveService(
                    appContext,
                    MainActivity.getSavedKeepAliveTitle(appContext),
                    MainActivity.getSavedKeepAliveBody(appContext)
                );
            }
        } catch (Exception ignored) {
        }
    }

    @Override protected void onServiceConnected() {
        active = this;
        monitoring = false;
        status = "无障碍服务已连接；请在账户页开启本地协同";
        nudgeQuantKeepAliveIfDesired();
    }
    @Override public void onInterrupt() { stop("系统中断本地协同，需重新启用"); }
    @Override public void onDestroy() { stop("本地协同服务已关闭"); active = null; super.onDestroy(); }
    private void stop(String why) {
        monitoring = false; pending = null; writing = false; bindingRole = null;
        handler.removeCallbacksAndMessages(null); status = why;
    }
    private static String version(Context context) {
        try { PackageInfo info = context.getPackageManager().getPackageInfo(TARGET, 0);
            return info.versionName + ":" + (android.os.Build.VERSION.SDK_INT >= 28 ? info.getLongVersionCode() : info.versionCode);
        } catch (Exception error) { return ""; }
    }
    private static void open(Context context) {
        Intent launch = context.getPackageManager().getLaunchIntentForPackage(TARGET);
        if (launch == null) throw new IllegalStateException("未检测到同花顺手机App，请先从官方渠道安装");
        context.startActivity(launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
    }
    static void handle(Context context, MethodCall call, MethodChannel.Result result) {
        try {
            LocalBrokerAssist service = active;
            switch (call.method) {
                case "localBrokerState": {
                    Map<String, Object> data = new HashMap<>();
                    data.put("installed", !version(context).isEmpty()); data.put("version", version(context));
                    data.put("accessibilityConnected", service != null);
                    data.put("monitoring", service != null && service.monitoring);
                    data.put("autoMode", service != null && service.autoExecuteMode);
                    boolean fullAutoReady = service != null && service.monitoring && service.autoExecuteMode &&
                            (service.fullAutoBound("buy") || service.fullAutoBound("sell"));
                    data.put("fullAutoReady", fullAutoReady);
                    data.put("status", status); data.put("package", TARGET);
                    List<String> fields = service == null ? new ArrayList<>() : service.boundFields();
                    data.put("bindings", fields.size());
                    data.put("fields", fields);
                    result.success(data); break;
                }
                case "localBrokerSetAutoMode": {
                    if (service == null) throw new IllegalStateException("请本人在系统设置中开启本地协同服务");
                    boolean enabled = Boolean.TRUE.equals(call.argument("enabled"));
                    service.autoExecuteMode = enabled;
                    status = enabled
                            ? "已开启本机全自动委托模式（需完成下单按钮绑定并保持监控）"
                            : "已切换为半自动草稿辅助模式";
                    result.success(enabled); break;
                }
                case "localBrokerOpen": open(context); result.success(true); break;
                case "localBrokerAppInfo":
                    context.startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            android.net.Uri.fromParts("package", context.getPackageName(), null))
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                    result.success(true); break;
                case "localBrokerSettings":
                    context.startActivity(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                    result.success(true); break;
                case "localBrokerStop":
                    if (service != null) service.stop("已停止本地协同；不影响本人已经提交的委托");
                    result.success(true); break;
                case "localBrokerClear":
                    context.getSharedPreferences("local_ths_fields", Context.MODE_PRIVATE).edit().clear().apply();
                    if (service != null) { service.pending = null; service.bindingRole = null; }
                    status = "已清除绑定，请按当前同花顺版本重新绑定"; result.success(true); break;
                case "localBrokerMonitor":
                    if (service == null) throw new IllegalStateException("请本人在系统设置中开启本地协同服务");
                    service.monitoring = true; status = "同花顺页面协同已启用，等待前台交易页";
                    result.success(true); break;
                case "localBrokerBind": {
                    requireReady(service);
                    String role = call.argument("role"), side = call.argument("side");
                    boolean validInputRole = "code".equals(role) || "price".equals(role) || "quantity".equals(role);
                    boolean validActionRole = "submit".equals(role) || "confirm".equals(role) ||
                            "cancel".equals(role) || "account_cash".equals(role);
                    boolean validSide = "buy".equals(side) || "sell".equals(side) ||
                            (("confirm".equals(role) || "cancel".equals(role) || "account_cash".equals(role)) && "common".equals(side));
                    if (!(validInputRole || validActionRole) || !validSide) {
                        throw new IllegalArgumentException("绑定类型无效");
                    }
                    service.pending = null; service.bindingRole = role; service.bindingSide = side;
                    service.bindingExpires = SystemClock.elapsedRealtime() + 45000;
                    status = validInputRole
                            ? "请在45秒内打开对应交易页并点选要绑定的输入框"
                            : "请在45秒内打开同花顺对应页面并点击要绑定的控件";
                    open(context);
                    result.success(true); break;
                }
                case "localBrokerPrepare": {
                    requireReady(service);
                    if (service.writing || service.pending != null) throw new IllegalStateException("已有草稿正在核验，请先停止或等待完成");
                    @SuppressWarnings("unchecked") Map<String, Object> args = new HashMap<>((Map<String, Object>) call.arguments);
                    args.put("autoSubmit", Boolean.FALSE);
                    LocalOrderSafety plan = new LocalOrderSafety(args, SystemClock.elapsedRealtime());
                    if (plan.id.equals(service.completedId) || service.submittedIds.contains(plan.id)) {
                        throw new IllegalStateException("此草稿已经处理，不会重复填写");
                    }
                    if (!service.bound(plan.side)) throw new IllegalStateException("当前方向的三个输入框尚未完成绑定，或同花顺已更新");
                    service.pending = plan; service.bindingRole = null;
                    status = "草稿已排队，等待核验同花顺交易页；尚未填写或提交"; open(context);
                    service.handler.postDelayed(service::tryPrepare, 400);
                    service.handler.postDelayed(() -> {
                        if (service.pending == plan && plan.expired(SystemClock.elapsedRealtime())) service.fail("草稿超过45秒有效期");
                    }, 45000);
                    result.success(true); break;
                }
                case "localBrokerAutoSubmit": {
                    requireReady(service);
                    if (!service.autoExecuteMode) throw new IllegalStateException("未开启全自动模式，拒绝自动提交");
                    if (service.writing || service.pending != null) throw new IllegalStateException("已有委托正在执行，请等待完成或先停止");
                    @SuppressWarnings("unchecked") Map<String, Object> args = new HashMap<>((Map<String, Object>) call.arguments);
                    args.put("autoSubmit", Boolean.TRUE);
                    LocalOrderSafety plan = new LocalOrderSafety(args, SystemClock.elapsedRealtime());
                    if (plan.id.equals(service.completedId) || service.submittedIds.contains(plan.id)) {
                        throw new IllegalStateException("该委托编号已处理，已拦截重复下单");
                    }
                    if (!service.fullAutoBound(plan.side)) {
                        throw new IllegalStateException("当前方向的输入框或下单按钮尚未绑定，无法全自动提交");
                    }
                    service.pending = plan; service.bindingRole = null;
                    status = "全自动委托已排队，等待核验同花顺前台交易页";
                    open(context);
                    service.handler.postDelayed(service::tryPrepare, 400);
                    service.handler.postDelayed(() -> {
                        if (service.pending == plan && plan.expired(SystemClock.elapsedRealtime())) service.fail("全自动委托超过45秒有效期");
                    }, 45000);
                    result.success(true); break;
                }
                case "localBrokerCancelPending": {
                    requireReady(service);
                    boolean cancelled = service.clickCancelIfVisible();
                    result.success(cancelled); break;
                }
                case "localBrokerReadSnapshot": {
                    if (service == null) throw new IllegalStateException("请本人在系统设置中开启本地协同服务");
                    result.success(service.readAccountSnapshot()); break;
                }
                default: result.notImplemented();
            }
        } catch (Exception error) { result.error("LOCAL_BROKER", error.getMessage(), null); }
    }
    private static void requireReady(LocalBrokerAssist service) {
        if (service == null || !service.monitoring) throw new IllegalStateException("需先启用系统无障碍服务和本地协同监控");
    }
    private boolean bound(String side) {
        if (!version(this).equals(prefs().getString("version", ""))) return false;
        Set<String> ids = new HashSet<>();
        for (String role : new String[]{"code", "price", "quantity"}) {
            String id = prefs().getString(side + "_" + role, "");
            if (id.isEmpty() || !ids.add(id)) return false;
        }
        return true;
    }
    private boolean fullAutoBound(String side) {
        if (!bound(side)) return false;
        String submitId = prefs().getString(side + "_submit", "");
        return !submitId.isEmpty();
    }
    private List<String> boundFields() {
        List<String> fields = new ArrayList<>();
        if (version(this).equals(prefs().getString("version", ""))) {
            for (String side : new String[]{"buy", "sell"}) {
                for (String role : new String[]{"code", "price", "quantity", "submit", "confirm", "cancel", "account_cash"}) {
                    String field = side + "_" + role;
                    if (!prefs().getString(field, "").isEmpty()) fields.add(field);
                }
            }
            for (String role : new String[]{"confirm", "cancel", "account_cash"}) {
                String field = "common_" + role;
                if (!prefs().getString(field, "").isEmpty()) fields.add(field);
            }
        }
        return fields;
    }
    private static boolean isEditableRole(String role) {
        return "code".equals(role) || "price".equals(role) || "quantity".equals(role);
    }
    private AccessibilityNodeInfo targetRoot() {
        AccessibilityNodeInfo root = getRootInActiveWindow();
        return root != null && TARGET.contentEquals(root.getPackageName() == null ? "" : root.getPackageName()) ? root : null;
    }
    private static List<AccessibilityNodeInfo> nodes(AccessibilityNodeInfo root) {
        List<AccessibilityNodeInfo> list = new ArrayList<>();
        if (root != null) list.add(root);
        for (int i = 0; i < list.size() && list.size() < 600; i++) {
            AccessibilityNodeInfo node = list.get(i);
            for (int j = 0; j < node.getChildCount() && list.size() < 600; j++) {
                AccessibilityNodeInfo child = node.getChild(j); if (child != null) list.add(child);
            }
        }
        return list;
    }
    private static String direction(AccessibilityNodeInfo root) {
        boolean buy = false, sell = false;
        for (AccessibilityNodeInfo node : nodes(root)) {
            if (!node.isVisibleToUser()) continue;
            if (node.isPassword()) return "locked";
            String text = node.getText() == null ? "" : node.getText().toString().trim();
            if (text.equals("登录") || text.contains("密码") || text.contains("验证") || text.contains("口令") ||
                    text.contains("指纹") || text.contains("人脸") || text.contains("资金账号")) return "locked";
            AccessibilityNodeInfo parent = node.getParent();
            boolean selected = node.isSelected() || node.isChecked() || (parent != null && (parent.isSelected() || parent.isChecked()));
            if (selected && text.equals("买入")) buy = true;
            if (selected && text.equals("卖出")) sell = true;
        }
        return buy == sell ? "unknown" : buy ? "buy" : "sell";
    }
    @Override public void onAccessibilityEvent(AccessibilityEvent event) {
        nudgeQuantKeepAliveIfDesired();
        if (!monitoring || event.getPackageName() == null || !TARGET.contentEquals(event.getPackageName())) return;
        if (writing) return;
        if (pending == null && bindingRole == null) {
            return;
        }
        AccessibilityNodeInfo root = targetRoot();
        if (root == null) return;
        String side = direction(root);
        if (side.equals("locked")) { pending = null; bindingRole = null; status = "检测到登录或验证页面，协同暂停；请本人完成验证"; return; }
        if (bindingRole != null) {
            if (SystemClock.elapsedRealtime() >= bindingExpires) { bindingRole = null; status = "绑定已超时，请重新选择"; return; }
            boolean editableRole = isEditableRole(bindingRole);
            int eventType = event.getEventType();
            if (editableRole) {
                if (eventType != AccessibilityEvent.TYPE_VIEW_FOCUSED) return;
            } else {
                if (eventType != AccessibilityEvent.TYPE_VIEW_CLICKED &&
                        eventType != AccessibilityEvent.TYPE_VIEW_FOCUSED &&
                        eventType != AccessibilityEvent.TYPE_VIEW_SELECTED) return;
            }
            AccessibilityNodeInfo node = event.getSource();
            boolean requireDirectionMatch = editableRole || "submit".equals(bindingRole);
            if ((requireDirectionMatch && !side.equals(bindingSide)) || node == null ||
                    (editableRole && !node.isEditable()) || node.isPassword() ||
                    !node.isVisibleToUser() || node.getViewIdResourceName() == null) {
                status = "方向或控件无法核验；不使用坐标猜测，请重新选择可识别的交易页"; return;
            }
            String id = node.getViewIdResourceName();
            if (!id.startsWith(TARGET + ":id/") || root.findAccessibilityNodeInfosByViewId(id).size() != 1) {
                status = "控件没有唯一原生标识，当前页面暂不支持自动协同"; return;
            }
            if (editableRole) {
                for (String role : new String[]{"code", "price", "quantity"}) {
                    if (!role.equals(bindingRole) && id.equals(prefs().getString(bindingSide + "_" + role, ""))) {
                        status = "同一输入框不能重复绑定为不同字段"; return;
                    }
                }
            }
            if (!version(this).equals(prefs().getString("version", ""))) prefs().edit().clear().commit();
            prefs().edit().putString("version", version(this)).putString(bindingSide + "_" + bindingRole, id).apply();
            bindingRole = null;
            status = editableRole ? "已绑定输入框；未读取或保存其中的账户内容" : "已绑定原生操作控件";
            return;
        }
        tryPrepare();
    }
    private void tryPrepare() {
        if (!monitoring || pending == null || writing) return;
        AccessibilityNodeInfo root = targetRoot();
        if (root == null) return;
        String side = direction(root);
        if (side.equals("locked")) { fail("检测到登录或验证页面"); return; }
        if (pending.expired(SystemClock.elapsedRealtime())) { pending = null; status = "草稿已超过45秒有效期，请重新核验行情"; return; }
        if (!pending.side.equals(side)) { status = "等待方向明确且匹配的交易页；未填写"; return; }
        writing = true; step(pending, 0);
    }
    private AccessibilityNodeInfo field(AccessibilityNodeInfo root, String side, String role) {
        String id = prefs().getString(side + "_" + role, "");
        if (id.isEmpty()) return null;
        List<AccessibilityNodeInfo> found = root.findAccessibilityNodeInfosByViewId(id);
        if (found.size() != 1) return null;
        AccessibilityNodeInfo node = found.get(0);
        return node.isVisibleToUser() && node.isEnabled() && node.isEditable() && !node.isPassword() ? node : null;
    }
    private AccessibilityNodeInfo boundNode(AccessibilityNodeInfo root, String key, boolean requireClickable) {
        String id = prefs().getString(key, "");
        if (id.isEmpty()) return null;
        List<AccessibilityNodeInfo> found = root.findAccessibilityNodeInfosByViewId(id);
        if (found.size() != 1) return null;
        AccessibilityNodeInfo node = found.get(0);
        if (!node.isVisibleToUser() || !node.isEnabled() || node.isPassword()) return null;
        if (requireClickable && !node.isClickable()) return null;
        return node;
    }
    private AccessibilityNodeInfo findRoleNode(AccessibilityNodeInfo root, String side, String role, boolean requireClickable) {
        AccessibilityNodeInfo node = boundNode(root, side + "_" + role, requireClickable);
        if (node != null) return node;
        return boundNode(root, "common_" + role, requireClickable);
    }
    private boolean clickCancelIfVisible() {
        AccessibilityNodeInfo root = targetRoot();
        if (root == null) {
            status = "同花顺未处于前台，无法执行撤单点击";
            return false;
        }
        if ("locked".equals(direction(root))) {
            status = "检测到登录或验证页面，取消撤单操作";
            return false;
        }
        for (String key : new String[]{"common_cancel", "buy_cancel", "sell_cancel"}) {
            AccessibilityNodeInfo cancelBtn = boundNode(root, key, false);
            if (cancelBtn != null && cancelBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                status = "已点击同花顺撤单按钮";
                return true;
            }
        }
        status = "未在当前前台页面检测到已绑定的撤单按钮";
        return false;
    }
    private Map<String, Object> readAccountSnapshot() {
        Map<String, Object> snap = new HashMap<>();
        snap.put("timestamp", System.currentTimeMillis());
        AccessibilityNodeInfo root = targetRoot();
        if (root == null) {
            snap.put("availableCashText", "");
            snap.put("status", "同花顺未在前台");
            return snap;
        }
        if ("locked".equals(direction(root))) {
            snap.put("availableCashText", "");
            snap.put("status", "检测到登录或验证页面，拒绝读取");
            return snap;
        }
        for (String key : new String[]{"common_account_cash", "buy_account_cash", "sell_account_cash"}) {
            AccessibilityNodeInfo cashNode = boundNode(root, key, false);
            if (cashNode != null && !cashNode.isPassword()) {
                String text = cashNode.getText() == null ? "" : cashNode.getText().toString().trim();
                snap.put("availableCashText", text);
                snap.put("status", text.isEmpty() ? "节点文本为空" : "ok");
                return snap;
            }
        }
        snap.put("availableCashText", "");
        snap.put("status", "未找到已绑定的可用资金节点");
        return snap;
    }
    private void fail(String reason) { pending = null; writing = false; status = reason + "；请本人检查表单，未提交委托"; }
    private void step(LocalOrderSafety plan, int index) {
        if (!monitoring || pending != plan || plan.expired(SystemClock.elapsedRealtime()) || !bound(plan.side)) { fail("协同已停止或草稿/绑定失效"); return; }
        AccessibilityNodeInfo root = targetRoot();
        if (root == null || !plan.side.equals(direction(root))) { fail("页面或方向发生变化"); return; }
        String[] roles = {"code", "price", "quantity"}, values = {plan.symbol, plan.price, plan.quantity};
        for (int i = 0; i < index; i++) {
            AccessibilityNodeInfo checked = field(root, plan.side, roles[i]);
            String text = checked == null || checked.getText() == null ? "" : checked.getText().toString();
            if (i == 0 ? !text.trim().equals(values[i]) : !LocalOrderSafety.equalNumber(text, values[i])) { fail("表单回读与草稿不一致"); return; }
        }
        if (index == 3) {
            if (!plan.autoSubmit || !autoExecuteMode) {
                completedId = plan.id; pending = null; writing = false;
                status = "代码、限价、数量已填写并回读一致；请本人核对账户、可用资金、可卖数量和费用后提交。尚无成交回报"; return;
            }
            if (submittedIds.contains(plan.id) || plan.id.equals(completedId)) {
                fail("该委托已提交过，拦截重复点击"); return;
            }
            AccessibilityNodeInfo submitBtn = boundNode(root, plan.side + "_submit", false);
            if (submitBtn == null) { fail("未找到已绑定的下单按钮"); return; }
            if (!submitBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                fail("同花顺未响应下单按钮点击"); return;
            }
            submittedIds.add(plan.id);
            completedId = plan.id;
            status = "全自动下单按钮已点击，等待确认弹窗";
            handler.postDelayed(() -> {
                try {
                    AccessibilityNodeInfo confirmRoot = targetRoot();
                    if (confirmRoot != null && !"locked".equals(direction(confirmRoot))) {
                        AccessibilityNodeInfo confirmBtn = findRoleNode(confirmRoot, plan.side, "confirm", false);
                        if (confirmBtn != null && confirmBtn.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                            status = "全自动委托已提交并完成弹窗确认；请以券商成交回报为准";
                        } else {
                            status = "全自动委托已点击下单（未检测到二次确认弹窗）";
                        }
                    } else {
                        status = "全自动委托已点击下单，确认阶段页面已切换";
                    }
                } finally {
                    pending = null;
                    writing = false;
                }
            }, 700);
            return;
        }
        AccessibilityNodeInfo node = field(root, plan.side, roles[index]);
        if (node == null) { fail("绑定控件不存在或不唯一"); return; }
        Bundle args = new Bundle(); args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, values[index]);
        if (!node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)) { fail("同花顺未允许填写该字段"); return; }
        handler.postDelayed(() -> step(plan, index + 1), 450);
    }
}
