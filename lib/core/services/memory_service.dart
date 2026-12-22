import 'dart:convert';
import 'dart:math' as math;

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
import 'model_router.dart';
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

  static const int _arcWindow = 4;

  /// Hard ceiling for the text of one exchange record. Large enough to keep
  /// numbers, items and promises from a normal reply; the summarizer sees the
  /// full text and stores its structured payload separately.
  static const int _exchangeCharLimit = 8000;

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
    String? conflictKey,
    MemoryStatus status = MemoryStatus.active,
    Map<String, Object?> meta = const <String, Object?>{},
    String? supersedesId,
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
      conflictKey: conflictKey,
      status: status,
      meta: meta,
      supersedesId: supersedesId,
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
    String? characterId,
    String? sourceStoryId,
    String? sourceBranchId,
    String? sourceMessageId,
    List<String> tags = const <String>['shared'],
    Map<String, Object?> meta = const <String, Object?>{},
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
      characterId: characterId,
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
      meta: meta,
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
      characterId: storyMemory.characterId,
      importance: storyMemory.importance,
      pinned: pinned,
      conflictKey: conflictKey,
      sourceStoryId: storyMemory.storyId,
      sourceBranchId: storyMemory.branchId,
      sourceMessageId: null,
      tags: <String>{...storyMemory.tags, 'shared', 'promoted'}.toList(growable: false),
      meta: storyMemory.meta,
    );
  }

  // ------------------------------------------------------------------ canon

  /// Pins a piece of prose (a message or explicit text) as durable canon for
  /// this story. Story-private by default; pass [sharedOwnerKey] to also write
  /// a character-scoped copy that other stories inherit.
  ///
  /// When [conflictKey] matches an existing story canon row, the older row is
  /// marked [MemoryStatus.superseded] and linked via `supersedesId` instead of
  /// both being injected.
  MemoryRecord pinCanonFromMessage(
    Message message, {
    String? content,
    String? conflictKey,
    String? sharedOwnerKey,
    String? sharedOwnerName,
    List<String> extraTags = const <String>[],
  }) {
    final String text = (content ?? message.content).trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.badRequest, '正史内容不能为空');
    }
    final MemoryRecord record = rememberCanon(
      storyId: message.storyId,
      branchId: message.branchId,
      content: text,
      fromSeq: message.seq,
      toSeq: message.seq,
      sourceMessageId: message.id,
      conflictKey: conflictKey,
      tags: <String>['user-pin', 'canon', ...extraTags],
    );
    if (sharedOwnerKey != null && sharedOwnerKey.trim().isNotEmpty) {
      rememberShared(
        ownerCharacterId: sharedOwnerKey.trim(),
        content: text,
        layer: MemoryLayer.canon,
        cognition: CognitionLayer.objective,
        importance: 5,
        pinned: true,
        conflictKey: conflictKey,
        sourceStoryId: message.storyId,
        sourceBranchId: message.branchId,
        sourceMessageId: message.id,
        tags: <String>['shared', 'canon', 'user-pin', ...extraTags],
        meta: <String, Object?>{
          if (sharedOwnerName != null) 'ownerName': sharedOwnerName,
        },
      );
    }
    return record;
  }

  /// Writes a story-scoped canon fact (no message required).
  MemoryRecord rememberCanon({
    required String storyId,
    required String branchId,
    required String content,
    int? fromSeq,
    int? toSeq,
    String? sourceMessageId,
    String? characterId,
    String? conflictKey,
    int importance = 5,
    List<String> tags = const <String>['user-pin', 'canon'],
    Map<String, Object?> meta = const <String, Object?>{},
  }) {
    final String text = content.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.badRequest, '正史内容不能为空');
    }
    final String? key = conflictKey?.trim().isEmpty == true ? null : conflictKey?.trim();
    MemoryRecord? superseded;
    if (key != null) {
      final List<MemoryRecord> existing = runtime.memory
          .all(storyId, layer: MemoryLayer.canon, includeStale: false)
          .where((MemoryRecord m) => m.conflictKey == key && !m.isSuperseded)
          .toList(growable: false)
        ..sort((MemoryRecord a, MemoryRecord b) => b.createdAt.compareTo(a.createdAt));
      if (existing.isNotEmpty && existing.first.contentHash == memoryContentHash(text)) {
        return existing.first;
      }
      superseded = existing.firstOrNull;
    }
    final MemoryRecord record = MemoryRecord(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      layer: MemoryLayer.canon,
      cognition: CognitionLayer.objective,
      characterId: characterId,
      content: text,
      importance: importance.clamp(1, 5),
      pinned: true,
      fromSeq: fromSeq,
      toSeq: toSeq,
      sourceMessageId: sourceMessageId,
      tags: tags,
      createdAt: runtime.clock.nowUtc(),
      status: MemoryStatus.active,
      conflictKey: key,
      updatedAt: runtime.clock.nowUtc(),
      meta: meta,
      supersedesId: superseded?.id,
    );
    runtime.db.write(() {
      runtime.memory.insert(record);
      if (superseded != null) {
        runtime.memory.update(superseded.copyWith(
          status: MemoryStatus.superseded,
          updatedAt: runtime.clock.nowUtc(),
        ));
      }
    });
    return record;
  }

  void updateCanon(MemoryRecord record, String content, {int? importance, String? conflictKey}) {
    final String text = content.trim();
    if (text.isEmpty) throw AppException(FailureKind.badRequest, '正史内容不能为空');
    runtime.memory.update(record.copyWith(
      content: text,
      importance: importance,
      conflictKey: conflictKey,
      updatedAt: runtime.clock.nowUtc(),
    ));
  }

  /// Removes a pinned canon fact so it stops being injected on the next turn.
  void unpinCanon(String memoryId) {
    final MemoryRecord? record = runtime.memory.byId(memoryId);
    if (record == null) return;
    runtime.memory.delete(memoryId);
  }

  // ---------------------------------------------------------------- shared

  /// Facts a story currently inherits. Ranked like story recall, but pending
  /// rows take a small penalty so the last confirmed version wins a tie.
  ///
  /// Character-cognition shared facts are private: they are only returned when
  /// the active speaker is that exact character. No speaker (narration/solo)
  /// never sees them.
  List<MemoryRecord> sharedRecall({
    required Story story,
    required int currentSeq,
    required Iterable<Character> cast,
    String? speakerId,
    String? queryText,
    Iterable<String> entities = const <String>[],
    int limit = 6,
    bool includeStale = false,
  }) {
    if (limit <= 0) return const <MemoryRecord>[];
    final Set<String> keys = <String>{for (final Character c in cast) c.memoryKey};
    if (keys.isEmpty) return const <MemoryRecord>[];
    final List<MemoryRecord> rows =
        runtime.memory.sharedForStory(story.id, keys, limit: limit * 8);
    final List<String> queryTokens = _tokenize(queryText ?? '');
    final List<String> entityList = <String>[
      for (final String e in entities)
        if (e.trim().isNotEmpty) e.trim().toLowerCase(),
    ];
    final List<({MemoryRecord record, double score})> scored =
        <({MemoryRecord record, double score})>[];
    for (final MemoryRecord m in rows) {
      if (!includeStale && m.stale) continue;
      if (m.isSuperseded) continue;
      if (!m.isValidAt(currentSeq)) continue;
      if (m.cognition == CognitionLayer.character) {
        if (speakerId == null || m.characterId != speakerId) continue;
      }
      final int age = m.toSeq == null ? 0 : (currentSeq - m.toSeq!).clamp(0, 1 << 20);
      final double recency = m.layer == MemoryLayer.canon ? 1.0 : 1.0 / (1.0 + age / 80.0);
      double score = m.importance / 5.0 * 0.55 + recency * 0.35;
      if (m.pinned) score += 0.2;
      if (m.status == MemoryStatus.pending) score -= 0.08;
      score += (m.confidence - 0.7) * 0.25;
      final String metaEntities = m.metaEntities.join(' ');
      if (queryTokens.isNotEmpty) {
        final String hay = '${m.content} ${m.tags.join(' ')} $metaEntities'.toLowerCase();
        int hits = 0;
        for (final String t in queryTokens) {
          if (hay.contains(t)) hits += 1;
        }
        if (hits > 0) score += math.min(0.35, hits / queryTokens.length * 0.35);
      }
      for (final String e in entityList) {
        if (e.length < 2) continue;
        final String lowerContent = '${m.content} $metaEntities'.toLowerCase();
        if (lowerContent.contains(e)) {
          score += 0.15;
          break;
        }
      }
      scored.add((record: m, score: score));
    }
    scored.sort((a, b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      return (b.record.updatedAt ?? b.record.createdAt)
          .compareTo(a.record.updatedAt ?? a.record.createdAt);
    });
    return scored.take(limit).map((s) => s.record).toList(growable: false);
  }

  static List<String> _tokenize(String text) {
    final Set<String> out = <String>{};
    final String lower = text.toLowerCase();
    for (final RegExpMatch m in RegExp('[a-z0-9_]{2,}').allMatches(lower)) {
      out.add(m.group(0)!);
    }
    for (final RegExpMatch m in RegExp('[\u4e00-\u9fff]+').allMatches(lower)) {
      final String run = m.group(0)!;
      if (run.length == 1) {
        out.add(run);
      } else {
        for (int i = 0; i < run.length - 1; i += 1) {
          out.add(run.substring(i, i + 2));
        }
      }
    }
    return out.toList(growable: false);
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

  // ------------------------------------------------------------- exchanges

  /// Records one exchange so recall has *something* before any summarizer has
  /// run. Idempotent per [turnId]: retries / confirmPatch / duplicate commits
  /// never create a second row for the same turn.
  MemoryRecord? noteExchange({
    required StorySession session,
    required List<Message> messages,
    String? turnId,
  }) {
    if (messages.isEmpty) return null;
    if (turnId != null && turnId.isNotEmpty) {
      final MemoryRecord? existing = runtime.memory.immediateForTurn(session.story.id, turnId);
      if (existing != null) return existing;
    }
    final StringBuffer text = StringBuffer();
    for (final Message m in messages) {
      final String who = _speakerName(session, m);
      if (m.content.trim().isEmpty && m.imagePaths.isEmpty) continue;
      text.writeln('$who：${m.content.trim()}');
    }
    final String body = text.toString().trim();
    if (body.isEmpty) return null;
    return remember(
      storyId: session.story.id,
      branchId: session.branch.id,
      layer: MemoryLayer.immediate,
      cognition: CognitionLayer.objective,
      content: body.length <= _exchangeCharLimit
          ? body
          : '${body.substring(0, 200)}…\n${body.substring(body.length - (_exchangeCharLimit - 220))}',
      importance: 2,
      fromSeq: messages.first.seq,
      toSeq: messages.last.seq,
      sourceTurnId: turnId,
      tags: const <String>['exchange'],
    );
  }

  String _speakerName(StorySession session, Message m) {
    switch (m.role) {
      case MessageRole.user:
        final String name = session.persona?.name.trim() ?? '';
        return name.isEmpty ? '玩家' : name;
      case MessageRole.character:
        final String? id = m.characterId;
        if (id != null) {
          for (final Character c in session.cast) {
            if (c.id == id) return c.name;
          }
        }
        final Object? metaName = m.meta['speakerName'];
        if (metaName is String && metaName.trim().isNotEmpty) return metaName.trim();
        return '未命名角色';
      case MessageRole.narrator:
      case MessageRole.system:
        return '旁白';
    }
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
    final bool forced = forceEveryTurns != null;
    final int configured = forceEveryTurns ?? settings.summarizeEveryTurns;
    if (configured <= 0) return;
    // summarizeEveryTurns is the real cadence now (clamped to a sane range so
    // a bad value cannot roll every single turn or never at all).
    final int window = forced ? configured.clamp(1, 40) : configured.clamp(4, 40);
    final String storyId = session.story.id;
    final String branchId = session.branch.id;

    try {
      final List<MemoryRecord> immediate = runtime.memory
          .all(storyId, layer: MemoryLayer.immediate, branchId: branchId, includeStale: false)
          .where((MemoryRecord m) =>
              !m.isSuperseded && (m.toSeq == null || m.toSeq! <= uptoSeq))
          .toList();
      final List<MemoryRecord> old = immediate
        ..sort((MemoryRecord a, MemoryRecord b) =>
            (a.fromSeq ?? 0).compareTo(b.fromSeq ?? 0));
      if (old.isEmpty) return;
      if (!forced && old.length < window) return;
      final int take = forced ? math.min(old.length, math.max(window, 12)) : window;
      final List<MemoryRecord> chunk = old.take(take).toList(growable: false);
      if (chunk.isEmpty) return;
      final int fromSeq = chunk.first.fromSeq ?? 0;
      final int toSeq = chunk.last.toSeq ?? 0;

      final _SummaryResult scene = await _summarize(
        session: session,
        source: chunk.map((MemoryRecord m) => m.content).join('\n'),
        layer: MemoryLayer.scene,
        fromSeq: fromSeq,
        toSeq: toSeq,
      );
      final Map<String, Object?> sceneMeta = _enrichMeta(
        session: session,
        layer: MemoryLayer.scene,
        meta: scene.meta,
        text: scene.text,
        chunk: chunk,
        fromSeq: fromSeq,
      );
      final bool hasScene = runtime.memory
          .all(storyId, layer: MemoryLayer.scene, branchId: branchId, includeStale: false)
          .any((MemoryRecord m) =>
              !m.isSuperseded &&
              m.fromSeq == fromSeq &&
              m.toSeq == toSeq &&
              m.contentHash == memoryContentHash(scene.text));
      // Insert + invalidate atomically: a crash can never leave a summary
      // written while its source rows stay active.
      runtime.db.write(() {
        if (!hasScene) {
          remember(
            storyId: storyId,
            branchId: branchId,
            layer: MemoryLayer.scene,
            cognition: CognitionLayer.objective,
            content: scene.text,
            importance: 3,
            fromSeq: fromSeq,
            toSeq: toSeq,
            tags: const <String>['auto', 'scene'],
            meta: sceneMeta,
          );
        }
        // Agentic-memory reflection: deterministically turn structured
        // relationship/status changes into one concise long-term record.
        // Never invents facts and never calls a model; deduped by content.
        final String? reflection = _reflectionText(scene.meta);
        if (reflection != null &&
            runtime.memory.byStoryHash(
                  storyId,
                  memoryContentHash(reflection),
                  branchId: branchId,
                ) ==
                null) {
          remember(
            storyId: storyId,
            branchId: branchId,
            layer: MemoryLayer.arc,
            cognition: CognitionLayer.objective,
            content: reflection,
            importance: 4,
            fromSeq: fromSeq,
            toSeq: toSeq,
            tags: const <String>['auto', 'reflection'],
            meta: <String, Object?>{
              'memoryType': 'relationship',
              'reflection': true,
              'confidence': 0.7,
              'entities': sceneMeta['entities'] ?? const <String>[],
              if (sceneMeta['relations'] != null) 'relations': sceneMeta['relations'],
              'consolidatedFrom': chunk.map((MemoryRecord m) => m.id).toList(growable: false),
              'validFromSeq': fromSeq,
            },
          );
        }
        for (final MemoryRecord m in chunk) {
          runtime.memory.setStale(m.id, true);
        }
      });
      _recordKnowledge(session, scene.meta, toSeq);

      final List<MemoryRecord> scenes = runtime.memory
          .all(storyId, layer: MemoryLayer.scene, branchId: branchId, includeStale: false)
          .where((MemoryRecord m) => !m.isSuperseded)
          .toList()
        ..sort((MemoryRecord a, MemoryRecord b) =>
            (a.fromSeq ?? 0).compareTo(b.fromSeq ?? 0));
      if (scenes.length >= _arcWindow) {
        final List<MemoryRecord> arcScenes = scenes.take(math.max(_arcWindow, scenes.length.clamp(0, 8))).toList(growable: false);
        final List<MemoryRecord> previousArcs = runtime.memory
            .all(storyId, layer: MemoryLayer.arc, branchId: branchId, includeStale: false)
            .where((MemoryRecord m) => !m.isSuperseded)
            .toList();
        final int arcFrom = arcScenes.first.fromSeq ?? 0;
        final int arcTo = arcScenes.last.toSeq ?? 0;
        final _SummaryResult arc = await _summarize(
          session: session,
          source: arcScenes.map((MemoryRecord m) => m.content).join('\n'),
          layer: MemoryLayer.arc,
          fromSeq: arcFrom,
          toSeq: arcTo,
          previous: previousArcs
              .map((MemoryRecord m) => m.content)
              .join('\n')
              .trim(),
        );
        final Map<String, Object?> arcMeta = _enrichMeta(
          session: session,
          layer: MemoryLayer.arc,
          meta: arc.meta,
          text: arc.text,
          chunk: arcScenes,
          fromSeq: arcFrom,
        );
        final bool hasArc = runtime.memory
            .all(storyId, layer: MemoryLayer.arc, branchId: branchId, includeStale: false)
            .any((MemoryRecord m) =>
                !m.isSuperseded &&
                m.fromSeq == arcFrom &&
                m.toSeq == arcTo &&
                m.contentHash == memoryContentHash(arc.text));
        runtime.db.write(() {
          if (!hasArc) {
            remember(
              storyId: storyId,
              branchId: branchId,
              layer: MemoryLayer.arc,
              cognition: CognitionLayer.objective,
              content: arc.text,
              importance: 4,
              fromSeq: arcFrom,
              toSeq: arcTo,
              tags: const <String>['auto', 'arc'],
              meta: arcMeta,
            );
          }
          for (final MemoryRecord m in arcScenes) {
            runtime.memory.setStale(m.id, true);
          }
        });
        _recordKnowledge(session, arc.meta, arcTo);
      }
    } on Object catch (e) {
      // Summaries are best-effort; the raw transcript is the source of truth.
      log.warn('memory', 'roll skipped: $e');
    }
  }

  /// Rebuilds stale/derived memory by deleting stale summaries, recreating
  /// missing immediate rows from the visible branch transcript and rolling
  /// again. This is what the memory editor's "recompute" action calls — it is
  /// not a cosmetic stale-flag clear.
  Future<int> rebuildStale(StorySession session) async {
    final String storyId = session.story.id;
    final String branchId = session.branch.id;
    int removed = 0;
    runtime.db.write(() {
      for (final MemoryLayer layer in <MemoryLayer>[
        MemoryLayer.scene,
        MemoryLayer.arc,
      ]) {
        final List<MemoryRecord> stale = runtime.memory
            .all(storyId, layer: layer, branchId: branchId)
            .where((MemoryRecord m) => m.stale)
            .toList(growable: false);
        for (final MemoryRecord m in stale) {
          runtime.memory.delete(m.id);
          removed += 1;
        }
      }
    });
    // Re-note visible messages that no longer have an immediate row (e.g.
    // after undo deleted a turn or the stale immediate was dropped).
    final List<Message> visible = session.recent(limit: 120)
        .where((Message m) => !m.deleted && m.kind != MessageKind.systemNote)
        .toList(growable: false);
    int recreated = 0;
    for (final Message m in visible) {
      final String turnKey = m.turnId ?? m.id;
      if (runtime.memory.immediateForTurn(storyId, turnKey) != null) continue;
      // Group user + following reply under one turn key when possible.
      final List<Message> exchange = <Message>[];
      if (m.role == MessageRole.user) {
        exchange.add(m);
      } else {
        final int idx = visible.indexOf(m);
        if (idx > 0 && visible[idx - 1].role == MessageRole.user) {
          exchange.add(visible[idx - 1]);
        }
        exchange.add(m);
      }
      noteExchange(session: session, messages: exchange, turnId: turnKey);
      recreated += 1;
    }
    await maybeRoll(session: session, uptoSeq: session.nextSeq, forceEveryTurns: 12);
    await maybeRoll(session: session, uptoSeq: session.nextSeq, forceEveryTurns: 4);
    return removed + recreated;
  }

  /// Enriches a summary's structured meta with the RP-OS temporal/entity
  /// conventions without changing the readable content. Deterministic and
  /// local: no extra model call.
  Map<String, Object?> _enrichMeta({
    required StorySession session,
    required MemoryLayer layer,
    required Map<String, Object?> meta,
    required String text,
    required List<MemoryRecord> chunk,
    required int fromSeq,
  }) {
    final String lower = text.toLowerCase();
    final List<String> entities = <String>[];
    void addEntity(String raw) {
      final String e = raw.trim();
      if (e.isEmpty || entities.contains(e)) return;
      if (lower.contains(e.toLowerCase())) entities.add(e);
    }

    for (final Character c in session.cast) {
      addEntity(c.id);
      addEntity(c.name);
      for (final String alias in c.aliases) {
        addEntity(alias);
      }
    }
    for (final Object? e in (meta['entities'] is List ? meta['entities']! as List : const <Object?>[])) {
      if (e is String) addEntity(e);
    }

    final List<Map<String, Object?>> relations = <Map<String, Object?>>[];
    final Object? rawRelations = meta['relationships'];
    if (rawRelations is List) {
      for (final Object? item in rawRelations) {
        if (item is! Map) continue;
        final String a = (item['a'] ?? '').toString().trim();
        final String b = (item['b'] ?? '').toString().trim();
        final String change = (item['change'] ?? '').toString().trim();
        if (change.isEmpty) continue;
        relations.add(<String, Object?>{
          'subject': a,
          'predicate': change,
          'object': b,
          'confidence': 0.75,
          if ((item['evidence'] ?? '').toString().trim().isNotEmpty)
            'evidence': item['evidence'].toString().trim(),
        });
      }
    }
    final List<String> quotes = <String>[];
    final Object? rawQuotes = meta['quotes'];
    if (rawQuotes is List) {
      for (final Object? q in rawQuotes) {
        if (q is Map) {
          final String t = (q['text'] ?? '').toString().trim();
          if (t.isNotEmpty) quotes.add(t);
        }
      }
    }
    return <String, Object?>{
      ...meta,
      'memoryType': layer == MemoryLayer.arc ? 'semantic' : 'episodic',
      'entities': entities,
      if (relations.isNotEmpty) 'relations': relations,
      'confidence': 0.7,
      'evidence': quotes,
      'consolidatedFrom': chunk.map((MemoryRecord m) => m.id).toList(growable: false),
      'validFromSeq': fromSeq,
      if (meta['sourceMessageIds'] == null && meta['evidence'] == null)
        'sourceMessageIds': <String>[
          for (final MemoryRecord m in chunk)
            if (m.sourceMessageId != null) m.sourceMessageId!,
        ],
    };
  }

  /// Concise deterministic reflection derived only from the summary's own
  /// structured fields. Returns null when nothing changed.
  static String? _reflectionText(Map<String, Object?> meta) {
    final List<String> parts = <String>[];
    final Object? relationships = meta['relationships'];
    if (relationships is List) {
      for (final Object? item in relationships) {
        if (item is! Map) continue;
        final String a = (item['a'] ?? '').toString().trim();
        final String b = (item['b'] ?? '').toString().trim();
        final String change = (item['change'] ?? '').toString().trim();
        if (change.isEmpty) continue;
        parts.add(a.isEmpty && b.isEmpty ? change : '$a ↔ $b：$change');
        if (parts.length >= 4) break;
      }
    }
    if (parts.length < 4) {
      final Object? promises = meta['promises'];
      if (promises is List) {
        for (final Object? item in promises) {
          if (item is! Map) continue;
          final String what = (item['what'] ?? '').toString().trim();
          if (what.isEmpty) continue;
          final String status = (item['status'] ?? 'open').toString().trim();
          if (status == 'open') continue;
          parts.add('承诺「$what」：$status');
          if (parts.length >= 4) break;
        }
      }
    }
    if (parts.isEmpty) return null;
    return '【关系/状态变化】${parts.join('；')}';
  }

  /// Records a structured semantic fact with idempotency and conflict
  /// supersession. Two different facts sharing [conflictKey] never overwrite
  /// each other: the older row is marked `superseded` and linked via
  /// `supersedesId`, keeping the audit trail.
  MemoryRecord rememberFact({
    required String storyId,
    required String branchId,
    required String content,
    String? conflictKey,
    int fromSeq = 0,
    int toSeq = 0,
    String? characterId,
    String? sourceTurnId,
    String? sourceMessageId,
    int importance = 4,
    List<String> entities = const <String>[],
    List<Map<String, Object?>> relations = const <Map<String, Object?>>[],
    List<String> evidence = const <String>[],
    double confidence = 0.75,
    String? memoryType,
  }) {
    final String text = content.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.badRequest, '事实内容不能为空');
    }
    final String hash = memoryContentHash(text);
    final MemoryRecord? duplicate = runtime.memory.byStoryHash(storyId, hash, branchId: branchId);
    if (duplicate != null) return duplicate;

    final String? key = conflictKey?.trim().isEmpty == true ? null : conflictKey?.trim();
    MemoryRecord? superseded;
    if (key != null) {
      final List<MemoryRecord> existing = runtime.memory
          .all(storyId, includeStale: false)
          .where((MemoryRecord m) =>
              m.conflictKey == key &&
              !m.isSuperseded &&
              m.scope == MemoryScope.story)
          .toList(growable: false)
        ..sort((MemoryRecord a, MemoryRecord b) => b.createdAt.compareTo(a.createdAt));
      superseded = existing.firstOrNull;
    }
    final MemoryRecord record = MemoryRecord(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      layer: MemoryLayer.canon,
      cognition: CognitionLayer.objective,
      characterId: characterId,
      content: text,
      importance: importance.clamp(1, 5),
      pinned: false,
      fromSeq: fromSeq,
      toSeq: toSeq,
      sourceTurnId: sourceTurnId,
      sourceMessageId: sourceMessageId,
      tags: const <String>['fact'],
      createdAt: runtime.clock.nowUtc(),
      status: MemoryStatus.active,
      conflictKey: key,
      updatedAt: runtime.clock.nowUtc(),
      meta: <String, Object?>{
        'memoryType': memoryType ?? 'semantic',
        if (entities.isNotEmpty) 'entities': entities,
        if (relations.isNotEmpty) 'relations': relations,
        if (evidence.isNotEmpty) 'evidence': evidence,
        'confidence': confidence.clamp(0.0, 1.0).toDouble(),
        'validFromSeq': fromSeq,
      },
      supersedesId: superseded?.id,
    );
    runtime.db.write(() {
      runtime.memory.insert(record);
      if (superseded != null) {
        runtime.memory.update(superseded.copyWith(
          status: MemoryStatus.superseded,
          updatedAt: runtime.clock.nowUtc(),
        ));
      }
    });
    return record;
  }

  /// Pins a fact so the patch engine refuses to overwrite it.
  void pinFact({required String storyId, required String path, required String value}) {
    runtime.states.lock(storyId, path, 'pinned: $value', runtime.clock.nowUtc());
  }

  // ------------------------------------------------------------- summaries

  String _instructionFor(MemoryLayer layer) {
    final bool arc = layer == MemoryLayer.arc;
    return '''
你是互动小说的记忆整理员。把${arc ? '多个场景摘要' : '本段对话'}整理成**结构化 JSON**，只输出 JSON（可放在 ```memory 代码块）。
要求：
1. 只记录本段**新增**的信息与变化，不要重复上一级摘要里已有的内容；保留精确的人名、地名、数字、数量、物品、时间、承诺与因果（因为→所以）。
2. `summary` 用第三人称陈述句，必须写具体事实，禁止“气氛紧张”“关系发生变化”这类空泛套话。
3. 没有的信息写空数组，禁止编造。每条事件至少有一个具体对象/动作/结果。
4. `facts[].path` 用点分路径，只允许字母数字下划线短横线；只写正文确实支持的事实并给 `evidence` 短引用。
5. `knowledge` 只写明确让某角色知道/误信的信息；不确定就降低 certainty。
${arc ? '6. arc 层更侧重主线进展、人物关系变化、承诺与伏笔状态、未解决的冲突。' : '6. scene 层更侧重具体事件、物品数量、地点与人物关系变化。'}
输出格式：
```memory
{
  "summary": "第三人称简明摘要",
  "events": [{"fromSeq": 12, "toSeq": 15, "what": "发生了什么", "cause": "因为…", "effect": "导致…"}],
  "facts": [{"path": "inventory.key.count", "kind": "set|increment|append|remove", "value": 2, "evidence": "原文短引用"}],
  "promises": [{"who": "角色/玩家", "to": "对象", "what": "承诺内容", "status": "open|fulfilled|broken", "due": "期限或条件"}],
  "foreshadowing": [{"clue": "伏笔/线索要点", "fromSeq": 12, "status": "open|paid_off"}],
  "relationships": [{"a": "角色A", "b": "角色B", "change": "关系/立场变化", "evidence": "依据"}],
  "knowledge": [{"character": "角色名", "subject": "对象", "statement": "新知道/误信的内容", "certainty": 0.9, "secret": false}],
  "openQuestions": ["悬而未决的问题"],
  "quotes": [{"speaker": "角色", "text": "必须保留的关键原话/数字"}]
}
```'''.trim();
  }

  Future<_SummaryResult> _summarize({
    required StorySession session,
    required String source,
    required MemoryLayer layer,
    required int fromSeq,
    required int toSeq,
    String previous = '',
  }) async {
    final int maxTokens = layer == MemoryLayer.arc ? 1000 : 900;
    final ModelRoute? route = runtime.modelRouter.route(
      session.story.settings,
      ModelTask.summary,
      maxTokens: maxTokens,
      temperature: 0.2,
    );
    final ProviderProfile provider = route?.provider ?? _summaryProvider(session);
    runtime.auth.assertAllowed(
      storyId: session.story.id,
      providerId: provider.id,
      category: DataCategory.memory,
    );
    final TextAdapter adapter = runtime.textAdapter(provider);
    final String instruction = _instructionFor(layer);
    GenerationRequest summaryRequest({
      required List<ChatMessage> messages,
      required double temperature,
    }) {
      final ModelRoute effective =
          route ?? ModelRoute(task: ModelTask.summary, provider: provider, model: _summaryModel(session, provider));
      return runtime.modelRouter.buildRequest(
        route: effective,
        messages: messages,
        maxTokens: maxTokens,
        stream: false,
        temperature: temperature,
      );
    }
    final String payload = _truncateForBudget(
      <String>[
        '片段范围：seq $fromSeq-$toSeq',
        if (previous.trim().isNotEmpty) '上一级摘要（只用于避免重复，不要照抄）：\n${_truncate(previous, 1800)}',
        '本段内容：\n$source',
      ].join('\n\n'),
      9000,
    );

    void audit(int estimated, String model) {
      runtime.auth.record(
        id: runtime.newId(),
        storyId: session.story.id,
        providerId: provider.id,
        category: DataCategory.memory,
        destination: sanitizeDestination(provider.baseUrl),
        model: model,
        estimatedTokens: estimated,
        at: runtime.clock.nowUtc(),
      );
    }

    final String model = route?.model ?? _summaryModel(session, provider);
    audit(
      const TokenEstimator().estimate(instruction) + const TokenEstimator().estimate(payload),
      model,
    );

    String raw = '';
    try {
      final GenerationResult result = await adapter.complete(summaryRequest(
        messages: <ChatMessage>[
          ChatMessage('system', instruction),
          ChatMessage('user', payload),
        ],
        temperature: 0.2,
      ));
      raw = result.text.trim();
    } on Object catch (e) {
      throw AppException(FailureKind.invalidOutput, '摘要请求失败：$e', cause: e);
    }
    if (raw.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '摘要结果为空（$fromSeq-$toSeq）');
    }

    _ParsedSummary? parsed = _parseStructured(raw);
    if (parsed == null) {
      // One repair/retry attempt, then fall back to plain text. A bad JSON
      // shape must never lose the summary or fail the turn.
      try {
        audit(
          const TokenEstimator().estimate(instruction) + const TokenEstimator().estimate(raw),
          model,
        );
        final GenerationResult retry = await adapter.complete(summaryRequest(
          messages: <ChatMessage>[
            ChatMessage('system', instruction),
            ChatMessage(
              'user',
              '上一次输出不是合法 JSON。请只输出符合格式的 JSON，不要解释。\n原始材料：\n${_truncate(payload, 4000)}\n上一次输出：\n${_truncate(raw, 800)}',
            ),
          ],
          temperature: 0,
        ));
        parsed = _parseStructured(retry.text.trim());
      } on Object {
        parsed = null;
      }
    }
    if (parsed == null) {
      log.warn('memory', 'structured summary unparsable; falling back to plain text ($fromSeq-$toSeq)');
      final String plain = _truncate(raw, 1200);
      return _SummaryResult(
        text: plain,
        meta: <String, Object?>{
          'summary': plain,
          'fallback': 'plain_text',
          'events': const <Object?>[],
          'facts': const <Object?>[],
          'promises': const <Object?>[],
          'foreshadowing': const <Object?>[],
          'relationships': const <Object?>[],
          'knowledge': const <Object?>[],
          'openQuestions': const <Object?>[],
          'quotes': const <Object?>[],
        },
      );
    }
    final String composed = _composeSummary(parsed);
    return _SummaryResult(
      text: composed.isEmpty ? _truncate(raw, 1200) : composed,
      meta: <String, Object?>{
        ...parsed.json,
        'fromSeq': fromSeq,
        'toSeq': toSeq,
        'generatedAt': runtime.clock.nowUtc().toIso8601String(),
      },
    );
  }

  ProviderProfile _summaryProvider(StorySession session) {
    final ModelRoute? route =
        runtime.modelRouter.route(session.story.settings, ModelTask.summary);
    return route?.provider ?? runtime.requireTextProvider(session.story.settings);
  }

  String _summaryModel(StorySession session, ProviderProfile provider) {
    final ModelRoute? route =
        runtime.modelRouter.route(session.story.settings, ModelTask.summary);
    if (route != null && route.provider.id == provider.id) return route.model;
    final StorySettings s = session.story.settings;
    return s.modelId ?? provider.defaultModel;
  }

  _ParsedSummary? _parseStructured(String raw) {
    String text = raw.trim();
    final RegExpMatch? match = RegExp(r'```(?:memory|json)?\s*([\s\S]*?)```').firstMatch(text);
    if (match != null) {
      text = match.group(1)!.trim();
    }
    if (!text.startsWith('{')) {
      final int start = text.indexOf('{');
      final int end = text.lastIndexOf('}');
      if (start >= 0 && end > start) text = text.substring(start, end + 1);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final Map<String, Object?> json =
        decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    final Object? summary = json['summary'];
    if (summary is! String || summary.trim().isEmpty) return null;
    return _ParsedSummary(json: json);
  }

  String _composeSummary(_ParsedSummary parsed) {
    final Map<String, Object?> j = parsed.json;
    final StringBuffer b = StringBuffer((j['summary'] ?? '').toString().trim());
    void section(String title, String Function(Object? item) render) {
      final Object? raw = j[title];
      if (raw is! List || raw.isEmpty) return;
      final List<String> lines = <String>[];
      for (final Object? item in raw.take(12)) {
        final String line = render(item).trim();
        if (line.isNotEmpty) lines.add('- $line');
      }
      if (lines.isEmpty) return;
      b.writeln();
      b.writeln('【${_sectionLabel(title)}】');
      for (final String line in lines) {
        b.writeln(line);
      }
    }

    section('events', (Object? e) {
      if (e is! Map) return '';
      final String what = (e['what'] ?? '').toString().trim();
      if (what.isEmpty) return '';
      final String cause = (e['cause'] ?? '').toString().trim();
      final String effect = (e['effect'] ?? '').toString().trim();
      final String seq =
          e['fromSeq'] == null ? '' : '（seq ${e['fromSeq']}-${e['toSeq'] ?? e['fromSeq']}）';
      return '$what$seq${cause.isEmpty ? '' : '；因：$cause'}${effect.isEmpty ? '' : '；果：$effect'}';
    });
    section('facts', (Object? f) {
      if (f is! Map) return '';
      final String path = (f['path'] ?? '').toString().trim();
      if (path.isEmpty) return '';
      final String kind = (f['kind'] ?? '').toString().trim();
      final String evidence = (f['evidence'] ?? '').toString().trim();
      return '$path ${kind.isEmpty ? '' : '$kind '}${f['value'] ?? ''}'
          '${evidence.isEmpty ? '' : '（依据：$evidence）'}';
    });
    section('promises', (Object? p) {
      if (p is! Map) return '';
      final String what = (p['what'] ?? '').toString().trim();
      if (what.isEmpty) return '';
      return '${p['who'] ?? '?'} → ${p['to'] ?? '?'}：$what'
          '（${p['status'] ?? 'open'}${p['due'] == null ? '' : '，期限：${p['due']}'}）';
    });
    section('foreshadowing', (Object? f) {
      if (f is! Map) return '';
      final String clue = (f['clue'] ?? '').toString().trim();
      if (clue.isEmpty) return '';
      return '$clue（${f['status'] ?? 'open'}${f['fromSeq'] == null ? '' : '，seq ${f['fromSeq']}'}）';
    });
    section('relationships', (Object? r) {
      if (r is! Map) return '';
      final String change = (r['change'] ?? '').toString().trim();
      if (change.isEmpty) return '';
      return '${r['a'] ?? '?'} ↔ ${r['b'] ?? '?'}：$change'
          '${(r['evidence'] ?? '').toString().trim().isEmpty ? '' : '（依据：${r['evidence']}）'}';
    });
    section('openQuestions', (Object? q) => q.toString());
    section('quotes', (Object? q) {
      if (q is! Map) return q?.toString() ?? '';
      return '${q['speaker'] ?? ''}：「${q['text'] ?? ''}」';
    });
    return b.toString().trim();
  }

  static String _sectionLabel(String key) => switch (key) {
        'events' => '事件',
        'facts' => '事实/数值',
        'promises' => '承诺',
        'foreshadowing' => '伏笔',
        'relationships' => '关系变化',
        'openQuestions' => '未决问题',
        'quotes' => '关键原话',
        _ => key,
      };

  /// Writes structured `knowledge` items to `knowledge_entries` for characters
  /// that exist in this story. Never rewrites existing secret flags silently:
  /// the manual knowledge editor remains the final authority.
  void _recordKnowledge(StorySession session, Map<String, Object?> meta, int atSeq) {
    final Object? raw = meta['knowledge'];
    if (raw is! List) return;
    for (final Object? item in raw) {
      if (item is! Map) continue;
      final String charName = (item['character'] ?? '').toString().trim();
      final String subject = (item['subject'] ?? '').toString().trim();
      final String statement = (item['statement'] ?? '').toString().trim();
      if (charName.isEmpty || statement.isEmpty) continue;
      Character? character;
      for (final Character c in session.cast) {
        if (c.name == charName || c.aliases.contains(charName) || c.id == charName) {
          character = c;
          break;
        }
      }
      if (character == null) continue;
      final double certainty =
          ((item['certainty'] as num?)?.toDouble() ?? 0.8).clamp(0.0, 1.0).toDouble();
      final bool secret = item['secret'] == true;
      final List<KnowledgeEntry> existing =
          runtime.knowledge.forCharacter(session.story.id, character.id);
      KnowledgeEntry? match;
      for (final KnowledgeEntry k in existing) {
        if (k.subject == subject && k.statement == statement) {
          match = k;
          break;
        }
      }
      if (match != null) {
        // Do not let an automatic pass flip an existing secret flag or lower
        // certainty; only fill in richer values.
        runtime.knowledge.upsert(match.copyWith(
          certainty: math.max(match.certainty, certainty),
          secret: match.secret || secret ? true : false,
        ));
      } else {
        runtime.knowledge.upsert(KnowledgeEntry(
          id: runtime.newId(),
          storyId: session.story.id,
          characterId: character.id,
          subject: subject,
          statement: statement,
          certainty: certainty,
          knownSinceSeq: atSeq,
          secret: secret,
          createdAt: runtime.clock.nowUtc(),
        ));
      }
    }
  }

  static String _truncate(String text, int maxChars) =>
      text.length <= maxChars ? text : '${text.substring(0, maxChars)}…';

  static String _truncateForBudget(String text, int maxChars) {
    if (text.length <= maxChars) return text;
    final int head = maxChars ~/ 3;
    final int tail = maxChars - head - 1;
    return '${text.substring(0, head)}…${text.substring(text.length - tail)}';
  }
}

class _SummaryResult {
  const _SummaryResult({required this.text, required this.meta});

  final String text;
  final Map<String, Object?> meta;
}

class _ParsedSummary {
  const _ParsedSummary({required this.json});

  final Map<String, Object?> json;
}
