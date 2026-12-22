// ignore_for_file: avoid_print

// 50,000-message performance benchmark.
//
// The guide's acceptance criterion is that a story with 50k messages stays
// usable: open, scroll, page, search, and compile a prompt. This tool builds a
// synthetic 50k-message branch in an in-memory database and prints the cost of
// every interaction the UI actually performs, so regressions show up as numbers
// rather than vibes.
//
// Run:  .tools\flutter\bin\dart.exe run tool\bench_50k.dart
//       (add --rows=200000 for a heavier run)

import 'dart:math';

import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/memory_dao.dart';
import 'package:aster_rp/core/persistence/messages_dao.dart';
import 'package:aster_rp/core/persistence/state_dao.dart';
import 'package:aster_rp/core/persistence/stories_dao.dart';
import 'package:aster_rp/core/persistence/worlds_dao.dart';

const List<String> _openers = <String>[
  '雨还在下，雾气把码头的灯揉成一团�?,
  '林合把手插进大衣口袋，指尖碰到一张折过三次的纸条�?,
  '阿鸢站在楼梯拐角，没有回头，只有声音落下来�?,
  '远处的汽笛拖得很长，像有人在水底叹气�?,
  '他把台灯扭亮了一点，桌面上那道划痕又显出来�?,
];

const List<String> _replies = <String>[
  '“你来得比约好的晚。”她说，把杯子往你这边推了推�?,
  '“账本不在我手上，”他顿了顿，“但我知道谁拿走了。�?,
  '“别问那天夜里的事。”她的手指在桌沿敲了三下�?,
  '“你身上有雨的味道，”他笑了一下，“也有别人的。�?,
  '“我们只有一次机会，”她说，“明晚十一点，旧钟楼。�?,
];

String _body(Random rng, int i) {
  final String opener = _openers[rng.nextInt(_openers.length)];
  final String reply = _replies[rng.nextInt(_replies.length)];
  return '$opener$reply（第 $i 回合�?;
}

void main(List<String> argv) {
  int rows = 50000;
  for (final String a in argv) {
    if (a.startsWith('--rows=')) {
      rows = int.tryParse(a.substring('--rows='.length)) ?? rows;
    }
  }

  final Random rng = Random(20261123);
  final AppDatabase db = AppDatabase.inMemory();
  final WorldDao worlds = WorldDao(db);
  final StoryDao stories = StoryDao(db);
  final MessageDao messages = MessageDao(db);
  final StateDao states = StateDao(db);
  final MemoryDao memory = MemoryDao(db);

  final DateTime t0 = DateTime.now().toUtc();
  final String worldId = 'world_bench';
  worlds.upsert(World(
    id: worldId,
    title: '基准世界',
    premise: 'p',
    setting: 's',
    rules: 'r',
    tone: 't',
    createdAt: t0,
    updatedAt: t0,
  ));
  final String storyId = 'story_bench';
  final String branchId = 'branch_bench';
  stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '基准故事',
      personaId: 'persona_bench',
      synopsis: '',
      activeBranchId: branchId,
      createdAt: t0,
      updatedAt: t0,
      lastPlayedAt: t0,
      settings: const StorySettings(),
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

  // ---- bulk insert -------------------------------------------------------
  const int batch = 1000;
  final Stopwatch sw = Stopwatch()..start();
  int seq = 1;
  for (int done = 0; done < rows; done += batch) {
    final int size = min(batch, rows - done);
    final List<Message> chunk = <Message>[];
    for (int i = 0; i < size; i++) {
      final bool player = (seq % 3) == 1;
      chunk.add(Message(
        id: 'msg_$seq',
        storyId: storyId,
        branchId: branchId,
        seq: seq,
        role: player ? MessageRole.user : MessageRole.narrator,
        content: _body(rng, seq),
        createdAt: t0.add(Duration(seconds: seq)),
      ));
      seq++;
    }
    db.write(() => messages.insertAll(chunk));
  }
  sw.stop();
  final double insertMs = sw.elapsedMilliseconds.toDouble();

  // ---- read paths --------------------------------------------------------
  double time(void Function() body, {int repeat = 1}) {
    final Stopwatch s = Stopwatch()..start();
    for (int i = 0; i < repeat; i++) {
      body();
    }
    s.stop();
    return s.elapsedMicroseconds / 1000.0 / repeat;
  }

  final double tailMs = time(() => messages.tail(branchId: branchId, limit: 30), repeat: 50);
  final double countMs = time(() => messages.countInBranch(branchId), repeat: 20);

  // Scroll back 20 pages of 40, as the reader UI does.
  List<Message> page = messages.pageBefore(branchId: branchId, beforeSeq: rows + 1, limit: 40).messages;
  final int firstPageSeq = page.isEmpty ? 1 : page.last.seq;
  final double pageMs = time(() {
    int cursor = firstPageSeq;
    for (int p = 0; p < 20; p++) {
      final MessagePage next =
          messages.pageBefore(branchId: branchId, beforeSeq: cursor, limit: 40);
      if (next.messages.isEmpty) break;
      cursor = next.messages.last.seq;
    }
  });

  final double searchMs = time(() {
    messages.search(storyId, '旧钟�?, limit: 60);
  }, repeat: 5);

  // ---- state + memory ----------------------------------------------------
  final Stopwatch stateSw = Stopwatch()..start();
  final StoryState state = StoryState(<String, Object?>{
    'scene': <String, Object?>{'location': '旧钟�?, 'time': '深夜', 'weather': '�?},
    'player': <String, Object?>{'name': '沈默', 'hasNotebook': true},
    for (int i = 0; i < 120; i++) 'fact$i': <String, Object?>{'value': 'v$i', 'knownBy': 'lin'},
  }, revision: rows);
  states.insertSnapshot(
    id: 'snap_1',
    storyId: storyId,
    branchId: branchId,
    version: rows,
    seq: rows,
    state: state,
    createdAt: t0,
  );
  stateSw.stop();

  for (int i = 0; i < 400; i++) {
    memory.insert(MemoryRecord(
      id: 'mem_$i',
      storyId: storyId,
      branchId: branchId,
      layer: i % 4 == 0 ? MemoryLayer.canon : MemoryLayer.scene,
      cognition: i % 7 == 0
          ? CognitionLayer.character
          : CognitionLayer.objective,
      characterId: i % 7 == 0 ? 'lin' : null,
      content: '记忆条目 $i',
      importance: (i % 5) + 1,
      pinned: i % 37 == 0,
      stale: i % 29 == 0,
      fromSeq: i * 10,
      toSeq: i * 10 + 9,
      tags: const <String>['bench'],
      createdAt: t0,
    ));
  }
  final double recallMs = time(() {
    memory.recall(storyId: storyId, currentSeq: rows, limit: 12);
  }, repeat: 20);

  // ---- context compile ---------------------------------------------------
  final ContextCompiler compiler = ContextCompiler();
  final List<Message> transcript =
      messages.tail(branchId: branchId, limit: 60).reversed.toList(growable: false);
  final CompileRequest req = CompileRequest(
    story: stories.byId(storyId)!,
    world: worlds.byId(worldId)!,
    characters: const <Character>[],
    persona: null,
    state: state,
    transcript: transcript,
    playerInput: '我把纸条摊开在灯下，看清了上面的字�?,
    lore: const <LoreEntry>[],
    memories: memory.recall(storyId: storyId, currentSeq: rows, limit: 12),
    threadsDigest: 'Open threads: 账本下落；旧钟楼之约',
    style: null,
    narrator: null,
    nextSeq: rows + 1,
    activeSpeaker: null,
    extraSystemNotes: const <String>[],
  );
  final double compileMs = time(() => compiler.compile(req), repeat: 20);
  final CompiledPrompt compiled = compiler.compile(req);

  // ---- report ------------------------------------------------------------
  final StringBuffer out = StringBuffer()
    ..writeln('artifact:  Aster 50k-message benchmark')
    ..writeln('rows:      $rows messages in one branch')
    ..writeln('storage:   in-memory sqlite3 (WAL settings applied)')
    ..writeln('')
    ..writeln('| step | value |')
    ..writeln('| --- | --- |')
    ..writeln('| bulk insert ${(insertMs / 1000).toStringAsFixed(2)} s total '
        '| ${(insertMs / rows).toStringAsFixed(3)} ms/msg |')
    ..writeln('| tail(30) | ${tailMs.toStringAsFixed(2)} ms |')
    ..writeln('| count messages | ${countMs.toStringAsFixed(2)} ms |')
    ..writeln('| 20 pages x 40 (keyset) | ${pageMs.toStringAsFixed(2)} ms '
        '(${(pageMs / 20).toStringAsFixed(2)} ms/page) |')
    ..writeln('| FTS search (60 hits cap) | ${searchMs.toStringAsFixed(2)} ms |')
    ..writeln('| memory recall (400 candidates) | ${recallMs.toStringAsFixed(2)} ms |')
    ..writeln('| context compile (60-msg window) | ${compileMs.toStringAsFixed(2)} ms |')
    ..writeln('| compiled prompt | ${compiled.trace.usedTokens} tokens, '
        'budget ${compiled.trace.budgetTokens} |')
    ..writeln('')
    ..writeln('notes:')
    ..writeln('- keyset pagination keeps scroll cost flat as the branch grows.');
  print(out);

  db.close();
}
