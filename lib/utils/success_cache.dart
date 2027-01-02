/// Computes a value on first use and keeps it. A failure is not kept: the next
/// call computes it again, so a transient error does not last until a restart.
///
/// When [ttl] is set, values older than [ttl] are recomputed on the next call.
/// Call [invalidate] to force recomputation on the next call (for example when
/// a long-running collector encounters a signature error).
class SuccessCache<T> {
  SuccessCache(this._compute, {this.ttl, DateTime Function()? now}) : _now = now ?? DateTime.now;

  final Future<T> Function() _compute;
  final Duration? ttl;
  final DateTime Function() _now;

  Future<T>? _value;
  DateTime? _computedAt;
  int _generation = 0;

  Future<T> call() {
    if (_value != null && _isExpired()) {
      _clear();
    }
    final generation = _generation;
    return _value ??= _attempt(generation);
  }

  /// Drops any cached value or in-flight result so the next call recomputes.
  void invalidate() {
    _generation++;
    _clear();
  }

  bool _isExpired() {
    final limit = ttl;
    final computedAt = _computedAt;
    if (limit == null || computedAt == null) return false;
    return _now().difference(computedAt) >= limit;
  }

  void _clear() {
    _value = null;
    _computedAt = null;
  }

  Future<T> _attempt(int generation) async {
    try {
      final result = await _compute();
      if (_generation == generation) {
        _computedAt = _now();
      }
      return result;
    } catch (_) {
      if (_generation == generation) {
        _clear();
      }
      rethrow;
    }
  }
}
