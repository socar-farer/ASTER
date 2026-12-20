import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../logger.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'story_session.dart';

/// Writes the four memory layers the doc describes.
///
/// Everything here is append-only except [MemoryDao.invalidateRange], which is
/// how an edit or an undo reaches back and marks downstream summaries stale
/// instead of silently keeping a summary of a message that no longer exists.
class MemoryService {
  MemoryService(this.runtime);

  final AppRuntime runtime;

  AppLog get log => runtime.log;

  static const int _sceneWindow = 24;

  MemoryRecord remember({
    required String storyId,
    required String branchId,
    required MemoryLayer layer,
    required CognitionLayer cognition,
    required String content,
    int importance = 3,
    int fromSeq = 0,
    int toSeq = 0,
    String? characterId,
    String? sourceTurnId,
    bool pinned = false,
    List<String> tags = const <String>[],
  }) {
    final MemoryRecord record = MemoryRecord(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      layer: layer,
      cognition: cognition,
      characterId: characterId,
      content: content.trim(),
      importance: importance.clamp(1, 5),
      pinned: pinned,
      fromSeq: fromSeq,
      toSeq: toSeq,
      sourceTurnId: sourceTurnId,
      tags: tags,
      createdAt: runtime.clock.nowUtc(),
    );
    runtime.memory.insert(record);
    return record;
  }

  /// Creates (or deduplicates) a character-scoped fact that every story
  /// featuring that character may inherit.
  ///
  /// Nothing is shared automatically: this method is only reached from the
  /// explicit "make this a character memory" action or the character memory
  /// editor. A second, different fact with the same [conflictKey] is kept as a
  /// competing version instead of overwriting the first one.
  MemoryRecord rememberShared({
    required String ownerCharacterId,
    required String content,
    MemoryLayer layer = MemoryLayer.canon,
    CognitionLayer cognition = CognitionLayer.objective,
    int importance = 4,
    bool pinned = true,
    String? conflictKey,
    String? sourceStoryId,
    String? sourceBranchId,
    String? sourceMessageId,
    List<String> tags = const <String>['shared'],
  }) {
    final String text = content.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.badRequest, '角色记忆不能为空');
    }
    final String hash = memoryContentHash(text);
    final MemoryRecord? duplicate = runtime.memory.byOwnerAndHash(ownerCharacterId, hash);
    if (duplicate != null) return duplicate;

    final String? key = conflictKey?.trim().isEmpty == true ? null : conflictKey?.trim();
    bool hadConflict = false;
    if (key != null) {
      final List<MemoryRecord> competitors =
          runtime.memory.byConflictKey(ownerCharacterId, key);
      hadConflict = competitors.isNotEmpty;
      for (final MemoryRecord other in competitors) {
        runtime.memory.setStatus(other.id, MemoryStatus.conflict);
      }
    }

    final MemoryRecord record = MemoryRecord(
      id: runtime.newId(),
      layer: layer,
      cognition: cognition,
      content: text,
      importance: importance.clamp(1, 5),
      pinned: pinned,
      tags: tags,
      createdAt: runtime.clock.nowUtc(),
      scope: MemoryScope.character,
      ownerCharacterId: ownerCharacterId,
      sourceStoryId: sourceStoryId,
      sourceBranchId: sourceBranchId,
      sourceMessageId: sourceMessageId,
      status: hadConflict ? MemoryStatus.conflict : MemoryStatus.active,
      conflictKey: key,
      updatedAt: runtime.clock.nowUtc(),
    );
    runtime.memory.insertSharedIfAbsent(record);
    if (hadConflict) {
      log.info('memory', 'shared fact kept as conflict: ${record.conflictKey}');
    }
    return record;
  }

  /// Promotes a story-private memory into a character-scoped one. The original
  /// row is kept (so the source story's transcript logic is unchanged) and the
  /// shared copy records where it came from.
  MemoryRecord promoteToShared(
    MemoryRecord storyMemory, {
    required String ownerCharacterId,
    String? conflictKey,
    bool pinned = true,
  }) {
    if (storyMemory.isShared) return storyMemory;
    return rememberShared(
      ownerCharacterId: ownerCharacterId,
      content: storyMemory.content,
      layer: storyMemory.layer,
      cognition: storyMemory.cognition,
      importance: storyMemory.importance,
      pinned: pinned,
      conflictKey: conflictKey,
      sourceStoryId: storyMemory.storyId,
      sourceBranchId: storyMemory.branchId,
      sourceMessageId: null,
      tags: <String>{...storyMemory.tags, 'shared', 'promoted'}.toList(growable: false),
    );
  }

  /// Facts a story currently inherits. Ranked like story recall, but pending
  /// rows take a small penalty so the last confirmed version wins a tie.
  List<MemoryRecord> sharedRecall({
    required Story story,
    required int currentSeq,
    required Iterable<Character> cast,
    String? speakerId,
    int limit = 6,
    bool includeStale = false,
  }) {
    if (limit <= 0) return const <MemoryRecord>[];
    final Set<String> keys = <String>{for (final Character c in cast) c.memoryKey};
    for (final Character c in cast) {
      if (c.id == speakerId) keys.add(c.memoryKey);
    }
    final List<MemoryRecord> rows =
        runtime.memory.sharedForStory(story.id, keys, limit: limit * 6);
    final List<({MemoryRecord record, double score})> scored = <({MemoryRecord record, double score})>[];
    for (final MemoryRecord m in rows) {
      if (!includeStale && m.stale) continue;
      if (m.cognition == CognitionLayer.character &&
          speakerId != null &&
          m.characterId != null &&
          m.characterId != speakerId) {
        continue;
      }
      final int age = m.toSeq == null ? 0 : (currentSeq - m.toSeq!).clamp(0, 1 << 20);
      final double recency = m.layer == MemoryLayer.canon ? 1.0 : 1.0 / (1.0 + age / 80.0);
      double score = m.importance / 5.0 * 0.55 + recency * 0.35;
      if (m.pinned) score += 0.2;
      if (m.status == MemoryStatus.pending) score -= 0.08;
      scored.add((record: m, score: score));
    }
    scored.sort((a, b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      return b.record.updatedAt!.compareTo(a.record.updatedAt!);
    });
    return scored.take(limit).map((s) => s.record).toList(growable: false);
  }

  /// Story-level inheritance switch. Excluding one fact is done with
  /// [MemoryDao.excludeFromStory]; neither operation deletes the global row.
  void setInheritsShared(String storyId, bool value) =>
      runtime.memory.setStoryInherits(storyId, value, runtime.clock.nowUtc());

  bool inheritsShared(String storyId) => runtime.memory.storyInheritsShared(storyId);

  void excludeShared(String storyId, String memoryId) =>
      runtime.memory.excludeFromStory(storyId, memoryId, runtime.clock.nowUtc());

  void includeShared(String storyId, String memoryId) =>
      runtime.memory.includeInStory(storyId, memoryId);

  /// Resolves a conflict by keeping [keep] and deleting (or re-tagging) the
  /// competing versions. Nothing is overwritten before the user picks.
  void resolveConflict({
    required MemoryRecord keep,
    required Iterable<MemoryRecord> discard,
    bool keepAsActive = true,
  }) {
    runtime.db.write(() {
      for (final MemoryRecord other in discard) {
        if (other.id == keep.id) continue;
        runtime.memory.delete(other.id);
      }
      runtime.memory.setStatus(
        keep.id,
        keepAsActive ? MemoryStatus.active : MemoryStatus.conflict,
      );
    });
  }

  /// Records the exchange itself so recall has *something* before any summarizer
  /// has run. Cheap, deterministic, and truncated hard.
  void noteExchange({
    required StorySession session,
    required List<Message> messages,
    String? turnId,
  }) {
    if (messages.isEmpty) return;
    final StringBuffer text = StringBuffer();
    for (final Message m in messages) {
      final String who = switch (m.role) {
        MessageRole.user => session.persona?.name ?? '玩家',
        MessageRole.character => session.cast
                .firstWhere((dynamic c) => c.id == m.characterId,
                    orElse: () => session.cast.first)
                .name,
        _ => '旁白',
      };
      text.writeln('$who：${m.content}');
    }
    remember(
      storyId: session.story.id,
      branchId: session.branch.id,
      layer: MemoryLayer.immediate,
      cognition: CognitionLayer.objective,
      content: _truncate(text.toString().trim(), 600),
      importance: 2,
      fromSeq: messages.first.seq,
      toSeq: messages.last.seq,
      sourceTurnId: turnId,
    );
  }

  /// Rolls old immediate memories into a scene summary, and scene into arc.
  ///
  /// Runs at most once per call and never throws: a failed summary must not take
  /// the turn down with it, since the transcript is already committed.
  Future<void> maybeRoll({
    required StorySession session,
    required int uptoSeq,
    int? forceEveryTurns,
  }) async {
    final StorySettings settings = session.story.settings;
    final int every = forceEveryTurns ?? settings.summarizeEveryTurns;
    if (every <= 0) return;

    final List<MemoryRecord> immediate = runtime.memory.all(
      session.story.id,
      layer: MemoryLayer.immediate,
    );
    final List<MemoryRecord> old = immediate.where((MemoryRecord m) => !m.stale).toList()
      ..sort((MemoryRecord a, MemoryRecord b) => (a.fromSeq ?? 0).compareTo(b.fromSeq ?? 0));
    if (old.length < _sceneWindow) return;

    final List<MemoryRecord> chunk = old.take(_sceneWindow).toList(growable: false);
    final int fromSeq = chunk.first.fromSeq ?? 0;
    final int toSeq = chunk.last.toSeq ?? 0;

    try {
      final String summary = await _summarize(
        session: session,
        source: chunk.map((MemoryRecord m) => m.content).join('\n'),
        layer: MemoryLayer.scene,
        fromSeq: fromSeq,
        toSeq: toSeq,
      );
      remember(
        storyId: session.story.id,
        branchId: session.branch.id,
        layer: MemoryLayer.scene,
        cognition: CognitionLayer.objective,
        content: summary,
        importance: 3,
        fromSeq: fromSeq,
        toSeq: toSeq,
        tags: const <String>['auto', 'scene'],
      );
      for (final MemoryRecord m in chunk) {
        runtime.memory.setStale(m.id, true);
      }

      final List<MemoryRecord> scenes = runtime.memory
          .all(session.story.id, layer: MemoryLayer.scene)
          .where((MemoryRecord m) => !m.stale)
          .toList();
      if (scenes.length >= 4) {
        final int arcFrom = scenes.first.fromSeq ?? 0;
        final int arcTo = scenes.last.toSeq ?? 0;
        final String arc = await _summarize(
          session: session,
          source: scenes.map((MemoryRecord m) => m.content).join('\n'),
          layer: MemoryLayer.arc,
          fromSeq: arcFrom,
          toSeq: arcTo,
        );
        remember(
          storyId: session.story.id,
          branchId: session.branch.id,
          layer: MemoryLayer.arc,
          cognition: CognitionLayer.objective,
          content: arc,
          importance: 4,
          fromSeq: arcFrom,
          toSeq: arcTo,
          tags: const <String>['auto', 'arc'],
        );
        for (final MemoryRecord m in scenes) {
          runtime.memory.setStale(m.id, true);
        }
      }
    } on AppException catch (e) {
      // Summaries are best-effort; the raw transcript is the source of truth.
      log.warn('memory', 'roll skipped: ${e.message}');
    }
  }

  /// Pins a fact so the patch engine refuses to overwrite it.
  void pinFact({required String storyId, required String path, required String value}) {
    runtime.states.lock(storyId, path, 'pinned: $value', runtime.clock.nowUtc());
  }

  Future<String> _summarize({
    required StorySession session,
    required String source,
    required MemoryLayer layer,
    required int fromSeq,
    required int toSeq,
  }) async {
    final ProviderProfile provider = runtime.requireTextProvider(session.story.settings);
    runtime.auth.assertAllowed(
      storyId: session.story.id,
      providerId: provider.id,
      category: DataCategory.memory,
    );
    final TextAdapter adapter = runtime.textAdapter(provider);
    final String instruction = layer == MemoryLayer.scene
        ? '把下面这段对话压缩成不超过 120 字的情节摘要，只保留：发生了什么、谁的立场变了、新出现的物品或地点、悬而未决的问题。用第三人称陈述句，不要评论，不要引用原文。'
        : '把下面这些场景摘要压缩成不超过 200 字的故事弧摘要，只保留主线进展、人物关系变化、尚未解决的冲突。用第三人称陈述句。';

    // Audit before the request goes out: the transcript is already leaving the
    // device, so a failure must still leave a trace. Tokens are estimated here
    // because the real usage only arrives with the response.
    final String payload = _truncate(source, 6000);
    runtime.auth.record(
      id: runtime.newId(),
      storyId: session.story.id,
      providerId: provider.id,
      category: DataCategory.memory,
      destination: sanitizeDestination(provider.baseUrl),
      model: session.story.settings.modelId ?? provider.defaultModel,
      estimatedTokens:
          const TokenEstimator().estimate(instruction) + const TokenEstimator().estimate(payload),
      at: runtime.clock.nowUtc(),
    );

    final GenerationResult result = await adapter.complete(GenerationRequest(
      model: session.story.settings.modelId ?? provider.defaultModel,
      messages: <ChatMessage>[
        ChatMessage('system', instruction),
        ChatMessage('user', payload),
      ],
      temperature: 0.25,
      maxTokens: 420,
    ));
    final String text = result.text.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '摘要结果为空（$fromSeq-$toSeq）');
    }
    return text;
  }

  static String _truncate(String text, int maxChars) =>
      text.length <= maxChars ? text : '${text.substring(0, maxChars)}…';
}
