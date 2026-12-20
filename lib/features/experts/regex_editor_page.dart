// Regex editor: the three stages where text can be rewritten before it is seen.
//
// Rules are ordered, silently applied, and can break a whole turn when a
// pattern is invalid - `RegexPipeline.apply` swallows those failures into a
// `failures` map nobody reads. So this page validates every pattern before it
// is saved, and keeps enable/disable and ordering one tap away.
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../core/text/regex_pipeline.dart';
import '../../l10n/strings.dart';

/// Opens the regex rule editor for [storyId].
Future<void> openRegexEditor(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => RegexEditorPage(storyId: storyId),
  ));
}

class RegexEditorPage extends ConsumerStatefulWidget {
  const RegexEditorPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<RegexEditorPage> createState() => _RegexEditorPageState();
}

class _RegexEditorPageState extends ConsumerState<RegexEditorPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  Story? _story;
  List<RegexRule> _rules = const <RegexRule>[];
  RegexStage _stage = RegexStage.input;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: RegexStage.values.length, vsync: this);
    _tabs.addListener(_onTabChanged);
    _load(notify: false);
  }

  @override
  void dispose() {
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    super.dispose();
  }

  void _onTabChanged() {
    if (_tabs.indexIsChanging) return;
    setState(() => _stage = RegexStage.values[_tabs.index]);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final List<RegexRule> rules =
        runtime.regexes.forStory(story?.id ?? widget.storyId);
    if (!mounted) return;
    if (notify) {
      setState(() {
        _story = story;
        _rules = rules;
      });
    } else {
      _story = story;
      _rules = rules;
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(milliseconds: 2200),
    ));
  }

  String _errorText(Object error) =>
      error is AppException ? redact(error.message) : redact('$error');

  String _stageLabel(AppStrings s, RegexStage stage) => switch (stage) {
        RegexStage.input => s['experts.regex.stage.input'],
        RegexStage.output => s['experts.regex.stage.output'],
        RegexStage.display => s['experts.regex.stage.display'],
      };

  List<RegexRule> _forStage(RegexStage stage) => _rules
      .where((RegexRule r) => r.stage == stage)
      .toList(growable: false);

  // ------------------------------------------------------------------ actions

  Future<void> _edit({RegexRule? existing}) async {
    final AppStrings s = ref.read(stringsProvider);
    final RegexPipeline pipeline = ref.read(runtimeProvider).regexPipeline;
    final TextEditingController name = TextEditingController(text: existing?.name ?? '');
    final TextEditingController pattern =
        TextEditingController(text: existing?.pattern ?? '');
    final TextEditingController replacement =
        TextEditingController(text: existing?.replacement ?? '');
    RegexStage stage = existing?.stage ?? _stage;
    bool enabled = existing?.enabled ?? true;
    bool caseSensitive = existing?.caseSensitive ?? false;
    String? patternError;

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(existing == null ? s['experts.regex.add'] : s['experts.regex.edit']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: name,
                  decoration: InputDecoration(labelText: s['experts.regex.name']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: pattern,
                  style: const TextStyle(fontFamily: 'monospace'),
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: s['experts.regex.pattern'],
                    errorText: patternError,
                    errorMaxLines: 3,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: replacement,
                  style: const TextStyle(fontFamily: 'monospace'),
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(labelText: s['experts.regex.replacement']),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<RegexStage>(
                  initialValue: stage,
                  decoration: InputDecoration(labelText: s['experts.regex.stage']),
                  items: <DropdownMenuItem<RegexStage>>[
                    for (final RegexStage value in RegexStage.values)
                      DropdownMenuItem<RegexStage>(
                        value: value,
                        child: Text(_stageLabel(s, value)),
                      ),
                  ],
                  onChanged: (RegexStage? value) => setLocal(() => stage = value ?? stage),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['experts.regex.enabled']),
                  value: enabled,
                  onChanged: (bool value) => setLocal(() => enabled = value),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['experts.regex.caseSensitive']),
                  value: caseSensitive,
                  onChanged: (bool value) => setLocal(() => caseSensitive = value),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(s['common.cancel']),
            ),
            FilledButton(
              onPressed: () {
                final String? error = pipeline.validatePattern(pattern.text);
                if (error != null) {
                  setLocal(() => patternError = error);
                  return;
                }
                Navigator.of(context).pop(true);
              },
              child: Text(s['common.save']),
            ),
          ],
        ),
      ),
    );
    if (saved != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      runtime.regexes.upsert(
        RegexRule(
          id: existing?.id ?? runtime.newId(),
          name: name.text.trim().isEmpty
              ? (pattern.text.trim().isEmpty ? s['experts.regex.unnamed'] : pattern.text.trim())
              : name.text.trim(),
          pattern: pattern.text.trim(),
          replacement: replacement.text,
          stage: stage,
          enabled: enabled,
          order: existing?.order ?? _nextOrder(stage),
          caseSensitive: caseSensitive,
          storyId: existing?.storyId ?? widget.storyId,
        ),
        at: runtime.clock.nowUtc(),
      );
      _load();
      _snack(existing == null ? s['experts.added'] : s['experts.saved']);
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    }
  }

  int _nextOrder(RegexStage stage) {
    int max = 0;
    for (final RegexRule rule in _forStage(stage)) {
      if (rule.order > max) max = rule.order;
    }
    return max + 10;
  }

  Future<void> _toggle(RegexRule rule) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.regexes.upsert(
      _rebuild(rule, enabled: !rule.enabled),
      at: runtime.clock.nowUtc(),
    );
    _load();
  }

  Future<void> _move(RegexRule rule, int delta) async {
    final List<RegexRule> group = _forStage(rule.stage);
    final int index = group.indexWhere((RegexRule r) => r.id == rule.id);
    final int target = index + delta;
    if (index < 0 || target < 0 || target >= group.length) return;
    final RegexRule other = group[target];
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime at = runtime.clock.nowUtc();
    final int a = rule.order;
    final int b = other.order;
    // Equal orders happen when rules were imported by hand; nudge them apart so
    // the swap is observable after the next sort.
    final int nextA = b == a ? b + delta : b;
    final int nextB = b == a ? a - delta : a;
    runtime.regexes.upsert(_rebuild(rule, order: nextA), at: at);
    runtime.regexes.upsert(_rebuild(other, order: nextB), at: at);
    _load();
  }

  RegexRule _rebuild(
    RegexRule rule, {
    bool? enabled,
    int? order,
  }) {
    return RegexRule(
      id: rule.id,
      name: rule.name,
      pattern: rule.pattern,
      replacement: rule.replacement,
      stage: rule.stage,
      enabled: enabled ?? rule.enabled,
      order: order ?? rule.order,
      caseSensitive: rule.caseSensitive,
      storyId: rule.storyId,
    );
  }

  Future<void> _delete(RegexRule rule) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['experts.regex.deleteConfirm']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    ref.read(runtimeProvider).regexes.delete(rule.id);
    _load();
    _snack(s['experts.deleted']);
  }

  // --------------------------------------------------------------- import/export

  Future<void> _importCommunity() async {
    final AppStrings s = ref.read(stringsProvider);
    final FilePickerResult? picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: <String>['json'],
      withData: true,
    );
    if (picked == null || picked.files.isEmpty) return;
    final PlatformFile file = picked.files.first;
    String? raw;
    if (file.bytes != null) {
      raw = utf8.decode(file.bytes!, allowMalformed: true);
    } else if (file.path != null) {
      raw = await File(file.path!).readAsString();
    }
    if (!mounted) return;
    if (raw == null) {
      _snack(s['experts.regex.importUnreadable']);
      return;
    }

    final List<Object?> entries;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is List<Object?>) {
        entries = decoded;
      } else if (decoded is Map<String, Object?> && decoded['regexes'] is List<Object?>) {
        entries = decoded['regexes']! as List<Object?>;
      } else {
        _snack(s['experts.regex.importShape']);
        return;
      }
    } on FormatException catch (error) {
      _snack(s.t('experts.error', <String, Object?>{'error': redact(error.message)}));
      return;
    }

    final RegexPipeline pipeline = ref.read(runtimeProvider).regexPipeline;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<String> skipped = <String>[];
    int order = _nextOrder(RegexStage.output);
    int added = 0;
    for (int i = 0; i < entries.length; i += 1) {
      final Object? entry = entries[i];
      final String where = '#${i + 1}';
      if (entry is! Map<String, Object?>) {
        skipped.add('$where: ${s['experts.regex.skipNotObject']}');
        continue;
      }
      final Object? patternValue = entry['pattern'];
      if (patternValue is! String || patternValue.trim().isEmpty) {
        skipped.add('$where: ${s['experts.regex.skipNoPattern']}');
        continue;
      }
      final String? patternError = pipeline.validatePattern(patternValue);
      if (patternError != null) {
        skipped.add('$where: $patternError');
        continue;
      }
      final Object? nameValue = entry['name'];
      final Object? replacementValue = entry['replacement'];
      final Object? stageValue = entry['stage'];
      final String name = nameValue is String && nameValue.trim().isNotEmpty
          ? nameValue.trim()
          : '$where ${patternValue.trim()}';
      final String replacement = replacementValue is String ? replacementValue : '';
      runtime.regexes.upsert(
        RegexRule(
          id: runtime.newId(),
          name: name.length > 80 ? name.substring(0, 80) : name,
          pattern: patternValue,
          replacement: replacement,
          stage: _parseStage(stageValue),
          order: order,
          storyId: widget.storyId,
        ),
        at: runtime.clock.nowUtc(),
      );
      order += 10;
      added += 1;
    }
    if (!mounted) return;
    _load();
    _snack(s.t('experts.regex.imported', <String, Object?>{'n': added}));
    if (skipped.isNotEmpty) await _showSkipped(skipped);
  }

  RegexStage _parseStage(Object? value) {
    if (value is String) {
      switch (value.trim().toLowerCase()) {
        case 'input':
          return RegexStage.input;
        case 'display':
          return RegexStage.display;
        case 'output':
          return RegexStage.output;
      }
    }
    return RegexStage.output;
  }

  Future<void> _showSkipped(List<String> skipped) async {
    final AppStrings s = ref.read(stringsProvider);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext context) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.5,
        maxChildSize: 0.9,
        builder: (BuildContext context, ScrollController controller) => Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                s.t('experts.regex.skippedTitle', <String, Object?>{'n': skipped.length}),
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            Expanded(
              child: ListView.builder(
                controller: controller,
                itemCount: skipped.length,
                itemBuilder: (BuildContext context, int index) => ListTile(
                  dense: true,
                  leading: const Icon(Icons.block, size: 18),
                  title: Text(
                    skipped[index],
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Future<void> _exportRules() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<Map<String, Object?>> payload = <Map<String, Object?>>[
      for (final RegexRule rule in _rules)
        <String, Object?>{
          'name': rule.name,
          'pattern': rule.pattern,
          'replacement': rule.replacement,
          'stage': rule.stage.name,
          'enabled': rule.enabled,
          'caseSensitive': rule.caseSensitive,
          'order': rule.order,
        },
    ];
    try {
      final Directory dir = await getApplicationDocumentsDirectory();
      final File file = File('${dir.path}/aster_rp_regex_${widget.storyId}.json');
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(<String, Object?>{
          'app': 'aster_rp',
          'exportedAt': DateTime.now().toUtc().toIso8601String(),
          'regexes': payload,
        }),
      );
      if (!mounted) return;
      await Share.shareXFiles(<XFile>[XFile(file.path)], subject: s['experts.regex.exportSubject']);
      if (!mounted) return;
      _snack(s.t('experts.regex.exported', <String, Object?>{'n': payload.length}));
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    }
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s['experts.regex.title']),
            if (_story != null)
              Text(
                _story!.title,
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: s['experts.regex.import'],
            icon: const Icon(Icons.file_download_outlined),
            onPressed: _importCommunity,
          ),
          IconButton(
            tooltip: s['experts.regex.export'],
            icon: const Icon(Icons.ios_share),
            onPressed: _rules.isEmpty ? null : _exportRules,
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: <Widget>[
            for (final RegexStage stage in RegexStage.values)
              Tab(text: _stageLabel(s, stage)),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _edit(),
        icon: const Icon(Icons.add),
        label: Text(s['experts.regex.add']),
      ),
      body: TabBarView(
        controller: _tabs,
        children: <Widget>[
          for (final RegexStage stage in RegexStage.values) _buildStage(s, theme, scheme, stage),
        ],
      ),
    );
  }

  Widget _buildStage(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    RegexStage stage,
  ) {
    final List<RegexRule> rules = _forStage(stage);
    return ListView(
      padding: const EdgeInsets.only(bottom: 96),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Text(
            s['experts.regex.hint.${stage.name}'],
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        if (rules.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
            child: Text(s['experts.regex.empty'], style: theme.textTheme.bodyMedium),
          ),
        for (final RegexRule rule in rules)
          _buildCard(s, theme, scheme, rule, rules),
      ],
    );
  }

  Widget _buildCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    RegexRule rule,
    List<RegexRule> siblings,
  ) {
    final bool isFirst = siblings.isNotEmpty && siblings.first.id == rule.id;
    final bool isLast = siblings.isNotEmpty && siblings.last.id == rule.id;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    rule.name.isEmpty ? rule.pattern : rule.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: rule.enabled ? scheme.onSurface : scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                _RegexBadge(
                  label: s.t('experts.regex.order', <String, Object?>{'n': rule.order}),
                  color: scheme.outline,
                ),
                if (rule.storyId == null)
                  _RegexBadge(label: s['experts.regex.global'], color: scheme.tertiary),
                Switch(
                  value: rule.enabled,
                  onChanged: (bool _) => _toggle(rule),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: SelectableText(
                rule.pattern,
                maxLines: 2,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  color: scheme.primary,
                ),
              ),
            ),
            if (rule.replacement.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8, top: 2),
                child: Text(
                  '→ ${rule.replacement}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontFamily: 'monospace',
                    color: scheme.tertiary,
                  ),
                ),
              ),
            Row(
              children: <Widget>[
                IconButton(
                  tooltip: s['experts.regex.moveUp'],
                  icon: const Icon(Icons.arrow_upward, size: 18),
                  onPressed: isFirst ? null : () => _move(rule, -1),
                ),
                IconButton(
                  tooltip: s['experts.regex.moveDown'],
                  icon: const Icon(Icons.arrow_downward, size: 18),
                  onPressed: isLast ? null : () => _move(rule, 1),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => _edit(existing: rule),
                  child: Text(s['experts.regex.edit']),
                ),
                TextButton(
                  onPressed: () => _delete(rule),
                  child: Text(s['common.delete']),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _RegexBadge extends StatelessWidget {
  const _RegexBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(right: 6),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
