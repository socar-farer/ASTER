// Regex editor: stage tabs, Tavern regex JSON import preview, isolated test-run,
// and rule authoring.
//
// Rules are ordered, silently applied, and can break a whole turn when a
// pattern is invalid - `RegexPipeline.apply` swallows those failures into a
// `failures` map nobody reads. So this page checks syntax before saving,
// surfaces static catastrophic-backtracking warnings, and runs manual test
// samples inside killable isolates (`applyIsolated`).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/domain/message.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../core/tavern/regex_import.dart';
import '../../core/text/regex_pipeline.dart';
import '../../l10n/strings.dart';

/// Opens the regex rule editor for [storyId].
Future<void> openRegexEditor(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => RegexEditorPage(storyId: storyId),
  ));
}

ThemeData _withMinTouch(ThemeData base) {
  const WidgetStatePropertyAll<Size> min44 = WidgetStatePropertyAll<Size>(Size(44, 44));
  return base.copyWith(
    textButtonTheme: TextButtonThemeData(
      style: (base.textButtonTheme.style ?? const ButtonStyle()).copyWith(minimumSize: min44),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: (base.filledButtonTheme.style ?? const ButtonStyle()).copyWith(minimumSize: min44),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: (base.outlinedButtonTheme.style ?? const ButtonStyle()).copyWith(minimumSize: min44),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: (base.elevatedButtonTheme.style ?? const ButtonStyle()).copyWith(minimumSize: min44),
    ),
  );
}

String targetLabelText(AppStrings s, String target) => switch (target) {
      'prompt' => s['experts.regex.target.prompt'],
      'display' => s['experts.regex.target.display'],
      'input' => s['experts.regex.target.input'],
      'worldInfo' => s['experts.regex.target.worldInfo'],
      _ => s['experts.regex.target.save_only'],
    };

String _stageLabel(AppStrings s, RegexStage stage) => switch (stage) {
      RegexStage.input => s['experts.regex.stage.input'],
      RegexStage.output => s['experts.regex.stage.output'],
      RegexStage.display => s['experts.regex.stage.display'],
      RegexStage.prompt => s['experts.regex.stage.prompt'],
      RegexStage.worldInfo => s['experts.regex.stage.worldInfo'],
    };

String _stageHint(AppStrings s, RegexStage stage) => switch (stage) {
      RegexStage.input => s['experts.regex.hint.input'],
      RegexStage.output => s['experts.regex.hint.output'],
      RegexStage.display => s['experts.regex.hint.display'],
      RegexStage.prompt => s['experts.regex.hint.prompt'],
      RegexStage.worldInfo => s['experts.regex.hint.worldInfo'],
    };

String _depthText(AppStrings s, int? minDepth, int? maxDepth) {
  if (minDepth != null && maxDepth != null) {
    return s.t('experts.regex.depthBoth', <String, Object?>{
      'min': minDepth,
      'max': maxDepth,
    });
  }
  if (minDepth != null) {
    return s.t('experts.regex.depthMinOnly', <String, Object?>{'min': minDepth});
  }
  if (maxDepth != null) {
    return s.t('experts.regex.depthMaxOnly', <String, Object?>{'max': maxDepth});
  }
  return '';
}

Color _warningColor(BuildContext context) {
  final Brightness brightness = Theme.of(context).brightness;
  return brightness == Brightness.dark ? Colors.amber : Colors.amber.shade900;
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
    if (!mounted) return;
    setState(() => _stage = RegexStage.values[_tabs.index]);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final List<RegexRule> rules = runtime.regexes.forStory(story?.id ?? widget.storyId);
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
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(milliseconds: 2200),
    ));
  }

  String _errorText(Object error) =>
      error is AppException ? redact(error.message) : redact('$error');

  bool _isPluginRule(RegexRule rule) {
    return rule.sourceJson['plugin'] == true ||
        rule.sourceJson['pluginId'] != null ||
        rule.sourceJson['source'] == 'plugin' ||
        rule.id.startsWith('plugin.');
  }

  List<RegexRule> _forStage(RegexStage stage) =>
      _rules.where((RegexRule r) => r.executionStage == stage).toList(growable: false);

  // ------------------------------------------------------------------ actions

  Future<void> _edit({RegexRule? existing}) async {
    final AppStrings s = ref.read(stringsProvider);
    final RegexPipeline pipeline = ref.read(runtimeProvider).regexPipeline;
    final TextEditingController name = TextEditingController(text: existing?.name ?? '');
    final TextEditingController pattern = TextEditingController(text: existing?.pattern ?? '');
    final TextEditingController replacement =
        TextEditingController(text: existing?.replacement ?? '');
    final TextEditingController minDepthCtrl = TextEditingController(
      text: existing?.minDepth?.toString() ?? '',
    );
    final TextEditingController maxDepthCtrl = TextEditingController(
      text: existing?.maxDepth?.toString() ?? '',
    );
    final ThemeData baseTheme = Theme.of(context);

    bool enabled = existing?.enabled ?? true;
    bool caseSensitive = existing?.caseSensitive ?? false;
    bool runOnEdit = existing?.runOnEdit ?? false;
    int substituteRegex = existing?.substituteRegex ?? 0;
    bool globalScope = existing != null && existing.storyId == null;

    String editTarget;
    if (existing != null && !existing.isExecutable) {
      editTarget = 'save_only';
    } else {
      editTarget = switch (existing?.executionStage) {
        RegexStage.input => 'input',
        RegexStage.output => 'output',
        RegexStage.display => 'display',
        RegexStage.worldInfo => 'worldInfo',
        RegexStage.prompt => 'prompt',
        null => _stage == RegexStage.output ? 'prompt' : _stage.name,
      };
      if (!const <String>{
        'prompt',
        'display',
        'input',
        'worldInfo',
        'output',
      }.contains(editTarget)) {
        editTarget = 'prompt';
      }
    }

    String? patternError;
    String? depthError;

    String? targetPlacement(String target) => switch (target) {
          'prompt' => 'prompt',
          'display' => 'display',
          'input' => 'userInput',
          'worldInfo' => 'worldInfo',
          'output' => '',
          _ => existing?.placement ?? 'saveOnly',
        };

    RegexStage targetStage(String target) => switch (target) {
          'prompt' => RegexStage.prompt,
          'display' => RegexStage.display,
          'input' => RegexStage.input,
          'worldInfo' => RegexStage.worldInfo,
          'output' => RegexStage.output,
          _ => existing?.stage ?? RegexStage.output,
        };

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => Theme(
        data: _withMinTouch(baseTheme),
        child: StatefulBuilder(
          builder: (BuildContext context, StateSetter setLocal) {
            final ParsedRegexPattern parsed = RegexPipeline.parsePattern(
              pattern.text,
              defaultCaseSensitive: caseSensitive,
            );
            final String? danger =
                pattern.text.trim().isEmpty ? null : RegexPipeline.dangerousShape(parsed.pattern);

            return AlertDialog(
              title: Text(existing == null ? s['experts.regex.add'] : s['experts.regex.edit']),
              content: SizedBox(
                width: 460,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      TextField(
                        key: const Key('regex-edit-name'),
                        controller: name,
                        decoration: InputDecoration(labelText: s['experts.regex.name']),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        key: const Key('regex-edit-pattern'),
                        controller: pattern,
                        onChanged: (_) => setLocal(() {}),
                        style: const TextStyle(fontFamily: 'monospace'),
                        minLines: 1,
                        maxLines: 3,
                        decoration: InputDecoration(
                          labelText: s['experts.regex.pattern'],
                          errorText: patternError,
                          errorMaxLines: 3,
                        ),
                      ),
                      if (danger != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            s.t('experts.regex.dangerWarning', <String, Object?>{'msg': danger}),
                            style: TextStyle(
                              color: _warningColor(context),
                              fontSize: 12,
                            ),
                          ),
                        ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: replacement,
                        style: const TextStyle(fontFamily: 'monospace'),
                        minLines: 1,
                        maxLines: 3,
                        decoration: InputDecoration(
                          labelText: s['experts.regex.replacement'],
                        ),
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<String>(
                        key: const Key('regex-edit-target'),
                        initialValue: editTarget,
                        isExpanded: true,
                        decoration: InputDecoration(labelText: s['experts.regex.stage']),
                        items: <DropdownMenuItem<String>>[
                          DropdownMenuItem<String>(
                            value: 'prompt',
                            child: Text(s['experts.regex.target.prompt']),
                          ),
                          DropdownMenuItem<String>(
                            value: 'display',
                            child: Text(s['experts.regex.target.display']),
                          ),
                          DropdownMenuItem<String>(
                            value: 'input',
                            child: Text(s['experts.regex.target.input']),
                          ),
                          DropdownMenuItem<String>(
                            value: 'worldInfo',
                            child: Text(s['experts.regex.target.worldInfo']),
                          ),
                          DropdownMenuItem<String>(
                            value: 'output',
                            child: Text(s['experts.regex.stage.output']),
                          ),
                          DropdownMenuItem<String>(
                            value: 'save_only',
                            child: Text(s['experts.regex.target.save_only']),
                          ),
                        ],
                        onChanged: (String? value) =>
                            setLocal(() => editTarget = value ?? editTarget),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Expanded(
                            child: TextField(
                              key: const Key('regex-edit-min-depth'),
                              controller: minDepthCtrl,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                labelText: s['experts.regex.minDepth'],
                                labelStyle: const TextStyle(fontSize: 12),
                                errorText: depthError,
                              ),
                              onChanged: (_) => setLocal(() => depthError = null),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              key: const Key('regex-edit-max-depth'),
                              controller: maxDepthCtrl,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                labelText: s['experts.regex.maxDepth'],
                                labelStyle: const TextStyle(fontSize: 12),
                                errorText: depthError,
                              ),
                              onChanged: (_) => setLocal(() => depthError = null),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<int>(
                        key: const Key('regex-edit-substitute'),
                        initialValue: substituteRegex,
                        isExpanded: true,
                        decoration: InputDecoration(labelText: s['experts.regex.substitute']),
                        items: <DropdownMenuItem<int>>[
                          DropdownMenuItem<int>(
                            value: 0,
                            child: Text(s['experts.regex.substitute0']),
                          ),
                          DropdownMenuItem<int>(
                            value: 1,
                            child: Text(s['experts.regex.substitute1']),
                          ),
                          DropdownMenuItem<int>(
                            value: 2,
                            child: Text(
                              s['experts.regex.substitute2'],
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                        onChanged: (int? value) => setLocal(
                          () => substituteRegex = value ?? substituteRegex,
                        ),
                      ),
                      const SizedBox(height: 10),
                      DropdownButtonFormField<bool>(
                        initialValue: globalScope,
                        decoration: InputDecoration(
                          labelText: s['experts.regex.scopeEditLabel'],
                        ),
                        items: <DropdownMenuItem<bool>>[
                          DropdownMenuItem<bool>(
                            value: false,
                            child: Text(s['experts.regex.scopeThisStory']),
                          ),
                          DropdownMenuItem<bool>(
                            value: true,
                            child: Text(s['experts.regex.scopeGlobalEdit']),
                          ),
                        ],
                        onChanged: (bool? value) =>
                            setLocal(() => globalScope = value ?? globalScope),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(s['experts.regex.enabled']),
                        value: enabled,
                        onChanged: (bool value) => setLocal(() => enabled = value),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(s['experts.regex.caseSensitive']),
                        value: caseSensitive,
                        onChanged: (bool value) => setLocal(() => caseSensitive = value),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(s['experts.regex.runOnEdit']),
                        value: runOnEdit,
                        onChanged: (bool value) => setLocal(() => runOnEdit = value),
                      ),
                    ],
                  ),
                ),
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text(s['common.cancel']),
                ),
                FilledButton(
                  key: const Key('regex-edit-save'),
                  onPressed: () {
                    final int? minD = int.tryParse(minDepthCtrl.text.trim());
                    final int? maxD = int.tryParse(maxDepthCtrl.text.trim());
                    if ((minDepthCtrl.text.trim().isNotEmpty && minD == null) ||
                        (maxDepthCtrl.text.trim().isNotEmpty && maxD == null)) {
                      setLocal(() => depthError = s['experts.regex.intError']);
                      return;
                    }
                    final ParsedRegexPattern p = RegexPipeline.parsePattern(
                      pattern.text,
                      defaultCaseSensitive: caseSensitive,
                    );
                    String? syntaxError;
                    try {
                      RegExp(p.pattern, multiLine: p.multiLine, dotAll: p.dotAll);
                    } on FormatException catch (e) {
                      syntaxError = e.message;
                    }
                    final String? validation = pipeline.validatePattern(p.pattern);
                    final String? dangerShape = RegexPipeline.dangerousShape(p.pattern);
                    if (syntaxError != null || (validation != null && dangerShape == null)) {
                      setLocal(() => patternError = syntaxError ?? validation);
                      return;
                    }
                    Navigator.of(context).pop(true);
                  },
                  child: Text(s['common.save']),
                ),
              ],
            );
          },
        ),
      ),
    );
    if (saved != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final int? minD = int.tryParse(minDepthCtrl.text.trim());
    final int? maxD = int.tryParse(maxDepthCtrl.text.trim());
    final RegexStage stage = targetStage(editTarget);
    final String placement = targetPlacement(editTarget) ?? '';
    final bool isPromptTarget = editTarget == 'prompt';
    final bool isDisplayTarget = editTarget == 'display';
    try {
      final RegexRule next = (existing ??
              RegexRule(
                id: runtime.newId(),
                name: '',
                pattern: '',
                replacement: '',
                stage: stage,
              ))
          .copyWith(
        name: name.text.trim().isEmpty
            ? (pattern.text.trim().isEmpty ? s['experts.regex.unnamed'] : pattern.text.trim())
            : name.text.trim(),
        pattern: pattern.text.trim(),
        replacement: replacement.text,
        stage: stage,
        enabled: enabled,
        order: existing?.order ?? _nextOrder(stage),
        caseSensitive: caseSensitive,
        storyId: globalScope ? null : widget.storyId,
        clearStoryId: globalScope,
        placement: placement,
        promptOnly: editTarget == 'save_only' ? (existing?.promptOnly ?? false) : isPromptTarget,
        displayOnly: editTarget == 'save_only' ? false : isDisplayTarget,
        minDepth: minD,
        clearMinDepth: minDepthCtrl.text.trim().isEmpty,
        maxDepth: maxD,
        clearMaxDepth: maxDepthCtrl.text.trim().isEmpty,
        runOnEdit: runOnEdit,
        substituteRegex: substituteRegex,
        sourceJson: existing?.sourceJson ?? const <String, Object?>{},
      );
      runtime.regexes.upsert(next, at: runtime.clock.nowUtc());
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
    for (final RegexRule rule in _rules) {
      if (rule.order > max) max = rule.order;
    }
    return max + 10;
  }

  Future<void> _toggle(RegexRule rule) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.regexes.upsert(
      rule.copyWith(enabled: !rule.enabled),
      at: runtime.clock.nowUtc(),
    );
    _load();
  }

  Future<void> _move(RegexRule rule, int delta) async {
    final List<RegexRule> group = _forStage(rule.executionStage);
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
    runtime.regexes.upsert(rule.copyWith(order: nextA), at: at);
    runtime.regexes.upsert(other.copyWith(order: nextB), at: at);
    _load();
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

  Future<void> _importTavern() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<RegexRule>? selected = await showDialog<List<RegexRule>>(
      context: context,
      builder: (BuildContext context) => _TavernImportDialog(storyId: widget.storyId),
    );
    if (selected == null || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime at = runtime.clock.nowUtc();
    int order = _nextOrder(RegexStage.prompt);
    int added = 0;
    for (final RegexRule rule in selected) {
      runtime.regexes.upsert(
        rule.copyWith(id: runtime.newId(), order: order),
        at: at,
      );
      order += 10;
      added += 1;
    }
    _load();
    if (added > 0) {
      _snack(s.t('experts.regex.imported', <String, Object?>{'n': added}));
    }
  }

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
      final ParsedRegexPattern parsed = RegexPipeline.parsePattern(patternValue);
      final String? patternError = pipeline.validatePattern(parsed.pattern);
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
        case 'prompt':
          return RegexStage.prompt;
        case 'worldinfo':
          return RegexStage.worldInfo;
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
          'placement': rule.placement,
          'promptOnly': rule.promptOnly,
          'displayOnly': rule.displayOnly,
          'minDepth': rule.minDepth,
          'maxDepth': rule.maxDepth,
          'runOnEdit': rule.runOnEdit,
          'substituteRegex': rule.substituteRegex,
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

  // ------------------------------------------------------------------ test run

  Future<void> _openTrialRun(RegexRule rule) async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => _TrialRunDialog(
        rule: rule,
        storyId: widget.storyId,
        timeoutMs: 150,
      ),
    );
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Theme(
      data: _withMinTouch(theme),
      child: Scaffold(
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
              key: const Key('regex-import-tavern-button'),
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              tooltip: s['experts.regex.stImport'],
              icon: const Icon(Icons.upload_file_outlined),
              onPressed: _importTavern,
            ),
            PopupMenuButton<String>(
              tooltip: s['experts.regex.moreActions'],
              onSelected: (String value) {
                if (value == 'community') {
                  unawaited(_importCommunity());
                } else if (value == 'export') {
                  unawaited(_exportRules());
                }
              },
              itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'community',
                  child: Text(s['experts.regex.import']),
                ),
                PopupMenuItem<String>(
                  value: 'export',
                  enabled: _rules.isNotEmpty,
                  child: Text(s['experts.regex.export']),
                ),
              ],
            ),
          ],
          bottom: TabBar(
            controller: _tabs,
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: <Widget>[
              for (final RegexStage stage in RegexStage.values) Tab(text: _stageLabel(s, stage)),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => unawaited(_edit()),
          icon: const Icon(Icons.add),
          label: Text(s['experts.regex.add']),
        ),
        body: TabBarView(
          controller: _tabs,
          children: <Widget>[
            for (final RegexStage stage in RegexStage.values) _buildStage(s, theme, scheme, stage),
          ],
        ),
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
            _stageHint(s, stage),
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        if (rules.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
            child: Text(s['experts.regex.empty'], style: theme.textTheme.bodyMedium),
          ),
        for (final RegexRule rule in rules) _buildCard(s, theme, scheme, rule, rules),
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
    final bool pluginReadOnly = _isPluginRule(rule);
    final bool saveOnly = !rule.isExecutable;
    final String depth = _depthText(s, rule.minDepth, rule.maxDepth);
    final Color warn = _warningColor(context);

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 10),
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
                const SizedBox(width: 6),
                Switch(
                  value: rule.enabled,
                  onChanged: pluginReadOnly ? null : (bool _) => _toggle(rule),
                ),
              ],
            ),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: <Widget>[
                _RegexBadge(
                  label: s.t('experts.regex.order', <String, Object?>{'n': rule.order}),
                  color: scheme.outline,
                ),
                _RegexBadge(
                  label: rule.storyId == null
                      ? s['experts.regex.global']
                      : s['experts.regex.target.storyScope'],
                  color: scheme.tertiary,
                ),
                if (pluginReadOnly)
                  _RegexBadge(
                    label: s['experts.regex.target.plugin'],
                    color: scheme.secondary,
                  ),
                _RegexBadge(
                  label: s.t('experts.regex.target.placementBadge', <String, Object?>{
                    'p': rule.placement.isEmpty ? rule.stage.name : rule.placement,
                  }),
                  color: scheme.primary,
                ),
                _RegexBadge(
                  label: targetLabelText(s, rule.executionTargetLabel),
                  color: saveOnly ? warn : scheme.primary,
                ),
                if (depth.isNotEmpty) _RegexBadge(label: depth, color: scheme.outline),
              ],
            ),
            const SizedBox(height: 6),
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
            Wrap(
              spacing: 2,
              runSpacing: 2,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                IconButton(
                  tooltip: s['experts.regex.moveUp'],
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  icon: const Icon(Icons.arrow_upward, size: 18),
                  onPressed: isFirst || pluginReadOnly ? null : () => _move(rule, -1),
                ),
                IconButton(
                  tooltip: s['experts.regex.moveDown'],
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  icon: const Icon(Icons.arrow_downward, size: 18),
                  onPressed: isLast || pluginReadOnly ? null : () => _move(rule, 1),
                ),
                OutlinedButton.icon(
                  key: Key('regex-trial-${rule.id}'),
                  onPressed: () => unawaited(_openTrialRun(rule)),
                  icon: const Icon(Icons.play_arrow, size: 16),
                  label: Text(s['experts.regex.testRun']),
                ),
                TextButton(
                  onPressed: pluginReadOnly ? null : () => unawaited(_edit(existing: rule)),
                  child: Text(s['experts.regex.edit']),
                ),
                TextButton(
                  onPressed: pluginReadOnly ? null : () => _delete(rule),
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

// ------------------------------------------------------- Tavern import dialog

class _TavernImportDialog extends ConsumerStatefulWidget {
  const _TavernImportDialog({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_TavernImportDialog> createState() => _TavernImportDialogState();
}

class _TavernImportDialogState extends ConsumerState<_TavernImportDialog> {
  final TextEditingController _jsonCtrl = TextEditingController();
  List<TavernRegexScript> _scripts = const <TavernRegexScript>[];
  List<TavernRegexRuleCandidate> _candidates = const <TavernRegexRuleCandidate>[];
  List<String> _parseWarnings = const <String>[];
  List<bool> _checked = const <bool>[];
  bool _parsed = false;
  bool _globalScope = false;
  bool _picking = false;

  @override
  void dispose() {
    _jsonCtrl.dispose();
    super.dispose();
  }

  void _parse() {
    final List<String> warnings = <String>[];
    final List<TavernRegexScript> scripts =
        parseTavernRegexScripts(_jsonCtrl.text, warnings: warnings);
    final List<TavernRegexRuleCandidate> candidates = previewTavernRegexImport(
      scripts,
      storyId: _globalScope ? null : widget.storyId,
      idPrefix: 'preview',
    );
    setState(() {
      _scripts = scripts;
      _candidates = candidates;
      _parseWarnings = warnings;
      _checked = List<bool>.filled(candidates.length, true);
      _parsed = true;
    });
  }

  Future<void> _pickFile() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['json'],
        withData: true,
      );
      if (picked == null || picked.files.isEmpty || !mounted) return;
      final PlatformFile file = picked.files.first;
      String? raw;
      if (file.bytes != null) {
        raw = utf8.decode(file.bytes!, allowMalformed: true);
      } else if (file.path != null) {
        raw = await File(file.path!).readAsString();
      }
      if (!mounted) return;
      final AppStrings s = ref.read(stringsProvider);
      if (raw == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(s['experts.regex.importUnreadable'])),
        );
        return;
      }
      _jsonCtrl.text = raw;
      _parse();
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(redact('$error'))),
      );
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Widget _buildCandidateCard(
    AppStrings s,
    ThemeData base,
    Color warn,
    int index,
  ) {
    final TavernRegexRuleCandidate c = _candidates[index];
    final String depth = _depthText(s, c.rule.minDepth, c.rule.maxDepth);
    final bool saveOnly = c.targetLabel == 'save_only';
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: Padding(
        padding: const EdgeInsets.all(6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 44,
              height: 44,
              child: Checkbox(
                key: Key('regex-import-check-$index'),
                value: _checked[index],
                onChanged: (bool? v) => setState(() => _checked[index] = v ?? true),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    c.script.scriptName,
                    style: base.textTheme.titleSmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${s['experts.regex.colPlacement']}: ${c.placementLabel}',
                    style: base.textTheme.bodySmall,
                  ),
                  Text(
                    '${s['experts.regex.colTarget']}: ${targetLabelText(s, c.targetLabel)}',
                    style: base.textTheme.bodySmall?.copyWith(
                      color: saveOnly ? warn : base.colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    c.targetDescription,
                    style: base.textTheme.bodySmall?.copyWith(
                      color: saveOnly ? warn : null,
                    ),
                  ),
                  if (c.splitNote)
                    Text(
                      s.t('experts.regex.splitInto', <String, Object?>{'n': c.splitCount}),
                      style: base.textTheme.labelSmall,
                    ),
                  if (depth.isNotEmpty)
                    Text(
                      '${s['experts.regex.colDepth']}: $depth',
                      style: base.textTheme.bodySmall,
                    ),
                  Text(
                    '${s['experts.regex.substituteLabel']}: ${c.script.substituteRegex}',
                    style: base.textTheme.bodySmall,
                  ),
                  Text(
                    '${s['experts.regex.pattern']}: ${c.script.findRegex}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: base.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                    ),
                  ),
                  for (final String w in c.warnings)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        w,
                        style: TextStyle(color: warn, fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _confirm() {
    final String? storyId = _globalScope ? null : widget.storyId;
    final List<RegexRule> selected = <RegexRule>[
      for (int i = 0; i < _candidates.length; i++)
        if (_checked[i])
          _candidates[i].rule.copyWith(
                storyId: storyId,
                clearStoryId: storyId == null,
              ),
    ];
    Navigator.of(context).pop(selected);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData base = Theme.of(context);
    final Color warn = _warningColor(context);
    final int selectedCount = _checked.where((bool v) => v).length;

    return Theme(
      data: _withMinTouch(base),
      child: AlertDialog(
        title: Text(s['experts.regex.stImport']),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    OutlinedButton.icon(
                      key: const Key('regex-pick-json-file'),
                      onPressed: _picking ? null : _pickFile,
                      icon: const Icon(Icons.folder_open, size: 18),
                      label: Text(s['experts.regex.pickFile']),
                    ),
                    TextButton.icon(
                      key: const Key('regex-parse-preview'),
                      onPressed: _parse,
                      icon: const Icon(Icons.preview_outlined, size: 18),
                      label: Text(s['experts.regex.parsePreview']),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('regex-paste-json-field'),
                  controller: _jsonCtrl,
                  minLines: 3,
                  maxLines: 6,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: InputDecoration(
                    labelText: s['experts.regex.pasteJson'],
                    hintText: s['experts.regex.pasteHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                if (_parsed) ...<Widget>[
                  const Divider(height: 24),
                  Text(
                    s.t('experts.regex.scriptCount', <String, Object?>{'n': _scripts.length}),
                    style: base.textTheme.labelLarge,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    s.t('experts.regex.previewTitle', <String, Object?>{'n': _candidates.length}),
                    style: base.textTheme.titleSmall,
                  ),
                  if (_parseWarnings.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          for (final String w in _parseWarnings)
                            Text(
                              w,
                              style: TextStyle(color: warn, fontSize: 12),
                            ),
                        ],
                      ),
                    ),
                  if (_candidates.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(s['experts.regex.noScripts']),
                    ),
                  const SizedBox(height: 8),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (int index = 0; index < _candidates.length; index++)
                        _buildCandidateCard(s, base, warn, index),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    s['experts.regex.scopeLabel'],
                    style: base.textTheme.labelLarge,
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      ChoiceChip(
                        key: const Key('regex-import-scope-story'),
                        label: Text(s['experts.regex.scopeCurrentStory']),
                        selected: !_globalScope,
                        onSelected: (bool _) => setState(() => _globalScope = false),
                      ),
                      ChoiceChip(
                        key: const Key('regex-import-scope-global'),
                        label: Text(s['experts.regex.scopeGlobal']),
                        selected: _globalScope,
                        onSelected: (bool _) => setState(() => _globalScope = true),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            key: const Key('regex-confirm-import'),
            onPressed: _parsed && selectedCount > 0 ? _confirm : null,
            child: Text(s.t('experts.regex.confirmImport', <String, Object?>{'n': selectedCount})),
          ),
        ],
      ),
    );
  }
}

// --------------------------------------------------------- Test-run dialog

class _TrialRunDialog extends ConsumerStatefulWidget {
  const _TrialRunDialog({
    required this.rule,
    required this.storyId,
    required this.timeoutMs,
  });

  final RegexRule rule;
  final String storyId;
  final int timeoutMs;

  @override
  ConsumerState<_TrialRunDialog> createState() => _TrialRunDialogState();
}

class _TrialRunDialogState extends ConsumerState<_TrialRunDialog> {
  final TextEditingController _sampleCtrl = TextEditingController();
  final TextEditingController _depthCtrl = TextEditingController();
  Timer? _debounce;
  RegexApplication? _result;
  bool _running = false;
  int _lastRunMs = 0;
  int _runToken = 0;

  @override
  void initState() {
    super.initState();
    _sampleCtrl.addListener(_onSampleChanged);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _sampleCtrl.removeListener(_onSampleChanged);
    _sampleCtrl.dispose();
    _depthCtrl.dispose();
    super.dispose();
  }

  void _onSampleChanged() {
    _debounce?.cancel();
    if (_sampleCtrl.text.isEmpty) return;
    _debounce = Timer(const Duration(milliseconds: 350), () {
      if (mounted) unawaited(_run());
    });
  }

  Future<void> _run() async {
    _debounce?.cancel();
    if (!mounted) return;
    final int token = ++_runToken;
    setState(() => _running = true);
    final Stopwatch sw = Stopwatch()..start();
    final AppRuntime runtime = ref.read(runtimeProvider);
    final RegexRule rule = widget.rule;

    RegexRule probe = rule.copyWith(enabled: true);
    RegexStage stage = rule.executionStage;
    if (!rule.isExecutable) {
      // Manual preview only: run the pattern against the sample text even though
      // the rule itself is never executed automatically.
      probe = rule.copyWith(
        enabled: true,
        placement: 'prompt',
        stage: RegexStage.prompt,
        promptOnly: false,
        displayOnly: false,
      );
      stage = RegexStage.prompt;
    }
    final int? depth = int.tryParse(_depthCtrl.text.trim());

    try {
      final RegexApplication result = await runtime.regexPipeline.applyIsolated(
        <RegexRule>[probe],
        _sampleCtrl.text,
        stage,
        storyId: widget.storyId,
        depth: depth,
        timeoutMs: widget.timeoutMs,
      );
      sw.stop();
      if (!mounted || token != _runToken) return;
      setState(() {
        _result = result;
        _lastRunMs = sw.elapsedMilliseconds;
        _running = false;
      });
    } on Object catch (e) {
      sw.stop();
      if (!mounted || token != _runToken) return;
      setState(() {
        _result = RegexApplication(
          _sampleCtrl.text,
          const <RegexHit>[],
          <String, String>{rule.id: '$e'},
        );
        _lastRunMs = sw.elapsedMilliseconds;
        _running = false;
      });
    }
  }

  void _fillRecent({required bool wantUser}) {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final Branch? branch = runtime.stories.mainBranch(widget.storyId) ??
        (story == null ? null : runtime.stories.activeBranch(story));
    String? found;
    if (branch != null) {
      final List<Message> messages = runtime.messages.visibleTail(branchId: branch.id, limit: 200);
      for (final Message m in messages) {
        if (m.content.trim().isEmpty) continue;
        final bool ai = m.role == MessageRole.character ||
            m.role == MessageRole.narrator ||
            m.role.name == 'assistant';
        if (wantUser ? m.role == MessageRole.user : ai) {
          found = m.content;
          break;
        }
      }
    }
    if (found == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['experts.regex.trialNoRecent'])),
      );
      return;
    }
    setState(() => _sampleCtrl.text = found!);
    unawaited(_run());
  }

  String _targetNote(AppStrings s, RegexRule rule) {
    if (!rule.isExecutable) return s['experts.regex.trialSaveOnlyHint'];
    switch (rule.executionStage) {
      case RegexStage.prompt:
        return s['experts.regex.trialPromptOnlyHint'];
      case RegexStage.display:
        return s['experts.regex.trialDisplayHint'];
      case RegexStage.input:
        return s['experts.regex.trialInputHint'];
      case RegexStage.worldInfo:
        return s['experts.regex.trialWorldInfoHint'];
      case RegexStage.output:
        return s['experts.regex.hint.output'];
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData base = Theme.of(context);
    final Color warn = _warningColor(context);
    final RegexRule rule = widget.rule;
    final int hitCount = _result?.hits.fold<int>(0, (int sum, RegexHit h) => sum + h.count) ?? 0;

    return Theme(
      data: _withMinTouch(base),
      child: AlertDialog(
        title: Text(s.t('experts.regex.trialTitle', <String, Object?>{
          'name': rule.name.isEmpty ? rule.pattern : rule.name,
        })),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  s.t('experts.regex.trialTargetNote', <String, Object?>{
                    'target': targetLabelText(s, rule.executionTargetLabel),
                  }),
                  style: base.textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                Text(
                  _targetNote(s, rule),
                  style: TextStyle(
                    color: rule.isExecutable ? base.colorScheme.primary : warn,
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('regex-trial-sample'),
                  controller: _sampleCtrl,
                  minLines: 3,
                  maxLines: 6,
                  decoration: InputDecoration(labelText: s['experts.regex.trialSample']),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    OutlinedButton(
                      key: const Key('regex-use-last-ai'),
                      onPressed: () => _fillRecent(wantUser: false),
                      child: Text(s['experts.regex.useLastAi']),
                    ),
                    OutlinedButton(
                      key: const Key('regex-use-last-user'),
                      onPressed: () => _fillRecent(wantUser: true),
                      child: Text(s['experts.regex.useLastUser']),
                    ),
                    SizedBox(
                      width: 150,
                      child: TextField(
                        controller: _depthCtrl,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          labelText: s['experts.regex.trialDepthLabel'],
                          labelStyle: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ),
                    FilledButton.icon(
                      key: const Key('regex-run-trial'),
                      onPressed: _running ? null : () => unawaited(_run()),
                      icon: _running
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.play_arrow, size: 16),
                      label: Text(s['experts.regex.runButton']),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_result == null)
                  Text(
                    s['experts.regex.trialEmptyHint'],
                    style: base.textTheme.bodySmall,
                  )
                else ...<Widget>[
                  Text(
                    s.t('experts.regex.trialStats', <String, Object?>{
                      'count': hitCount,
                      'ms': _lastRunMs,
                    }),
                    key: const Key('regex-trial-stats'),
                    style: base.textTheme.titleSmall?.copyWith(
                      color: base.colorScheme.primary,
                    ),
                  ),
                  if (_result!.timedOutIds.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        s['experts.regex.trialTimeoutNote'],
                        key: const Key('regex-trial-timeout'),
                        style: TextStyle(
                          color: warn,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  for (final MapEntry<String, String> e in _result!.failures.entries)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        e.value,
                        style: TextStyle(color: warn, fontSize: 12),
                      ),
                    ),
                  const SizedBox(height: 8),
                  Text(
                    s['experts.regex.trialOutput'],
                    style: base.textTheme.labelLarge,
                  ),
                  const SizedBox(height: 4),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: base.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SelectableText(
                      _result!.text,
                      key: const Key('regex-trial-output'),
                      style: const TextStyle(fontFamily: 'monospace'),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.close']),
          ),
        ],
      ),
    );
  }
}
