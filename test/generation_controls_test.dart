// 保护不变式（生成控制参数）：
// 1. 故事设置里的采样项会经过 SamplingPlan 按接口能力裁剪，不支持项被明确忽略而不是悄悄发送；
// 2. 聊天首轮与 swipe 重生成使用同一套解析结果，并真实写入 GenerationRequest；
// 3. 上下文预算同时受故事预算与接口 contextWindow 约束，输出预留不小于回复上限；
// 4. 适配器请求体按 ProviderCapabilities 开关字段（min_p / max_completion_tokens / stop 等）。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/sampling.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/anthropic.dart';
import 'package:aster_rp/data/adapters/gemini.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 2, 9);

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _RecordingAdapter implements TextAdapter {
  _RecordingAdapter(this.reply);

  String reply;
  final List<GenerationRequest> requests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    yield GenerationChunk(delta: reply);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 200, completionTokens: 30),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    return GenerationResult(
      text: reply,
      usage: const TokenUsage(promptTokens: 200, completionTokens: 30),
      finishReason: 'stop',
      model: request.model,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

ProviderProfile _profile({
  required ProviderKind kind,
  ProviderCapabilities? capabilities,
  int contextWindow = 8000,
}) =>
    ProviderProfile(
      id: 'p1',
      name: 'test',
      kind: kind,
      baseUrl: 'https://example.test/v1',
      createdAt: _t0,
      updatedAt: _t0,
      defaultModel: 'm1',
      capabilities: capabilities ?? ProviderCapabilities.forKind(kind),
      contextWindow: contextWindow,
    );

void main() {
  test('SamplingPlan 按接口能力裁剪、忽略并保留真实发送值', () {
    const StorySettings settings = StorySettings(
      temperature: 1.8,
      topP: 1.2,
      frequencyPenalty: 0.5,
      presencePenalty: -0.4,
      minP: 0.2,
      stopSequences: <String>[' a ', 'b', 'c', 'd', 'e', 'a', '  '],
      maxOutputTokens: 700,
    );

    final ProviderCapabilities anthropicCaps = ProviderCapabilities.forKind(ProviderKind.anthropic);
    final SamplingPlan plan = SamplingPlan.resolve(settings: settings, caps: anthropicCaps);
    expect(plan.temperature, 1.0);
    expect(plan.clamped, contains(SamplingField.temperature));
    expect(plan.sendsTemperature, isTrue);
    expect(plan.topP, 1.0);
    expect(plan.clamped, contains(SamplingField.topP));
    expect(plan.frequencyPenalty, isNull);
    expect(plan.presencePenalty, isNull);
    expect(plan.minP, isNull);
    expect(
      plan.ignored,
      containsAll(<SamplingField>[
        SamplingField.frequencyPenalty,
        SamplingField.presencePenalty,
        SamplingField.minP,
      ]),
    );
    expect(plan.stopSequences, <String>[' a ', 'b', 'c', 'd'],
        reason: '停止词要保留首尾空白，例如 \\nUser: 依赖开头的换行');
    expect(plan.clamped, contains(SamplingField.stopSequences));
    expect(plan.ignored, isNot(contains(SamplingField.stopSequences)));

    final ProviderCapabilities compat = ProviderCapabilities.forKind(ProviderKind.openAiCompatible);
    expect(compat.minP, isFalse, reason: '官方 OpenAI 不接受 min_p，默认不发送');
    final SamplingPlan local = SamplingPlan.resolve(
      settings: settings,
      caps: compat.copyWith(minP: true),
    );
    expect(local.temperature, 1.8);
    expect(local.frequencyPenalty, 0.5);
    expect(local.presencePenalty, -0.4);
    expect(local.minP, 0.2);
    expect(local.stopSequences, <String>[' a ', 'b', 'c', 'd']);

    final SamplingPlan tiny = SamplingPlan.resolve(
      settings: const StorySettings(maxOutputTokens: 1),
      caps: compat,
    );
    expect(tiny.maxTokens, 16);
    expect(tiny.clamped, contains(SamplingField.maxOutputTokens));

    expect(
      SamplingPlan.effectiveContextBudget(
        const StorySettings(maxContextTokens: 32000),
        providerContextWindow: 8000,
      ),
      8000,
      reason: '实际预算不能超过接口上下文窗口',
    );
    expect(
      SamplingPlan.effectiveContextBudget(
        const StorySettings(maxContextTokens: 4000),
        providerContextWindow: 8000,
      ),
      4000,
    );
    expect(
      SamplingPlan.effectiveReservedOutputTokens(
        const StorySettings(maxOutputTokens: 2048, reservedOutputTokens: 900),
      ),
      2048,
      reason: '输出预留必须至少等于回复上限',
    );
    expect(
      SamplingPlan.effectiveReservedOutputTokens(
        const StorySettings(maxOutputTokens: 999999, reservedOutputTokens: -5),
      ),
      32000,
      reason: '异常导入值不能产生负数/无限大的预留',
    );
    expect(const ProviderCapabilities().minP, isFalse, reason: '能力默认值不能假定所有网关都支持 min_p');
  });

  test('StorySettings clear 标志能清空可选绑定', () {
    const StorySettings bound = StorySettings(
      providerId: 'p1',
      modelId: 'm1',
      narratorCharacterId: 'c1',
      utilityProviderId: 'u1',
      utilityModelId: 'um1',
    );
    final StorySettings cleared = bound.copyWith(
      clearProviderId: true,
      clearModelId: true,
      clearNarratorCharacter: true,
      clearUtilityProvider: true,
      clearUtilityModelId: true,
    );
    expect(cleared.providerId, isNull);
    expect(cleared.modelId, isNull);
    expect(cleared.narratorCharacterId, isNull);
    expect(cleared.utilityProviderId, isNull);
    expect(cleared.utilityModelId, isNull);
  });

  test('ProviderCapabilities 旧 JSON 按协议类型回退，新字段可往返', () {
    final Map<String, Object?> legacy = <String, Object?>{
      'text': true,
      'streaming': true,
    };
    final ProviderCapabilities anthropic =
        ProviderCapabilities.fromJson(legacy, kind: ProviderKind.anthropic);
    expect(anthropic.frequencyPenalty, isFalse);
    expect(anthropic.presencePenalty, isFalse);
    expect(anthropic.maxTemperature, 1.0);
    expect(anthropic.stopSequences, isTrue);

    final ProviderCapabilities compat =
        ProviderCapabilities.fromJson(legacy, kind: ProviderKind.openAiCompatible);
    expect(compat.frequencyPenalty, isTrue);
    expect(compat.minP, isFalse);

    final ProviderCapabilities custom = compat.copyWith(
      minP: true,
      maxCompletionTokens: true,
      maxTemperature: 1.0,
    );
    final ProviderCapabilities back = ProviderCapabilities.fromJson(
      custom.toJson(),
      kind: ProviderKind.openAiCompatible,
    );
    expect(back.minP, isTrue);
    expect(back.maxCompletionTokens, isTrue);
    expect(back.maxTemperature, 1.0);
  });

  test('请求体按能力开关字段：OpenAI / Anthropic / Gemini', () {
    const GenerationRequest request = GenerationRequest(
      model: 'm',
      messages: <ChatMessage>[ChatMessage('user', 'hi')],
      temperature: 1.5,
      topP: 0.8,
      maxTokens: 300,
      stop: <String>['END'],
      frequencyPenalty: 0.3,
      presencePenalty: 0.2,
      minP: 0.1,
    );

    final Map<String, Object?> openAi = request.toBody(
      ProviderCapabilities.forKind(ProviderKind.openAiCompatible),
    );
    expect(openAi['temperature'], 1.5);
    expect(openAi['max_tokens'], 300);
    expect(openAi['stop'], <String>['END']);
    expect(openAi['frequency_penalty'], 0.3);
    expect(openAi.containsKey('min_p'), isFalse);

    final ProviderCapabilities localCaps =
        ProviderCapabilities.forKind(ProviderKind.openAiCompatible).copyWith(
      minP: true,
      maxCompletionTokens: true,
      maxTemperature: 1.0,
      stopSequences: false,
      frequencyPenalty: false,
    );
    final Map<String, Object?> local = request.toBody(localCaps);
    expect(local['temperature'], 1.0);
    expect(local.containsKey('max_tokens'), isFalse);
    expect(local['max_completion_tokens'], 300);
    expect(local.containsKey('min_p'), isTrue);
    expect(local.containsKey('stop'), isFalse);
    expect(local.containsKey('frequency_penalty'), isFalse);

    final AnthropicAdapter anthropic = AnthropicAdapter(
      profile: _profile(kind: ProviderKind.anthropic),
      secret: (String _) async => 'k',
      apiKey: 'k',
    );
    final Map<String, Object?> anthropicBody = anthropic.buildBody(request);
    expect(anthropicBody['temperature'], 1.0);
    expect(anthropicBody['stop_sequences'], <String>['END']);
    expect(anthropicBody.containsKey('frequency_penalty'), isFalse);
    expect(anthropicBody.containsKey('min_p'), isFalse);

    final GeminiAdapter gemini = GeminiAdapter(
      profile: _profile(kind: ProviderKind.gemini),
      secret: (String _) async => 'k',
      apiKey: 'k',
    );
    final Map<String, Object?> geminiBody = gemini.buildBody(request);
    final Map<Object?, Object?> config = geminiBody['generationConfig']! as Map<Object?, Object?>;
    expect(config['temperature'], 1.5);
    expect(config['topP'], 0.8);
    expect(config['presencePenalty'], 0.2);
    expect(config['frequencyPenalty'], 0.3);
    expect(config['stopSequences'], <String>['END']);
    expect(config.containsKey('min_p'), isFalse);
  });

  test('故事发送与 swipe 重生成都携带玩家的采样参数和上下文预算约束', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _RecordingAdapter adapter = _RecordingAdapter('雨更大了。');
    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(_t0),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      textAdapterOverride: (ProviderProfile _) => adapter,
    );
    addTearDown(rt.close);

    final String worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _t0,
      updatedAt: _t0,
    ));
    final String personaId = rt.newId();
    rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '我'));
    final String providerId = rt.newId();
    rt.providers.upsert(
      ProviderProfile(
        id: providerId,
        name: '本地',
        kind: ProviderKind.openAiCompatible,
        baseUrl: 'https://example.test/v1',
        secretRef: null,
        defaultModel: 'm1',
        contextWindow: 8000,
        capabilities:
            ProviderCapabilities.forKind(ProviderKind.openAiCompatible).copyWith(minP: true),
        createdAt: _t0,
        updatedAt: _t0,
      ),
      at: _t0,
    );
    final String storyId = rt.newId();
    final String branchId = rt.newId();
    final Story story = Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      settings: StorySettings(
        maxContextTokens: 12000,
        reservedOutputTokens: 900,
        maxOutputTokens: 700,
        temperature: 0.7,
        topP: 0.8,
        frequencyPenalty: 0.4,
        presencePenalty: -0.3,
        minP: 0.1,
        stopSequences: <String>['\nUser:', '###'],
        providerId: providerId,
        streamingEnabled: true,
      ),
    );
    rt.stories.create(
      story,
      Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
    );
    rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );

    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
    final List<TurnEvent> events = await session.send('我推门进去，雨水顺着袖口往下滴。').toList();
    final TurnStarted started = events.whereType<TurnStarted>().single;
    expect(started.trace.budgetTokens, 8000, reason: '故事预算 12000 受接口窗口 8000 约束');
    expect(started.trace.reservedOutputTokens, 900);
    expect(events.whereType<TurnCommitted>(), hasLength(1));

    final GenerationRequest first = adapter.requests.single;
    expect(first.temperature, 0.7);
    expect(first.topP, 0.8);
    expect(first.maxTokens, 700);
    expect(first.stop, <String>['\nUser:', '###']);
    expect(first.frequencyPenalty, 0.4);
    expect(first.presencePenalty, -0.3);
    expect(first.minP, 0.1);
    expect(first.stream, isTrue);
    final Map<String, Object?> body = first.toBody(
      ProviderCapabilities.forKind(ProviderKind.openAiCompatible).copyWith(minP: true),
    );
    expect(body['frequency_penalty'], 0.4);
    expect(body['presence_penalty'], -0.3);
    expect(body['min_p'], 0.1);
    expect(body['stop'], <String>['\nUser:', '###']);
    expect(body['max_tokens'], 700);

    final String replyId = session.recent().last.id;
    adapter.reply = '第二版。';
    await session.regenerateSwipe(replyId);
    final GenerationRequest second = adapter.requests.last;
    expect(second.stream, isTrue,
        reason: 'P-07/M1：Swipe 重刷默认跟随 StorySettings.streamingEnabled 走流式请求');
    expect(second.frequencyPenalty, 0.4);
    expect(second.presencePenalty, -0.3);
    expect(second.minP, 0.1);
    expect(second.stop, <String>['\nUser:', '###']);
    expect(second.temperature, 0.7);
    expect(second.topP, 0.8);
  });
}
