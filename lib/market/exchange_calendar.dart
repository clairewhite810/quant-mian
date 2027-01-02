import '../market_models.dart' show MarketRegion;
import 'derivatives_spec.dart';

/// Verified exchange-local calendars. Unknown years fail closed until updated.
/// Sources: SSE/SZSE/BSE 2025-2027 holiday notices (2027 released 2026-12-23),
/// HKEX CT/063/24, CT/075/25 and CT/077/26, NYSE hours-calendars, and the
/// 2027 five-exchange domestic futures holiday and night-session schedule.
class ExchangeCalendar {
  static const holidays = <MarketRegion, Map<int, Set<String>>>{
    MarketRegion.aShare: {
      2025: {
        '01-01',
        '01-28',
        '01-29',
        '01-30',
        '01-31',
        '02-03',
        '02-04',
        '04-04',
        '05-01',
        '05-02',
        '05-05',
        '06-02',
        '10-01',
        '10-02',
        '10-03',
        '10-06',
        '10-07',
        '10-08',
      },
      2026: {
        '01-01',
        '01-02',
        '02-16',
        '02-17',
        '02-18',
        '02-19',
        '02-20',
        '02-23',
        '04-06',
        '05-01',
        '05-04',
        '05-05',
        '06-19',
        '09-25',
        '10-01',
        '10-02',
        '10-05',
        '10-06',
        '10-07',
      },
      2027: {
        '01-01',
        '02-05',
        '02-08',
        '02-09',
        '02-10',
        '02-11',
        '02-12',
        '04-05',
        '05-03',
        '05-04',
        '05-05',
        '06-09',
        '09-15',
        '10-01',
        '10-04',
        '10-05',
        '10-06',
        '10-07',
      },
    },
    MarketRegion.hkShare: {
      2025: {
        '01-01',
        '01-29',
        '01-30',
        '01-31',
        '04-04',
        '04-18',
        '04-21',
        '05-01',
        '05-05',
        '07-01',
        '10-01',
        '10-07',
        '10-29',
        '12-25',
        '12-26',
      },
      2026: {
        '01-01',
        '02-17',
        '02-18',
        '02-19',
        '04-03',
        '04-06',
        '04-07',
        '05-01',
        '05-25',
        '06-19',
        '07-01',
        '10-01',
        '10-19',
        '12-25',
      },
      2027: {
        '01-01',
        '02-08',
        '02-09',
        '03-26',
        '03-29',
        '04-05',
        '05-13',
        '06-09',
        '07-01',
        '09-16',
        '10-01',
        '10-08',
        '12-27',
      },
    },
    MarketRegion.usShare: {
      2025: {
        '01-01',
        '01-09',
        '01-20',
        '02-17',
        '04-18',
        '05-26',
        '06-19',
        '07-04',
        '09-01',
        '11-27',
        '12-25',
      },
      2026: {
        '01-01',
        '01-19',
        '02-16',
        '04-03',
        '05-25',
        '06-19',
        '07-03',
        '09-07',
        '11-26',
        '12-25',
      },
      2027: {
        '01-01',
        '01-18',
        '02-15',
        '03-26',
        '05-31',
        '06-18',
        '07-05',
        '09-06',
        '11-25',
        '12-24',
      },
      2028: {
        '01-17',
        '02-21',
        '04-14',
        '05-29',
        '06-19',
        '07-04',
        '09-04',
        '11-23',
        '12-25',
      },
    },
    MarketRegion.cnFutures: {
      2025: {
        '01-01',
        '01-28',
        '01-29',
        '01-30',
        '01-31',
        '02-03',
        '02-04',
        '04-04',
        '05-01',
        '05-02',
        '05-05',
        '06-02',
        '10-01',
        '10-02',
        '10-03',
        '10-06',
        '10-07',
        '10-08',
      },
      2026: {
        '01-01',
        '01-02',
        '02-16',
        '02-17',
        '02-18',
        '02-19',
        '02-20',
        '02-23',
        '04-06',
        '05-01',
        '05-04',
        '05-05',
        '06-19',
        '09-25',
        '10-01',
        '10-02',
        '10-05',
        '10-06',
        '10-07',
      },
      2027: {
        '01-01',
        '02-05',
        '02-08',
        '02-09',
        '02-10',
        '02-11',
        '02-12',
        '04-05',
        '05-03',
        '05-04',
        '05-05',
        '06-09',
        '09-15',
        '10-01',
        '10-04',
        '10-05',
        '10-06',
        '10-07',
      },
    },
    MarketRegion.cnOptions: {
      2025: {
        '01-01',
        '01-28',
        '01-29',
        '01-30',
        '01-31',
        '02-03',
        '02-04',
        '04-04',
        '05-01',
        '05-02',
        '05-05',
        '06-02',
        '10-01',
        '10-02',
        '10-03',
        '10-06',
        '10-07',
        '10-08',
      },
      2026: {
        '01-01',
        '01-02',
        '02-16',
        '02-17',
        '02-18',
        '02-19',
        '02-20',
        '02-23',
        '04-06',
        '05-01',
        '05-04',
        '05-05',
        '06-19',
        '09-25',
        '10-01',
        '10-02',
        '10-05',
        '10-06',
        '10-07',
      },
      2027: {
        '01-01',
        '02-05',
        '02-08',
        '02-09',
        '02-10',
        '02-11',
        '02-12',
        '04-05',
        '05-03',
        '05-04',
        '05-05',
        '06-09',
        '09-15',
        '10-01',
        '10-04',
        '10-05',
        '10-06',
        '10-07',
      },
    },
  };

  static String dayKey(DateTime d) =>
      '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static bool isUsDst(DateTime instant) {
    final utc = instant.toUtc();
    int sunday(int month) {
      final first = DateTime.utc(utc.year, month, 1);
      return 1 + (7 - first.weekday) % 7;
    }

    final start = DateTime.utc(utc.year, 3, sunday(3) + 7, 7);
    final end = DateTime.utc(utc.year, 11, sunday(11), 6);
    return !utc.isBefore(start) && utc.isBefore(end);
  }

  static DateTime localDateTime(MarketRegion region, DateTime instant) =>
      instant.toUtc().add(
        Duration(
          hours: region == MarketRegion.usShare
              ? (isUsDst(instant) ? -4 : -5)
              : 8,
        ),
      );

  static bool isTradingDate(MarketRegion region, DateTime local) =>
      holidays[region]?[local.year] != null &&
      local.weekday <= DateTime.friday &&
      !holidays[region]![local.year]!.contains(dayKey(local));

  static DateTime? nextTradingDate(MarketRegion region, DateTime local) {
    var day = DateTime.utc(local.year, local.month, local.day + 1);
    while (holidays[region]?.containsKey(day.year) == true) {
      if (isTradingDate(region, day)) return day;
      day = day.add(const Duration(days: 1));
    }
    return null;
  }

  static bool sameLocalDate(
    MarketRegion region,
    DateTime first,
    DateTime second,
  ) {
    final a = localDateTime(region, first);
    final b = localDateTime(region, second);
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  static int closeMinute(MarketRegion region, DateTime local) {
    final key = dayKey(local);
    if (region == MarketRegion.aShare ||
        region == MarketRegion.cnFutures ||
        region == MarketRegion.cnOptions) {
      return 15 * 60;
    }
    if (region == MarketRegion.hkShare) {
      const halfDays = {
        2025: {'01-28', '12-24', '12-31'},
        2026: {'02-16', '12-24', '12-31'},
        2027: {'02-05', '12-24', '12-31'},
      };
      return halfDays[local.year]?.contains(key) == true ? 12 * 60 : 16 * 60;
    }
    const early = {
      2025: {'07-03', '11-28', '12-24'},
      2026: {'11-27', '12-24'},
      2027: {'11-26'},
      2028: {'07-03', '11-24'},
    };
    return early[local.year]?.contains(key) == true ? 13 * 60 : 16 * 60;
  }

  static bool _isHolidayDate(MarketRegion region, DateTime local) =>
      holidays[region]?[local.year]?.contains(dayKey(local)) == true;

  static bool _isKnownYear(MarketRegion region, int year) =>
      holidays[region]?[year] != null;

  /// Domestic futures evening session (21:00 -> post-midnight next morning) runs
  /// only on verified trading days that are not the eve of a statutory holiday,
  /// including Friday eves before Saturday-start holidays (e.g. 2027-04-02,
  /// 2027-04-30), and fails closed if the next day/Monday year is unverified.
  static bool _hasCnFuturesNightSessionOn(DateTime localTradingDay) {
    if (!isTradingDate(MarketRegion.cnFutures, localTradingDay)) return false;
    final nextDay = DateTime.utc(
      localTradingDay.year,
      localTradingDay.month,
      localTradingDay.day + 1,
    );
    if (!_isKnownYear(MarketRegion.cnFutures, nextDay.year) ||
        _isHolidayDate(MarketRegion.cnFutures, nextDay)) {
      return false;
    }
    if (localTradingDay.weekday == DateTime.friday) {
      final nextMonday = DateTime.utc(
        localTradingDay.year,
        localTradingDay.month,
        localTradingDay.day + 3,
      );
      if (!_isKnownYear(MarketRegion.cnFutures, nextMonday.year) ||
          _isHolidayDate(MarketRegion.cnFutures, nextMonday)) {
        return false;
      }
    }
    return true;
  }

  static ({bool open, int minutesToClose, bool known, String closedReason})
  session(MarketRegion region, DateTime instant, {String? symbol}) {
    final local = localDateTime(region, instant);
    final known = holidays[region]?[local.year] != null;
    final minute = local.hour * 60 + local.minute;

    if (region == MarketRegion.cnFutures) {
      final bool hasSymbol = symbol != null && symbol.trim().isNotEmpty;
      final int nightClose = hasSymbol
          ? DerivativeContractSpec.nightCloseMinute(symbol)
          : 150;
      final int postMidnightClose =
          (nightClose > 0 && nightClose < 12 * 60) ? nightClose : 0;

      // Post-midnight night session continuation (00:00 - 02:30 / 01:00) only
      // runs when the preceding trading day actually opened an evening session.
      if (postMidnightClose > 0 && minute < postMidnightClose) {
        final prevDay = DateTime.utc(local.year, local.month, local.day - 1);
        if (known &&
            _hasCnFuturesNightSessionOn(prevDay) &&
            !_isHolidayDate(region, local)) {
          return (
            open: true,
            minutesToClose: postMidnightClose - minute,
            known: known,
            closedReason: '',
          );
        }
      }

      if (!isTradingDate(region, local)) {
        return (
          open: false,
          minutesToClose: 0,
          known: known,
          closedReason: local.weekday > DateTime.friday ? '周末休市' : '节假日休市',
        );
      }

      // Day session: 09:00-11:30 & 13:30-15:00
      final bool morningOpen = minute >= 540 && minute < 690;
      final bool lunch = minute >= 690 && minute < 810;
      final bool afternoonOpen = minute >= 810 && minute < 900;
      if (morningOpen || afternoonOpen) {
        return (
          open: true,
          minutesToClose: 900 - minute,
          known: known,
          closedReason: '',
        );
      }

      // Evening night session: 21:00-23:59 (or 21:00-23:00).
      if (minute >= 1260 &&
          nightClose > 0 &&
          _hasCnFuturesNightSessionOn(local)) {
        if (nightClose >= 1260) {
          if (minute < nightClose) {
            return (
              open: true,
              minutesToClose: nightClose - minute,
              known: known,
              closedReason: '',
            );
          }
        } else {
          return (
            open: true,
            minutesToClose: (1440 - minute) + nightClose,
            known: known,
            closedReason: '',
          );
        }
      }

      return (
        open: false,
        minutesToClose: 0,
        known: known,
        closedReason: minute < 540
            ? '未开盘'
            : lunch
            ? '午间休市'
            : '已收盘',
      );
    }

    if (!isTradingDate(region, local)) {
      return (
        open: false,
        minutesToClose: 0,
        known: known,
        closedReason: local.weekday > DateTime.friday ? '周末休市' : '节假日休市',
      );
    }
    final close = closeMinute(region, local);
    final lunch =
        minute < close &&
        ((region == MarketRegion.aShare || region == MarketRegion.cnOptions)
            ? minute >= 690 && minute < 780
            : region == MarketRegion.hkShare && minute >= 720 && minute < 780);
    final open = minute >= 570 && minute < close && !lunch;
    return (
      open: open,
      minutesToClose: open ? close - minute : 0,
      known: known,
      closedReason: minute < 570
          ? '未开盘'
          : lunch
          ? '午间休市'
          : '已收盘',
    );
  }

  /// Next core-session opening as an instant, using DST on the opening date.
  static DateTime? nextUsOpen(DateTime instant) {
    final local = localDateTime(MarketRegion.usShare, instant);
    for (var offset = 0; offset < 10; offset++) {
      final standard = DateTime.utc(
        local.year,
        local.month,
        local.day + offset,
        14,
        30,
      );
      if (!isTradingDate(MarketRegion.usShare, standard)) continue;
      final open = isUsDst(standard)
          ? standard.subtract(const Duration(hours: 1))
          : standard;
      if (open.isAfter(instant)) return open;
    }
    return null;
  }
}
