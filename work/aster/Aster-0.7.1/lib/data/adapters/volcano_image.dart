import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/domain/asset.dart';
import '../../core/domain/provider.dart';
import 'image_support.dart';
import 'text_generation.dart';

/// Volcano Engine Ark image adapter (Doubao Seedream / 即梦, OpenAI-style wire).
///
/// `POST {base}/images/generations` with a Bearer API key; the response carries
/// a short-lived image URL (or base64 when `response_format` asks for it).
class VolcanoArkImageAdapter extends ImageAdapter {
  VolcanoArkImageAdapter({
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

  String get _base => normalizeBaseUrl(profile.baseUrl);

  String get _model => profile.defaultModel.trim().isEmpty
      ? 'doubao-seedream-3-0-t2i-250415'
      : profile.defaultModel.trim();

  String get endpoint =>
      _base.endsWith('/images/generations') ? _base : '$_base/images/generations';

  String get _root => _base.endsWith('/images/generations')
      ? _base.substring(0, _base.length - '/images/generations'.length)
      : _base;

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

  /// Frame → Seedream-supported size.
  String get _size {
    final int w = profile.comfy.width;
    final int h = profile.comfy.height;
    if (w > h) return '1280x720';
    if (h > w) return '864x1152';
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
        'size': _size,
        'response_format': 'url',
        'watermark': false,
      };
      final int? parsedSeed = seed == null ? null : int.tryParse(seed);
      if (parsedSeed != null) body['seed'] = parsedSeed;
      yield* _post(body);
    } on DioException catch (e) {
      yield* _describeError(e);
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Image-to-image on the same `/images/generations` route.
  ///
  /// Seedream takes the source image as a data URL in the `image` field rather
  /// than as a multipart upload, so the bytes are base64-encoded here. Only one
  /// source image is accepted, so extra references are rejected explicitly.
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
    if (request.references.length > 1) {
      yield const ImageJobStatus(
        ImageJobState.failed,
        error: '火山方舟图生图只支持一张参考图，请只保留一张',
      );
      return;
    }
    yield const ImageJobStatus(ImageJobState.running, progress: 0.05);
    _cancelToken = CancelToken();
    try {
      final ImageReference ref = request.references.first;
      final Map<String, Object?> body = <String, Object?>{
        'model': _model,
        'prompt': request.prompt,
        'size': _size,
        'response_format': 'url',
        'watermark': false,
        'image': 'data:${ref.mime};base64,${base64Encode(ref.bytes)}',
      };
      if (request.seed != null) body['seed'] = request.seed;
      yield* _post(body);
    } on DioException catch (e) {
      yield* _describeError(e);
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Posts the JSON body and yields the terminal status.
  ///
  /// Both modes share the `data[]` envelope, so base64 and URL handling live in
  /// one place.
  Stream<ImageJobStatus> _post(Map<String, Object?> body) async* {
    final Response<Object?> res = await _dio.post<Object?>(
      endpoint,
      data: body,
      options: Options(
        headers: await _headers(),
        validateStatus: (int? code) => code != null && code < 500,
      ),
      cancelToken: _cancelToken,
    );
    if (res.statusCode != 200) {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: '火山方舟返回 HTTP ${res.statusCode}：'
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

  Stream<ImageJobStatus> _describeError(DioException e) async* {
    final Object? data = e.response?.data;
    final int? status = e.response?.statusCode;
    if (status != null) {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: '火山方舟返回 HTTP $status：${providerError(data, e.message ?? '请求失败')}',
      );
    } else {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: '无法连接火山方舟（$_base）：${e.message}',
      );
    }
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
