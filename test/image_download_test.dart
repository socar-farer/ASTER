// 不变式（远程结果下载的边界）：
// 1. 只允许 http/https，file:/data: 等协议被拒绝；
// 2. 不向第三方返回 URL 发送任何鉴权头（供应商密钥不能跟随重定向主机）；
// 3. 非 image/* Content-Type 被拒绝，空响应被拒绝。
import 'dart:io';
import 'dart:typed_data';

import 'package:aster_rp/data/adapters/image_support.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _png() {
  final Uint8List bytes = Uint8List(33);
  final List<int> sig = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (int i = 0; i < sig.length; i += 1) {
    bytes[i] = sig[i];
  }
  bytes[12] = 0x49;
  bytes[13] = 0x48;
  bytes[14] = 0x44;
  bytes[15] = 0x52;
  bytes[16] = 0;
  bytes[17] = 0;
  bytes[18] = 0;
  bytes[19] = 32;
  bytes[20] = 0;
  bytes[21] = 0;
  bytes[22] = 0;
  bytes[23] = 32;
  return bytes;
}

void main() {
  late HttpServer server;
  late Dio dio;
  final Map<String, HttpHeaders> seen = <String, HttpHeaders>{};

  setUp(() async {
    seen.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) async {
      seen[request.uri.path] = request.headers;
      switch (request.uri.path) {
        case '/img':
          request.response.headers.contentType = ContentType('image', 'png');
          request.response.add(_png());
        case '/text':
          request.response.headers.contentType = ContentType.text;
          request.response.write('not an image');
        default:
          request.response.statusCode = 404;
      }
      await request.response.close();
    });
    dio = Dio(BaseOptions(validateStatus: (int? c) => c != null && c < 500));
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('下载图片不携带鉴权头，且接受 image/png', () async {
    final String url = 'http://127.0.0.1:${server.port}/img';
    final List<int> bytes = await downloadImageBytes(dio, url);
    expect(bytes, _png());
    final HttpHeaders headers = seen['/img']!;
    expect(headers.value('authorization'), isNull);
    expect(headers.value('x-api-key'), isNull);
  });

  test('非图片 Content-Type 与非法协议被拒绝', () async {
    await expectLater(
      downloadImageBytes(dio, 'http://127.0.0.1:${server.port}/text'),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      downloadImageBytes(dio, 'file:///etc/passwd'),
      throwsA(isA<StateError>()),
    );
    await expectLater(
      downloadImageBytes(dio, 'data:image/png;base64,AAAA'),
      throwsA(isA<StateError>()),
    );
  });
}
