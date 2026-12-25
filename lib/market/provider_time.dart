import '../market_models.dart' show MarketRegion;
import 'exchange_calendar.dart';

/// Provider event time, never the local HTTP receipt time.
class ProviderTime {
  static final unknown = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
  static DateTime epoch(dynamic value) {
    final n = int.tryParse(value?.toString() ?? '');
    if (n == null || n <= 0 || n > 9999999999999) return unknown;
    return DateTime.fromMillisecondsSinceEpoch(
      n < 100000000000 ? n * 1000 : n,
      isUtc: true,
    );
  }

  static DateTime tencent(String raw, MarketRegion region) {
    var text = raw.trim();
    if (RegExp(r'^\d{14}$').hasMatch(text)) {
      text =
          '${text.substring(0, 4)}-${text.substring(4, 6)}-${text.substring(6, 8)} ${text.substring(8, 10)}:${text.substring(10, 12)}:${text.substring(12, 14)}';
    }
    final match = RegExp(
      r'^(\d{4})[-/](\d{2})[-/](\d{2}) (\d{2}):(\d{2}):(\d{2})$',
    ).firstMatch(text);
    if (match == null) return unknown;
    final n = List.generate(6, (i) => int.parse(match.group(i + 1)!));
    final local = DateTime.utc(n[0], n[1], n[2], n[3], n[4], n[5]);
    if (local.year != n[0] ||
        local.month != n[1] ||
        local.day != n[2] ||
        local.hour != n[3] ||
        local.minute != n[4] ||
        local.second != n[5])
      return unknown;
    if (region != MarketRegion.usShare)
      return local.subtract(const Duration(hours: 8));
    final candidates =
        [
              local.add(const Duration(hours: 4)),
              local.add(const Duration(hours: 5)),
            ]
            .where(
              (utc) => ExchangeCalendar.localDateTime(region, utc) == local,
            )
            .toList();
    // Ambiguous or nonexistent DST wall-clock times are unusable.
    return candidates.length == 1 ? candidates.single : unknown;
  }

  /// Sina GB regular-session price uses field 25 (EST/EDT), year in field 29.
  /// Field 3 is not the last regular trade time and must not refresh old prices.
  static DateTime sinaRegular(List<String> fields) {
    if (fields.length <= 29) return unknown;
    final match = RegExp(
      r'^(\w{3})\s+(\d{1,2})\s+(\d{1,2}):(\d{2})(AM|PM)\s+(EST|EDT)$',
    ).firstMatch(fields[25].trim());
    final year = int.tryParse(fields[29]);
    if (match == null || year == null) return unknown;
    const months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec',
    ];
    final month = months.indexOf(match[1]!) + 1;
    final hour = int.parse(match[3]!);
    final day = int.parse(match[2]!);
    final minute = int.parse(match[4]!);
    if (month == 0 || hour < 1 || hour > 12 || minute > 59) return unknown;
    final local = DateTime.utc(
      year,
      month,
      day,
      hour % 12 + (match[5] == 'PM' ? 12 : 0),
      minute,
    );
    if (local.month != month || local.day != day) return unknown;
    final utc = local.add(Duration(hours: match[6] == 'EDT' ? 4 : 5));
    return ExchangeCalendar.localDateTime(MarketRegion.usShare, utc) == local
        ? utc
        : unknown;
  }
}
