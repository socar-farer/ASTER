/// Shared retry pacing for the text adapters.
///
/// Honours `Retry-After` (delta-seconds form, which is what OpenAI-compatible
/// gateways send on 429), falls back to quadratic backoff, and adds jitter so
/// several stories retrying against the same gateway do not synchronise.
library;

import 'dart:math' as math;

import 'package:dio/dio.dart';

final math.Random _jitter = math.Random();

Duration retryDelay(DioException e, int attempt) {
  const Duration cap = Duration(seconds: 20);
  final String? retryAfter = e.response?.headers.value('retry-after');
  if (retryAfter != null) {
    final int? seconds = int.tryParse(retryAfter.trim());
    if (seconds != null && seconds >= 0) {
      final Duration asked = Duration(seconds: seconds);
      return asked > cap ? cap : asked;
    }
  }
  final int baseMs = math.min(8000, 400 * attempt * attempt);
  return Duration(milliseconds: baseMs + _jitter.nextInt(250));
}