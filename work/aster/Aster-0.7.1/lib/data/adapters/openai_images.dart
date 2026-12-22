import 'dart:async';

import 'package:dio/dio.dart';

import '../../core/domain/asset.dart';
import '../../core/domain/provider.dart';
import 'image_support.dart';
import 'text_generation.dart';

/// OpenAI Images API adapter (`POST /images/generations`).
///
/// Works with `gpt-image-1` (always returns base64) and `dall-e-3` (asked for
/// base64 so the URL never expires under us). Any other model name is passed
/// through untouched, which also covers OpenAI-compatible image gateways.
class OpenAiImagesAdapter extends ImageAdapter {
  OpenAiImagesAdapter({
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
            ));

  final ProviderProfile profile;
  final Dio _dio;
  final SecretResolver _secret;
  String? _apiKey;
  CancelToken? _cancelToken;

  @override
  void cancelCurrent() {
    _cancelToken?.cancel('cancelled by user');
    _cancelToken = null;
  }

  String get _model =>
      profile.defaultModel.trim().isEmpty ? 'gpt-image-1' : profile.defaultModel.trim();

  String get _base => normalizeBaseUrl(profile.baseUrl);

  String get endpoint =>
      _base.endsWith('/images/generations') ? _base : '$_base/images/generations';

  String get _root => _base.endsWith('/images/generations')
      ? _base.substring(0, _base.length - '/images/generations'.length)
      : _base;

  /// `POST /images/edits`, used as soon as a request carries reference images.
  String get editsEndpoint => _base.endsWith('/images/edits')
      ? _base
      : '$_root/images/edits';

  Future<String?> _key() async {
    if (_apiKey != null) return _apiKey;
    final String? ref = profile.secretRef;
    if (ref == null || ref.isEmpty) return null;
    _apiKey = await _secret(ref);
    return _apiKey;
  }

  Future<Map<String, String>> _headers() async {
    final String? key = await _key();
    return <String, String>{
      'content-type': 'application/json',
      'accept': 'application/json',
      if (key != null && key.isNotEmpty) 'authorization': 'Bearer $key',
      ...profile.extraHeaders,
    };
  }

  /// Maps the requested frame onto a size the selected model accepts.
  String get _size {
    final int w = profile.comfy.width;
    final int h = profile.comfy.height;
    final bool dallE = _model.toLowerCase().contains('dall-e');
    if (w > h) return dallE ? '1792x1024' : '1536x1024';
    if (h > w) return dallE ? '1024x1792' : '1024x1536';
    return '1024x1024';
  }

  @override
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  }) async* {
    yield const ImageJobStatus(ImageJobState.running, progress: 0.05);
    _cancelToken = CancelToken();
    try {
      final Map<String, Object?> body = <String, Object?>{
        'model': _model,
        'prompt': prompt,
        'n': 1,
        'size': _size,
      };
      if (_model.toLowerCase().contains('dall-e')) {
        body['response_format'] = 'b64_json';
        body['quality'] = 'standard';
      }
      final Response<Object?> res = await _dio.post<Object?>(
        endpoint,
        data: body,
        options: Options(
          headers: await _headers(),
          validateStatus: (int? code) => code != null && code < 500,
        ),
        cancelToken: _cancelToken,
      );
      yield* _readResult(res);
    } on DioException catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: _describe(e));
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Image-to-image through `POST /images/edits`.
  ///
  /// The endpoint takes multipart form data, so the reference bytes are sent as
  /// files rather than base64 in a JSON body. `gpt-image-1` accepts several
  /// images under the repeated `image[]` field; `dall-e-2` only accepts one and
  /// has no strength control, so a multi-reference request is rejected instead
  /// of being silently reduced to the first image.
  @override
  Stream<ImageJobStatus> generateRequest(ImageRequest request) async* {
    if (request.mode == ImageMode.text2img && request.references.isEmpty) {
      yield* generate(
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        seed: request.seed?.toString(),
      );
      return;
    }
    if (request.references.isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '图生图缺少参考图');
      return;
    }
    final bool dallE = _model.toLowerCase().contains('dall-e');
    if (dallE && request.references.length > 1) {
      yield const ImageJobStatus(
        ImageJobState.failed,
        error: 'dall-e 只支持一张参考图，请改用 gpt-image-1 或只保留一张',
      );
      return;
    }
    yield const ImageJobStatus(ImageJobState.running, progress: 0.05);
    _cancelToken = CancelToken();
    try {
      final List<MultipartFile> files = <MultipartFile>[
        for (final ImageReference ref in request.references)
          MultipartFile.fromBytes(ref.bytes, filename: ref.fileName),
      ];
      final Map<String, Object?> fields = <String, Object?>{
        'model': _model,
        'prompt': request.prompt,
        'n': 1,
        'size': _size,
        // A repeated field for the multi-image models, a single field for the
        // one-image models: sending `image[]` to dall-e-2 is rejected outright.
        if (dallE) 'image': files.first else 'image[]': files,
      };
      final Response<Object?> res = await _dio.post<Object?>(
        editsEndpoint,
        data: FormData.fromMap(fields),
        options: Options(
          headers: await _headers(),
          validateStatus: (int? code) => code != null && code < 500,
        ),
        cancelToken: _cancelToken,
      );
      yield* _readResult(res);
    } on DioException catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: _describe(e));
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Turns a generations/edits response into the terminal job status.
  ///
  /// Both endpoints answer with the same `data[]` envelope, so the base64 and
  /// URL branches are shared instead of duplicated per call site.
  Stream<ImageJobStatus> _readResult(Response<Object?> res) async* {
    if (res.statusCode != 200) {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: 'OpenAI 返回 HTTP ${res.statusCode}：'
            '${providerError(res.data, '请求失败')}',
      );
      return;
    }
    final Object? data = res.data;
    Map<Object?, Object?>? first;
    if (data is Map && data['data'] is List) {
      final List<Object?> list = data['data']! as List<Object?>;
      if (list.isNotEmpty && list.first is Map) {
        first = list.first as Map<Object?, Object?>;
      }
    }
    List<int>? bytes = decodeBase64Image(first?['b64_json']);
    final Object? url = first?['url'];
    if (bytes == null && url is String && url.isNotEmpty) {
      bytes = await downloadImageBytes(_dio, url);
    }
    if (bytes == null || bytes.isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '接口没有返回图片数据');
      return;
    }
    yield ImageJobStatus(ImageJobState.done, bytes: bytes, progress: 1);
  }

  String _describe(DioException e) {
    final Object? data = e.response?.data;
    final int? status = e.response?.statusCode;
    if (status != null) {
      return 'OpenAI 返回 HTTP $status：${providerError(data, e.message ?? '请求失败')}';
    }
    return '无法连接 OpenAI（$_base）：${e.message}';
  }

  @override
  Future<bool> ping() async {
    try {
      final Response<Object?> res = await _dio.get<Object?>(
        '$_root/models',
        options: Options(
          headers: await _headers(),
          validateStatus: (int? code) => code != null && code < 500,
        ),
      );
      return (res.statusCode ?? 0) >= 200 && (res.statusCode ?? 0) < 300;
    } on DioException {
      return false;
    }
  }
}
