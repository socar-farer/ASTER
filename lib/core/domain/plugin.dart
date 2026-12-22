import 'common.dart';

/// API surface a plugin was written against. Bumped only when the declarative
/// manifest or hook contract changes in a breaking way.
const int kPluginApiVersion = 1;

/// Minimum app version that can run this build of Aster.
const String kPluginAppVersion = '0.7.2';

/// What a plugin may do. Deny-by-default; a manifest must list every capability
/// it uses and the installer shows the list before enabling anything.
enum PluginPermission {
  /// Read the current story's title, synopsis and cast names.
  readStory,

  /// Read the story's transcript window when a hook asks for it.
  readTranscript,

  /// Read shared character memories.
  readSharedMemory,

  /// Inject prompt blocks before/during compilation.
  modifyPrompt,

  /// Add display-time notes (never rewrites stored prose).
  modifyDisplay,

  /// Read/write its own key-value store.
  pluginStorage,

  /// Call a model endpoint through the host's authorized adapters.
  network,

  /// Read files the user explicitly picked.
  pickFiles,
}

PluginPermission? pluginPermissionFrom(String? raw) {
  for (final PluginPermission p in PluginPermission.values) {
    if (p.name == raw) return p;
  }
  return null;
}

/// Where an installed plugin is active.
enum PluginScope { global, world, story }

PluginScope pluginScopeFrom(String? raw) => PluginScope.values.firstWhere(
      (PluginScope s) => s.name == raw,
      orElse: () => PluginScope.global,
    );

/// A declarative prompt fragment contributed by a plugin.
class PluginPromptBlock {
  const PluginPromptBlock({
    required this.id,
    required this.text,
    this.title = '',
    this.position = 'beforeNote',
    this.maxChars = 2000,
  });

  final String id;
  final String title;
  final String text;
  final String position;
  final int maxChars;
}

/// A declarative regex rule. Kept in the same shape as the app's own
/// `RegexRule` so the existing pipeline applies it, in a deterministic order.
class PluginRegexRule {
  const PluginRegexRule({
    required this.name,
    required this.pattern,
    this.replacement = '',
    this.stage = 'output',
    this.caseSensitive = false,
    this.maxPatternLength = 500,
  });

  final String name;
  final String pattern;
  final String replacement;
  final String stage;
  final bool caseSensitive;
  final int maxPatternLength;
}

/// One lore entry contributed by a plugin. Injected only when a keyword hits or
/// the entry is constant, exactly like world lore, but into the plugin slice of
/// the system prompt.
class PluginLore {
  const PluginLore({
    required this.content,
    this.title = '',
    this.keys = const <String>[],
    this.constant = false,
  });

  final String title;
  final String content;
  final List<String> keys;
  final bool constant;

  bool matches(String text) {
    if (constant) return true;
    final String haystack = text.toLowerCase();
    return keys.any((String key) => key.trim().isNotEmpty && haystack.contains(key.toLowerCase()));
  }
}

/// One restricted hook rule. No Dart, no native calls: predicates and small
/// text appends only, so a plugin can never take the app down with a loop.
class PluginHookRule {
  const PluginHookRule({
    required this.event,
    this.ifContains = '',
    this.appendPrompt = '',
    this.setVariable = '',
    this.variableValue = '',
    this.logMessage = '',
    this.maxChars = 2000,
  });

  final String event;
  final String ifContains;
  final String appendPrompt;
  final String setVariable;
  final String variableValue;
  final String logMessage;
  final int maxChars;

  bool matches(String text) =>
      ifContains.trim().isEmpty ||
      text.toLowerCase().contains(ifContains.trim().toLowerCase());
}

/// The parsed `.asterplugin` manifest.
class PluginManifest {
  const PluginManifest({
    required this.id,
    required this.name,
    required this.version,
    this.apiVersion = kPluginApiVersion,
    this.minAppVersion = kPluginAppVersion,
    this.author = '',
    this.description = '',
    this.permissions = const <PluginPermission>[],
    this.networkDomains = const <String>[],
    this.promptBlocks = const <PluginPromptBlock>[],
    this.regexRules = const <PluginRegexRule>[],
    this.hooks = const <PluginHookRule>[],
    this.lore = const <PluginLore>[],
    this.supportedHooks = const <String>[],
    this.themeName = '',
    this.themeSeed = '',
    this.comfyWorkflowPath = '',
    this.extra = const <String, Object?>{},
  });

  final String id;
  final String name;
  final String version;
  final int apiVersion;
  final String minAppVersion;
  final String author;
  final String description;
  final List<PluginPermission> permissions;
  final List<String> networkDomains;
  final List<PluginPromptBlock> promptBlocks;
  final List<PluginRegexRule> regexRules;
  final List<PluginHookRule> hooks;

  /// Declarative world-info entries; keyword-triggered or constant.
  final List<PluginLore> lore;

  /// Hook events the manifest claims. Anything the host does not implement is
  /// shown as "not supported" instead of a dead switch.
  final List<String> supportedHooks;

  final String themeName;

  /// Optional `#RRGGBB` accent colour a plugin asks the host to use.
  final String themeSeed;

  final String comfyWorkflowPath;
  final Json extra;

  bool has(PluginPermission p) => permissions.contains(p);

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'version': version,
        'apiVersion': apiVersion,
        'minAppVersion': minAppVersion,
        'author': author,
        'description': description,
        'permissions': permissions.map((PluginPermission p) => p.name).toList(growable: false),
        'networkDomains': networkDomains,
        'promptBlocks': <Object?>[
          for (final PluginPromptBlock b in promptBlocks)
            <String, Object?>{
              'id': b.id,
              'title': b.title,
              'text': b.text,
              'position': b.position,
              'maxChars': b.maxChars,
            },
        ],
        'regex': <Object?>[
          for (final PluginRegexRule r in regexRules)
            <String, Object?>{
              'name': r.name,
              'pattern': r.pattern,
              'replacement': r.replacement,
              'stage': r.stage,
              'caseSensitive': r.caseSensitive,
            },
        ],
        'hooks': <Object?>[
          for (final PluginHookRule h in hooks)
            <String, Object?>{
              'event': h.event,
              'ifContains': h.ifContains,
              'appendPrompt': h.appendPrompt,
              'setVariable': h.setVariable,
              'variableValue': h.variableValue,
              'logMessage': h.logMessage,
            },
        ],
        'lore': <Object?>[
          for (final PluginLore l in lore)
            <String, Object?>{
              'title': l.title,
              'content': l.content,
              'keys': l.keys,
              'constant': l.constant,
            },
        ],
        'supportedHooks': supportedHooks,
        'theme': themeName,
        'themeSeed': themeSeed,
        'comfyWorkflow': comfyWorkflowPath,
        'extra': extra,
      };

  static PluginManifest? fromJson(Object? raw, {List<String>? warnings}) {
    if (raw is! Map) {
      warnings?.add('manifest 顶层必须是 JSON 对象');
      return null;
    }
    final Map<String, Object?> j = raw.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    final String id = _str(j['id']);
    final String name = _str(j['name']);
    final String version = _str(j['version']);
    if (!RegExp(r'^[a-z0-9][a-z0-9._-]{2,63}$').hasMatch(id)) {
      warnings?.add('插件 id 必须是 3–64 位小写字母/数字/点/下划线/连字符');
    }
    if (name.isEmpty) warnings?.add('插件缺少名称');
    if (!RegExp(r'^\d+\.\d+\.\d+').hasMatch(version)) {
      warnings?.add('插件版本必须形如 1.0.0');
    }
    if (id.isEmpty || name.isEmpty || version.isEmpty) return null;

    final List<PluginPermission> permissions = <PluginPermission>[];
    final Object? rawPerms = j['permissions'];
    if (rawPerms is List) {
      for (final Object? p in rawPerms) {
        final PluginPermission? parsed = pluginPermissionFrom(p?.toString());
        if (parsed == null) {
          warnings?.add('未知权限：$p');
        } else if (!permissions.contains(parsed)) {
          permissions.add(parsed);
        }
      }
    }

    final List<String> domains = <String>[];
    final Object? rawDomains = j['networkDomains'];
    if (rawDomains is List) {
      for (final Object? d in rawDomains) {
        final String domain = d?.toString().trim().toLowerCase() ?? '';
        if (domain.isNotEmpty) domains.add(domain);
      }
    }

    final List<PluginPromptBlock> blocks = <PluginPromptBlock>[];
    final Object? rawBlocks = j['promptBlocks'];
    if (rawBlocks is List) {
      for (final Object? item in rawBlocks) {
        if (item is! Map) continue;
        final String text = _str(item['text']);
        if (text.isEmpty) continue;
        blocks.add(PluginPromptBlock(
          id: _str(item['id']).isEmpty ? 'block.${blocks.length}' : _str(item['id']),
          title: _str(item['title']),
          text: text.length > 4000 ? text.substring(0, 4000) : text,
          position: _str(item['position']).isEmpty ? 'beforeNote' : _str(item['position']),
          maxChars: _int(item['maxChars'], 2000).clamp(50, 4000),
        ));
      }
    }

    final List<PluginRegexRule> regexes = <PluginRegexRule>[];
    final Object? rawRegex = j['regex'];
    if (rawRegex is List) {
      for (final Object? item in rawRegex) {
        if (item is! Map) continue;
        final String pattern = _str(item['pattern']);
        if (pattern.isEmpty || pattern.length > 500) {
          if (pattern.isNotEmpty) warnings?.add('正则过长，已忽略：${_str(item['name'])}');
          continue;
        }
        try {
          RegExp(pattern);
        } on FormatException {
          warnings?.add('非法正则，已忽略：$pattern');
          continue;
        }
        regexes.add(PluginRegexRule(
          name: _str(item['name']).isEmpty ? 'rule.${regexes.length}' : _str(item['name']),
          pattern: pattern,
          replacement: _str(item['replacement']),
          stage: _str(item['stage']).isEmpty ? 'output' : _str(item['stage']),
          caseSensitive: item['caseSensitive'] == true,
        ));
      }
    }

    final List<PluginHookRule> hooks = <PluginHookRule>[];
    final Object? rawHooks = j['hooks'];
    if (rawHooks is List) {
      for (final Object? item in rawHooks) {
        if (item is! Map) continue;
        final String event = _str(item['event']);
        if (event.isEmpty) continue;
        hooks.add(PluginHookRule(
          event: event,
          ifContains: _str(item['ifContains']),
          appendPrompt: _clip(_str(item['appendPrompt']), 2000),
          setVariable: _str(item['setVariable']),
          variableValue: _clip(_str(item['variableValue']), 1000),
          logMessage: _clip(_str(item['logMessage']), 500),
          maxChars: _int(item['maxChars'], 2000).clamp(50, 4000),
        ));
        if (hooks.length >= 40) break;
      }
    }

    final List<PluginLore> lore = <PluginLore>[];
    final Object? rawLore = j['lore'];
    if (rawLore is List) {
      for (final Object? item in rawLore) {
        if (item is! Map) continue;
        final String content = _clip(_str(item['content']), 4000);
        if (content.isEmpty) continue;
        lore.add(PluginLore(
          title: _str(item['title']),
          content: content,
          keys: (item['keys'] is List)
              ? (item['keys']! as List).map((Object? e) => e.toString()).toList(growable: false)
              : const <String>[],
          constant: item['constant'] == true,
        ));
        if (lore.length >= 100) break;
      }
    }

    final String themeSeed = _str(j['themeSeed']);

    final List<String> supported = <String>[];
    final Object? rawSupported = j['supportedHooks'];
    if (rawSupported is List) {
      supported.addAll(rawSupported.map((Object? e) => e.toString()));
    }

    return PluginManifest(
      id: id,
      name: name,
      version: version,
      apiVersion: _int(j['apiVersion'], kPluginApiVersion),
      minAppVersion: _str(j['minAppVersion']).isEmpty ? kPluginAppVersion : _str(j['minAppVersion']),
      author: _str(j['author']),
      description: _str(j['description']),
      permissions: permissions,
      networkDomains: domains,
      promptBlocks: blocks,
      regexRules: regexes,
      hooks: hooks,
      lore: lore,
      supportedHooks: supported,
      themeName: _str(j['theme']),
      themeSeed: RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(themeSeed) ? themeSeed : '',
      comfyWorkflowPath: _str(j['comfyWorkflow']),
      extra: j['extra'] is Map
          ? (j['extra']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v))
          : const <String, Object?>{},
    );
  }
}

/// Registry row plus its manifest.
class InstalledPlugin {
  const InstalledPlugin({
    required this.id,
    required this.name,
    required this.version,
    required this.manifest,
    required this.enabled,
    required this.scope,
    required this.installedAt,
    required this.updatedAt,
    this.scopeId,
    this.packagePath = '',
    this.fileCount = 0,
    this.byteSize = 0,
    this.lastError,
  });

  final String id;
  final String name;
  final String version;
  final PluginManifest manifest;
  final bool enabled;
  final PluginScope scope;
  final String? scopeId;
  final DateTime installedAt;
  final DateTime updatedAt;
  final String packagePath;
  final int fileCount;
  final int byteSize;
  final String? lastError;

  bool appliesTo({String? storyId, String? worldId}) => switch (scope) {
        PluginScope.global => true,
        PluginScope.story => scopeId != null && scopeId == storyId,
        PluginScope.world => scopeId != null && scopeId == worldId,
      };
}

/// One entry in a package, used by the installer preview.
class PluginPackageFile {
  const PluginPackageFile({required this.path, required this.bytes});

  final String path;
  final List<int> bytes;
}

/// Validated package ready to be written to disk.
class PluginPackage {
  const PluginPackage({required this.manifest, required this.files, required this.warnings});

  final PluginManifest manifest;
  final List<PluginPackageFile> files;
  final List<String> warnings;

  int get byteSize => files.fold(0, (int a, PluginPackageFile f) => a + f.bytes.length);
}

String _str(Object? v) => v is String ? v.trim() : '';
int _int(Object? v, int fallback) => v is int ? v : (v is num ? v.toInt() : fallback);
String _clip(String v, int max) => v.length <= max ? v : v.substring(0, max);
