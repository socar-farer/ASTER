import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/preset_plan.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/data/adapters/request_body_preview.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('ChatMessage 可选 name 透传且默认 JSON 保持旧结构', () {
    const ChatMessage plain = ChatMessage('system', 'S');
    expect(plain.toJson(), <String, Object?>{'role': 'system', 'content': 'S'});
    const ChatMessage named = ChatMessage('assistant', 'A', name: '林合');
    expect(named.toJson(), <String, Object?>{
      'role': 'assistant',
      'content': 'A',
      'name': '林合',
    });
  });

  test('OpenAI toBody：extraBody 透传 repetition_penalty/top_k 且不丢多 role 与 name', () {
    const GenerationRequest request = GenerationRequest(
      model: 'm',
      messages: <ChatMessage>[
        ChatMessage('system', '规则', name: null),
        ChatMessage('user', '你好', name: '玩家'),
        ChatMessage('assistant', '你好呀', name: '林合'),
        ChatMessage('assistant', '前缀：', name: null),
      ],
      extraBody: <String, Object?>{
        'repetition_penalty': 1.17,
        'top_k': 40,
        'messages': 'must_not_override',
      },
    );
    final Map<String, Object?> body = request.toBody(const ProviderCapabilities());
    final List<Object?> messages = body['messages']! as List<Object?>;
    expect(messages, hasLength(4));
    expect((messages[1]! as Map)['role'], 'user');
    expect((messages[1]! as Map)['name'], '玩家');
    expect((messages[2]! as Map)['name'], '林合');
    expect((messages[3]! as Map)['role'], 'assistant');
    expect(body['repetition_penalty'], 1.17);
    expect(body['top_k'], 40);
  });

  test('无 systemRole 时折叠 system 到首条非 system 消息并保留其 name', () {
    const GenerationRequest request = GenerationRequest(
      model: 'm',
      messages: <ChatMessage>[
        ChatMessage('system', 'S1'),
        ChatMessage('user', 'U1', name: '旅人'),
      ],
    );
    final Map<String, Object?> body = request.toBody(const ProviderCapabilities(systemRole: false));
    final List<Object?> messages = body['messages']! as List<Object?>;
    expect(messages, hasLength(1));
    final Map<Object?, Object?> first = messages.first! as Map<Object?, Object?>;
    expect(first['role'], 'user');
    expect(first['name'], '旅人');
    expect(first['content'] as String, contains('S1'));
  });

  test('Anthropic 原生支持末尾 assistant prefill；适配器末端转换不改逻辑 role 标签', () {
    expect(ProviderCapabilities.forKind(ProviderKind.anthropic).prefixCompletion, isTrue);
    final ProviderProfile anthropic = ProviderProfile(
      id: 'a1',
      name: 'claude',
      kind: ProviderKind.anthropic,
      baseUrl: 'https://api.anthropic.com/v1',
      defaultModel: 'claude-x',
      capabilities: const ProviderCapabilities(),
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    const GenerationRequest request = GenerationRequest(
      model: 'claude-x',
      messages: <ChatMessage>[
        ChatMessage('system', 'SYS_A'),
        ChatMessage('system', 'SYS_B'),
        ChatMessage('user', 'U1'),
        ChatMessage('user', 'AT_DEPTH_USER_NOTE'),
        ChatMessage('assistant', 'A1'),
        ChatMessage('assistant', 'PREFILL_END'),
      ],
    );
    final Map<String, Object?> wire = buildAdapterRequestBody(anthropic, request);
    expect((wire['system'] as List).length, 2);
    final List<Object?> wireMsgs = wire['messages']! as List<Object?>;
    // Adjacent user messages merged by terminal adapter; trailing assistant prefill preserved.
    expect(wireMsgs, hasLength(2));
    expect(((wireMsgs[0] as Map)['content']) as String, contains('AT_DEPTH_USER_NOTE'));
    expect(((wireMsgs[1] as Map)['role']), 'assistant');
    expect(request.messages[3].role, 'user', reason: '逻辑层 role 标签不被适配器篡改');
  });

  test('PresetPromptPlan.fromPreset：promptOrder 决定注入集，未入 order 块单列；protected 默认与覆盖', () {
    final DateTime now = DateTime(2026);
    const List<PresetBlock> blocks = <PresetBlock>[
      PresetBlock(identifier: 'jailbreak', name: 'J', content: 'jb'),
      PresetBlock(identifier: 'main', name: 'M', content: 'main'),
      PresetBlock(identifier: 'custom', name: 'C', content: 'c'),
      PresetBlock(identifier: 'storedOnly', name: 'S', content: 's'),
    ];
    final Preset withOrder = Preset(
      id: 'p1',
      name: 'P',
      promptOrder: const <String>['main', 'chatHistory_missing_ok', 'jailbreak'],
      blocks: blocks,
      createdAt: now,
      updatedAt: now,
    );
    final PresetPromptPlan plan = PresetPromptPlan.fromPreset(withOrder, authorNoteRole: 'user');
    expect(plan.blocks.map((PresetPromptBlock b) => b.identifier).toList(),
        <String>['main', 'jailbreak']);
    expect(plan.unlistedBlocks.map((PresetPromptBlock b) => b.identifier), contains('storedOnly'));
    expect(plan.authorsNoteRole, 'user');
    final PresetPromptBlock mainB = plan.blocks.first;
    expect(mainB.effectiveProtected, isTrue);

    final PresetPromptPlan legacyNoOrder = PresetPromptPlan.fromPreset(
      withOrder.copyWith(promptOrder: const <String>[]),
    );
    expect(legacyNoOrder.blocks, hasLength(4));
    expect(legacyNoOrder.blocks.where((PresetPromptBlock b) => b.effectiveProtected), hasLength(2));

    final Preset unlockedMain = withOrder.copyWith(
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'main', name: 'M', content: 'm', budgetProtected: false),
      ],
    );
    expect(PresetPromptPlan.fromPreset(unlockedMain).blocks.single.effectiveProtected, isFalse);

    final Preset withGroupId = withOrder.withActivePromptOrderCharacterId('100001');
    expect(withGroupId.activePromptOrderCharacterId, '100001');
    expect(withGroupId.withActivePromptOrderCharacterId(null).activePromptOrderCharacterId, isNull);
  });
}
