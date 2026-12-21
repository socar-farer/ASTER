import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../domain/plugin.dart';
import '../failures.dart';
import '../text/regex_pipeline.dart';
import 'app_runtime.dart';

/// Result of installing or updating a package.
class PluginInstallOutcome {
  const PluginInstallOutcome({
    required this.plugin,
    required this.warnings,
    this.addedPermissions = const <PluginPermission>[],
    this.incompatibleReason,
  });

  final InstalledPlugin plugin;
  final List<String> warnings;

  /// Permissions the previous version did not have. The UI must ask again
  /// before enabling the update.
  final List<PluginPermission> addedPermissions;

  /// Non-null when the plugin cannot run on this build. It can still be viewed
  /// and removed.
  final String? incompatibleReason;

  bool get usable => incompatibleReason == null;
}

/// Install, enable and execute declarative plugins.
///
/// The security model is deliberately boring: a plugin never runs Dart, never
/// touches the database directly and never gets a network handle. It may declare
/// prompt blocks, regex rules and small conditional text hooks; the host reads
/// those and enforces size, time and permission limits on every call.
class PluginManager {
  PluginManager(this.runtime, {required this.rootDir, this.hookTimeoutMs = 100});

  final AppRuntime runtime;

  /// Directory that holds `<rootDir>/plugins/<plugin-id>/`.
  final String rootDir;

  /// Per-plugin wall-clock budget for declarative hooks. Exceeding it isolates
  /// the plugin for that call and writes a readable error.
  final int hookTimeoutMs;

  static const int maxPackageBytes = 8 * 1024 * 1024;
  static const int maxFileBytes = 4 * 1024 * 1024;
  static const int maxFileCount = 200;
  static const int maxHookOutput = 8000;

  /// Hook events the host actually implements. Anything else is surfaced as
  /// "not supported" instead of a switch that does nothing.
  static const Set<String> supportedHookEvents = <String>{'beforeCompile', 'afterReply'};

  String pluginDir(String id) => p.join(rootDir, 'plugins', id);

  List<InstalledPlugin> installed() => runtime.plugins.all();

  List<InstalledPlugin> effectiveFor({String? storyId, String? worldId}) => runtime.plugins
      .enabled()
      .where((InstalledPlugin p) => p.appliesTo(storyId: storyId, worldId: worldId))
      .toList(growable: false);

  Future<PluginInstallOutcome> installFromFile(String path) async {
    final File file = File(path);
    if (!file.existsSync()) {
      throw AppException(FailureKind.storage, '找不到插件包：$path');
    }
    if (file.lengthSync() > maxPackageBytes) {
      throw AppException(FailureKind.badRequest, '插件包超过 8MB 上限');
    }
    return installFromBytes(await file.readAsBytes(), sourceName: p.basename(path));
  }

  /// Validates and installs a `.asterplugin` ZIP. Installation never enables the
  /// plugin; the user must review permissions and turn it on.
  Future<PluginInstallOutcome> installFromBytes(
    List<int> bytes, {
    String? sourceName,
  }) async {
    final PluginPackage package = parsePackage(bytes);
    final InstalledPlugin? previous = runtime.plugins.byId(package.manifest.id);
    final List<PluginPermission> added = previous == null
        ? package.manifest.permissions
        : package.manifest.permissions
            .where((PluginPermission p) => !previous.manifest.has(p))
            .toList(growable: false);

    final String? incompatible = _incompatibility(package.manifest);
    final String dir = pluginDir(package.manifest.id);
    final String temp = '$dir.installing';
    final Directory tempDir = Directory(temp);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    tempDir.createSync(recursive: true);
    try {
      for (final PluginPackageFile file in package.files) {
        final String target = p.join(temp, p.normalize(file.path));
        final Directory parent = Directory(p.dirname(target));
        if (!parent.existsSync()) parent.createSync(recursive: true);
        await File(target).writeAsBytes(file.bytes, flush: true);
      }
      final Directory old = Directory(dir);
      if (old.existsSync()) old.deleteSync(recursive: true);
      await tempDir.rename(dir);
    } on FileSystemException catch (e) {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      throw AppException(FailureKind.storage, '写入插件失败：${e.message}');
    }

    final DateTime now = runtime.clock.nowUtc();
    final InstalledPlugin plugin = InstalledPlugin(
      id: package.manifest.id,
      name: package.manifest.name,
      version: package.manifest.version,
      manifest: package.manifest,
      // An update keeps the previous switch, a fresh install stays off.
      enabled: previous?.enabled ?? false,
      scope: previous?.scope ?? PluginScope.global,
      scopeId: previous?.scopeId,
      installedAt: previous?.installedAt ?? now,
      updatedAt: now,
      packagePath: dir,
      fileCount: package.files.length,
      byteSize: package.byteSize,
      lastError: incompatible,
    );
    runtime.plugins.upsert(plugin);
    if (incompatible != null) {
      log(plugin.id, 'warn', incompatible);
    }
    log(
      plugin.id,
      'info',
      'installed ${plugin.name} ${plugin.version}'
      '${sourceName == null ? '' : ' from $sourceName'}',
    );
    return PluginInstallOutcome(
      plugin: plugin,
      warnings: package.warnings,
      addedPermissions: added,
      incompatibleReason: incompatible,
    );
  }

  /// Pure validation step, also used by tests and the install preview.
  PluginPackage parsePackage(List<int> bytes) {
    if (bytes.isEmpty) {
      throw AppException(FailureKind.malformed, '插件包为空');
    }
    if (bytes.length > maxPackageBytes) {
      throw AppException(FailureKind.badRequest, '插件包超过 8MB 上限');
    }
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } on Object catch (e) {
      throw AppException(FailureKind.malformed, '插件包不是有效的 ZIP：$e');
    }
    final List<String> warnings = <String>[];
    final Map<String, PluginPackageFile> files = <String, PluginPackageFile>{};
    int total = 0;
    int count = 0;
    for (final ArchiveFile file in archive.files) {
      if (!file.isFile) continue;
      count += 1;
      if (count > maxFileCount) {
        throw AppException(FailureKind.badRequest, '插件包文件数超过 $maxFileCount');
      }
      final String raw = file.name.replaceAll('\\', '/');
      if (raw.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(raw)) {
        throw AppException(FailureKind.malformed, '插件包含绝对路径：$raw');
      }
      final List<String> segments = raw.split('/');
      if (segments.any((String s) => s == '..')) {
        throw AppException(FailureKind.malformed, '插件包含路径穿越：$raw');
      }
      final String name = segments.where((String s) => s.isNotEmpty && s != '.').join('/');
      if (name.isEmpty) continue;
      if (files.containsKey(name)) {
        throw AppException(FailureKind.malformed, '插件包含重复文件：$name');
      }
      final List<int> data = file.content as List<int>;
      if (data.length > maxFileBytes) {
        throw AppException(FailureKind.badRequest, '插件文件超过 4MB：$name');
      }
      total += data.length;
      if (total > maxPackageBytes) {
        throw AppException(FailureKind.badRequest, '插件解压后超过 8MB 上限');
      }
      files[name] = PluginPackageFile(path: name, bytes: data);
    }

    final PluginPackageFile? manifestFile = files['manifest.json'] ?? files['plugin.json'];
    if (manifestFile == null) {
      throw AppException(FailureKind.malformed, '插件包根目录缺少 manifest.json');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(manifestFile.bytes));
    } on Object {
      throw AppException(FailureKind.malformed, 'manifest.json 不是合法 UTF-8 JSON');
    }
    final PluginManifest? manifest = PluginManifest.fromJson(decoded, warnings: warnings);
    if (manifest == null) {
      throw AppException(FailureKind.malformed, 'manifest.json 缺少 id/name/version');
    }
    if (manifest.networkDomains.isNotEmpty &&
        !manifest.permissions.contains(PluginPermission.network)) {
      warnings.add('声明了 networkDomains 但没有 network 权限，网络域名会被忽略');
    }
    for (final String hook in manifest.supportedHooks) {
      if (!supportedHookEvents.contains(hook)) {
        warnings.add('钩子 $hook 在当前版本不受支持，将不会执行');
      }
    }
    final Set<String> present = files.keys.toSet();
    final List<PluginPackageFile> out = <PluginPackageFile>[];
    for (final String name in present) {
      if (name == 'manifest.json') continue;
      out.add(files[name]!);
    }
    out.insert(0, PluginPackageFile(path: 'manifest.json', bytes: manifestFile.bytes));
    return PluginPackage(manifest: manifest, files: out, warnings: warnings);
  }

  String? _incompatibility(PluginManifest manifest) {
    if (manifest.apiVersion > kPluginApiVersion) {
      return '插件 API 版本 ${manifest.apiVersion} 高于本应用支持的 $kPluginApiVersion';
    }
    if (_compareVersions(manifest.minAppVersion, kPluginAppVersion) > 0) {
      return '插件要求应用版本 ≥ ${manifest.minAppVersion}，当前 $kPluginAppVersion';
    }
    return null;
  }

  /// Public compatibility check for the UI. Runtime errors are not version
  /// incompatibilities and must not permanently disable the switch.
  String? incompatibilityReason(InstalledPlugin plugin) => _incompatibility(plugin.manifest);

  void setEnabled(String pluginId, bool enabled) {
    final InstalledPlugin? plugin = runtime.plugins.byId(pluginId);
    if (plugin == null) return;
    if (enabled) {
      final String? reason = _incompatibility(plugin.manifest);
      if (reason != null) {
        log(pluginId, 'warn', '启用被拒绝：$reason');
        throw AppException(FailureKind.badRequest, reason);
      }
    }
    runtime.plugins.setEnabled(pluginId, enabled, runtime.clock.nowUtc());
    if (enabled) runtime.plugins.setError(pluginId, null);
    log(pluginId, 'info', enabled ? 'enabled' : 'disabled');
  }

  void setScope(String pluginId, PluginScope scope, String? scopeId) {
    if (scope != PluginScope.global && (scopeId == null || scopeId.trim().isEmpty)) {
      throw AppException(FailureKind.badRequest, '世界/故事作用域必须指定目标');
    }
    runtime.plugins.setScope(
      pluginId,
      scope,
      scope == PluginScope.global ? null : scopeId,
      runtime.clock.nowUtc(),
    );
  }

  void uninstall(String pluginId) {
    final String dir = pluginDir(pluginId);
    runtime.plugins.delete(pluginId);
    final Directory directory = Directory(dir);
    if (directory.existsSync()) {
      try {
        directory.deleteSync(recursive: true);
      } on FileSystemException {
        // Registry is clean; an orphan directory is harmless and can be removed
        // on the next cleanup pass.
      }
    }
  }

  /// Prompt blocks contributed by effective plugins, in install order.
  List<String> promptBlocksFor({String? storyId, String? worldId}) => structuredPromptNotesFor(
        storyId: storyId,
        worldId: worldId,
      ).map((PluginPromptNote n) => n.text).toList(growable: false);

  /// Same blocks as [promptBlocksFor], but with plugin/candidate attribution
  /// so the compiler trace can show which plugin injected what.
  List<PluginPromptNote> structuredPromptNotesFor({String? storyId, String? worldId}) {
    final List<PluginPromptNote> out = <PluginPromptNote>[];
    for (final InstalledPlugin plugin in effectiveFor(storyId: storyId, worldId: worldId)) {
      if (!plugin.manifest.has(PluginPermission.modifyPrompt)) continue;
      for (int i = 0; i < plugin.manifest.promptBlocks.length; i += 1) {
        final PluginPromptBlock block = plugin.manifest.promptBlocks[i];
        final String text = block.text.trim();
        if (text.isEmpty) continue;
        out.add(PluginPromptNote(
          text: text.length > block.maxChars ? text.substring(0, block.maxChars) : text,
          pluginId: plugin.id,
          pluginName: plugin.name,
          source: 'promptBlock',
          candidateId: '${plugin.id}:block:$i',
        ));
      }
    }
    return out;
  }

  /// Attributed `beforeCompile` hook/lore output. Keeps [beforeCompile] intact
  /// for existing callers/tests.
  List<PluginPromptNote> structuredBeforeCompile({
    required String text,
    String? storyId,
    String? worldId,
  }) {
    if (text.isEmpty) return const <PluginPromptNote>[];
    final String haystack = text.length > 20000 ? text.substring(0, 20000) : text;
    final List<PluginPromptNote> out = <PluginPromptNote>[];
    int budget = maxHookOutput;
    for (final InstalledPlugin plugin in effectiveFor(storyId: storyId, worldId: worldId)) {
      if (!plugin.manifest.has(PluginPermission.modifyPrompt)) continue;
      final Stopwatch watch = Stopwatch()..start();
      try {
        for (int i = 0; i < plugin.manifest.hooks.length; i += 1) {
          final PluginHookRule rule = plugin.manifest.hooks[i];
          if (rule.event != 'beforeCompile') continue;
          if (watch.elapsedMilliseconds > hookTimeoutMs) {
            throw AppException(FailureKind.badRequest, '钩子执行超过 ${hookTimeoutMs}ms 限制');
          }
          if (!rule.matches(haystack)) continue;
          final String addition = rule.appendPrompt.trim();
          if (addition.isEmpty) continue;
          final int room = budget - (out.isEmpty ? 0 : 20);
          if (room <= 0) break;
          final String clipped = addition.length <= room ? addition : addition.substring(0, room);
          budget -= clipped.length;
          out.add(PluginPromptNote(
            text: clipped,
            pluginId: plugin.id,
            pluginName: plugin.name,
            source: 'beforeCompile',
            candidateId: '${plugin.id}:hook:$i',
            originalSource: rule.event,
          ));
        }
        for (int i = 0; i < plugin.manifest.lore.length; i += 1) {
          final PluginLore entry = plugin.manifest.lore[i];
          if (budget <= 0) break;
          if (!entry.matches(haystack)) continue;
          final String content = entry.content.trim();
          if (content.isEmpty) continue;
          final String clipped = content.length <= budget ? content : content.substring(0, budget);
          budget -= clipped.length;
          out.add(PluginPromptNote(
            text: clipped,
            pluginId: plugin.id,
            pluginName: plugin.name,
            source: 'lore',
            candidateId: '${plugin.id}:lore:$i',
            originalSource: 'pluginLore',
          ));
        }
      } on Object catch (e) {
        final String message = e is AppException ? e.message : '$e';
        log(plugin.id, 'error', 'beforeCompile 失败（已隔离）：$message');
        runtime.plugins.setError(plugin.id, message);
      } finally {
        watch.stop();
      }
    }
    return out;
  }

  /// Runs the declared `beforeCompile` hooks and returns the text that should be
  /// appended to the compiled system prompt.
  String beforeCompile({
    required String text,
    String? storyId,
    String? worldId,
  }) {
    if (text.isEmpty) return '';
    // Hooks only see a bounded window; a 5 MB transcript must not be piped
    // through third-party regexes.
    final String haystack = text.length > 20000 ? text.substring(0, 20000) : text;
    final StringBuffer out = StringBuffer();
    int budget = maxHookOutput;
    for (final InstalledPlugin plugin in effectiveFor(storyId: storyId, worldId: worldId)) {
      if (!plugin.manifest.has(PluginPermission.modifyPrompt)) continue;
      final Stopwatch watch = Stopwatch()..start();
      try {
        for (final PluginHookRule rule in plugin.manifest.hooks) {
          if (rule.event != 'beforeCompile') continue;
          if (watch.elapsedMilliseconds > hookTimeoutMs) {
            throw AppException(FailureKind.badRequest, '钩子执行超过 ${hookTimeoutMs}ms 限制');
          }
          if (!rule.matches(haystack)) continue;
          final String addition = rule.appendPrompt.trim();
          if (addition.isEmpty) continue;
          final int room = budget - out.length;
          if (room <= 0) break;
          final String clipped = addition.length <= room ? addition : addition.substring(0, room);
          out.writeln(clipped);
          budget -= clipped.length;
        }
        // Keyword-triggered lore uses the same bounded slice.
        for (final PluginLore entry in plugin.manifest.lore) {
          if (out.length >= budget) break;
          if (!entry.matches(haystack)) continue;
          final int room = budget - out.length;
          if (room <= 0) break;
          final String text = entry.content.length <= room
              ? entry.content
              : entry.content.substring(0, room);
          out.writeln(text);
        }
      } on Object catch (e) {
        final String message = e is AppException ? e.message : '$e';
        log(plugin.id, 'error', 'beforeCompile 失败（已隔离）：$message');
        runtime.plugins.setError(plugin.id, message);
      } finally {
        watch.stop();
      }
    }
    return out.toString().trim();
  }

  /// `afterReply` hooks write their own state and a log line. They can never
  /// modify the committed prose.
  void afterReply({
    required String text,
    String? storyId,
    String? worldId,
  }) {
    for (final InstalledPlugin plugin in effectiveFor(storyId: storyId, worldId: worldId)) {
      try {
        for (final PluginHookRule rule in plugin.manifest.hooks) {
          if (rule.event != 'afterReply') continue;
          if (!rule.matches(text)) continue;
          if (rule.setVariable.isNotEmpty) {
            if (!plugin.manifest.has(PluginPermission.pluginStorage)) {
              log(plugin.id, 'warn', '没有 pluginStorage 权限，跳过变量写入');
              continue;
            }
            runtime.plugins.setKv(
              plugin.id,
              rule.setVariable,
              rule.variableValue,
              runtime.clock.nowUtc(),
            );
          }
          if (rule.logMessage.isNotEmpty) {
            log(plugin.id, 'info', rule.logMessage);
          }
        }
      } on Object catch (e) {
        log(plugin.id, 'error', 'afterReply 失败（已隔离）：$e');
        runtime.plugins.setError(plugin.id, '$e');
      }
    }
  }

  /// Regex contributions in the same shape as the app's own rules. They are
  /// applied by the existing pipeline, in plugin install order after user rules.
  List<RegexRule> regexRulesFor({String? storyId, String? worldId}) {
    final List<RegexRule> out = <RegexRule>[];
    for (final InstalledPlugin plugin in effectiveFor(storyId: storyId, worldId: worldId)) {
      if (!plugin.manifest.has(PluginPermission.modifyDisplay)) continue;
      for (int i = 0; i < plugin.manifest.regexRules.length; i += 1) {
        final PluginRegexRule rule = plugin.manifest.regexRules[i];
        out.add(RegexRule(
          id: 'plugin.${plugin.id}.$i',
          name: '${plugin.name}: ${rule.name}',
          pattern: rule.pattern,
          replacement: rule.replacement,
          stage: RegexStage.values.firstWhere(
            (RegexStage s) => s.name == rule.stage,
            orElse: () => RegexStage.output,
          ),
          caseSensitive: rule.caseSensitive,
          order: 1000 + i,
        ));
      }
    }
    return out;
  }

  /// Accent colour a globally-scoped, enabled plugin asks the app to use.
  /// Returns null when no plugin declares one; the app then keeps its own seed.
  int? themeSeedColor() {
    for (final InstalledPlugin plugin in effectiveFor()) {
      final String raw = plugin.manifest.themeSeed;
      if (raw.length == 7 && raw.startsWith('#')) {
        final int? value = int.tryParse(raw.substring(1), radix: 16);
        if (value != null) return 0xFF000000 | value;
      }
    }
    return null;
  }

  /// Reads a declared ComfyUI workflow from inside the plugin directory.
  /// Path traversal is rejected even though install already validated names.
  String? readComfyWorkflow(InstalledPlugin plugin) {
    final String relative = plugin.manifest.comfyWorkflowPath.trim();
    if (relative.isEmpty) return null;
    final String base = pluginDir(plugin.id);
    final String normalized = p.normalize(p.join(base, relative));
    if (!p.isWithin(base, normalized)) {
      log(plugin.id, 'error', '工作流路径越界：$relative');
      return null;
    }
    final File file = File(normalized);
    if (!file.existsSync()) return null;
    final String raw = file.readAsStringSync();
    if (raw.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
    } on FormatException {
      return null;
    }
    if (raw.length > 2 * 1024 * 1024) return null;
    return raw;
  }

  /// Display-only transformation declared by plugins (regex contribution with
  /// `stage: "display"`). Never written back to a message row.
  String displayText(String text, {String? storyId, String? worldId}) {
    if (text.isEmpty) return text;
    final String bounded = text.length > 20000 ? text.substring(0, 20000) : text;
    final List<RegexRule> rules = regexRulesFor(storyId: storyId, worldId: worldId)
        .where((RegexRule r) => r.stage == RegexStage.display)
        .toList(growable: false);
    if (rules.isEmpty) return bounded;
    try {
      final String out =
          runtime.regexPipeline.apply(rules, bounded, RegexStage.display, storyId: storyId).text;
      return out.length > 40000 ? out.substring(0, 40000) : out;
    } on Object {
      // A pathological pattern must not take the reader down.
      return bounded;
    }
  }

  String pluginState(String pluginId, String key, {String fallback = ''}) =>
      runtime.plugins.kv(pluginId, key) ?? fallback;

  void log(String pluginId, String level, String message) {
    runtime.plugins.log(pluginId, level, message, runtime.clock.nowUtc());
  }
}

/// One attributed prompt contribution from a plugin.
class PluginPromptNote {
  const PluginPromptNote({
    required this.text,
    required this.pluginId,
    required this.pluginName,
    required this.source,
    this.candidateId,
    this.originalSource,
  });

  final String text;
  final String pluginId;
  final String pluginName;
  final String source;
  final String? candidateId;
  final String? originalSource;
}

int _compareVersions(String a, String b) {
  final List<int> av = _parts(a);
  final List<int> bv = _parts(b);
  for (int i = 0; i < 3; i += 1) {
    final int left = i < av.length ? av[i] : 0;
    final int right = i < bv.length ? bv[i] : 0;
    if (left != right) return left.compareTo(right);
  }
  return 0;
}

List<int> _parts(String version) => version
    .split(RegExp(r'[.+-]'))
    .map((String s) => int.tryParse(s) ?? 0)
    .toList(growable: false);
