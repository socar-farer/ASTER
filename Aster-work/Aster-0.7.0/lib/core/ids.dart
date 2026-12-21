import 'dart:math';

/// Crockford base32 alphabet — excludes I, L, O, U to keep ids readable.
const String _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

final Random _rng = Random.secure();

/// Generates a lexicographically sortable, time-prefixed identifier (ULID-ish).
///
/// The first 10 characters encode the millisecond timestamp, so ids created
/// later sort after ids created earlier. This matters for the event log, where
/// replay order must be stable even when two writes share a millisecond.
///
/// [prefix] is a short kind tag (e.g. `msg`, `trn`) kept for debuggability; it
/// never participates in ordering.
String newId([String prefix = '']) {
  final int ms = DateTime.now().toUtc().millisecondsSinceEpoch;
  final StringBuffer out = StringBuffer();
  if (prefix.isNotEmpty) {
    out
      ..write(prefix)
      ..write('_');
  }
  // 48 bit timestamp -> 10 base32 chars.
  for (int shift = 45; shift >= 0; shift -= 5) {
    out.write(_alphabet[(ms >> shift) & 0x1F]);
  }
  // 80 bits of randomness -> 16 base32 chars.
  for (int i = 0; i < 16; i++) {
    out.write(_alphabet[_rng.nextInt(32)]);
  }
  return out.toString();
}

/// Deterministic id source for tests: increments instead of using entropy.
class SequentialIds {
  SequentialIds([this.seed = 0]);

  int seed;
  final StringBuffer _buf = StringBuffer();

  String next(String prefix) {
    seed += 1;
    _buf
      ..clear()
      ..write(prefix)
      ..write('_')
      ..write(seed.toString().padLeft(8, '0'));
    return _buf.toString();
  }
}
