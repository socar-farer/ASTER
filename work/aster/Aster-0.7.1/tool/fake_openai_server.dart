// A dependency-free, OpenAI-compatible stand-in used only for on-device smoke
// testing of the Aster APK (see tool/build_apk.ps1 and docs/testing.md).
//
//   dart.bat run .tools\fake-openai\server.dart
//
// It answers GET /v1/models and POST /v1/chat/completions (streaming and not),
// and echoes a fixed noir reply with one ```state patch so the whole turn
// pipeline — stream, patch validate/apply, commit, memory, suggestions — runs
// against a real HTTP socket from an emulator instead of a fake adapter.
//
// Every request is appended to server.log next to this file: that log is the
// evidence that the APK really talked to the network.

import 'dart:convert';
import 'dart:io';

final String _logPath = '${File.fromUri(Platform.script).parent.path}${Platform.pathSeparator}server.log';

const String _reply = '''
窗外的雨没有要停的意思。你推开档案室的门，走廊尽头的灯正一明一灭，林合站在楼梯口，肩上全是水，像是从外面一路走回来的。

他看见你手里的名单，脚步慢了半拍。

"那张纸，"他说，"不该还在你手上。"''';

const String _stateBlock = r'''
```state
{"ops":[
  {"kind":"set","path":"scene.weather","value":"雨势转小，走廊灯管故障"},
  {"kind":"set","path":"flags.metLinHe","value":true},
  {"kind":"set","path":"scene.location","value":"档案室门外走廊"}
]}
```''';

Future<void> main(List<String> args) async {
  final int port = args.isNotEmpty ? int.parse(args.first) : 8787;
  final HttpServer server = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: true);
  stdout.writeln('fake-openai listening on http://0.0.0.0:$port (v1 base: http://10.0.2.2:$port/v1)');

  await for (final HttpRequest req in server) {
    final String path = req.uri.path;
    try {
      if (req.method == 'GET' && path.endsWith('/models')) {
        await _json(req, 200, <String, Object?>{
          'object': 'list',
          'data': <Object?>[
            <String, Object?>{'id': 'fake-noir-1', 'object': 'model', 'owned_by': 'local'},
          ],
        });
        continue;
      }
      if (req.method == 'POST' && path.contains('chat/completions')) {
        final String raw = await utf8.decoder.bind(req).join();
        Map<String, Object?> body = const <String, Object?>{};
        try {
          final Object? parsed = jsonDecode(raw);
          if (parsed is Map<String, Object?>) body = parsed;
        } on FormatException {
          // keep the empty body; the reply is fixed anyway
        }
        final String lastUser = _lastUserText(body);
        _log('POST chat/completions stream=${body['stream']} model=${body['model']} '
            'messages=${(body['messages'] as List<Object?>?)?.length} lastUser="$lastUser"');
        if (body['stream'] == true) {
          await _stream(req);
        } else {
          await _json(req, 200, <String, Object?>{
            'id': 'chatcmpl-fake',
            'object': 'chat.completion',
            'model': 'fake-noir-1',
            'choices': <Object?>[
              <String, Object?>{
                'index': 0,
                'message': <String, Object?>{'role': 'assistant', 'content': '$_reply\n$_stateBlock'},
                'finish_reason': 'stop',
              },
            ],
            'usage': <String, Object?>{
              'prompt_tokens': 1200,
              'completion_tokens': 220,
              'total_tokens': 1420,
            },
          });
        }
        continue;
      }
      _log('404 ${req.method} $path');
      await _json(req, 404, <String, Object?>{'error': 'not found: $path'});
    } on Object catch (e) {
      _log('500 ${req.method} $path -> $e');
      try {
        await _json(req, 500, <String, Object?>{'error': '$e'});
      } on Object {
        // client already gone
      }
    }
  }
}

String _lastUserText(Map<String, Object?> body) {
  final Object? msgs = body['messages'];
  if (msgs is! List<Object?>) return '';
  for (int i = msgs.length - 1; i >= 0; i--) {
    final Object? m = msgs[i];
    if (m is Map<String, Object?> && m['role'] == 'user') {
      return (m['content'] as String? ?? '').replaceAll('\n', ' ').trim();
    }
  }
  return '';
}

Future<void> _stream(HttpRequest req) async {
  req.response.statusCode = 200;
  req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
  req.response.headers.set('cache-control', 'no-cache');
  req.response.bufferOutput = false;

  void chunk(String delta, {String? finish}) {
    req.response.write('data: ${jsonEncode(<String, Object?>{
          'id': 'chatcmpl-fake',
          'object': 'chat.completion.chunk',
          'model': 'fake-noir-1',
          'choices': <Object?>[
            <String, Object?>{
              'index': 0,
              'delta': finish == null ? <String, Object?>{'content': delta} : <String, Object?>{},
              'finish_reason': finish,
            },
          ],
        })}\n\n');
  }

  final String all = '$_reply\n$_stateBlock';
  // Small pieces so the UI visibly streams; the app concatenates the deltas and
  // parses the ```state fence out of the finished text.
  const int step = 12;
  for (int i = 0; i < all.length; i += step) {
    chunk(all.substring(i, i + step > all.length ? all.length : i + step));
    await req.response.flush();
    await Future<void>.delayed(const Duration(milliseconds: 22));
  }
  chunk('', finish: 'stop');
  req.response.write('data: [DONE]\n\n');
  await req.response.flush();
  await req.response.close();
  _log('stream done (${all.length} chars)');
}

Future<void> _json(HttpRequest req, int status, Object? body) async {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType('application', 'json', charset: 'utf-8');
  req.response.write(jsonEncode(body));
  await req.response.close();
}

void _log(String line) {
  final String stamp = DateTime.now().toIso8601String();
  final String row = '$stamp $line\n';
  stdout.write(row);
  try {
    File(_logPath).writeAsStringSync(row, mode: FileMode.append, flush: true);
  } on Object {
    // logging is best-effort
  }
}
