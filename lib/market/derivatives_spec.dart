/// Multi-market domestic futures & options contract specifications.
enum PositionSide { long, short }

enum OrderOffsetFlag { open, close, closeToday }

class DerivativeContractSpec {
  static final RegExp _cnFuturesCodeRegExp = RegExp(
    r'^(IF|IH|IC|IM|TF|TS|T|TL|AU|AG|CU|AL|ZN|PB|NI|SN|RB|HC|SS|SC|LU|FU|BU|RU|NR|SP|AO|BR|EC|I|J|JM|M|Y|A|B|P|C|CS|JD|LH|L|V|PP|EB|EG|PG|SR|CF|CY|TA|MA|FG|SA|UR|OI|RM|SF|SM|AP|CJ|PK|SH|PX|SI|LC|PS)(0|\d{3,4})$',
    caseSensitive: false,
  );

  static final RegExp _etfOption8DigitRegExp = RegExp(r'^(100|900)\d{5}$');

  static final RegExp _indexOptionRegExp = RegExp(
    r'^[A-Z]{2}\d{3,4}-[CP]-\d+(\.\d+)?$',
    caseSensitive: false,
  );

  static final RegExp _etfOptionVerboseRegExp = RegExp(
    r'^\d{6}[CP]\d{4}[MA]\d{5}$',
    caseSensitive: false,
  );

  static final RegExp _productPrefixRegExp = RegExp(r'^([A-Z]+)(0|\d{3,4})$');

  static const Set<String> _financialFuturesProducts = {
    'IF',
    'IH',
    'IC',
    'IM',
    'T',
    'TF',
    'TS',
    'TL',
  };

  static const Set<String> _night0230Products = {'AU', 'AG', 'SC'};

  static const Set<String> _night0100Products = {
    'CU',
    'AL',
    'ZN',
    'PB',
    'NI',
    'SN',
  };

  static const Set<String> _night2300Products = {
    'RB',
    'HC',
    'I',
    'M',
    'Y',
    'P',
    'TA',
    'MA',
    'FG',
    'SA',
    'SR',
    'CF',
    'RU',
    'FU',
    'BU',
    'SP',
    'SS',
    'LU',
    'NR',
    'AO',
    'BR',
    'J',
    'JM',
    'A',
    'B',
    'C',
    'CS',
    'L',
    'V',
    'PP',
    'EB',
    'EG',
    'PG',
    'CY',
    'OI',
    'RM',
    'SH',
    'PX',
  };

  static String _stripPrefix(String symbol) {
    final clean = symbol.trim().toUpperCase();
    if (clean.startsWith('CNFUT_')) return clean.substring(6);
    if (clean.startsWith('FUT_')) return clean.substring(4);
    if (clean.startsWith('CNOPT_')) return clean.substring(6);
    if (clean.startsWith('OPT_')) return clean.substring(4);
    return clean;
  }

  /// Extracts the domestic futures product code (e.g. `IF2506` -> `IF`, `FUT_RB2510` -> `RB`).
  static String extractProductCode(String symbol) {
    final core = _stripPrefix(symbol);
    final match = _productPrefixRegExp.firstMatch(core);
    return match?.group(1) ?? '';
  }

  /// Returns true for China domestic futures symbols (e.g. `IF2506`, `RB2510`, `FUT_AU2506`, `CNFUT_CU2505`).
  /// Does not match US stocks (e.g. `AAPL`, `NVDA`, `PDD`, `BRK.B`) or 5/6-digit equity codes.
  static bool isCnFutures(String symbol) {
    final clean = symbol.trim().toUpperCase();
    if (clean.isEmpty) return false;
    if (clean.startsWith('FUT_') || clean.startsWith('CNFUT_')) {
      return _stripPrefix(clean).isNotEmpty;
    }
    return _cnFuturesCodeRegExp.hasMatch(clean);
  }

  /// Returns true for China domestic ETF or index options symbols.
  static bool isCnOptions(String symbol) {
    final clean = symbol.trim().toUpperCase();
    if (clean.isEmpty) return false;
    if (clean.startsWith('OPT_') || clean.startsWith('CNOPT_')) {
      return _stripPrefix(clean).isNotEmpty;
    }
    return _etfOption8DigitRegExp.hasMatch(clean) ||
        _indexOptionRegExp.hasMatch(clean) ||
        _etfOptionVerboseRegExp.hasMatch(clean);
  }

  /// Returns true if the symbol represents a CFFEX financial futures contract.
  static bool isFinancialFutures(String symbol) {
    if (!isCnFutures(symbol)) return false;
    return _financialFuturesProducts.contains(extractProductCode(symbol));
  }

  /// Returns the contract multiplier (1.0 for equities).
  static double contractMultiplier(String symbol) {
    if (isCnOptions(symbol)) {
      final core = _stripPrefix(symbol);
      if (_indexOptionRegExp.hasMatch(core)) {
        return 100.0;
      }
      return 10000.0;
    }
    if (!isCnFutures(symbol)) {
      return 1.0;
    }
    final product = extractProductCode(symbol);
    switch (product) {
      case 'IF':
      case 'IH':
        return 300.0;
      case 'IC':
      case 'IM':
        return 200.0;
      case 'T':
      case 'TF':
      case 'TL':
        return 10000.0;
      case 'TS':
        return 20000.0;
      case 'AU':
      case 'SC':
        return 1000.0;
      case 'AG':
        return 15.0;
      case 'CU':
      case 'AL':
      case 'ZN':
      case 'PB':
      case 'SS':
      case 'L':
      case 'V':
      case 'PP':
      case 'EB':
      case 'CF':
      case 'CY':
      case 'TA':
      case 'MA':
      case 'SF':
      case 'SM':
      case 'PK':
      case 'SI':
      case 'PX':
      case 'AP':
      case 'CJ':
        return 5.0;
      case 'NI':
      case 'SN':
      case 'LC':
        return 1.0;
      case 'RB':
      case 'HC':
      case 'M':
      case 'Y':
      case 'P':
      case 'C':
      case 'I':
      case 'A':
      case 'B':
      case 'CS':
      case 'JD':
      case 'EG':
      case 'SR':
      case 'OI':
      case 'RM':
      case 'RU':
      case 'NR':
      case 'SP':
      case 'FU':
      case 'BU':
      case 'LU':
      case 'BR':
        return 10.0;
      case 'LH':
        return 16.0;
      case 'FG':
      case 'SA':
      case 'UR':
      case 'AO':
      case 'PG':
      case 'SH':
        return 20.0;
      case 'JM':
        return 60.0;
      case 'J':
        return 100.0;
      default:
        return 10.0;
    }
  }

  /// Returns the initial margin ratio (financial futures 0.12, commodity futures 0.10,
  /// options 0.15, equities 1.0).
  static double marginRatio(String symbol) {
    if (isCnOptions(symbol)) return 0.15;
    if (isCnFutures(symbol)) {
      return isFinancialFutures(symbol) ? 0.12 : 0.10;
    }
    return 1.0;
  }

  /// Returns the night session close time in minutes from midnight:
  /// - `150` (02:30 next day) for AU/AG/SC
  /// - `60` (01:00 next day) for CU/AL/ZN/PB/NI/SN
  /// - `1380` (23:00 same day) for major commodity night-session products
  /// - `0` (no night session) for financial futures, options, day-only commodities, and equities
  static int nightCloseMinute(String symbol) {
    if (isCnOptions(symbol) || !isCnFutures(symbol)) return 0;
    final product = extractProductCode(symbol);
    if (_night0230Products.contains(product)) return 150;
    if (_night0100Products.contains(product)) return 60;
    if (_night2300Products.contains(product)) return 1380;
    return 0;
  }

  /// Returns true if the domestic futures contract has a night trading session.
  static bool hasNightSession(String symbol) => nightCloseMinute(symbol) > 0;
}
