/// Keeps a small number of market data reads in flight. Consumers can
/// evaluate completed reads as they arrive and still submit orders serially.
class CandidateReadWindow<T, R> {
  CandidateReadWindow(Iterable<T> candidates, this._read, {this.parallelism = 3})
    : assert(parallelism > 0),
      _candidates = candidates.iterator;

  final Iterator<T> _candidates;
  final Future<R> Function(T) _read;
  final int parallelism;
  final _pending = <int, Future<(int, T, R)>>{};
  int _nextId = 0;

  Future<(T, R)?> next() async {
    while (_pending.length < parallelism && _candidates.moveNext()) {
      final candidate = _candidates.current;
      final id = _nextId++;
      _pending[id] = _read(candidate).then((value) => (id, candidate, value));
    }
    if (_pending.isEmpty) return null;
    final (id, candidate, result) = await Future.any(_pending.values);
    _pending.remove(id);
    return (candidate, result);
  }
}
