import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/turn_beat.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/services/turn_post_commit_coordinator.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/play_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _now = DateTime.utc(2026, 12, 24, 10);

class _HttpServerFixture {
  _HttpServerFixture._(this.server, this.url, this.requests);

  final HttpServer server;
  final String url;
  final List<Map<String, Object?>> requests;

  static Future<_HttpServerFixture> start(
    Future<void> Function(
      HttpRequest request,
      Map<String, Object?> body,
      int index,
      HttpResponse response,
    ) handler,
  ) async {
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final List<Map<String, Object?>> requests = <Map<String, Object?>>[];
    late _HttpServerFixture fixture;
    fixture = _HttpServerFixture._(
      server,
      'http://127.0.0.1:${server.port}/v1',
      requests,
    );
    server.listen((HttpRequest req) async {
      try {
        final String text = await utf8.decoder.bind(req).join();
        final Map<String, Object?> body =
            text.isEmpty ? <String, Object?>{} : (jsonDecode(text) as Map).cast<String, Object?>();
        requests.add(<String, Object?>{
          'method': req.method,
          'path': req.uri.path,
          'headers': () {
            final Map<String, String> h = <String, String>{};
            req.headers.forEach((String k, List<String> v) => h[k] = v.join(', '));
            return h;
          }(),
          'body': body,
        });
        await handler(req, body, requests.length - 1, req.response);
      } on Object {
        // Client cancellation legitimately closes the socket mid-write.
        try {
          await req.response.close();
        } on Object {
          // Socket already gone.
        }
      }
    });
    return fixture;
  }

  Future<void> close() async {
    await server.close(force: true);
  }
}

Future<void> _sendSse(
  HttpResponse response,
  List<String> chunks, {
  String? reasoning,
}) async {
  response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  if (reasoning != null) {
    response.write('data: ${jsonEncode(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'index': 0,
              'delta': <String, Object?>{'reasoning_content': reasoning},
            }
          ]
        })}\n\n');
    await response.flush();
  }
  for (final String piece in chunks) {
    response.write('data: ${jsonEncode(<String, Object?>{
          'choices': <Object?>[
            <String, Object?>{
              'index': 0,
              'delta': <String, Object?>{'content': piece},
            }
          ]
        })}\n\n');
    await response.flush();
  }
  response.write('data: ${jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'index': 0,
            'delta': <String, Object?>{},
            'finish_reason': 'stop',
          }
        ],
        'usage': <String, Object?>{'prompt_tokens': 50, 'completion_tokens': 12},
      })}\n\n');
  response.write('data: [DONE]\n\n');
  await response.close();
}

Future<void> _sendJsonError(HttpResponse response, int status, String message) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.write(jsonEncode(<String, Object?>{
    'error': <String, Object?>{'message': message},
  }));
  await response.close();
}

class _HttpCtx {
  _HttpCtx({required this.db, required this.rt, required this.storyId, required this.branchId});

  final AppDatabase db;
  final AppRuntime rt;
  final String storyId;
  final String branchId;

  void close() {
    rt.close();
    db.close();
  }
}

_HttpCtx _httpRuntime(
  String serverUrl, {
  StorySettings settings = const StorySettings(
    suggestionsEnabled: false,
    summarizeEveryTurns: 100,
  ),
  List<String> names = const <String>['林合'],
}) {
  final AppDatabase db = AppDatabase.inMemory();
  int n = 0;
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: () => 'http_${++n}',
    // Intentionally no textAdapterOverride: exercise the real Dio/HTTP adapter.
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
      id: worldId,
      title: 'HTTP 世界',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '玩家', description: ''));
  for (int i = 0; i < names.length; i += 1) {
    rt.worlds.upsertCharacter(
        Character(id: 'char-$i', worldId: worldId, name: names[i], sortOrder: i + 1));
  }
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: 'HTTP 故事',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: _now,
      updatedAt: _now,
      settings: settings,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{}),
    createdAt: _now,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'local-http',
      kind: ProviderKind.openAiCompatible,
      baseUrl: serverUrl,
      defaultModel: 'http-fake-model',
      contextWindow: 32000,
      timeoutMs: 10000,
      maxRetries: 0,
      capabilities: const ProviderCapabilities(streaming: true),
      createdAt: _now,
      updatedAt: _now,
    ),
    at: _now,
  );
  rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: DataCategory.chat,
      allowed: true,
      at: _now);
  return _HttpCtx(db: db, rt: rt, storyId: storyId, branchId: branchId);
}

Future<void> _waitFor(
  bool Function() test, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final Stopwatch sw = Stopwatch()..start();
  while (!test()) {
    if (sw.elapsed > timeout) throw TimeoutException('HTTP condition timeout');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

List<Map<String, Object?>> _messagesOf(Map<String, Object?> body) => (body['messages']! as List)
    .map((Object? e) => (e as Map).cast<String, Object?>())
    .toList(growable: false);

class _CountingCoordinator extends TurnPostCommitCoordinator {
  _CountingCoordinator(super.runtime);
  int beatCalls = 0;

  @override
  Future<bool> runForTurns(
    StorySession session,
    List<Turn> turns, {
    PostCommitHooks hooks = const PostCommitHooks(),
    String? scopeKey,
  }) {
    beatCalls += 1;
    return Future<bool>.value(true);
  }

  @override
  Future<bool> runForTurn(
    StorySession session,
    Turn turn, {
    PostCommitHooks hooks = const PostCommitHooks(),
  }) {
    beatCalls += 1;
    return Future<bool>.value(true);
  }
}

class _RawSseHangServer {
  _RawSseHangServer._(this.server, this.url);

  final ServerSocket server;
  final String url;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];
  final Completer<void> threeSent = Completer<void>();
  bool sawClientDisconnect = false;
  final List<Socket> sockets = <Socket>[];

  static Future<_RawSseHangServer> start() async {
    final ServerSocket ss = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final _RawSseHangServer out = _RawSseHangServer._(ss, 'http://127.0.0.1:${ss.port}/v1');
    ss.listen(out._handleSocket);
    return out;
  }

  void _handleSocket(Socket sock) {
    sockets.add(sock);
    final BytesBuilder received = BytesBuilder();
    final Completer<void> requestDone = Completer<void>();
    sock.listen(
      (List<int> data) {
        if (requestDone.isCompleted) return;
        received.add(data);
        final String head = latin1.decode(received.toBytes());
        final int headerEnd = head.indexOf('\r\n\r\n');
        if (headerEnd < 0) return;
        final RegExpMatch? m =
            RegExp(r'content-length: (\d+)', caseSensitive: false).firstMatch(head);
        final int contentLength = m == null ? 0 : int.parse(m.group(1)!);
        if (received.length >= headerEnd + 4 + contentLength) {
          requestDone.complete();
        }
      },
      onDone: () {
        sawClientDisconnect = true;
        sock.destroy();
      },
      onError: (Object _) {
        sawClientDisconnect = true;
        sock.destroy();
      },
    );
    () async {
      await requestDone.future;
      final String raw = latin1.decode(received.toBytes());
      final int headerEnd = raw.indexOf('\r\n\r\n');
      final String jsonText = utf8
          .decode(received.toBytes().sublist(headerEnd + 4, received.length), allowMalformed: true);
      requests.add(jsonDecode(jsonText) as Map<String, Object?>);

      sock.write('HTTP/1.1 200 OK\r\n'
          'Content-Type: text/event-stream; charset=utf-8\r\n'
          'Transfer-Encoding: chunked\r\n'
          'Connection: close\r\n\r\n');
      for (final String piece in <String>['半截甲', '半截乙', '半截丙']) {
        final List<int> payload = utf8.encode('data: ${jsonEncode(<String, Object?>{
              'choices': <Object?>[
                <String, Object?>{
                  'index': 0,
                  'delta': <String, Object?>{'content': piece},
                }
              ]
            })}\n\n');
        sock.add('${payload.length.toRadixString(16)}\r\n'.codeUnits);
        sock.add(payload);
        sock.add('\r\n'.codeUnits);
        await sock.flush();
      }
      if (!threeSent.isCompleted) threeSent.complete();
      // Socket remains open until the client cancels and closes it.
    }()
        .catchError((Object _) {
      sock.destroy();
    });
  }

  Future<void> close() async {
    for (final Socket s in sockets) {
      s.destroy();
    }
    await server.close();
  }
}

void main() {
  test('假 HTTP 端到端：模型原文与思考隔离入史，下一轮 assistant content 字节级原样回流', () async {
    const String raw = '她说“别走”，*雨*还没停。\n\n「我在听。」';
    int call = 0;
    final _HttpServerFixture server = await _HttpServerFixture.start(
      (HttpRequest req, Map<String, Object?> body, int index, HttpResponse res) async {
        expect(req.uri.path, '/v1/chat/completions');
        call += 1;
        if (call == 1) {
          await _sendSse(res, <String>['她说“别走”，', '*雨*还没停。\n\n', '「我在听。」'], reasoning: '内部思考不进历史');
        } else {
          await _sendSse(res, <String>['第二轮回复。']);
        }
      },
    );
    addTearDown(server.close);
    final _HttpCtx ctx = _httpRuntime(server.url);
    addTearDown(ctx.close);

    final StorySession session = StorySession(ctx.rt, story: ctx.rt.stories.byId(ctx.storyId)!)
      ..load();
    final List<TurnEvent> first = await session.send('我推门。').toList();
    expect(first.whereType<TurnCommitted>(), hasLength(1));
    final Message reply1 = session.recent(limit: 4).last;
    expect(reply1.content, raw);
    expect(reply1.reasoning, '内部思考不进历史');
    expect(reply1.rawProseAvailable, isTrue);

    // Switching bubble/AVG is pure settings/UI state and never rewrites content.
    final Story stored = ctx.rt.stories.byId(ctx.storyId)!;
    ctx.rt.stories.updateSettings(
        ctx.storyId, stored.settings.copyWith(scrollAvg: !stored.settings.scrollAvg));
    session.load();
    expect(session.recent(limit: 4).last.content, raw);

    await session.send('第二句。').toList();
    expect(server.requests, hasLength(2));
    final List<Map<String, Object?>> secondMessages =
        _messagesOf(server.requests[1]['body']! as Map<String, Object?>);
    final List<Map<String, Object?>> assistants =
        secondMessages.where((Map<String, Object?> m) => m['role'] == 'assistant').toList();
    expect(assistants, hasLength(1));
    expect(assistants.single['content'], raw);
    expect('${assistants.single['content']}', isNot(contains('内部思考')));
    expect('${assistants.single['content']}', isNot(contains('林合：「')));
  });

  test('假 HTTP SSE 挂起时取消：客户端 1 秒内停住、无半截 assistant 入库、文本进草稿且 DB turn 终态', () async {
    final _RawSseHangServer server = await _RawSseHangServer.start();
    addTearDown(server.close);
    final _HttpCtx ctx = _httpRuntime(server.url);
    addTearDown(ctx.close);

    final ProviderContainer container =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    addTearDown(container.dispose);
    final PlayController controller = container.read(playControllerProvider(ctx.storyId).notifier);
    addTearDown(controller.dispose);
    await controller.init();

    await controller.send('玩家原句不能丢');
    await server.threeSent.future;
    await _waitFor(() => controller.state.streaming.contains('半截丙'));

    await controller.cancelActiveRun().timeout(const Duration(seconds: 1));
    await _waitFor(() => server.sawClientDisconnect, timeout: const Duration(seconds: 1));

    expect(controller.state.busy, isFalse);
    expect(controller.state.streaming, isEmpty);
    expect(controller.draftText(), contains('半截甲'));
    expect(controller.draftText(), contains('半截乙'));
    expect(controller.draftText(), contains('半截丙'));

    final List<Map<String, Object?>> rows = ctx.rt.db.query(
      'SELECT role, content FROM messages WHERE branch_id = ?',
      <Object?>[ctx.branchId],
    );
    expect(rows.where((r) => r['role'] == 'user'), hasLength(1));
    expect(rows.where((r) => r['role'] != 'user'), isEmpty);
    final int activeTurns = ctx.rt.db.scalarInt(
      "SELECT count(*) FROM turns WHERE branch_id = ? AND status IN ('drafting','validating','committing')",
      <Object?>[ctx.branchId],
    );
    expect(activeTurns, 0);
    expect(server.requests, hasLength(1), reason: '取消不会触发 fallback 或重试');
    // Retry entry becomes available because the last visible row is the user line.
    expect(controller.state.canRetryGeneration, isTrue);
  });

  test('假 HTTP 群聊：A 成功 B 首次 500 后续跑 B/C，HTTP 请求数与整拍协调器严格满足验收', () async {
    final Map<String, int> speakerCalls = <String, int>{};
    late bool busyWhenBobFailed;
    late PlayController controller;

    final _HttpServerFixture server = await _HttpServerFixture.start(
      (HttpRequest req, Map<String, Object?> body, int index, HttpResponse res) async {
        final String promptText =
            _messagesOf(body).map((Map<String, Object?> m) => '${m['content']}').join('\n');
        final RegExpMatch? m = RegExp(r'本回合视角人物：([^\n（]+)').firstMatch(promptText);
        final String who = m?.group(1)?.trim() ?? 'unknown';
        speakerCalls[who] = (speakerCalls[who] ?? 0) + 1;
        if (who == 'Bob' && speakerCalls[who] == 1) {
          busyWhenBobFailed = controller.state.busy;
          await _sendJsonError(res, 500, 'simulated Bob outage');
          return;
        }
        final String text = switch (who) {
          'Alice' => 'Alice 的回复。',
          'Bob' => 'Bob 恢复后的回复。',
          'Cara' => 'Cara 的回复。',
          _ => '未知角色回复。',
        };
        await _sendSse(res, <String>[text]);
      },
    );
    addTearDown(server.close);
    final _HttpCtx ctx = _httpRuntime(
      server.url,
      settings: const StorySettings(
        suggestionsEnabled: false,
        summarizeEveryTurns: 100,
        groupMaxSpeakers: 3,
      ),
      names: const <String>['Alice', 'Bob', 'Cara'],
    );
    addTearDown(ctx.close);

    final _CountingCoordinator counter = _CountingCoordinator(ctx.rt);
    final ProviderContainer container =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    final Provider<PlayController> provider = Provider<PlayController>(
        (Ref ref) => PlayController(ref, ctx.storyId, postCommitCoordinator: counter));
    controller = container.read(provider);
    addTearDown(() {
      controller.dispose();
      container.dispose();
    });

    await controller.init();
    controller.toggleGroupMode();
    await controller.send('三位请轮流说说。');
    await _waitFor(() => !controller.state.busy && controller.state.error != null);

    expect(speakerCalls, <String, int>{'Alice': 1, 'Bob': 1});
    expect(busyWhenBobFailed, isTrue);
    final TurnBeat failedBeat = ctx.rt.beats.latestForBranch(ctx.branchId)!;
    expect(failedBeat.status, 'failed');
    expect(counter.beatCalls, 0);

    expect(await controller.retry(), isTrue);
    await _waitFor(
        () => !controller.state.busy && ctx.rt.beats.byId(failedBeat.id)?.status == 'completed');
    await _waitFor(() => counter.beatCalls == 1);

    expect(speakerCalls['Alice'], 1, reason: 'speaker A 正文请求恰好 1 次');
    expect(speakerCalls['Bob'], 2, reason: 'speaker B 失败 1 + 重试 1');
    expect(speakerCalls['Cara'], 1, reason: 'speaker C 正常 1');
    expect(server.requests, hasLength(4), reason: '群拍无额外摘要/建议偷跑请求');
    expect(counter.beatCalls, 1, reason: '整拍收尾协调器只执行一次');

    final List<Message> all = ctx.rt.db
        .query(
            'SELECT * FROM messages WHERE branch_id = ? AND deleted = 0', <Object?>[ctx.branchId])
        .map(Message.fromRow)
        .toList();
    expect(all.where((Message m) => m.role == MessageRole.user), hasLength(1));
    for (int i = 0; i < 3; i += 1) {
      expect(all.where((Message m) => m.characterId == 'char-$i'), hasLength(1));
    }
  });
}
