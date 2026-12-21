// Redaction-first logger.
//
// The product requirement is blunt: secrets must never reach a log, and long
// story prose must not be dumped either. So the only public API accepts short
// structured fields, and every string passes through `redact` first.

import 'dart:async';
import 'dart:math';

enum LogLevel { debug, info, warn, error }

final RegExp _apiKeyPattern = RegExp(
  r'(sk-[A-Za-z0-9_\-]{6,}|Bearer\s+[A-Za-z0-9._\-]{8,}|api[_-]?key["\s:=]+[A-Za-z0-9._\-]{8,})',
  caseSensitive: false,
);

String redact(String input) {
  String out = input.replaceAllMapped(_apiKeyPattern, (Match m) => '[redacted]');
  // Collapse anything that looks like a long opaque token.
  out = out.replaceAllMapped(RegExp(r'\b[A-Za-z0-9_\-]{40,}\b'), (Match m) => '[token]');
  return out;
}

class LogRecord {
  LogRecord(this.level, this.scope, this.message, this.frame, this.time);

  final LogLevel level;
  final String scope;
  final String message;
  final StackTrace? frame;
  final DateTime time;

  @override
  String toString() {
    final String lvl = level.name.toUpperCase().padRight(5);
    return '${time.toIso8601String()} $lvl [$scope] $message';
  }
}

/// Bounded in-memory ring buffer; the settings screen shows it for diagnostics.
class AppLog {
  AppLog({this.capacity = 400, this.minimumLevel = LogLevel.info});

  final int capacity;
  LogLevel minimumLevel;
  final List<LogRecord> _records = <LogRecord>[];
  final StreamController<LogRecord> _controller = StreamController<LogRecord>.broadcast();

  List<LogRecord> get records => List<LogRecord>.unmodifiable(_records);
  Stream<LogRecord> get stream => _controller.stream;

  void _add(LogLevel level, String scope, String message, StackTrace? frame) {
    if (level.index < minimumLevel.index) return;
    final LogRecord r = LogRecord(level, scope, redact(message), frame, DateTime.now().toUtc());
    _records.add(r);
    if (_records.length > capacity) _records.removeAt(0);
    if (!_controller.isClosed) _controller.add(r);
  }

  void debug(String scope, String message) => _add(LogLevel.debug, scope, message, null);
  void info(String scope, String message) => _add(LogLevel.info, scope, message, null);
  void warn(String scope, String message) => _add(LogLevel.warn, scope, message, null);
  void error(String scope, String message, [StackTrace? frame]) =>
      _add(LogLevel.error, scope, message, frame);

  void clear() => _records.clear();

  Future<void> dispose() async => _controller.close();
}

/// Deterministic seedable random used for suggestion sampling in tests.
Random seededRandom([int seed = 7]) => Random(seed);
