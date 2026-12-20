import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:path/path.dart' as p;

import '../domain/asset.dart';
import '../domain/image_task.dart';
import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/narrative.dart';
import '../domain/outline.dart';
import '../domain/plugin.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../persistence/memory_dao.dart' show kSeqInfinity;
import '../persistence/worlds_dao.dart' show WorldDao;
import 'app_runtime.dart';
import 'backup_codec.dart';

/// Everything needed to rebuild one story outside this app.
class StoryExport {
  StoryExport({
    required this.story,
    required this.world,
    required this.branch,
    required this.messages,
    required this.state,
    required this.cast,
    required this.memories,
    required this.threads,
    required this.persona,
    required this.exportedAt,
    required this.appVersion,
    this.settings,
    this.sharedMemories = const <MemoryRecord>[],
    this.assets = const <ArtAsset>[],
    this.imageTasks = const <ImageTask>[],
    this.outline,
    this.outlineNodes = const <OutlineNode>[],
    this.worldLore = const <LoreEntry>[],
  });

  final Story story;
  final World world;
  final Branch branch;
  final List<Message> messages;
  final StoryState state;
  final List<Character> cast;
  final List<MemoryRecord> memories;

  /// Character-scoped facts the cast inherits. Exported as a self-contained
  /// snapshot so restoring one story never leaves a dangling owner id.
  final List<MemoryRecord> sharedMemories;

  /// Art rows produced by this story. Bytes are only added to the encrypted
  /// payload when the user asks for them.
  final List<ArtAsset> assets;

  /// Durable illustration job history for this story.
  final List<ImageTask> imageTasks;

  final List<NarrativeThread> threads;
  final Persona? persona;
  final StorySettings? settings;

  /// The story's plot outline and its node progress. Optional so backups from
  /// before the outline feature restore unchanged.
  final StoryOutline? outline;
  final List<OutlineNode> outlineNodes;

  /// World lorebook + story overrides, so a restored story keeps its book.
  final List<LoreEntry> worldLore;
  final DateTime exportedAt;
  final String appVersion;

  String _speakerName(Message m) {
    if (m.role == MessageRole.user) {
      return persona?.name ?? '你';
    }
    if (m.characterId == null) return '旁白';
    return cast.firstWhereOrNull((Character c) => c.id == m.characterId)?.name ?? '旁白';
  }

  String? _charName(String? id) {
    if (id == null) return null;
    for (final Character c in cast) {
      if (c.memoryKey == id) return c.name;
    }
    return null;
  }

  String? _castNameById(String? id) {
    if (id == null) return null;
    for (final Character c in cast) {
      if (c.id == id) return c.name;
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'format': 'aster.story',
        'formatVersion': 1,
        'appVersion': appVersion,
        'exportedAt': exportedAt.toUtc().toIso8601String(),
        'story': <String, Object?>{
          'id': story.id,
          'title': story.title,
          'synopsis': story.synopsis,
          'coverPath': story.coverPath,
          'createdAt': story.createdAt.toIso8601String(),
          'settings': (settings ?? story.settings).toJson(),
        },
        'world': <String, Object?>{
          'id': world.id,
          'title': world.title,
          'premise': world.premise,
          'setting': world.setting,
          'rules': world.rules,
          'tone': world.tone,
          'extra': world.extra,
          'characters': cast.map((Character c) => <String, Object?>{
                'name': c.name,
                'role': c.role,
                'persona': c.persona,
                'speechStyle': c.speechStyle,
                'appearance': c.appearance,
                'background': c.background,
                'goals': c.goals,
                'forbidden': c.forbidden,
                'speechExamples': c.speechExamples,
                'importance': c.importance,
                'aliases': c.aliases,
                'extra': c.extra,
              }).toList(growable: false),
          'lore': worldLore
              .map((LoreEntry e) => <String, Object?>{
                    'title': e.title,
                    'content': e.content,
                    'keys': e.keys,
                    'secondaryKeys': e.secondaryKeys,
                    'priority': e.priority,
                    'enabled': e.enabled,
                    'constant': e.constant,
                    'caseSensitive': e.caseSensitive,
                    'probability': e.probability,
                    'position': e.position,
                    'depth': e.depth,
                    'recursive': e.recursive,
                    'insertionOrder': e.insertionOrder,
                    'selective': e.selective,
                    'selectiveLogic': e.selectiveLogic,
                    'matchWholeWords': e.matchWholeWords,
                    'characterName': _castNameById(e.characterId),
                    'storyScoped': e.storyId != null,
                    'worldview': e.id == WorldDao.worldviewId(world.id),
                  })
              .toList(growable: false),
          'persona': persona == null
              ? null
              : <String, Object?>{
                  'name': persona!.name,
                  'description': persona!.description,
                },
        },
        'branch': <String, Object?>{
          'name': branch.name,
          'headVersion': branch.headVersion,
        },
        'state': state.toJson(),
        'messages': messages
            .map((Message m) => <String, Object?>{
                  'seq': m.seq,
                  'role': m.role.name,
                  'kind': m.kind.name,
                  'speaker': _speakerName(m),
                  'content': m.content,
                  'createdAt': m.createdAt.toIso8601String(),
                  'edited': m.edited,
                  'images': m.imagePaths,
                })
            .toList(growable: false),
        'memories': memories
            .map((MemoryRecord m) => <String, Object?>{
                  'layer': m.layer.name,
                  'cognition': m.cognition.name,
                  'content': m.content,
                  'fromSeq': m.fromSeq,
                  'toSeq': m.toSeq,
                  'importance': m.importance,
                  'pinned': m.pinned,
                  'scope': m.scope.name,
                  'characterId': m.characterId,
                  'ownerCharacterId': m.ownerCharacterId,
                  'conflictKey': m.conflictKey,
                  'status': m.status.name,
                  'tags': m.tags,
                  'createdAt': m.createdAt.toIso8601String(),
                })
            .toList(growable: false),
        'sharedMemories': <Object?>[
          for (final MemoryRecord m in sharedMemories)
            <String, Object?>{
              'layer': m.layer.name,
              'cognition': m.cognition.name,
              'content': m.content,
              'importance': m.importance,
              'pinned': m.pinned,
              'status': m.status.name,
              'conflictKey': m.conflictKey,
              'tags': m.tags,
              'ownerName': _charName(m.ownerCharacterId),
              'ownerKey': m.ownerCharacterId,
              'sourceBranchId': m.sourceBranchId,
              'createdAt': m.createdAt.toIso8601String(),
            },
        ],
        'assets': <Object?>[
          for (final ArtAsset a in assets)
            <String, Object?>{
              ...a.toRow(),
              'createdAt': a.createdAt.toIso8601String(),
              'assetId': a.id,
              'storyId': a.storyId,
              // The file path is kept for metadata-only backups; when bytes are
              // included the restorer writes a new file and remaps the path.
            },
        ],
        'imageTasks': <Object?>[
          for (final ImageTask t in imageTasks)
            <String, Object?>{
              'mode': t.mode.name,
              'state': t.state.name,
              'prompt': t.prompt,
              'negativePrompt': t.negativePrompt,
              'request': t.requestJson,
              'errorKind': t.errorKind,
              'errorMessage': t.errorMessage,
              'attempts': t.attempts,
              'createdAt': t.createdAt.toIso8601String(),
            },
        ],
        'threads': threads
            .map((NarrativeThread t) => <String, Object?>{
                  'title': t.title,
                  'summary': t.summary,
                  'status': t.status.name,
                  'nextBeatHint': t.nextBeatHint,
                })
            .toList(growable: false),
        'outline': outline == null
            ? null
            : <String, Object?>{
                'text': outline!.text,
                'enabled': outline!.enabled,
                'minTurns': outline!.minTurns,
                'maxTurns': outline!.maxTurns,
                'nodes': <Object?>[
                  for (final OutlineNode n in outlineNodes)
                    <String, Object?>{
                      'position': n.position,
                      'title': n.title,
                      'detail': n.detail,
                      'status': n.status.name,
                      'completedSeq': n.completedSeq,
                    },
                ],
              },
      };

  /// Markdown meant for reading or pasting, not re-importing.
  String toMarkdown() {
    final StringBuffer out = StringBuffer()
      ..writeln('# ${story.title}')
      ..writeln()
      ..writeln('> 世界：${world.title}')
      ..writeln('> 分支：${branch.name} · 版本 ${branch.headVersion}')
      ..writeln('> 导出：${exportedAt.toIso8601String()}')
      ..writeln();
    if (world.premise.isNotEmpty) {
      out
        ..writeln('## 设定')
        ..writeln(world.premise)
        ..writeln();
    }
    if (cast.isNotEmpty) {
      out.writeln('## 人物');
      for (final Character c in cast) {
        out.writeln('- **${c.name}**${c.role.isEmpty ? '' : '（${c.role}）'}：${c.persona}');
      }
      out.writeln();
    }
    if (outline != null && outline!.text.trim().isNotEmpty) {
      out
        ..writeln('## 大纲${outline!.enabled ? '' : '（已停用）'}')
        ..writeln(outline!.text)
        ..writeln();
      if (outlineNodes.isNotEmpty) {
        for (final OutlineNode n in outlineNodes) {
          final String mark = switch (n.status) {
            OutlineNodeStatus.done => '[x]',
            OutlineNodeStatus.skipped => '[跳过]',
            OutlineNodeStatus.pending => '[ ]',
          };
          out.writeln('- $mark ${n.position + 1}. ${n.title}');
        }
        out.writeln();
      }
    }
    out.writeln('## 正文');
    out.writeln();
    for (final Message m in messages) {
      switch (m.kind) {
        case MessageKind.image:
          out
            ..writeln('**${_speakerName(m)}**（图）')
            ..writeln('${m.imagePaths.length} 张图片')
            ..writeln();
        case MessageKind.stateNote:
        case MessageKind.systemNote:
          out
            ..writeln('<!-- ${m.kind.name}: ${m.content} -->')
            ..writeln();
        case MessageKind.summary:
          out
            ..writeln('**摘要**：${m.content}')
            ..writeln();
        case MessageKind.text:
          out
            ..writeln('**${_speakerName(m)}**')
            ..writeln(m.content)
            ..writeln();
      }
    }
    final List<NarrativeThread> open = threads
        .where((NarrativeThread t) => t.status == ThreadStatus.active || t.status == ThreadStatus.simmering)
        .toList(growable: false);
    if (open.isNotEmpty) {
      out
        ..writeln('## 未闭合的线索')
        ..writeln();
      for (final NarrativeThread t in open) {
        out.writeln('- ${t.title}：${t.summary}');
      }
      out.writeln();
    }
    return out.toString();
  }

  String toPlainText() {
    final StringBuffer out = StringBuffer();
    if (outline != null && outline!.text.trim().isNotEmpty) {
      out
        ..writeln('【大纲】')
        ..writeln(outline!.text)
        ..writeln();
    }
    for (final Message m in messages) {
      if (m.kind == MessageKind.stateNote || m.kind == MessageKind.systemNote) continue;
      out.writeln('${_speakerName(m)}：${m.content}');
      out.writeln();
    }
    return out.toString();
  }
}

/// Export, import-facing JSON, and password-encrypted backups.
///
/// The encrypted container is `ASTB` + version + PBKDF2 iterations + salt +
/// nonce + AES-256-GCM(ciphertext||tag). GCM is chosen because a backup that can
/// be silently truncated is worse than no backup: the tag makes tampering loud.
class BackupService {
  BackupService(this.runtime, {this.appVersion = kPluginAppVersion});

  final AppRuntime runtime;
  final String appVersion;

  static const int _defaultIterations = BackupCodec.defaultIterations;

  StoryExport exportStory(String storyId, {bool includeDeleted = false}) {
    final Story? story = runtime.stories.byId(storyId);
    if (story == null) throw AppException(FailureKind.storage, '故事不存在');
    final Branch? branch = story.activeBranchId == null
        ? runtime.stories.mainBranch(story.id)
        : runtime.stories.branchById(story.activeBranchId!);
    if (branch == null) throw AppException(FailureKind.storage, '故事没有分支');
    final World? world = runtime.worlds.byId(story.worldId);

    final List<Message> messages = <Message>[];
    int cursor = kSeqInfinity;
    while (true) {
      final List<Message> page = runtime.messages
          .pageBefore(
            branchId: branch.id,
            beforeSeq: cursor,
            limit: 400,
            includeDeleted: includeDeleted,
          )
          .messages;
      if (page.isEmpty) break;
      messages.insertAll(0, page.reversed);
      cursor = page.last.seq;
      if (page.length < 400) break;
    }

    final List<Character> cast = runtime.worlds.characters(story.worldId);
    final Set<String> keys = <String>{for (final Character c in cast) c.memoryKey};
    final Map<String, MemoryRecord> shared = <String, MemoryRecord>{};
    for (final String key in keys) {
      for (final MemoryRecord m in runtime.memory.shared(
        ownerCharacterId: key,
        includeStale: true,
        limit: 500,
      )) {
        shared[m.id] = m;
      }
    }

    return StoryExport(
      story: story,
      world: world ?? _placeholderWorld(story),
      branch: branch,
      messages: messages,
      state: runtime.states.latest(branch.id) ?? StoryState(<String, Object?>{}),
      cast: cast,
      memories: runtime.memory.all(story.id),
      sharedMemories: shared.values.toList(growable: false),
      assets: runtime.art.page(ArtFilter(storyId: story.id, limit: 2000)),
      imageTasks: runtime.imageTasks.forStory(story.id, limit: 500),
      threads: runtime.narrative.threads(story.id),
      persona: runtime.worlds.personaById(story.personaId),
      settings: story.settings,
      outline: runtime.outlineService.outline(storyId),
      outlineNodes: runtime.outlineService.nodes(storyId),
      worldLore: runtime.worlds.lore(story.worldId, storyId: story.id, onlyEnabled: false),
      exportedAt: runtime.clock.nowUtc(),
      appVersion: appVersion,
    );
  }

  World _placeholderWorld(Story story) => World(
        id: story.worldId,
        title: '（世界已删除）',
        premise: '',
        setting: '',
        rules: '',
        tone: '',
        createdAt: story.createdAt,
        updatedAt: story.updatedAt,
      );

  /// Writes an export and returns the created file path.
  Future<String> writeExport({
    required String directory,
    required String storyId,
    required ExportFormat format,
  }) async {
    final StoryExport bundle = exportStory(storyId);
    final Directory dir = Directory(directory);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final String slug = _slug(bundle.story.title);
    final String stamp = bundle.exportedAt.toUtc().toIso8601String().split('.').first.replaceAll(':', '-');
    switch (format) {
      case ExportFormat.markdown:
        final File f = File(p.join(dir.path, '$slug-$stamp.md'));
        return (await f.writeAsString(bundle.toMarkdown())).path;
      case ExportFormat.text:
        final File f = File(p.join(dir.path, '$slug-$stamp.txt'));
        return (await f.writeAsString(bundle.toPlainText())).path;
      case ExportFormat.json:
        final File f = File(p.join(dir.path, '$slug-$stamp.json'));
        return (await f.writeAsString(
          const JsonEncoder.withIndent('  ').convert(bundle.toJson()),
        ))
            .path;
      case ExportFormat.encrypted:
        throw AppException(FailureKind.badRequest, '加密导出需要密码，请使用 writeEncryptedBackup');
    }
  }

  /// Encrypted backup. With [storyId] only that story is included; without it the
  /// whole library is written.
  ///
  /// [includeImages] adds the actual picture bytes (base64 inside the encrypted
  /// payload). Without it the backup stays small and only carries asset
  /// metadata; restoring on another device then shows "file missing" instead of
  /// silently pretending the art is there.
  Future<String> writeEncryptedBackup({
    required String directory,
    required String password,
    String? storyId,
    bool includeImages = false,
    int iterations = _defaultIterations,
  }) async {
    if (password.length < 8) {
      throw AppException(FailureKind.badRequest, '备份密码至少 8 位');
    }
    final List<StoryExport> bundles = storyId == null
        ? <StoryExport>[
            for (final Story s in runtime.stories.recent(limit: 2000, includeArchived: true))
              exportStory(s.id),
          ]
        : <StoryExport>[exportStory(storyId)];
    final List<Object?> storiesJson = <Object?>[];
    for (final StoryExport b in bundles) {
      final Map<String, Object?> json = b.toJson();
      if (includeImages) {
        final List<Object?> assets = (json['assets'] as List<Object?>?) ?? const <Object?>[];
        for (final Object? entry in assets) {
          if (entry is! Map<String, Object?>) continue;
          final String path = (entry['local_path'] as String?) ?? '';
          if (path.isEmpty) continue;
          final File file = File(path);
          if (!file.existsSync()) continue;
          final int length = file.lengthSync();
          if (length > 15 * 1024 * 1024) continue; // one rogue file must not bloat the archive
          entry['bytes'] = base64Encode(await file.readAsBytes());
        }
      }
      storiesJson.add(json);
    }
    final List<Object?> pluginConfigs = <Object?>[
      for (final InstalledPlugin plugin in runtime.plugins.all())
        <String, Object?>{
          'id': plugin.id,
          'name': plugin.name,
          'version': plugin.version,
          'scope': plugin.scope.name,
          'scopeId': plugin.scopeId,
          'enabled': plugin.enabled,
          'manifest': plugin.manifest.toJson(),
        },
    ];
    final Map<String, Object?> payload = <String, Object?>{
      'formatVersion': 2,
      'minAppVersion': kPluginAppVersion,
      'appVersion': appVersion,
      'exportedAt': runtime.clock.nowUtc().toUtc().toIso8601String(),
      'schemaVersion': runtime.db.schemaVersion,
      'includesImages': includeImages,
      'stories': storiesJson,
      // Plugin packages are not embedded; restoring only remembers which ones
      // were installed and keeps them disabled until the user reinstalls.
      'pluginConfigs': pluginConfigs,
    };
    final Uint8List plain = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    // PBKDF2 at 150k iterations takes long enough to freeze the UI, so the whole
    // seal runs on a worker isolate.
    final Uint8List encrypted = await Isolate.run(
      () => BackupCodec.encrypt(plain, password, iterations: iterations),
    );
    final Directory dir = Directory(directory);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final String slug = storyId == null ? 'aster-library' : _slug(bundles.first.story.title);
    final String name = '$slug-'
        '${DateTime.now().toUtc().toIso8601String().split('.').first.replaceAll(':', '-')}.astb';
    final File file = File(p.join(dir.path, name));
    await file.writeAsBytes(encrypted, flush: true);
    return file.path;
  }

  Map<String, Object?> decryptBackup(Uint8List bytes, String password) =>
      BackupCodec.decryptJson(bytes, password);

  /// Same as [decryptBackup] but the PBKDF2 cost is paid on a worker isolate,
  /// so the restore sheet stays responsive while the password is checked.
  Future<Map<String, Object?>> decryptBackupAsync(Uint8List bytes, String password) =>
      Isolate.run(() => BackupCodec.decryptJson(bytes, password));

  /// Kept for callers/tests that need the synchronous primitive; the container
  /// format lives in [BackupCodec] so there is exactly one implementation.
  Uint8List encryptBytes(Uint8List plain, String password, {int iterations = _defaultIterations}) =>
      BackupCodec.encrypt(plain, password, iterations: iterations);

  Uint8List decryptBytes(Uint8List bytes, String password) => BackupCodec.decrypt(bytes, password);

  static String _slug(String title) {
    final String cleaned = title.trim().replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-');
    return cleaned.isEmpty ? 'story' : cleaned.substring(0, cleaned.length.clamp(1, 40));
  }
}

enum ExportFormat { markdown, text, json, encrypted }

extension ExportFormatX on ExportFormat {
  String get extension => switch (this) {
        ExportFormat.markdown => 'md',
        ExportFormat.text => 'txt',
        ExportFormat.json => 'json',
        ExportFormat.encrypted => 'astb',
      };
}
