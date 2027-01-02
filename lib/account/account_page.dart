import 'package:flutter/material.dart';

import '../database_helper.dart';
import '../execution/broker_router.dart';
import '../market_models.dart';
import '../notification_service.dart';
import '../risk/risk_switch_config.dart';
import '../risk/trade_payoff.dart';
import '../strategy/ai_copilot_client.dart';
import 'closed_trade_review_panel.dart';
import 'local_broker_controller.dart';

class AccountPage extends StatefulWidget {
  final AccountInfo paper;
  final LocalBrokerController? controller;
  const AccountPage({super.key, required this.paper, this.controller});
  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> with WidgetsBindingObserver {
  late final local = widget.controller ?? LocalBrokerController();
  final code = TextEditingController(),
      price = TextEditingController(),
      quantity = TextEditingController(text: '100'),
      cap = TextEditingController(),
      target = TextEditingController(),
      stop = TextEditingController(),
      gatewayUrl = TextEditingController(),
      gatewayKey = TextEditingController(),
      gatewaySecret = TextEditingController(),
      aiEndpoint = TextEditingController(),
      aiModel = TextEditingController(),
      aiKey = TextEditingController();
  bool consent = false, busy = false, aiEnabled = false, batteryWhitelist = false;
  String side = 'buy', message = '', gatewayStatus = '', aiStatus = '';

  static const _brandPrimary = Color(0xFF0F766E);
  static const _surfaceBorder = Color(0xFFE2E8F0);
  static const _textDark = Color(0xFF0F172A);
  static const _textMuted = Color(0xFF475569);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadConfigs();
    refresh();
  }

  Future<void> _loadConfigs() async {
    await RiskSwitchStore.instance.load();
    await BrokerRouter.instance.loadMode();
    await AiCopilotClient.instance.loadConfig();
    final apiCfg = BrokerRouter.instance.liveApiAdapter.config;
    final aiCfg = AiCopilotClient.instance.config;
    gatewayUrl.text = apiCfg.baseUrl;
    gatewayKey.text = apiCfg.apiKey;
    gatewaySecret.text = apiCfg.apiSecret;
    aiEndpoint.text = aiCfg.apiEndpoint;
    aiModel.text = aiCfg.modelName;
    aiKey.text = aiCfg.apiKey;
    aiEnabled = aiCfg.enabled;
    aiStatus = AiCopilotClient.instance.statusLabel;
    if (mounted) setState(() {});
  }

  Future<void> refresh() async {
    await local.refresh();
    batteryWhitelist =
        await SystemNotificationService.instance.isIgnoringBatteryOptimizations();
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) refresh();
  }

  Future<void> action(Future<void> Function() operation) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await operation();
      if (message.isEmpty) message = local.status;
    } catch (error) {
      message = '$error';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final c in [
      code,
      price,
      quantity,
      cap,
      target,
      stop,
      gatewayUrl,
      gatewayKey,
      gatewaySecret,
      aiEndpoint,
      aiModel,
      aiKey,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  String payoffPreview() {
    final symbol = code.text.trim(),
        shares = int.tryParse(quantity.text.trim()) ?? 0;
    final entry = double.tryParse(price.text.trim()) ?? 0;
    final goal = double.tryParse(target.text.trim()) ?? 0;
    final floor = double.tryParse(stop.text.trim()) ?? 0;
    if (!RegExp(r'^[036]\d{5}$').hasMatch(symbol) ||
        shares <= 0 ||
        shares % 100 != 0 ||
        (symbol.startsWith('688') && shares < 200) ||
        ![entry, goal, floor].every((p) => p.isFinite && p > 0) ||
        goal <= entry ||
        floor >= entry) {
      return '填写有效的沪深代码、股数和买入限价。目标价须高于限价，止损价须低于限价。';
    }
    final p = TradePayoff.estimate(
      symbol: symbol,
      shares: shares,
      entryFill: entry,
      targetQuote: goal,
      stopQuote: floor,
      signalPrice: entry,
    );
    final rate = p.breakEvenWinRate;
    return '到目标价的净盈亏 ¥${p.netReward.toStringAsFixed(2)}\n'
        '触发止损的情景亏损 ¥${p.netRisk.toStringAsFixed(2)}\n'
        '${rate == null ? '目标涨幅不足以覆盖成本' : '按这两种结果计算的保本胜率 ${rate.toStringAsFixed(1)}%'}\n'
        '按限价买足、项目费率和卖出滑点 0.10% 估算。${MarketRules.isTPlusZero(symbol) ? '' : 'T+1 止损另计 0.50% 跳空情景。'}实际费用与成交价以券商回报为准。';
  }

  double? _parsedOptionalNotionalCap() {
    final raw = cap.text.trim();
    if (raw.isEmpty) return null;
    final value = double.tryParse(raw);
    return value ?? -1;
  }

  String _modePlainDescription(TradingExecutionMode mode) => switch (mode) {
        TradingExecutionMode.paper => '零风险体验：使用虚拟资金自动演练选股、买入和止盈止损，不操作真实资金。',
        TradingExecutionMode.semiAutoLocal =>
          '省心填单：软件自动把代码、价格、股数填进同花顺，您最后核对一眼点确认下单。',
        TradingExecutionMode.fullAutoLocalApp =>
          '手机全自动：绑定同花顺输入框与下单按钮后，手机端自动完成开平仓闭环。',
        TradingExecutionMode.fullAutoLiveApi =>
          '券商高速直连：连接 QMT / PTrade / IBKR / CTP 量化网关，全市场股票与期货/期权全自动实盘。',
      };

  Widget _sectionCard({required Widget child, EdgeInsets? padding}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: Colors.white,
          elevation: 0.5,
          shadowColor: _textDark.withOpacity(0.08),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: _surfaceBorder),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: padding ?? const EdgeInsets.all(14),
            child: child,
          ),
        ),
      );

  Widget _stepHeader({
    required int step,
    required String title,
    required bool done,
    String? badge,
  }) =>
      Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done ? _brandPrimary : const Color(0xFFE2E8F0),
              shape: BoxShape.circle,
            ),
            child: Text(
              done ? '✓' : '$step',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: done ? Colors.white : _textDark,
              ),
            ),
          ),
          Text(
            title,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w700,
              color: _textDark,
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: done
                  ? const Color(0xFFECFDF5)
                  : const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              badge ?? (done ? '已就绪' : '待设置'),
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: done ? const Color(0xFF047857) : _textMuted,
              ),
            ),
          ),
        ],
      );

  Widget _buildOverviewAndModeCard() => ValueListenableBuilder<TradingExecutionMode>(
        valueListenable: BrokerRouter.instance.modeNotifier,
        builder: (context, mode, _) {
          final eq = widget.paper.totalEquity;
          final usedRatio = eq > 0 ? (widget.paper.marketValue / eq).clamp(0.0, 1.0) : 0.0;
          return _sectionCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '手机本地同花顺协同',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: _textDark,
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF0F766E), Color(0xFF115E59)],
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '模拟账户总权益 ¥${eq.toStringAsFixed(2)}',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '可用现金 ¥${widget.paper.availableCash.toStringAsFixed(2)} · 资金使用 ${(usedRatio * 100).toStringAsFixed(1)}%',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFCCFBF1),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                _stepHeader(
                  step: 1,
                  title: '第 1 步 · 选择交易模式',
                  done: true,
                  badge: mode.label,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final item in TradingExecutionMode.values)
                      ChoiceChip(
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 200),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(item.label),
                          ),
                        ),
                        selected: mode == item,
                        selectedColor: _brandPrimary,
                        labelStyle: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: mode == item ? Colors.white : _textDark,
                        ),
                        onSelected: busy
                            ? null
                            : (_) async {
                                await BrokerRouter.instance.setMode(item);
                                if (item == TradingExecutionMode.fullAutoLocalApp &&
                                    local.connected) {
                                  await local.setAutoMode(true);
                                } else if (item == TradingExecutionMode.semiAutoLocal &&
                                    local.connected) {
                                  await local.setAutoMode(false);
                                }
                                if (mounted) setState(() {});
                              },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: _surfaceBorder),
                  ),
                  child: Text(
                    _modePlainDescription(mode),
                    style: const TextStyle(fontSize: 12, color: _textMuted, height: 1.45),
                  ),
                ),
              ],
            ),
          );
        },
      );

  Widget _buildQuickTutorialCard() {
    final step2Done = local.installed && local.connected && local.monitoring;
    final step3Done = local.readyFor(side);
    return _sectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '3 步极简上手指南（同花顺实盘）',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: _textDark,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '如果只玩「模拟盘演练」或「API直连」，以下同花顺步骤可直接跳过。',
            style: TextStyle(fontSize: 12, color: _textMuted),
          ),
          const SizedBox(height: 12),
          _stepHeader(
            step: 2,
            title: '第 2 步 · 登录同花顺并开权限',
            done: step2Done,
          ),
          const SizedBox(height: 6),
          const Text(
            '先在手机同花顺登录您的券商账号，再打开系统无障碍里的「量化终端本地协同」开关。',
            style: TextStyle(fontSize: 12, color: _textMuted, height: 1.4),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton(
                onPressed: busy ? null : () => action(() => local.command('Open')),
                child: const Text('打开本机同花顺'),
              ),
              TextButton(
                onPressed: busy ? null : refresh,
                child: const Text('刷新状态'),
              ),
            ],
          ),
          if (!local.installed)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text(
                '未检测到同花顺，请先在应用商店安装官方同花顺并登录券商账户。',
                style: TextStyle(fontSize: 12, color: Color(0xFFB45309)),
              ),
            ),
          if (local.installed && !local.connected) ...[
            const SizedBox(height: 6),
            OutlinedButton(
              onPressed: busy ? null : () => action(() => local.command('Settings')),
              child: const Text('去打开无障碍「量化终端本地协同」'),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text(
                '系统提示「已限制授予无障碍」？',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              children: [
                const Text(
                  '点下方按钮打开本应用信息页 → 点右上角「更多」→ 打开「允许受限制的设置」，再回来开启无障碍开关即可。',
                  style: TextStyle(fontSize: 12, color: _textMuted, height: 1.4),
                ),
                const SizedBox(height: 6),
                OutlinedButton(
                  onPressed: busy ? null : () => action(() => local.command('AppInfo')),
                  child: const Text('打开量化终端应用信息'),
                ),
              ],
            ),
          ],
          if (local.connected && !local.monitoring) ...[
            CheckboxListTile(
              value: consent,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text(
                '我同意本软件识别同花顺前台交易页并操作我绑定的控件',
                style: TextStyle(fontSize: 12),
              ),
              onChanged: busy
                  ? null
                  : (value) => setState(() => consent = value ?? false),
            ),
            FilledButton(
              onPressed: busy || !consent
                  ? null
                  : () => action(() => local.command('Monitor')),
              child: const Text('开启手机协同'),
            ),
          ],
          if (local.monitoring) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton(
                  onPressed: () async {
                    try {
                      await local.command('Stop');
                      if (mounted) {
                        setState(() {
                          consent = false;
                          message = '';
                        });
                      }
                    } catch (error) {
                      if (mounted) setState(() => message = '$error');
                    }
                  },
                  child: const Text('立即停止协同'),
                ),
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () => action(() => local.setAutoMode(!local.autoMode)),
                  child: Text(
                    local.autoMode ? '当前：全自动提交（点此切半自动）' : '切为全自动实盘提交',
                  ),
                ),
              ],
            ),
          ],
          if (busy) const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: LinearProgressIndicator(),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              message.isEmpty || message == local.status
                  ? '当前状态：${local.status}'
                  : '当前状态：${local.status}\n$message',
              style: const TextStyle(fontSize: 12, color: _brandPrimary),
            ),
          ),
          if (local.monitoring && local.connected) ...[
            const Divider(height: 22),
            _stepHeader(
              step: 3,
              title: '第 3 步 · 点一下绑定输入框（仅首次 30 秒）',
              done: step3Done,
            ),
            const SizedBox(height: 6),
            const Text(
              '点下面任意一个按钮后会自动跳去同花顺，您用手指点一下对应的输入框，软件就自动记住了。全部绑完后，去底部「智能驾驶舱」打开托管即可全自动运行！',
              style: TextStyle(fontSize: 12, color: _textMuted, height: 1.4),
            ),
            const SizedBox(height: 8),
            DropdownButton<String>(
              isExpanded: true,
              value: side,
              items: const [
                DropdownMenuItem(value: 'buy', child: Text('绑定：买入页控件')),
                DropdownMenuItem(value: 'sell', child: Text('绑定：卖出页控件')),
              ],
              onChanged: busy ? null : (v) => setState(() => side = v!),
            ),
            if (!local.readyFor(side))
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final entry in const {
                    'code': '代码框',
                    'price': '价格框',
                    'quantity': '数量框',
                  }.entries)
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => action(() => local.bind(entry.key, side)),
                      child: Text(
                        '${local.hasField(side, entry.key) ? '✓ 已绑定' : '点此绑定'}${entry.value}',
                      ),
                    ),
                ],
              ),
            if (local.autoMode) ...[
              const SizedBox(height: 8),
              const Text(
                '全自动提交扩展绑定（下单按钮必绑，确认弹窗/撤单/可用资金按需绑定）：',
                style: TextStyle(fontSize: 12, color: _textMuted),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final entry in const {
                    'submit': '下单按钮',
                    'confirm': '二次确认按钮',
                    'cancel': '撤单按钮',
                    'account_cash': '可用资金节点',
                  }.entries)
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => action(() => local.bind(entry.key, side)),
                      child: Text(
                        '${local.hasField(side, entry.key) ? '✓ 已绑定' : '绑定'}${entry.value}',
                      ),
                    ),
                ],
              ),
            ],
            if ((local.state['bindings'] as int? ?? 0) > 0)
              TextButton(
                onPressed: busy ? null : () => action(() => local.command('Clear')),
                child: const Text('同花顺更新后重新绑定（清除旧绑定）'),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildManualDraftCard() => _sectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '核验并填写草稿',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: _textDark,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              '可先填一笔验证自动填单或提交效果，单笔金额默认不设死限额。',
              style: TextStyle(fontSize: 12, color: _textMuted),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: code,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '沪深证券代码（6位）'),
            ),
            TextField(
              controller: price,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(labelText: '限价'),
            ),
            TextField(
              controller: quantity,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '股数（100股整数倍）'),
            ),
            TextField(
              controller: cap,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                labelText: '可选单笔金额上限（元，留空不限额）',
              ),
            ),
            if (side == 'buy')
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text('买入前盈亏试算'),
                children: [
                  for (final field in [(target, '目标价'), (stop, '止损触发价')])
                    TextField(
                      controller: field.$1,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(labelText: field.$2),
                    ),
                  ListenableBuilder(
                    listenable: Listenable.merge(
                      [code, price, quantity, target, stop],
                    ),
                    builder: (_, __) => Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(payoffPreview()),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton(
                  onPressed: busy || !local.monitoring
                      ? null
                      : () => action(
                            () => local.prepareDraft(
                              symbol: code.text.trim(),
                              side: side,
                              shares: int.tryParse(quantity.text) ?? 0,
                              price: double.tryParse(price.text) ?? 0,
                              maxNotional: _parsedOptionalNotionalCap(),
                            ),
                          ),
                  child: const Text('核验行情并填写到同花顺'),
                ),
                if (local.fullAutoReadyFor(side))
                  FilledButton.tonal(
                    onPressed: busy || !local.monitoring
                        ? null
                        : () => action(
                              () => local.submitAutoOrder(
                                clientOrderId:
                                    'AUTO_${DateTime.now().microsecondsSinceEpoch}',
                                symbol: code.text.trim(),
                                side: side,
                                shares: int.tryParse(quantity.text) ?? 0,
                                price: double.tryParse(price.text) ?? 0,
                                maxNotional: _parsedOptionalNotionalCap(),
                              ),
                            ),
                    child: const Text('全自动核验并提交委托'),
                  ),
              ],
            ),
          ],
        ),
      );

  Widget _buildRiskSwitchPanel() => ValueListenableBuilder<RiskSwitchConfig>(
        valueListenable: RiskSwitchStore.instance.notifier,
        builder: (context, cfg, _) => _sectionCard(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: ExpansionTile(
            shape: const Border(),
            title: const Text(
              '多级硬风控手动开关与急停',
              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
            ),
            subtitle: const Text(
              '单笔限额已取消；S 级极佳行情自动放量，每级风控可按需自由开关',
              style: TextStyle(fontSize: 12),
            ),
            children: [
              SwitchListTile(
                title: const Text('高资金利用率模式（消除闲置现金）'),
                subtitle: const Text('基础单票上限 35%、T+1 合计 85%/12 只，避免现金大量闲置'),
                value: cfg.enableHighCapitalUtilization,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableHighCapitalUtilization: v)),
              ),
              SwitchListTile(
                title: const Text('日内亏损暂停开仓（3%）'),
                subtitle: const Text('当天亏超 3% 自动停买，关闭后可继续开仓'),
                value: cfg.enableDailyLossLock,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableDailyLossLock: v)),
              ),
              SwitchListTile(
                title: const Text('最大回撤熔断冷却（8% / 24小时）'),
                subtitle: const Text('回撤达 8% 冷静 24 小时，关闭后不自动熔断'),
                value: cfg.enableDrawdownCircuitBreaker,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableDrawdownCircuitBreaker: v)),
              ),
              SwitchListTile(
                title: const Text('单笔硬止损保护'),
                subtitle: const Text('跌破止损位自动平仓控损'),
                value: cfg.enableHardStopLoss,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableHardStopLoss: v)),
              ),
              SwitchListTile(
                title: const Text('移动跟踪止盈与冲高回撤锁利'),
                subtitle: const Text('盈利拉高后自动上移止盈线锁住利润'),
                value: cfg.enableTrailingTakeProfit,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableTrailingTakeProfit: v)),
              ),
              SwitchListTile(
                title: const Text('收盘前20分钟停买与尾盘回笼'),
                subtitle: const Text('避免尾盘剧烈波动被套'),
                value: cfg.enableTailWindowFreeze,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableTailWindowFreeze: v)),
              ),
              SwitchListTile(
                title: const Text('常规单票仓位集中度限制'),
                subtitle: const Text('关闭后彻底放开单只股票资金上限（可用全部闲置现金）'),
                value: cfg.enableSinglePositionCap,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(enableSinglePositionCap: v)),
              ),
              SwitchListTile(
                title: const Text('极佳行情（S级）自动动态放开建仓限额'),
                subtitle: const Text('遇到高确定性强共振行情自动加大单票建仓额度'),
                value: cfg.allowDynamicConvictionBoost,
                onChanged: (v) => RiskSwitchStore.instance
                    .update(cfg.copyWith(allowDynamicConvictionBoost: v)),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: busy
                          ? null
                          : () => action(() async {
                                await DatabaseHelper.instance
                                    .resetCircuitBreakerCooldown();
                                BrokerRouter.instance.liveApiAdapter
                                    .resetCircuitBreaker();
                                message = '已手动解除熔断冷却并重置当前风控基线';
                              }),
                      child: const Text('一键解除熔断冷却'),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFE11D48),
                      ),
                      onPressed: busy
                          ? null
                          : () => action(() async {
                                await DatabaseHelper.instance
                                    .setEmergencyHalt(true);
                                await BrokerRouter.instance.emergencyCancelAll();
                                message = '已触发全局紧急停止并发送全撤单指令';
                              }),
                      child: const Text('全局急停并全撤单'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );

  Widget _buildLiveApiGatewayTile() => _sectionCard(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: ExpansionTile(
          shape: const Border(),
          title: const Text(
            '实盘量化 API 网关配置（QMT/PTrade/IBKR/CTP）',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
          ),
          subtitle: Text(
            gatewayStatus.isEmpty ? '选填：使用券商量化柜台直连时配置' : gatewayStatus,
            style: const TextStyle(fontSize: 12),
          ),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: gatewayUrl,
                    decoration: const InputDecoration(
                      labelText: '实盘网关 API 地址（如 https://broker.example.com）',
                    ),
                  ),
                  TextField(
                    controller: gatewayKey,
                    decoration: const InputDecoration(labelText: '网关 API Key'),
                  ),
                  TextField(
                    controller: gatewaySecret,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'HMAC 签名密钥（可选）'),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      FilledButton(
                        onPressed: busy
                            ? null
                            : () => action(() async {
                                  await BrokerRouter.instance.liveApiAdapter
                                      .saveConfig(
                                    BrokerRouter.instance.liveApiAdapter.config
                                        .copyWith(
                                      baseUrl: gatewayUrl.text.trim(),
                                      apiKey: gatewayKey.text.trim(),
                                      apiSecret: gatewaySecret.text.trim(),
                                    ),
                                  );
                                  gatewayStatus = '实盘 API 网关配置已保存';
                                }),
                        child: const Text('保存网关配置'),
                      ),
                      OutlinedButton(
                        onPressed: busy
                            ? null
                            : () => action(() async {
                                  final ok = await BrokerRouter
                                      .instance.liveApiAdapter
                                      .testConnection();
                                  gatewayStatus =
                                      ok ? '网关连通正常' : '网关连接失败，请核对地址与密钥';
                                }),
                        child: const Text('测试连通'),
                      ),
                      OutlinedButton(
                        onPressed: busy
                            ? null
                            : () => action(() async {
                                  final rec = await BrokerRouter
                                      .instance.liveApiAdapter
                                      .reconcileWithBroker();
                                  final eq =
                                      (rec['totalEquity'] as num?)?.toDouble() ??
                                          0.0;
                                  final cnt = rec['positionCount'] ?? 0;
                                  final isReal = rec['isLiveBroker'] == true;
                                  final modeTag = isReal ? '实盘券商' : '模拟网关';
                                  gatewayStatus =
                                      '对账完成($modeTag)：总权益 ¥${eq.toStringAsFixed(2)} · 持仓 $cnt 项';
                                }),
                        child: const Text('实时持仓资金对账'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _buildAiCopilotTile() => _sectionCard(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: ExpansionTile(
          shape: const Border(),
          title: const Text(
            'AI 智能体协同配置（不填自动用本地量化内核）',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
          ),
          subtitle: Text(
            aiStatus.isEmpty ? AiCopilotClient.instance.statusLabel : aiStatus,
            style: const TextStyle(fontSize: 12),
          ),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用大模型辅助风控与情绪协同'),
                    subtitle: const Text('3.5秒超时自动降级至本地确定性多因子内核'),
                    value: aiEnabled,
                    onChanged: (v) => setState(() => aiEnabled = v),
                  ),
                  TextField(
                    controller: aiEndpoint,
                    decoration: const InputDecoration(
                      labelText: '大模型 API Endpoint（OpenAI/Gemini/DeepSeek 兼容）',
                    ),
                  ),
                  TextField(
                    controller: aiModel,
                    decoration: const InputDecoration(labelText: '模型名称'),
                  ),
                  TextField(
                    controller: aiKey,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: '大模型 API Key'),
                  ),
                  const SizedBox(height: 8),
                  FilledButton(
                    onPressed: busy
                        ? null
                        : () => action(() async {
                              await AiCopilotClient.instance.saveConfig(
                                AiCopilotClient.instance.config.copyWith(
                                  enabled: aiEnabled,
                                  apiEndpoint: aiEndpoint.text.trim(),
                                  modelName: aiModel.text.trim(),
                                  apiKey: aiKey.text.trim(),
                                ),
                              );
                              aiStatus = AiCopilotClient.instance.statusLabel;
                            }),
                    child: const Text('保存 AI 协同配置'),
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _buildBackgroundKeepAliveCard() => _sectionCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _stepHeader(
              step: 0,
              title: '后台长期常驻保活授权',
              done: batteryWhitelist,
              badge: batteryWhitelist ? '电池无限制已开启' : '建议立即开启',
            ),
            const SizedBox(height: 6),
            const Text(
              '为防止手机锁屏或切后台后系统冻结行情监控与自动托管，请开启「电池无限制」并在手机管家中允许自启动与后台锁定。',
              style: TextStyle(fontSize: 12, color: _textMuted, height: 1.4),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () async {
                    await SystemNotificationService.instance
                        .requestIgnoreBatteryOptimizations();
                    await refresh();
                  },
                  icon: Icon(
                    batteryWhitelist ? Icons.check_circle : Icons.battery_charging_full,
                    size: 16,
                  ),
                  label: Text(batteryWhitelist ? '已开启电池无限制' : '申请电池无限制'),
                ),
                OutlinedButton.icon(
                  onPressed: () => SystemNotificationService.instance
                      .openOemBackgroundSettings(),
                  icon: const Icon(Icons.phonelink_lock, size: 16),
                  label: const Text('打开手机自启动/后台锁定设置'),
                ),
              ],
            ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(14),
        children: [
          _buildOverviewAndModeCard(),
          _buildBackgroundKeepAliveCard(),
          _buildQuickTutorialCard(),
          if (local.monitoring && local.connected && local.readyFor(side))
            _buildManualDraftCard(),
          _buildRiskSwitchPanel(),
          _buildLiveApiGatewayTile(),
          _buildAiCopilotTile(),
          _sectionCard(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: const ClosedTradeReviewPanel(),
          ),
        ],
      );
}
