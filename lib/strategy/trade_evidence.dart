import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Canonical evidence key: restarting or backing up cannot create new learning.
class TradeEvidence {
  static String fingerprint(List<Map<String, dynamic>> records) {
    final closes =
        records
            .where((r) => '${r['action']}'.contains('平仓'))
            .map(
              (r) => jsonEncode([
                r['id'],
                r['symbol'],
                r['trade_time'],
                r['amount'],
                r['price'],
                r['fee'],
                r['realized_pnl'],
              ]),
            )
            .toList()
          ..sort();
    return sha256.convert(utf8.encode(jsonEncode(closes))).toString();
  }
}
