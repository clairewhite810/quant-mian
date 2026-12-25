import 'dart:math';

import 'package:flutter/material.dart';

import '../market_models.dart';

class QuoteDepthPanel extends StatelessWidget {
  final MarketStockItem? quote;
  final int decimals;
  final String quoteStatus;
  const QuoteDepthPanel({
    super.key, required this.quote, required this.decimals, required this.quoteStatus,
  });

  @override
  Widget build(BuildContext context) {
    final value = quote;
    Widget row(bool ask, int index) {
      final prices = ask ? value?.askPrices : value?.bidPrices;
      final amounts = ask ? value?.askVolumes : value?.bidVolumes;
      final price = prices != null && index < prices.length && prices[index] > 0
          ? prices[index].toStringAsFixed(decimals) : '—';
      final qty = price != '—' && amounts != null && index < amounts.length &&
          amounts[index] > 0 ? '${amounts[index]}' : '—';
      return Row(children: [
        Text('${ask ? '卖' : '买'}${index + 1}',
            style: const TextStyle(color: Colors.white60, fontSize: 10)),
        const SizedBox(width: 3),
        Expanded(child: Align(alignment: Alignment.centerRight, child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(price, style: TextStyle(
            color: price == '—' ? Colors.white54 :
                ask ? const Color(0xFFF87171) : const Color(0xFF34D399),
            fontSize: 11, fontWeight: FontWeight.w700,
          )),
        ))),
        const SizedBox(width: 3),
        Expanded(child: Align(alignment: Alignment.centerRight, child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(qty, style: const TextStyle(color: Colors.white60, fontSize: 10)),
        ))),
      ]);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text('五档盘口\n$quoteStatus', style: const TextStyle(
            color: Colors.white70, fontSize: 10, fontWeight: FontWeight.w600,
          )),
          for (var i = 4; i >= 0; i--) row(true, i),
          const Divider(height: 6, color: Colors.white24),
          for (var i = 0; i < 5; i++) row(false, i),
        ],
      ),
    );
  }
}

class StockQuoteIdentity extends StatelessWidget {
  final MarketStockItem stock;
  final String exchange;
  const StockQuoteIdentity({
    super.key,
    required this.stock,
    required this.exchange,
  });

  @override
  Widget build(BuildContext context) {
    final known = stock.region != MarketRegion.unknown;
    final rule = !known ? '规则待核验' : stock.isT0 ? 'T+0' : 'T+1';
    final color = stock.isT0
        ? const Color(0xFF7E22CE)
        : const Color(0xFF0369A1);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(stock.name, style: const TextStyle(
          fontWeight: FontWeight.bold, fontSize: 13.5, color: Color(0xFF0F172A),
        )),
        const SizedBox(height: 2),
        Text('$exchange ${stock.code}', style: const TextStyle(
          fontSize: 12, color: Color(0xFF475569),
        )),
        const SizedBox(height: 2),
        Tooltip(
          message: !known ? '交易规则待核验' : stock.isT0
              ? '当日买入可当日卖出'
              : '当日买入最早在下一交易日卖出',
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: stock.isT0 ? const Color(0xFFF3E8FF) : const Color(0xFFE0F2FE),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              child: Text(rule, style: TextStyle(
                fontSize: 12, fontWeight: FontWeight.bold, color: color,
              )),
            ),
          ),
        ),
      ],
    );
  }
}

/// A single horizontal row; every category and full label remains reachable.
class MarketIndexStrip extends StatefulWidget {
  final List<Map<String, dynamic>> indices;
  const MarketIndexStrip({super.key, required this.indices});
  @override
  State<MarketIndexStrip> createState() => _MarketIndexStripState();
}

class _MarketIndexStripState extends State<MarketIndexStrip> {
  String category = '全部';
  @override
  Widget build(BuildContext context) {
    final categories = [
      '全部',
      ...widget.indices.map((e) => e['category']?.toString() ?? 'A股').toSet(),
    ];
    final selected = categories.contains(category) ? category : '全部';
    final entries = widget.indices.where(
      (e) => selected == '全部' || (e['category'] ?? 'A股') == selected,
    );
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final label in categories)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: ChoiceChip(
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    labelStyle: const TextStyle(fontSize: 12),
                    label: Text(label, softWrap: false),
                    selected: selected == label,
                    onSelected: (_) => setState(() => category = label),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          key: PageStorageKey('index-strip-$selected'),
          scrollDirection: Axis.horizontal,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final idx in entries)
                Container(
                  width: max(134, 146 * scale),
                  margin: const EdgeInsets.only(right: 10),
                  padding: const EdgeInsets.all(7),
                  decoration: BoxDecoration(
                    color: ((idx['change'] as num? ?? 0) >= 0
                            ? Colors.red
                            : Colors.green)
                        .withOpacity(.06),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.black12),
                  ),
                  child: Column(
                    children: [
                      Text(
                        idx['name']?.toString() ?? '指数',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        idx['price'] is num
                            ? (idx['price'] as num).toStringAsFixed(2)
                            : '--',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: (idx['change'] as num? ?? 0) >= 0
                              ? const Color(0xFFDC2626)
                              : const Color(0xFF059669),
                        ),
                      ),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        children: [
                          Text(
                            idx['changeAmount'] is num
                                ? '${(idx['changeAmount'] as num) >= 0 ? '+' : ''}${(idx['changeAmount'] as num).toStringAsFixed(2)}'
                                : '--',
                            style: const TextStyle(fontSize: 11),
                          ),
                          Text(
                            idx['change'] is num
                                ? '${(idx['change'] as num) >= 0 ? '+' : ''}${(idx['change'] as num).toStringAsFixed(2)}%'
                                : '--',
                            style: const TextStyle(fontSize: 11),
                          ),
                        ],
                      ),
                      if (idx['status'] != null)
                        Text(
                          '${idx['status']}',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.black54,
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class MarketBreadthPanel extends StatelessWidget {
  final int up, flat, down, limitUp, limitDown;
  final double temperature;
  const MarketBreadthPanel({
    super.key,
    required this.up,
    required this.flat,
    required this.down,
    required this.limitUp,
    required this.limitDown,
    required this.temperature,
  });
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: Colors.black12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 6,
          children: [
            Text(
              '上涨 $up家',
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFFDC2626),
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              '平盘 $flat家',
              style: const TextStyle(fontSize: 12.5, color: Colors.black54),
            ),
            Text(
              '下跌 $down家',
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFF059669),
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              '涨跌停 $limitUp : $limitDown',
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFFB91C1C),
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(
              '温度 ${temperature.toStringAsFixed(0)}°C',
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFFB91C1C),
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            height: 6,
            child: Row(
              children: [
                Expanded(
                  flex: max(1, up),
                  child: Container(color: const Color(0xFFEF4444)),
                ),
                Expanded(
                  flex: max(1, flat),
                  child: Container(color: const Color(0xFFCBD5E1)),
                ),
                Expanded(
                  flex: max(1, down),
                  child: Container(color: const Color(0xFF10B981)),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

class QuoteSummaryHeader extends StatelessWidget {
  final String name, symbol, hint;
  final double price, changeAmount, changePct, previousClose;
  final MarketStockItem? quote;
  final VoidCallback onFullScreen;
  const QuoteSummaryHeader({
    super.key,
    required this.name,
    required this.symbol,
    required this.price,
    required this.changeAmount,
    required this.changePct,
    required this.previousClose,
    required this.hint,
    required this.onFullScreen,
    this.quote,
  });
  @override
  Widget build(BuildContext context) {
    const red = Color(0xFFFF5252), green = Color(0xFF00E676);
    final color = changePct >= 0 ? red : green;
    final dec = price < 2 ? 3 : 2;
    String number(double? value) =>
        value != null && value.isFinite && value > 0 ? value.toStringAsFixed(dec) : '—';
    String percent(double? value) =>
        value != null && value.isFinite ? '${value.toStringAsFixed(2)}%' : '—';
    final data = quote;
    final buy = data != null && data.outerBuyVolume + data.innerSellVolume > 0
        ? (data.activeBuyFlowRatio * 100).round().clamp(0, 100) : null;
    final metrics = <(String, String)>[
      ('今开', number(quote?.open)),
      ('最高', number(quote?.high)),
      ('换手', percent(quote?.turnoverRate)),
      ('昨收', number(previousClose)),
      ('最低', number(quote?.low)),
      ('量比', number(quote?.volRatio)),
      ('振幅', percent(quote?.amplitude)),
      ('委比', percent(quote?.hasRealOrderBook == true ? quote!.orderBookImbalance * 100 : null)),
      ('外盘', percent(buy?.toDouble())),
    ];
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                name,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                '($symbol)',
                style: const TextStyle(
                  color: Color(0xFF94A3B8),
                  fontSize: 12.5,
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                price > 0 ? price.toStringAsFixed(dec) : '--',
                style: TextStyle(
                  color: color,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
              if (price > 0 && previousClose > 0) Text(
                '${changePct >= 0 ? '+' : ''}${changeAmount.toStringAsFixed(dec)}  ${changePct >= 0 ? '+' : ''}${changePct.toStringAsFixed(2)}%',
                style: TextStyle(color: color, fontSize: 13),
              ),
            ],
          ),
          const SizedBox(height: 8),
          LayoutBuilder(
            builder: (context, box) {
              final scale = MediaQuery.textScalerOf(context).scale(12.5) / 12.5;
              final columns = (box.maxWidth / (110 * scale)).floor().clamp(
                1,
                3,
              );
              final width = (box.maxWidth - (columns - 1) * 8) / columns;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: metrics
                    .map(
                      (m) => SizedBox(
                        width: width,
                        child: Wrap(
                          spacing: 6,
                          children: [
                            Text(
                              m.$1,
                              style: const TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 12.5,
                              ),
                            ),
                            Text(
                              m.$2,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                    .toList(),
              );
            },
          ),
          if (buy != null) ...[
            const SizedBox(height: 12),
            Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              Text(
                '外盘主动买 $buy%',
                style: const TextStyle(color: red, fontSize: 12),
              ),
              Text(
                '内盘主动卖 ${100 - buy}%',
                style: const TextStyle(color: green, fontSize: 12),
              ),
            ],
          ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              value: buy / 100,
              color: red,
              backgroundColor: green,
            ),
          ],
          const SizedBox(height: 8),
          Text(
            hint,
            style: const TextStyle(fontSize: 12, color: Color(0xFFCBD5E1)),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: onFullScreen,
              icon: const Icon(Icons.fullscreen, size: 16),
              label: const Text('全屏K线', style: TextStyle(fontSize: 12.5)),
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                backgroundColor: const Color(0xFF1E88E5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
