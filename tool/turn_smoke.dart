// End-to-end turn smoke test (no network, no UI).
//
// Everything downstream of the model call is what actually protects the story:
// the player message is persisted first, the reply is parsed, the state patch is
// validated against the branch head, and message + snapshot + patch record +
// request ledger land in one transaction. This exercises that whole path with a
// fake adapter, so a regression shows up as a failed expectation instead of a
// corrupted save.
//
// Run with the Flutter tester, not `dart run` �?the runtime pulls in Flutter
// plugins (secure storage), so plain dart:ui-less execution cannot link it:
//
//   flutter test tool/turn_smoke.dart
//
// Exit code 0 = all checks passed.

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

int _checks = 0;
int _failures = 0;

void check(String label, bool ok, [String detail = '']) {
  _checks++;
  if (!ok) _failures++;
  // ignore: avoid_print
  print('[${ok ? 'PASS' : 'FAIL'}] $label${detail.isEmpty ? '' : '  ($detail)'}');
}

/// Streams a fixed script: prose, then a fenced state block with two ops.
class FakeAdapter implements TextAdapter {
  FakeAdapter(this.parts);

  final List<String> parts;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    for (final String part in parts) {
      yield GenerationChunk(delta: part);
      await Future<void>.delayed(Duration.zero);
    }
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 900, completionTokens: 120),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    final StringBuffer b = StringBuffer();
    for (final String p in parts) {
      b.write(p);
    }
    return GenerationResult(
      text: b.toString(),
      usage: const TokenUsage(promptTokens: 900, completionTokens: 120),
      finishReason: 'stop',
      model: request.model,
      latencyMs: 1,
    );
  }

  @override
  Future<bool> ping() async => true;
}

void main() {
  test('one full turn: stream, parse patch, commit, undo', () async {
    final AppDatabase db = AppDatabase.inMemory();
    final DateTime t0 = DateTime.utc(2026, 11, 23, 12);
    final List<String> fakeParts = <String>[
      '雨更大了。她把台灯拧暗了一格，',
      '光落在桌面那道划痕上�?,
      '\n```state\n'
          '{"ops":['
          '{"kind":"set","path":"scene.weather","value":"大雨"},'
          '{"kind":"increment","path":"flags.rainLevel","value":1}'
          ']}\n```',
    ];

    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      secrets: MemorySecretStore(),
      newId: _SeqIds(),
      clock: _Fixed(t0),
      textAdapterOverride: (ProviderProfile _) => FakeAdapter(fakeParts),
    );

    // ---- fixtures --------------------------------------------------------
    final String worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜的码�?,
      setting: '1927 年，南方港城',
      rules: '没有超自然力�?,
      tone: '冷静、克制、潮�?,
      createdAt: t0,
      updatedAt: t0,
    ));
    final String personaId = rt.newId();
    rt.worlds.upsertPersona(Persona(
      id: personaId,
      worldId: worldId,
      name: '沈默',
      description: '记�?,
    ));
    rt.worlds.upsertCharacter(Character(
      id: rt.newId(),
      worldId: worldId,
      name: '林合',
      role: '警探',
      persona: '沉默寡言，习惯观察别人的�?,
      sortOrder: 1,
      status: EntityStatus.active,
    ));

    final String storyId = rt.newId();
    final String branchId = rt.newId();
    rt.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: '第三个雨�?,
        personaId: personaId,
        synopsis: '',
        activeBranchId: branchId,
        createdAt: t0,
        updatedAt: t0,
        lastPlayedAt: t0,
        settings: const StorySettings(maxContextTokens: 4000),
      ),
      Branch(
        id: branchId,
        storyId: storyId,
        name: '主线',
        headVersion: 0,
        isMain: true,
        createdAt: t0,
      ),
    );
    rt.states.insertSnapshot(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      version: 0,
      seq: 0,
      state: StoryState(<String, Object?>{
        'scene': <String, Object?>{'weather': '小雨', 'location': '码头'},
        'flags': <String, Object?>{'rainLevel': 1},
      }),
      createdAt: t0,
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
        enabled: true,
        createdAt: t0,
        updatedAt: t0,
      ),
      at: t0,
    );
    for (final DataCategory c in <DataCategory>[
      DataCategory.chat,
      DataCategory.memory,
    ]) {
      rt.auth.setGrant(
        storyId: storyId,
        providerId: providerId,
        category: c,
        allowed: true,
        at: t0,
      );
    }

    // ---- one turn --------------------------------------------------------
    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!);
    await session.load();

    final List<TurnEvent> events =
        await session.send('我推门进去，雨水顺着袖口往下滴�?).toList();

    for (final TurnEvent e in events) {
      if (e is TurnFailed) {
        // ignore: avoid_print
        print('[event] TurnFailed: ${e.error.runtimeType} / ${e.error}');
      }
    }

    check('turn emitted a commit event',
        events.any((TurnEvent e) => e is TurnCommitted));
    check('turn emitted deltas', events.whereType<TurnDelta>().isNotEmpty);

    final List<Message> transcript = session.recent(limit: 20);
    check('two messages persisted', transcript.length == 2, 'got ${transcript.length}');
    check('player message is first and role=user',
        transcript.isNotEmpty && transcript.first.role == MessageRole.user);
    check('reply has role=narrator',
        transcript.length > 1 && transcript.last.role == MessageRole.narrator);
    check('state block stripped from prose',
        transcript.length > 1 && !transcript.last.content.contains('```state'));
    check('seq is dense 1,2',
        transcript.length == 2 && transcript[0].seq == 1 && transcript[1].seq == 2);

    final StoryState state = session.state;
    check('patch applied: scene.weather', state.readString('scene.weather') == '大雨',
        'got ${state.readString('scene.weather')}');
    check('increment applied: flags.rainLevel', state.readInt('flags.rainLevel') == 2,
        'got ${state.readInt('flags.rainLevel')}');
    check('state revision advanced', state.revision == 1, 'revision ${state.revision}');
    check('branch head advanced', session.headVersion == 1, 'head ${session.headVersion}');

    final StoryState? snapshot = rt.states.latest(branchId);
    check('snapshot stored at new version',
        snapshot != null && snapshot.revision == 1, 'snapshot ${snapshot?.revision}');
    check('patch record stored', rt.states.patchesForBranch(branchId).isNotEmpty);
    check('turn row committed',
        rt.turns.recent(branchId, limit: 5).any((Turn t) => t.status == TurnStatus.committed));

    // ---- a second turn appends exactly one exchange ----------------------
    final int before = session.recent(limit: 10).length;
    await session.send('我把伞靠在门边�?).toList();
    check('second turn appended one exchange',
        session.recent(limit: 10).length == before + 2,
        'now ${session.recent(limit: 10).length}');
    check('second turn wrote a second snapshot version',
        rt.states.latest(branchId)!.revision == 2,
        'revision ${rt.states.latest(branchId)!.revision}');

    // ---- undo restores the earlier state ---------------------------------
    session.undoLastMessage();
    check('undo removed the last exchange', session.recent(limit: 10).length == before);
    check('undo restored revision 1', session.state.revision == 1,
        'revision ${session.state.revision}');

    // ---- audit trail ------------------------------------------------------
    check('outbound audit recorded', rt.providers.audits(storyId).isNotEmpty);
    check('sent timestamps stored as millis',
        msOf(t0) > 0 && session.story.createdAt.millisecondsSinceEpoch == msOf(t0));

    // ignore: avoid_print
    print('\nchecks: $_checks, failures: $_failures');
    db.close();
    expect(_failures, 0, reason: '$_failures of $_checks checks failed');
  });
}

/// Deterministic ids so the script's output is comparable across runs.
class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _Fixed implements Clock {
  _Fixed(this._now);
  final DateTime _now;
  @override
  DateTime nowUtc() => _now;
  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}
