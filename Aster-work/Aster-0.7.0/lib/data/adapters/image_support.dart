import 'dart:convert';

import 'package:dio/dio.dart';

/// Shared helpers for the remote image APIs.

/// Removes trailing slashes from a user-entered base URL.
String normalizeBaseUrl(String raw) {
  String base = raw.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  return base;
}

/// Decodes a base64 image payload, tolerating a `data:image/png;base64,` prefix.
List<int>? decodeBase64Image(Object? value) {
  if (value is! String || value.isEmpty) return null;
  String raw = value;
  final int comma = raw.indexOf(',');
  if (raw.startsWith('data:') && comma >= 0) {
    raw = raw.substring(comma + 1);
  }
  try {
    return base64Decode(raw);
  } on FormatException {
    return null;
  }
}

/// Downloads an image URL into bytes.
///
/// Security boundaries that matter for generated results:
///  * only `http`/`https` are allowed (no file:, data:, ftp:),
///  * no headers are attached, so a provider key can never be forwarded to a
///    third-party CDN host,
///  * responses are capped at [maxDownloadBytes] and must be an image type.
const int maxDownloadBytes = 25 * 1024 * 1024;

Future<List<int>> downloadImageBytes(Dio dio, String url) async {
  final Uri? uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw StateError('refused to download a non-http(s) image URL');
  }
  final Response<List<int>> res = await dio.get<List<int>>(
    url,
    options: Options(
      responseType: ResponseType.bytes,
      receiveTimeout: const Duration(minutes: 2),
      validateStatus: (int? code) => code != null && code < 400,
      // Deliberately no headers here.
    ),
  );
  final String? type = res.headers.value('content-type');
  if (type != null && type.isNotEmpty && !type.toLowerCase().startsWith('image/')) {
    throw StateError('image download returned content-type $type');
  }
  final List<int>? bytes = res.data;
  if (bytes == null || bytes.isEmpty) {
    throw StateError('image download returned no bytes');
  }
  if (bytes.length > maxDownloadBytes) {
    throw StateError('image download exceeded 25MB');
  }
  return bytes;
}

/// Extracts a human-readable provider error from a 4xx/5xx body.
String providerError(Object? data, String fallback) {
  if (data is Map) {
    final Object? error = data['error'];
    if (error is Map && error['message'] is String) return error['message']! as String;
    if (error is String) return error;
    if (data['message'] is String) return data['message']! as String;
    if (data['detail'] is String) return data['detail']! as String;
  }
  if (data is String && data.isNotEmpty) return data;
  return fallback;
}
