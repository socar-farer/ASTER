import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/domain/provider.dart';
import '../../core/failures.dart';
import '../../core/text/sse.dart';
import 'retry.dart';
import 'text_generation.dart';

/// Adapter for anything speaking the OpenAI chat-completions protocol.
///
/// Kept deliberately thin: no model-name table, no capability guessing beyond
/// what [ProviderProfile] declares, because the brief targets "OpenAI-compatible"
/// broadly and every vendor drifts. Two concrete concessions to reality:
///
///  * `baseUrl` may or may not already include `/v1` and may even be the full
///    `/chat/completions` path,
///  * `usage` is optional and often absent while streaming, so token accounting
///    falls back to the estimator and marks the row as estimated.
class OpenAiCompatibleAdapter implements TextAdapter {
  OpenAiCompatibleAdapter({
    required this.profile,
    required SecretResolver secret,
    String? apiKey,
    Dio? dio,
  })  : _secret = secret,
        _apiKey = apiKey,
        _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: Duration(milliseconds: profile.timeoutMs),
              sendTimeout: const Duration(seconds: 30),
              validateStatus: (int? code) => code != null && code < 500,
            ));

  final ProviderProfile profile;
  final Dio _dio;
  final SecretResolver _secret;
  String? _apiKey;
  final Set<CancelToken> _inFlight = <CancelToken>{};

  @override
  void cancelCurrent() {
    for (final CancelToken token in _inFlight.toList(growable: false)) {
      if (!token.isCancelled) token.cancel('cancelled by user');
    }
    _inFlight.clear();
  }

  CancelToken _newToken() {
    final CancelToken token = CancelToken();
    _inFlight.add(token);
    return token;
  }

  Future<String?> _key() async {
    if (_apiKey != null) return _apiKey;
    final String? ref = profile.secretRef;
    if (ref == null || ref.isEmpty) return null;
    _apiKey = await _secret(ref);
    return _apiKey;
  }

  /// Normalises a user-entered base URL into an endpoint.
  String get endpoint {
    String base = profile.baseUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/chat/completions')) return base;
    return '$base/chat/completions';
  }

  String get modelsEndpoint {
    String base = profile.baseUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/chat/completions')) {
      return base.replaceFirst(RegExp(r'/chat/completions$'), '/models');
    }
    return '$base/models';
  }

  Future<Map<String, String>> _headers() async {
    final String? key = await _key();
    return <String, String>{
      'content-type': 'application/json',
      'accept': 'text/event-stream, application/json',
      if (key != null && key.isNotEmpty) 'authorization': 'Bearer $key',
      ...profile.extraHeaders,
    };
  }

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    if (!profile.capabilities.streaming) {
      final GenerationResult r = await complete(request.copyForStreaming());
      yield GenerationChunk(delta: r.text, usage: r.usage, done: true);
      return;
    }

    final Map<String, String> headers = await _headers();
    final Map<String, Object?> body = request.toBody(profile.capabilities);

    final CancelToken token = _newToken();
    Response<ResponseBody> res;
    try {
      res = await _dio.post<ResponseBody>(
        endpoint,
        data: body,
        options: Options(
          responseType: ResponseType.stream,
          headers: headers,
          receiveTimeout: Duration(milliseconds: profile.timeoutMs),
        ),
        cancelToken: token,
      );
    } on DioException catch (e) {
      _inFlight.remove(token);
      throw _mapError(e);
    }

    final int? code = res.statusCode;
    if (code == 401 || code == 403) {
      _inFlight.remove(token);
      throw ProviderException(
        FailureKind.auth,
        '认证失败（HTTP $code）：检查 API Key 是否有效',
        statusCode: code,
        providerId: profile.id,
      );
    }
    if (code != null && code >= 400) {
      _inFlight.remove(token);
      throw ProviderException(
        _kindForStatus(code),
        '服务端返回 HTTP $code',
        statusCode: code,
        providerId: profile.id,
      );
    }
    final ResponseBody? rb = res.data;
    if (rb == null) {
      _inFlight.remove(token);
      throw ProviderException(FailureKind.malformed, '空响应体', providerId: profile.id);
    }

    final SseDecoder decoder = SseDecoder();
    TokenUsage? usage;
    String? finish;

    // `utf8.decoder` is a chunked converter: it holds partial multi-byte
    // sequences between chunks instead of emitting replacement characters.
    try {
      await for (final String text in utf8.decoder.bind(rb.stream)) {
        final List<SseEvent> events = decoder.add(text);
        for (final SseEvent ev in events) {
          if (ev.isDone) {
            yield GenerationChunk(done: true, usage: usage, finishReason: finish ?? 'stop');
            return;
          }
          if (ev.data.isEmpty) continue;
          final Object? decoded = _tryJson(ev.data);
          if (decoded is! Map<String, Object?>) continue;
          final Object? err = decoded['error'];
          if (err != null) {
            throw ProviderException(
              FailureKind.server,
              'stream error: ${err is Map ? err['message'] : err}',
              providerId: profile.id,
            );
          }
          final Object? u = decoded['usage'];
          if (u is Map<String, Object?>) {
            usage = TokenUsage(
              promptTokens: (u['prompt_tokens'] as num?)?.toInt() ?? 0,
              completionTokens: (u['completion_tokens'] as num?)?.toInt() ?? 0,
            );
          }
          final List<Object?> choices = decoded['choices'] as List<Object?>? ?? const <Object?>[];
          if (choices.isEmpty) continue;
          final Map<String, Object?> choice = (choices.first as Map<Object?, Object?>).cast<String, Object?>();
          finish = (choice['finish_reason'] as String?) ?? finish;
          final Object? delta = choice['delta'];
          String piece = '';
          String thinking = '';
          if (delta is Map) {
            final Object? c = delta['content'];
            if (c is String) piece = c;
            // DeepSeek-R1 and friends stream the chain of thought separately;
            // surface it as reasoning instead of dropping it on the floor.
            final Object? r = delta['reasoning_content'] ?? delta['reasoning'];
            if (r is String) thinking = r;
          } else {
            final Object? c = choice['text'];
            if (c is String) piece = c;
          }
          if (piece.isEmpty && thinking.isEmpty && finish == null) continue;
          if (piece.isNotEmpty || thinking.isNotEmpty) {
            yield GenerationChunk(delta: piece, reasoningDelta: thinking);
          }
        }
      }
    } on DioException catch (e) {
      throw _mapError(e);
    } finally {
      _inFlight.remove(token);
    }
    yield GenerationChunk(done: true, usage: usage, finishReason: finish ?? 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    final Map<String, String> headers = await _headers();
    final Map<String, Object?> body = request.copyForStreaming().toBody(profile.capabilities);
    final Stopwatch sw = Stopwatch()..start();

    int attempt = 0;
    while (true) {
      attempt += 1;
      final CancelToken token = _newToken();
      try {
        final Response<Object?> res = await _dio.post<Object?>(
          endpoint,
          data: body,
          options: Options(
            headers: headers,
            receiveTimeout: Duration(milliseconds: profile.timeoutMs),
          ),
          cancelToken: token,
        );
        // validateStatus admits 4xx so the body can be inspected; a 4xx without
        // an `error` field must still fail loudly instead of returning empty
        // text as a "successful" completion.
        final int code = res.statusCode ?? 0;
        if (code >= 400) {
          final Object? d = res.data;
          final Object? err = d is Map ? d['error'] : null;
          throw ProviderException(
            code == 401 || code == 403 ? FailureKind.auth : _kindForStatus(code),
            err is Map ? '${err['message']}' : '服务端返回 HTTP $code',
            statusCode: code,
            providerId: profile.id,
          );
        }
        final Object? data = res.data;
        if (data is! Map) {
          throw ProviderException(FailureKind.malformed, '响应不是 JSON 对象', providerId: profile.id);
        }
        final Map<String, Object?> map = (data as Map<Object?, Object?>).cast<String, Object?>();
        final Object? err = map['error'];
        if (err != null) {
          throw ProviderException(
            FailureKind.server,
            '服务端错误：${err is Map ? err['message'] : err}',
            providerId: profile.id,
            statusCode: res.statusCode,
          );
        }
        final List<Object?> choices = map['choices'] as List<Object?>? ?? const <Object?>[];
        String text = '';
        String finish = '';
        if (choices.isNotEmpty) {
          final Map<String, Object?> choice = (choices.first as Map<Object?, Object?>).cast<String, Object?>();
          finish = (choice['finish_reason'] as String?) ?? '';
          final Object? msg = choice['message'];
          if (msg is Map) {
            text = (msg['content'] as String?) ?? '';
          } else if (choice['text'] is String) {
            text = choice['text']! as String;
          }
        }
        final Object? u = map['usage'];
        final TokenUsage usage = u is Map
            ? TokenUsage(
                promptTokens: ((u as Map<Object?, Object?>)['prompt_tokens'] as num?)?.toInt() ?? 0,
                completionTokens: (u['completion_tokens'] as num?)?.toInt() ?? 0,
              )
            : const TokenUsage(estimated: true);
        sw.stop();
        return GenerationResult(
          text: text,
          usage: usage,
          finishReason: finish,
          model: (map['model'] as String?) ?? profile.defaultModel,
          latencyMs: sw.elapsedMilliseconds,
        );
      } on DioException catch (e) {
        final AppException mapped = _mapError(e);
        final bool retryable = attempt <= profile.maxRetries && mapped.isRetryable;
        if (!retryable) throw mapped;
        await Future<void>.delayed(retryDelay(e, attempt));
      } finally {
        _inFlight.remove(token);
      }
    }
  }

  @override
  Future<bool> ping() async {
    try {
      final String? key = await _key();
      final Response<Object?> res = await _dio.get<Object?>(
        modelsEndpoint,
        options: Options(
          headers: <String, String>{
            if (key != null && key.isNotEmpty) 'authorization': 'Bearer $key',
            ...profile.extraHeaders,
          },
          receiveTimeout: const Duration(seconds: 15),
          validateStatus: (int? c) => c != null && c < 500,
        ),
      );
      return (res.statusCode ?? 0) >= 200 && (res.statusCode ?? 0) < 300;
    } on DioException {
      return false;
    }
  }

  AppException _mapError(DioException e) {
    final int? code = e.response?.statusCode;
    String detail = '';
    final Object? d = e.response?.data;
    if (d is Map) {
      final Object? err = d['error'];
      detail = err is Map ? '${err['message']}' : '$d';
    } else if (d is String) {
      detail = d.length > 300 ? d.substring(0, 300) : d;
    }
    final FailureKind kind = switch (e.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        FailureKind.timeout,
      DioExceptionType.cancel => FailureKind.cancelled,
      DioExceptionType.connectionError => FailureKind.network,
      _ => code == null ? FailureKind.network : _kindForStatus(code),
    };
    return ProviderException(
      kind,
      detail.isEmpty ? '请求失败（${e.type.name}）' : detail,
      statusCode: code,
      providerId: profile.id,
    );
  }

  static FailureKind _kindForStatus(int code) {
    if (code == 401 || code == 403) return FailureKind.auth;
    if (code == 429) return FailureKind.rateLimited;
    if (code == 408 || code == 504) return FailureKind.timeout;
    if (code == 400 || code == 422) return FailureKind.badRequest;
    if (code == 402) return FailureKind.budgetExceeded;
    if (code >= 500) return FailureKind.server;
    return FailureKind.server;
  }

  static Object? _tryJson(String data) {
    try {
      return jsonDecode(data);
    } on FormatException {
      return null;
    }
  }
}

extension on GenerationRequest {
  /// Same request but stream=false, for the non-streaming path.
  GenerationRequest copyForStreaming() => GenerationRequest(
        model: model,
        messages: messages,
        temperature: temperature,
        topP: topP,
        maxTokens: maxTokens,
        stream: false,
        stop: stop,
        prefill: prefill,
        extraBody: extraBody,
        frequencyPenalty: frequencyPenalty,
        presencePenalty: presencePenalty,
        minP: minP,
        reasoningEffort: reasoningEffort,
      );
}
