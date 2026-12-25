import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'closed_trade_review.dart';

class ClosedTradeReviewPanel extends StatefulWidget {
  const ClosedTradeReviewPanel({super.key});
  @override
  State<ClosedTradeReviewPanel> createState() => _ClosedTradeReviewPanelState();
}

class _ClosedTradeReviewPanelState extends State<ClosedTradeReviewPanel> {
  static const storageKey = 'brokerReview.closedRmbPositions.v1';
  final input = TextEditingController();
  final formKey = GlobalKey<FormState>();
  final fields = List.generate(5, (_) => TextEditingController());
  static const labels = ['证券代码', '已卖出股数', '买入成交均价（元）', '卖出成交均价（元）', '买卖合计费用（元）'];
  static const hints = ['600000', '100', '10.00', '10.50', '10.00'];
  String stored = '';
  bool batch = false;
  bool hasLoaded = false;
  double? lastSavedNet;
  ClosedTradeReview? saved;
  String? error;
  bool busy = true;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final source = prefs.getString(storageKey) ?? '';
      if (!mounted) return;
      stored = input.text = source;
      hasLoaded = true;
      saved = ClosedTradeReview.parse(source);
      error = null;
    } on FormatException catch (e) {
      batch = true;
      error = e.message;
    } catch (_) {
      error = '读取本机复盘记录失败';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> save() async {
    if (busy || !hasLoaded) return;
    if (!batch && !(formKey.currentState?.validate() ?? false)) return;
    setState(() => busy = true);
    try {
      final row = batch ? null : ['R${DateTime.now().microsecondsSinceEpoch}', ...fields.map((f) => f.text.trim())].join(',');
      final source = row == null ? input.text.trim() : [
        if (stored.isNotEmpty) stored, row,
      ].join('\n');
      final result = ClosedTradeReview.parse(source);
      final rowNet = row == null ? null : ClosedTradeReview.parse(row).net;
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(storageKey, source)) throw StateError('写入失败');
      if (!mounted) return;
      stored = input.text = source;
      saved = result;
      lastSavedNet = rowNet;
      if (!batch) {
        for (final f in fields) { f.clear(); }
      }
      error = null;
    } on FormatException catch (e) {
      error = e.message;
    } catch (_) {
      error = '复盘记录写入本机失败';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    input.dispose();
    for (final f in fields) { f.dispose(); }
    super.dispose();
  }

  String? validateField(int index, String? value) {
    final text = value?.trim() ?? '';
    if (index == 0) return RegExp(r'^\d{6}$').hasMatch(text) ? null : '请输入交割单上的六位证券代码';
    if (index == 1) return RegExp(r'^[1-9]\d*$').hasMatch(text) && int.tryParse(text) != null ? null : '请输入大于零的整数股数';
    if (!RegExp(r'^\d{1,15}(?:\.\d{1,8})?$').hasMatch(text) ||
        (index != 4 && double.parse(text) <= 0)) {
      return index == 4 ? '请输入买卖费用之和，确实免收可填 0' : '请输入大于零的成交均价';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final r = saved;
    return ExpansionTile(title: const Text('实盘交割复盘'),
      subtitle: const Text('选填 · 记下已卖出的交易，查看扣费后的盈亏'), children: [
      const Text('在同花顺「交易」中查看券商的成交记录或交割单。选一笔已经全部卖出的人民币交易，按实际成交填写；分批成交请使用这笔交易的加权均价。'),
      if (!hasLoaded) ...[
        if (!busy) TextButton(onPressed: () {
          setState(() => busy = true);
          load();
        }, child: const Text('重新读取本机记录')),
      ] else if (!batch) ...[
        Form(key: formKey, child: Column(children: [
          for (var i = 0; i < fields.length; i++)
            TextFormField(controller: fields[i], enabled: !busy,
              keyboardType: TextInputType.numberWithOptions(decimal: i >= 2),
              decoration: InputDecoration(labelText: labels[i], hintText: '例如 ${hints[i]}'),
              validator: (value) => validateField(i, value)),
        ])),
        const Text('例如 100 股以 10 元买入、10.50 元卖出，两次费用共 10 元，这笔净赚 40 元。'),
        FilledButton(onPressed: busy ? null : save, child: const Text('保存这笔交易并计算盈亏')),
        if (lastSavedNet != null)
          Text('刚保存的这笔交易：扣费后净盈亏 ¥${lastSavedNet!.toStringAsFixed(2)}'),
      ] else ...[
        const Text('每行一笔，依次为编号、代码、股数、买入均价、卖出均价、买卖总费用，用逗号分隔。保存后以这里的完整列表为准。'),
        TextField(
          controller: input,
          enabled: !busy,
          minLines: 2,
          maxLines: 6,
          decoration: const InputDecoration(
              labelText: '本机复盘记录',
              hintText: 'T001,600000,100,10.00,10.50,10.55')),
        TextButton(onPressed: busy ? null : save, child: const Text('保存到本机并复盘')),
      ],
      if (hasLoaded) TextButton(onPressed: busy ? null : () => setState(() {
        batch = !batch; input.text = stored; error = null; lastSavedNet = null;
      }), child: Text(batch ? '返回逐笔填写' : '批量编辑已有记录')),
      if (error != null) Text(error!),
      if (r != null && r.trades > 0)
        Text(
            '已保存 ${r.trades} 笔，${r.wins} 胜 / ${r.losses} 负 / ${r.trades - r.wins - r.losses} 平\n'
            '费用后胜率 ${(100 * r.wins / r.trades).toStringAsFixed(1)}% · 单笔平均净收益 ¥${r.meanNet!.toStringAsFixed(2)}\n'
            '累计净收益 ¥${r.net.toStringAsFixed(2)} · 盈利笔均 ${r.wins == 0 ? "—" : (r.profits / r.wins).toStringAsFixed(2)} · 亏损笔均损失 ${r.losses == 0 ? "—" : (r.lossAmount / r.losses).toStringAsFixed(2)}')
      else if (!busy && error == null)
        const Text('暂无已保存的实盘交割记录'),
      if (r != null && r.trades > 0)
        Text(
            '双边费用合计 ¥${r.totalFees.toStringAsFixed(2)} · 卖出均价高于买入但扣费后亏损 ${r.grossWinnersLostToFees} 笔'),
      if (r?.breakEvenRateAmongDecisiveTrades != null)
        Text(
            '若平均盈利与平均亏损维持本样本水平，盈亏笔中的保本胜率为 ${r!.breakEvenRateAmongDecisiveTrades!.toStringAsFixed(1)}%（剔除持平笔）。'),
    ]);
  }
}
