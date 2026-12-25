import 'dart:async';

/// A cycle shares one clock. Read timeouts cannot abandon an in-flight order.
class TradingReadBudget {
  final Duration total;
  final Duration Function() _elapsed;

  TradingReadBudget(this.total, {Duration Function()? elapsed})
    : _elapsed = elapsed ?? _startClock();

  static Duration Function() _startClock() {
    final timer = Stopwatch()..start();
    return () => timer.elapsed;
  }

  Duration get remaining => total - _elapsed();
  bool get exhausted => remaining <= Duration.zero;

  Future<T> read<T>(
    String label,
    Future<T> Function() operation, {
    required Duration limit,
  }) async {
    final started = _elapsed();
    final left = total - started;
    if (left <= Duration.zero) throw TimeoutException(label);
    final allowed = left < limit ? left : limit;
    final result = await operation().timeout(
      allowed,
      onTimeout: () => throw TimeoutException(label),
    );
    if (_elapsed() - started >= allowed) throw TimeoutException(label);
    return result;
  }

  /// A failed candidate read may be skipped while the round still has time.
  Future<T?> readCandidate<T>(
    String label,
    Future<T?> Function() operation, {
    required Duration limit,
    required void Function() onTimeout,
  }) async {
    try {
      return await read(label, operation, limit: limit);
    } on TimeoutException {
      onTimeout();
      return null;
    }
  }
}
