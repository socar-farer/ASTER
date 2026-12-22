import 'dart:convert';

import '../domain/message.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'story_session.dart';

/// Generates the "what could I do next" chips under the input box.
///
/// Two properties matter: it must never block the transcript, and it must never
/// invent an option that contradicts committed state. The model is therefore only
/// allowed to paraphrase the state it was shown, and any malformed answer falls
/// back to deterministic suggestions instead of throwing.
class SuggestionService {
  SuggestionService(this.runtime);

  final AppRuntime runtime;

  Future<List<String>> suggest({
    required StorySession session,
    int count = 3,
    Character? speaker,
  }) async {
    final StorySettings settings = session.story.settings;
    if (!settings.suggestionsEnabled) return const <String>[];
    final int n = count.clamp(1, 4);

    try {
      final List<String> asked = await _askModel(session: session, count: n, speaker: speaker);
      if (asked.isNotEmpty) return asked.take(n).toList(growable: false);
    } on AppException {
      // Fall through: suggestions are decoration, the turn already committed.
    }
    return _heuristic(session: session, count: n);
  }

  Future<List<String>> _askModel({
    required StorySession session,
    required int count,
    Character? speaker,
  }) async {
    final ProviderProfile provider = runtime.requireTextProvider(session.story.settings);
    runtime.auth.assertAllowed(
      storyId: session.story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    final TextAdapter adapter = runtime.textAdapter(provider);
    final List<Message> recent = session.recent(limit: 6);
    final String transcript = recent
        .map((Message m) => '${m.role.name}: ${m.content}')
        .join('\n');
    final String payload = transcript.isEmpty ? '故事刚刚开始。' : transcript;

    // Suggestions ship the recent transcript off the device too, so they are
    // audited like any other outbound request (before it is made).
    runtime.auth.record(
      id: runtime.newId(),
      storyId: session.story.id,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: session.story.settings.modelId ?? provider.defaultModel,
      estimatedTokens: const TokenEstimator().estimate(payload),
      at: runtime.clock.nowUtc(),
    );

    final GenerationResult result = await adapter.complete(GenerationRequest(
      model: session.story.settings.modelId ?? provider.defaultModel,
      messages: <ChatMessage>[
        ChatMessage(
          'system',
          '你是互动小说的选项生成器。根据最近对话，给出 $count 个玩家可以立刻执行的下一步行动。'
              '要求：每条不超过 24 字；以动词开头；语气与当前场景一致；不要重复已经发生的事；'
              '不要替玩家写台词；只输出 JSON 数组，例如 ["推开门", "问她在怕什么"]。'
              '${speaker == null ? '' : '当前说话的是 ${speaker.name}。'}',
        ),
        ChatMessage('user', payload),
      ],
      temperature: 0.85,
      maxTokens: 220,
      stream: false,
    ));

    final List<String>? parsed = _parse(result.text, count);
    return parsed ?? const <String>[];
  }

  List<String>? _parse(String text, int count) {
    final int start = text.indexOf('[');
    final int end = text.lastIndexOf(']');
    if (start < 0 || end <= start) return null;
    try {
      final Object? decoded = jsonDecode(text.substring(start, end + 1));
      if (decoded is! List) return null;
      final List<String> out = <String>[];
      for (final Object? item in decoded) {
        if (item is String && item.trim().isNotEmpty) out.add(item.trim());
        if (out.length >= count) break;
      }
      return out.isEmpty ? null : out;
    } on FormatException {
      return null;
    }
  }

  List<String> _heuristic({required StorySession session, required int count}) {
    final List<String> out = <String>[];
    for (final dynamic thread in session.runtime.narrative.threads(
      session.story.id,
      limit: 3,
    )) {
      final String hint = thread.nextBeatHint as String? ?? '';
      if (hint.isNotEmpty) out.add(hint);
    }
    // Without threads the fallback used to be three generic lines. Anchor one
    // option in the current scene so a player without an outline still sees a
    // concrete next move that matches what the state says is around them.
    final String location = session.state.readString('scene.location')?.trim() ?? '';
    if (location.isNotEmpty && location.length <= 10) {
      out.add('观察$location');
    }
    out.addAll(const <String>['环顾四周，找线索', '追问对方', '暂时离开这里']);
    return out.take(count).toList(growable: false);
  }
}
