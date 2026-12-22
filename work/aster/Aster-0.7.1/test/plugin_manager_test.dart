// 不变式（声明式插件系统）：
// 1. `.asterplugin` 安装前校验 manifest、路径穿越、重复文件、文件数与体积；
// 2. 新装插件默认停用；不兼容版本可以查看/删除但不能启用；
// 3. 插件只能通过声明的权限产生效果：提示词、显示期正则、受限钩子与自己的 KV；
// 4. 卸载删除注册表、文件和键值；安装失败不留下半个目录；
// 5. 权限不足或钩子异常被隔离并记录，不影响宿主。
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/plugin.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/plugin_manager.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _FixedClock implements Clock {
  _FixedClock(this._now);
  final DateTime _now;

  @override
  DateTime nowUtc() => _now;

  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 16);

Map<String, Object?> _manifest({
  String id = 'aster.test.plugin',
  int apiVersion = 1,
  int minAppMajor = 0,
  List<String> permissions = const <String>['modifyPrompt', 'modifyDisplay', 'pluginStorage'],
  List<Map<String, Object?>> hooks = const <Map<String, Object?>>[],
  List<Map<String, Object?>> blocks = const <Map<String, Object?>>[],
  List<Map<String, Object?>> regex = const <Map<String, Object?>>[],
}) =>
    <String, Object?>{
      'id': id,
      'name': '测试插件',
      'version': '1.0.0',
      'apiVersion': apiVersion,
      'minAppVersion': '$minAppMajor.0.0',
      'author': 'test',
      'description': 'demo',
      'permissions': permissions,
      'supportedHooks': <String>['beforeCompile', 'afterReply'],
      'promptBlocks': blocks.isEmpty
          ? <Object?>[
              <String, Object?>{
                'id': 'b1',
                'text': '【插件】这是注入的提示词。',
                'maxChars': 500,
              },
            ]
          : blocks,
      'regex': regex,
      'hooks': hooks,
    };

List<int> _zip(Map<String, Object?> manifest, {Map<String, String> extra = const <String, String>{}}) {
  final Archive archive = Archive();
  final List<int> manifestBytes = utf8.encode(jsonEncode(manifest));
  archive.addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes));
  for (final MapEntry<String, String> entry in extra.entries) {
    final List<int> bytes = utf8.encode(entry.value);
    archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
  }
  return ZipEncoder().encode(archive)!;
}

void main() {
  late Directory temp;
  late AppDatabase db;
  late AppRuntime rt;
  late PluginManager manager;
  late String root;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_plugin_');
    root = p.join(temp.path, 'plugins-root');
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: root,
    );
    manager = rt.pluginManager;
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('合法包：默认停用、文件落盘、清单可读', () async {
    final PluginInstallOutcome outcome = await manager.installFromBytes(
      _zip(_manifest(), extra: <String, String>{'README.md': '# hi'}),
      sourceName: 'test.asterplugin',
    );
    expect(outcome.usable, isTrue);
    final InstalledPlugin plugin = rt.plugins.byId('aster.test.plugin')!;
    expect(plugin.enabled, isFalse, reason: '安装不等于信任');
    expect(plugin.manifest.permissions, contains(PluginPermission.modifyPrompt));
    expect(File(p.join(root, 'plugins', plugin.id, 'README.md')).existsSync(), isTrue);

    manager.setEnabled(plugin.id, true);
    final InstalledPlugin enabled = rt.plugins.byId(plugin.id)!;
    expect(enabled.enabled, isTrue);
    expect(manager.installed().single.enabled, isTrue, reason: '重启后应保留启用状态');
  });

  test('ZIP 路径穿越与绝对路径被拒绝，且不写插件目录', () async {
    final Archive archive = Archive();
    final List<int> manifestBytes = utf8.encode(jsonEncode(_manifest()));
    archive.addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes));
    final List<int> evil = utf8.encode('pwn');
    archive.addFile(ArchiveFile('../evil.txt', evil.length, evil));
    final List<int> bytes = ZipEncoder().encode(archive)!;
    await expectLater(
      manager.installFromBytes(bytes),
      throwsA(isA<AppException>()),
    );
    expect(Directory(p.join(root, 'plugins', 'aster.test.plugin')).existsSync(), isFalse);

    final Archive absolute = Archive();
    absolute.addFile(ArchiveFile('manifest.json', manifestBytes.length, manifestBytes));
    absolute.addFile(ArchiveFile('/etc/passwd', evil.length, evil));
    await expectLater(
      manager.installFromBytes(ZipEncoder().encode(absolute)!),
      throwsA(isA<AppException>()),
    );
  });

  test('过多文件被拒绝', () async {
    final Map<String, String> many = <String, String>{
      for (int i = 0; i < 201; i += 1) 'f$i.txt': 'x',
    };
    await expectLater(
      manager.installFromBytes(_zip(_manifest(), extra: many)),
      throwsA(isA<AppException>()),
    );
  });

  test('缺失/非法 manifest 被拒绝', () async {
    final Archive empty = Archive();
    final List<int> junk = utf8.encode('not json');
    empty.addFile(ArchiveFile('manifest.json', junk.length, junk));
    await expectLater(
      manager.installFromBytes(ZipEncoder().encode(empty)!),
      throwsA(isA<AppException>()),
    );
  });

  test('不兼容 API：可安装但保持停用，启用会给出原因', () async {
    final PluginInstallOutcome outcome = await manager.installFromBytes(
      _zip(_manifest(apiVersion: 99)),
    );
    expect(outcome.usable, isFalse);
    expect(outcome.incompatibleReason, contains('API'));
    expect(rt.plugins.byId('aster.test.plugin')!.enabled, isFalse);
    expect(
      () => manager.setEnabled('aster.test.plugin', true),
      throwsA(isA<AppException>()),
    );
    // Still removable.
    manager.uninstall('aster.test.plugin');
    expect(rt.plugins.byId('aster.test.plugin'), isNull);
  });

  test('权限内的效果：提示词块、编译前钩子、显示期正则、回复后 KV', () async {
    final Map<String, Object?> manifest = _manifest(
      hooks: <Map<String, Object?>>[
        <String, Object?>{
          'event': 'beforeCompile',
          'ifContains': '雨',
          'appendPrompt': '【插件】下雨时写雨声。',
        },
        <String, Object?>{
          'event': 'afterReply',
          'ifContains': '雨',
          'setVariable': 'rain.seen',
          'variableValue': 'yes',
          'logMessage': 'rain hook fired',
        },
        <String, Object?>{'event': 'beforeDisplay', 'appendPrompt': '不应执行'},
      ],
      regex: <Map<String, Object?>>[
        <String, Object?>{
          'name': 'ellipsis',
          'pattern': r'\.\.\.',
          'replacement': '……',
          'stage': 'display',
        },
      ],
    );
    await manager.installFromBytes(_zip(manifest));
    manager.setEnabled('aster.test.plugin', true);

    expect(manager.promptBlocksFor(), contains('【插件】这是注入的提示词。'));
    expect(manager.beforeCompile(text: '外面在下雨'), contains('下雨时写雨声'));
    expect(manager.beforeCompile(text: '晴天'), isEmpty);
    expect(manager.displayText('等等...'), '等等……');
    expect(manager.pluginState('aster.test.plugin', 'rain.seen'), '');

    manager.afterReply(text: '雨更大了');
    expect(manager.pluginState('aster.test.plugin', 'rain.seen'), 'yes');
    expect(rt.plugins.logs('aster.test.plugin').length, greaterThanOrEqualTo(2));

    // Unsupported hook is advertised but never run.
    expect(PluginManager.supportedHookEvents, isNot(contains('beforeDisplay')));
    expect(manager.beforeCompile(text: '雨'), isNot(contains('不应执行')));
  });

  test('未声明 modifyPrompt 时无法注入提示词', () async {
    await manager.installFromBytes(
      _zip(_manifest(permissions: <String>['pluginStorage'])),
    );
    manager.setEnabled('aster.test.plugin', true);
    expect(manager.promptBlocksFor(), isEmpty);
    expect(manager.beforeCompile(text: '任意'), isEmpty);
  });

  test('钩子超时被隔离并记录，宿主继续可用', () async {
    final Map<String, Object?> manifest = _manifest(hooks: <Map<String, Object?>>[
      <String, Object?>{
        'event': 'beforeCompile',
        'ifContains': '雨',
        'appendPrompt': '不应出现的追加',
      },
    ]);
    await manager.installFromBytes(_zip(manifest));
    manager.setEnabled('aster.test.plugin', true);
    // A negative budget forces the timeout branch deterministically.
    final PluginManager strict = PluginManager(rt, rootDir: root, hookTimeoutMs: -1);
    expect(strict.beforeCompile(text: '下雨了'), isEmpty, reason: '超时钩子的输出必须被丢弃');
    expect(rt.plugins.logs('aster.test.plugin').any((Map<String, Object?> r) =>
        '${r['level']}' == 'error' && '${r['message']}'.contains('钩子执行超过')), isTrue);
    // Other plugin features still work.
    expect(strict.promptBlocksFor(), isNotEmpty);
  });

  test('插件存储有上限，不能无界增长', () async {
    await manager.installFromBytes(_zip(_manifest()));
    manager.setEnabled('aster.test.plugin', true);
    for (int i = 0; i < 200; i += 1) {
      rt.plugins.setKv('aster.test.plugin', 'k$i', 'v', _now);
    }
    expect(
      () => rt.plugins.setKv('aster.test.plugin', 'overflow', 'v', _now),
      throwsA(isA<StateError>()),
    );
    expect(rt.plugins.kvAll('aster.test.plugin').length, 200);
  });

  test('世界书条目、主题色与 ComfyUI 工作流贡献是真实生效的', () async {
    final Map<String, Object?> manifest = <String, Object?>{
      ..._manifest(),
      'themeSeed': '#AABBCC',
      'comfyWorkflow': 'workflows/flow.json',
      'lore': <Object?>[
        <String, Object?>{
          'title': '码头',
          'content': '【插件世界书】码头在午夜关闭。',
          'keys': <String>['码头'],
        },
      ],
    };
    final List<int> bytes = _zip(manifest, extra: <String, String>{
      'workflows/flow.json': '{"1":{"class_type":"CLIPTextEncode","inputs":{"text":""}}}',
    });
    await manager.installFromBytes(bytes);
    manager.setEnabled('aster.test.plugin', true);

    expect(manager.beforeCompile(text: '去码头'), contains('码头在午夜关闭'));
    expect(manager.beforeCompile(text: '晴天'), isNot(contains('码头在午夜关闭')));
    expect(manager.themeSeedColor(), 0xFFAABBCC);

    final InstalledPlugin plugin = rt.plugins.byId('aster.test.plugin')!;
    expect(manager.readComfyWorkflow(plugin), contains('CLIPTextEncode'));

    // A rogue relative path must not read outside the plugin directory.
    rt.plugins.upsert(InstalledPlugin(
      id: plugin.id,
      name: plugin.name,
      version: plugin.version,
      manifest: PluginManifest(
        id: plugin.id,
        name: plugin.name,
        version: plugin.version,
        comfyWorkflowPath: '../../../etc/passwd',
      ),
      enabled: true,
      scope: PluginScope.global,
      installedAt: plugin.installedAt,
      updatedAt: plugin.updatedAt,
      packagePath: plugin.packagePath,
    ));
    expect(manager.readComfyWorkflow(rt.plugins.byId(plugin.id)!), isNull);
  });

  test('作用域之外不生效', () async {
    await manager.installFromBytes(_zip(_manifest()));
    manager.setEnabled('aster.test.plugin', true);
    manager.setScope('aster.test.plugin', PluginScope.story, 'story-a');
    expect(manager.promptBlocksFor(storyId: 'story-b'), isEmpty);
    expect(manager.promptBlocksFor(storyId: 'story-a'), isNotEmpty);
    expect(
      () => manager.setScope('aster.test.plugin', PluginScope.world, null),
      throwsA(isA<AppException>()),
    );
  });

  test('更新保留启用状态并报告新增权限', () async {
    await manager.installFromBytes(_zip(_manifest(permissions: <String>['pluginStorage'])));
    manager.setEnabled('aster.test.plugin', true);
    final PluginInstallOutcome update = await manager.installFromBytes(
      _zip(_manifest(permissions: <String>['pluginStorage', 'modifyPrompt'])),
    );
    expect(update.addedPermissions, contains(PluginPermission.modifyPrompt));
    expect(rt.plugins.byId('aster.test.plugin')!.enabled, isTrue);
    expect(rt.plugins.byId('aster.test.plugin')!.manifest.permissions, hasLength(2));
  });

  test('卸载删除文件、键值与日志', () async {
    await manager.installFromBytes(_zip(_manifest()));
    manager.setEnabled('aster.test.plugin', true);
    rt.plugins.setKv('aster.test.plugin', 'k', 'v', _now);
    manager.log('aster.test.plugin', 'info', 'hello');
    final String dir = manager.pluginDir('aster.test.plugin');
    expect(Directory(dir).existsSync(), isTrue);
    manager.uninstall('aster.test.plugin');
    expect(rt.plugins.byId('aster.test.plugin'), isNull);
    expect(Directory(dir).existsSync(), isFalse);
    expect(rt.plugins.kvAll('aster.test.plugin'), isEmpty);
    expect(rt.plugins.logs('aster.test.plugin'), isEmpty);
  });
}
