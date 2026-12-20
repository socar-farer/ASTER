/// Injectable time source.
///
/// Domain code must never call `DateTime.now()` directly: tests replay exact
/// sequences, and the turn ledger needs a single notion of "now" per commit.
abstract class Clock {
  const Clock();

  DateTime nowUtc();

  int nowMs() => nowUtc().millisecondsSinceEpoch;
}

class SystemClock extends Clock {
  const SystemClock();

  @override
  DateTime nowUtc() => DateTime.now().toUtc();
}

/// Frozen clock for tests; can be advanced explicitly.
class FixedClock extends Clock {
  FixedClock(this._now);

  DateTime _now;

  void advance(Duration d) => _now = _now.add(d);

  void set(DateTime t) => _now = t;

  @override
  DateTime nowUtc() => _now.toUtc();
}

/// Milliseconds since epoch helpers used across DAOs (all timestamps are UTC ms).
int nowMs(Clock clock) => clock.nowMs();

DateTime fromMs(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
