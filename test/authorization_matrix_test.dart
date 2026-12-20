// 不变式：外发数据默认全拒——没有显式授权行时任何（故事 x 提供方 x 类别）都不得外发；
// 授权是按三元组存储的矩阵，撤销只影响本故事，审计记录必须留下令牌估算。
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/authorization.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:test/test.dart';

final DateTime _t0 = DateTime.utc(2026, 2, 1, 9);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late Story story;
  late ProviderProfile provider;

  setUp(() async {
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    await seedIfEmpty(rt);
    story = rt.stories.recent(limit: 1).first;
    provider = rt.providers.all().first;
  });

  tearDown(() async {
    await rt.close();
  });

  bool allowed(DataCategory category, {String? storyId}) {
    return rt.auth.isAllowed(storyId ?? story.id, provider.id, category);
  }

  test('未授权的类别默认拒绝：isAllowed=false，assertAllowed 抛 AuthorizationException', () {
    expect(allowed(DataCategory.memory), isFalse,
        reason: '内存/摘要文本默认不得外发，这是产品红线');

    Object? caught;
    try {
      rt.auth.assertAllowed(
        storyId: story.id,
        providerId: provider.id,
        category: DataCategory.memory,
      );
    } catch (e) {
      caught = e;
    }

    expect(caught, isA<AuthorizationException>(),
        reason: '未授权时抛的必须是 AuthorizationException，UI 才能引导用户去授权');
    final AuthorizationException err = caught! as AuthorizationException;
    expect(err.kind, FailureKind.unauthorized,
        reason: '失败类型应为 unauthorized，便于上层区分权限失败与网络失败');
    expect(err.category, DataCategory.memory.name,
        reason: '异常要带上具体类别，否则用户不知道是哪类数据被拦截');
    expect(err.storyId, story.id, reason: '异常要能定位到故事');
    expect(err.providerId, provider.id, reason: '异常要能定位到提供方');
  });

  test('种子只授权了 chat，其余三个类别一律全拒', () {
    expect(allowed(DataCategory.chat), isTrue,
        reason: '种子故事必须能直接对话，否则新用户首次进入就报权限错误');
    for (final DataCategory category in <DataCategory>[
      DataCategory.memory,
      DataCategory.vision,
      DataCategory.imagePrompt,
    ]) {
      expect(allowed(category), isFalse,
          reason: '${category.name} 未显式授权，必须默认拒绝');
    }
  });

  test('授权矩阵是三维的：给 memory 授权后 vision 仍然被拒', () {
    rt.auth.setGrant(
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.memory,
      allowed: true,
      at: _t0,
    );

    expect(allowed(DataCategory.memory), isTrue, reason: '显式授权后 memory 应放行');
    expect(allowed(DataCategory.vision), isFalse,
        reason: '授权按类别隔离，给 memory 不能顺带放行图片外发');
    expect(rt.providers.grants(story.id)['${provider.id}|memory'], isTrue,
        reason: '授权行应以 providerId|category 键落库，便于矩阵展示');
    expect(rt.providers.grants(story.id)['${provider.id}|vision'], isNot(isTrue),
        reason: '未授权的类别不应出现 true 行');
  });

  test('revokeAll 之后本故事的 chat 与 memory 都回到拒绝', () {
    rt.auth.setGrant(
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.memory,
      allowed: true,
      at: _t0,
    );
    expect(allowed(DataCategory.chat), isTrue, reason: '前置：种子已授权 chat');

    rt.auth.revokeAll(story.id, provider.id);

    expect(allowed(DataCategory.chat), isFalse, reason: '撤销应清掉 chat 授权');
    expect(allowed(DataCategory.memory), isFalse, reason: '撤销应清掉 memory 授权');
  });

  test('revokeAll 只影响本故事，别的故事授权不受牵连', () {
    rt.stories.create(
      Story(
        id: 's_other',
        worldId: story.worldId,
        title: '另一条街',
        personaId: story.personaId,
        createdAt: _t0,
        updatedAt: _t0,
        activeBranchId: 'b_other',
      ),
      Branch(
        id: 'b_other',
        storyId: 's_other',
        name: '主线',
        createdAt: _t0,
        isMain: true,
      ),
    );
    expect(allowed(DataCategory.chat, storyId: 's_other'), isFalse,
        reason: '新故事没有任何授权行，必须先被拒');

    rt.auth.setGrant(
      storyId: 's_other',
      providerId: provider.id,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
    rt.auth.revokeAll(story.id, provider.id);

    expect(allowed(DataCategory.chat, storyId: 's_other'), isTrue,
        reason: '撤销是按故事隔离的，别的故事授权不能被误删');
    expect(allowed(DataCategory.chat), isFalse,
        reason: '本故事的授权必须已被撤销');
  });

  test('record 写入外发审计：audits 能读到一条并保留 estimatedTokens', () {
    rt.auth.record(
      id: 'audit_1',
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: 'https://api.example.com/v1/chat',
      model: 'fake-model',
      estimatedTokens: 321,
      at: _t0,
      turnId: 'turn_1',
    );

    final List<OutboundAudit> rows = rt.providers.audits(story.id);
    expect(rows, hasLength(1), reason: '一次外发必须对应恰好一条审计');
    final OutboundAudit entry = rows.single;
    expect(entry.estimatedTokens, 321,
        reason: '令牌估算要原样落库，审计页面靠它展示外发规模');
    expect(entry.category, DataCategory.chat, reason: '审计要记录外发类别');
    expect(entry.model, 'fake-model', reason: '审计要记录模型名');
    expect(entry.destination, 'https://api.example.com/v1/chat',
        reason: '审计要记录目标地址');
    expect(entry.turnId, 'turn_1', reason: '审计要能关联到具体回合');
  });

  test('审计 destination 剥掉 query 与 fragment，本机端口原样保留', () {
    expect(
      sanitizeDestination('https://api.openai.com/v1?key=sk-xxx'),
      'https://api.openai.com',
      reason: 'query 里常带 key，审计只保存 scheme://host，不能把密钥写进可导出的审计表',
    );
    expect(
      sanitizeDestination('http://127.0.0.1:8188'),
      'http://127.0.0.1:8188',
      reason: '本机 ComfyUI 的地址必须原样保留，否则审计无法指认真实出口',
    );
    expect(
      sanitizeDestination('https://api.openai.com/v1#frag'),
      'https://api.openai.com',
      reason: 'fragment 同样可能夹带内容，必须剥掉',
    );

    final String bare = sanitizeDestination('localhost');
    expect(bare, isNot(contains('?')), reason: '裸串（非 URL）也必须剥掉 query');
    expect(bare, isNotEmpty, reason: '裸串不能被清成空串，否则审计行没有可读目标');
  });

  test('destination 规整：剥 userinfo/query/fragment，保留非默认端口', () {
    expect(
      sanitizeDestination('https://user:pass@host:8080/v1'),
      'https://host:8080',
      reason: 'userinfo 里的账号密码必须剥掉，非默认端口要保留以便定位接口',
    );
    expect(
      sanitizeDestination('https://user:pass@host/v1'),
      'https://host',
      reason: '剥掉 userinfo 后本来就没有端口，不能凭空补一个端口',
    );
    expect(
      sanitizeDestination('http://host:80/v1'),
      'http://host',
      reason: '默认端口是噪音，显式写 80 也要省掉',
    );
    expect(
      sanitizeDestination('https://host:443/v1'),
      'https://host',
      reason: '默认端口是噪音，显式写 443 也要省掉',
    );
    expect(
      sanitizeDestination('https://host:8443/v1?key=sk-xxx'),
      'https://host:8443',
      reason: '非默认端口保留、query 剥掉，key 不得进审计表',
    );
    expect(
      sanitizeDestination('https://host/v1?key=sk-xxx#frag'),
      'https://host',
      reason: 'query 与 fragment 都要剥掉',
    );
  });

  test('无法解析的裸串走回退：先砍 ?/#，再砍最后一个 @ 之前', () {
    expect(
      sanitizeDestination('localhost'),
      'localhost',
      reason: '裸 host 没有可解析的 scheme，原样保留才有审计价值',
    );
    expect(
      sanitizeDestination('user:pass@localhost:9000/v1?x=1'),
      'localhost:9000/v1',
      reason: '回退分支同样要剥 query 与 userinfo，凭据不能落审计',
    );
  });
}
