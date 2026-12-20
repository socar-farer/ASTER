// 不变式（隐私默认值）：
// 1. 默认（非严格）模式下，用户显式启用的文本接口可以收到 chat 类别数据，首次使用不需要额外授权仪式；
// 2. 这条隐式放行只覆盖 chat：memory / vision / imagePrompt 仍必须逐类显式授权；
// 3. 显式拒绝（allowed=false）必须压过隐式放行，否则用户在隐私页关掉的开关是假的；
// 4. 严格模式下连 chat 也要显式授权。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/authorization.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

class _Ctx {
  _Ctx(this.rt, this.storyId, this.providerId);

  final AppRuntime rt;
  final String storyId;
  final String providerId;
}

_Ctx _build(AppDatabase db, {bool providerEnabled = true}) {
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: FixedClock(_t0),
  );

  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年，南方港城',
    rules: '没有超自然力量',
    tone: '冷静、克制、潮湿',
    createdAt: _t0,
    updatedAt: _t0,
  ));

  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: rt.newId(),
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      lastPlayedAt: _t0,
      settings: const StorySettings(maxContextTokens: 4000),
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: '主线',
      headVersion: 0,
      isMain: true,
      createdAt: _t0,
    ),
  );

  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      contextWindow: 8000,
      enabled: providerEnabled,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  return _Ctx(rt, storyId, providerId);
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase.inMemory();
  });

  tearDown(() {
    db.close();
  });

  test('无 grant + 已启用接口：chat 隐式放行，assertAllowed 不抛', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);

    expect(ctx.rt.auth.isAllowed(ctx.storyId, ctx.providerId, DataCategory.chat), isTrue,
        reason: '首次使用时，用户启用接口就等于同意把对话发出去，不应再弹一次授权');
    expect(
      () => ctx.rt.auth.assertAllowed(
        storyId: ctx.storyId,
        providerId: ctx.providerId,
        category: DataCategory.chat,
      ),
      returnsNormally,
      reason: '隐式放行必须让真正的发送路径走得通，否则首次对话直接失败',
    );
  });

  test('隐式放行只覆盖 chat：memory 仍然拒绝，且异常带类别名', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);

    expect(ctx.rt.auth.isAllowed(ctx.storyId, ctx.providerId, DataCategory.memory), isFalse,
        reason: '记忆摘要比对话更私密，不能跟着 chat 一起隐式放行');
    expect(
      () => ctx.rt.auth.assertAllowed(
        storyId: ctx.storyId,
        providerId: ctx.providerId,
        category: DataCategory.memory,
      ),
      throwsA(isA<AuthorizationException>()
          .having((AuthorizationException e) => e.kind, 'kind', FailureKind.unauthorized)
          .having((AuthorizationException e) => e.category, 'category', 'memory')),
      reason: '拒绝信息必须点名是 memory 类别，隐私页才能把用户带到正确的开关',
    );
    expect(
      () => ctx.rt.auth.assertAllowed(
        storyId: ctx.storyId,
        providerId: ctx.providerId,
        category: DataCategory.vision,
      ),
      throwsA(isA<AuthorizationException>()
          .having((AuthorizationException e) => e.category, 'category', 'vision')),
      reason: '图片同样不能借用 chat 的隐式放行',
    );
  });

  test('显式 allowed:false 的 chat grant 必须压过隐式放行', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    ctx.rt.auth.setGrant(
      storyId: ctx.storyId,
      providerId: ctx.providerId,
      category: DataCategory.chat,
      allowed: false,
      at: _t0,
    );

    expect(ctx.rt.auth.isAllowed(ctx.storyId, ctx.providerId, DataCategory.chat), isFalse,
        reason: '用户在隐私页明确关掉 chat 后，隐式放行不能把它又打开');
    expect(
      () => ctx.rt.auth.assertAllowed(
        storyId: ctx.storyId,
        providerId: ctx.providerId,
        category: DataCategory.chat,
      ),
      throwsA(isA<AuthorizationException>()
          .having((AuthorizationException e) => e.category, 'category', 'chat')),
      reason: '显式拒绝必须让发送路径真的失败，否则这是假的隐私开关',
    );
  });

  test('DAO 的 explicitGrant 三态：无行 null、允许 true、拒绝 false', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);

    expect(ctx.rt.providers.explicitGrant(ctx.storyId, ctx.providerId, DataCategory.chat), isNull,
        reason: '没有授权行必须返回 null，服务层才能区分「没表态」与「明确拒绝」');

    ctx.rt.auth.setGrant(
      storyId: ctx.storyId,
      providerId: ctx.providerId,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
    expect(ctx.rt.providers.explicitGrant(ctx.storyId, ctx.providerId, DataCategory.chat), isTrue,
        reason: '允许行必须返回 true');

    ctx.rt.auth.setGrant(
      storyId: ctx.storyId,
      providerId: ctx.providerId,
      category: DataCategory.chat,
      allowed: false,
      at: _t0,
    );
    expect(ctx.rt.providers.explicitGrant(ctx.storyId, ctx.providerId, DataCategory.chat), isFalse,
        reason: '拒绝行必须返回 false（而不是 null），否则隐式放行会把它当成没表态');
  });

  test('严格模式：即使接口已启用，chat 也必须显式授权', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final AuthorizationService strict =
        AuthorizationService(ctx.rt.providers, strictByDefault: () => true);

    expect(strict.isAllowed(ctx.storyId, ctx.providerId, DataCategory.chat), isFalse,
        reason: '严格模式下不允许任何隐式放行，chat 也不例外');
    expect(
      () => strict.assertAllowed(
        storyId: ctx.storyId,
        providerId: ctx.providerId,
        category: DataCategory.chat,
      ),
      throwsA(isA<AuthorizationException>()
          .having((AuthorizationException e) => e.category, 'category', 'chat')),
      reason: '严格模式必须拦住发送',
    );

    strict.setGrant(
      storyId: ctx.storyId,
      providerId: ctx.providerId,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
    expect(strict.isAllowed(ctx.storyId, ctx.providerId, DataCategory.chat), isTrue,
        reason: '严格模式只是要求显式授权，授权之后必须放行');
  });

  test('接口被停用时：chat 的隐式放行随之失效', () {
    final _Ctx ctx = _build(db, providerEnabled: false);
    addTearDown(ctx.rt.close);

    expect(ctx.rt.auth.isAllowed(ctx.storyId, ctx.providerId, DataCategory.chat), isFalse,
        reason: '接口停用后连对话都不该发出去，隐式放行以 enabled 为前提');
  });

  test('显式允许的 memory grant 不依赖严格模式也能生效', () {
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    ctx.rt.auth.setGrant(
      storyId: ctx.storyId,
      providerId: ctx.providerId,
      category: DataCategory.memory,
      allowed: true,
      at: _t0,
    );

    expect(ctx.rt.auth.isAllowed(ctx.storyId, ctx.providerId, DataCategory.memory), isTrue,
        reason: '显式授权是最强的允许，默认策略不应覆盖它');
  });
}
