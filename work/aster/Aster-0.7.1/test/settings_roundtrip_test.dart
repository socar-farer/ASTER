// 保护不变式：聊天背景（路径 + 透明度）必须无损穿过 JSON 与数据库；越界透明度被
// clamp、旧库缺键回落 0.18；copyWith 的「null=不修改 / clear=清空」语义不能反。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:test/test.dart';

final DateTime t0 = DateTime.utc(2026, 11, 24, 9);

StorySettings withOpacity(Object? value) {
  final Map<String, Object?> json = StorySettings.defaults.toJson();
  json['chatBackgroundOpacity'] = value;
  return StorySettings.fromJson(json);
}

void main() {
  test('带背景字段的 settings 经 toJson/fromJson 完全无损', () {
    final StorySettings original = StorySettings.defaults.copyWith(
      chatBackgroundPath: 'assets/brand/story_third_rainy_night.webp',
      chatBackgroundOpacity: 0.16,
    );

    final StorySettings back = StorySettings.fromJson(original.toJson());

    expect(back.chatBackgroundPath, 'assets/brand/story_third_rainy_night.webp',
        reason: '背景图路径必须原样往返，否则重启后背景丢失');
    expect(back.chatBackgroundOpacity, closeTo(0.16, 1e-12),
        reason: '透明度浮点必须原样往返，不能四舍五入成 0');
    expect(back.toJson(), equals(original.toJson()),
        reason: '整份 settings JSON 必须等价，任何字段都不能在往返中丢失');
  });

  test('透明度越界被 clamp 到 [0, 1]', () {
    expect(withOpacity(-1).chatBackgroundOpacity, 0.0,
        reason: '负数透明度必须是全透明 0，不能被负值破坏渲染');
    expect(withOpacity(5).chatBackgroundOpacity, 1.0,
        reason: '超过 1 的透明度必须被压到 1，否则背景遮死正文');
    expect(withOpacity(0.42).chatBackgroundOpacity, closeTo(0.42, 1e-12),
        reason: '合法值必须原样保留，clamp 不能伤到正常配置');
    expect(withOpacity(0).chatBackgroundOpacity, 0.0,
        reason: '边界 0 必须保留（用户可能故意关掉背景）');
    expect(withOpacity(1).chatBackgroundOpacity, 1.0,
        reason: '边界 1 必须保留');
  });

  test('旧版本 JSON（没有背景键）回落到 null / 0.18', () {
    final Map<String, Object?> legacy = StorySettings.defaults.toJson()
      ..remove('chatBackgroundPath')
      ..remove('chatBackgroundOpacity');

    final StorySettings migrated = StorySettings.fromJson(legacy);

    expect(migrated.chatBackgroundPath, isNull,
        reason: '旧库没有背景图，迁移后必须是未设置而不是空字符串');
    expect(migrated.chatBackgroundOpacity, 0.18,
        reason: '旧库没有透明度时必须回落默认 0.18，不能是 0（否则背景不可见）');
  });

  test('copyWith 三段语义：传值修改 / 传 null 不改 / clear 清空且不动透明度', () {
    final StorySettings base = StorySettings.defaults.copyWith(
      chatBackgroundPath: 'a.png',
      chatBackgroundOpacity: 0.3,
    );

    expect(base.copyWith().chatBackgroundPath, 'a.png',
        reason: '不传 chatBackgroundPath 时必须保持原路径（null 表示不修改）');
    expect(base.copyWith().chatBackgroundOpacity, closeTo(0.3, 1e-12),
        reason: '不传透明度时必须保持原值');

    expect(base.copyWith(chatBackgroundPath: 'b.png').chatBackgroundPath, 'b.png',
        reason: '传新路径必须替换');
    expect(base.copyWith(chatBackgroundOpacity: 0.7).chatBackgroundOpacity, closeTo(0.7, 1e-12),
        reason: '传新透明度必须替换');
    expect(base.copyWith(chatBackgroundOpacity: 0.7).chatBackgroundPath, 'a.png',
        reason: '只改透明度不得顺手清掉背景路径');

    final StorySettings cleared = base.copyWith(clearChatBackground: true);
    expect(cleared.chatBackgroundPath, isNull,
        reason: 'clearChatBackground=true 才允许清空背景路径');
    expect(cleared.chatBackgroundOpacity, closeTo(0.3, 1e-12),
        reason: '清除背景图不应重置透明度（用户下次选图仍用同一强度）');

    expect(
      base.copyWith(clearChatBackground: true, chatBackgroundPath: 'c.png').chatBackgroundPath,
      isNull,
      reason: 'clear 与赋值同时出现时以 clear 为准，避免「清了又设」的歧义',
    );
  });

  test('背景设置能通过真实 DAO 落库再读回', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    int n = 0;
    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(t0),
      secrets: MemorySecretStore(),
      newId: () => 'id${n++}',
    );
    addTearDown(rt.close);

    rt.worlds.upsert(World(
      id: 'w1',
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: t0,
      updatedAt: t0,
    ));
    rt.stories.create(
      Story(
        id: 's1',
        worldId: 'w1',
        title: '第三个雨夜',
        personaId: 'p1',
        createdAt: t0,
        updatedAt: t0,
        settings: StorySettings.defaults.copyWith(
          chatBackgroundPath: 'assets/brand/story_third_rainy_night.webp',
          chatBackgroundOpacity: 0.16,
        ),
      ),
      Branch(id: 'b1', storyId: 's1', name: '主线', isMain: true, createdAt: t0),
    );

    final Story loaded = rt.stories.byId('s1')!;
    expect(loaded.settings.chatBackgroundPath, 'assets/brand/story_third_rainy_night.webp',
        reason: 'create 必须把背景路径写进 stories.settings 并能读回');
    expect(loaded.settings.chatBackgroundOpacity, closeTo(0.16, 1e-12),
        reason: 'create 必须把透明度写进 stories.settings 并能读回');

    rt.stories.updateSettings(
      's1',
      loaded.settings.copyWith(chatBackgroundPath: 'assets/b.png', chatBackgroundOpacity: 0.42),
    );
    final Story updated = rt.stories.byId('s1')!;
    expect(updated.settings.chatBackgroundPath, 'assets/b.png',
        reason: 'updateSettings 必须持久化新路径');
    expect(updated.settings.chatBackgroundOpacity, closeTo(0.42, 1e-12),
        reason: 'updateSettings 必须持久化新透明度');

    rt.stories.updateSettings('s1', updated.settings.copyWith(clearChatBackground: true));
    final Story cleared = rt.stories.byId('s1')!;
    expect(cleared.settings.chatBackgroundPath, isNull,
        reason: '清空背景也必须落库，重启后不能复活旧图');
    expect(cleared.settings.chatBackgroundOpacity, closeTo(0.42, 1e-12),
        reason: '清空背景不得重置已保存的透明度');
  });

  test('新故事默认无背景、透明度 0.18', () {
    final StorySettings defaults = StorySettings.defaults;
    expect(defaults.chatBackgroundPath, isNull, reason: '默认不应有背景图');
    expect(defaults.chatBackgroundOpacity, 0.18, reason: '默认透明度必须是 0.18');
    expect(StorySettings.fromJson(<String, Object?>{}).chatBackgroundOpacity, 0.18,
        reason: '空 JSON 必须回落到默认设置（旧库/损坏行兜底）');
  });
}
