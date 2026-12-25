/// Coalesces concurrent reads and briefly caches results, including misses.
/// Execution quotes retain their original timestamps and are validated later.
class RequestCache<T> {
  final Duration ttl;
  final DateTime Function() clock;
  final int capacity;
  final bool Function(T value)? shouldCache;
  final _values = <String, ({DateTime at, T value})>{};
  final _pending = <String, Future<T>>{};
  RequestCache({
    required this.ttl,
    this.capacity = 256,
    DateTime Function()? clock,
    this.shouldCache,
  }) : clock = clock ?? DateTime.now;
  Future<T> read(String key, Future<T> Function() fetch, {bool force = false}) {
    if (_pending.containsKey(key)) return _pending[key]!;
    final old = _values[key];
    if (!force && old != null && clock().difference(old.at) < ttl) {
      return Future.value(old.value);
    }
    final future = Future<T>.sync(fetch).then((value) {
      if (shouldCache == null || shouldCache!(value)) {
        _values.remove(key);
        _values[key] = (at: clock(), value: value);
        if (_values.length > capacity) _values.remove(_values.keys.first);
      }
      return value;
    }).whenComplete(() {
      _pending.remove(key);
    });
    _pending[key] = future;
    return future;
  }
}
