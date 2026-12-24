// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/services/card_field_repair_service.dart';
import '../../l10n/strings.dart';

/// Opens the legacy card-field repair preview sheet. Supports filtering by
/// [worldId], a single [characterId], and carries [storyId] for callers that
/// enter from a story screen (story context is not required by the repair).
Future<void> showCardFieldRepairSheet(
  BuildContext context, {
  String? worldId,
  String? characterId,
  String? storyId,
}) {
  final ProviderContainer container = ProviderScope.containerOf(context, listen: false);
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (BuildContext sheetContext) => UncontrolledProviderScope(
      container: container,
      child: CardFieldRepairSheet(
        worldId: worldId,
        characterId: characterId,
        storyId: storyId,
      ),
    ),
  );
}

class CardFieldRepairSheet extends ConsumerStatefulWidget {
  const CardFieldRepairSheet({
    super.key,
    this.worldId,
    this.characterId,
    this.storyId,
  });

  final String? worldId;
  final String? characterId;
  final String? storyId;

  @override
  ConsumerState<CardFieldRepairSheet> createState() => _CardFieldRepairSheetState();
}

class _CardFieldRepairSheetState extends ConsumerState<CardFieldRepairSheet> {
  late final CardFieldRepairService _service;
  List<CardFieldRepairItem> _items = const <CardFieldRepairItem>[];
  final Set<String> _checked = <String>{};
  bool _canUndo = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _service = CardFieldRepairService(ref.read(runtimeProvider));
    _reloadState();
  }

  void _reloadState() {
    final List<CardFieldRepairItem> items = _service.scan(
      worldId: widget.worldId,
      characterId: widget.characterId,
    );
    _items = items;
    _checked
      ..clear()
      ..addAll(<String>[
        for (final CardFieldRepairItem item in items)
          if (item.defaultSelected) item.key,
      ]);
    _canUndo = _service.hasUndo();
  }

  void _resetToDefaultSelection() {
    setState(() {
      _checked
        ..clear()
        ..addAll(<String>[
          for (final CardFieldRepairItem item in _items)
            if (item.defaultSelected) item.key,
        ]);
    });
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final double sheetHeight = MediaQuery.sizeOf(context).height * 0.92;
    final ThemeData theme = Theme.of(context);

    return SafeArea(
      child: SizedBox(
        height: sheetHeight,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(s['cardRepair.title'], style: theme.textTheme.titleMedium),
                  ),
                  IconButton(
                    tooltip: s['common.close'],
                    constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                children: <Widget>[
                  Text(_scopeLabel(s), style: theme.textTheme.bodySmall),
                  const SizedBox(height: 6),
                  Text(
                    s['cardRepair.intro'],
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(44, 44),
                        ),
                        onPressed: _resetToDefaultSelection,
                        icon: const Icon(Icons.restart_alt, size: 18),
                        label: Text(s['cardRepair.resetDefault']),
                      ),
                    ],
                  ),
                  const Divider(height: 24),
                  if (_items.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Text(s['cardRepair.empty'], textAlign: TextAlign.center),
                    )
                  else
                    for (final CardFieldRepairItem item in _items) _itemCard(context, s, item),
                ],
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (_canUndo) ...<Widget>[
                    OutlinedButton.icon(
                      key: const ValueKey<String>('cardRepairUndoButton'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(44, 44),
                      ),
                      onPressed: _busy ? null : () => _confirmUndo(s),
                      icon: const Icon(Icons.undo, size: 18),
                      label: Text(s['cardRepair.undoButton']),
                    ),
                    const SizedBox(height: 8),
                  ],
                  Text(s.t('cardRepair.selectedCount', <String, Object?>{'n': _checked.length})),
                  const SizedBox(height: 6),
                  FilledButton.icon(
                    key: const ValueKey<String>('cardRepairApplyButton'),
                    style: FilledButton.styleFrom(minimumSize: const Size(44, 44)),
                    onPressed: _checked.isEmpty || _busy ? null : () => _applySelected(s),
                    icon: const Icon(Icons.build_outlined, size: 18),
                    label: Text(s['cardRepair.applyButton']),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _scopeLabel(AppStrings s) {
    if (widget.characterId != null && widget.characterId!.isNotEmpty) {
      return s['cardRepair.scopeCharacter'];
    }
    if (widget.worldId != null && widget.worldId!.isNotEmpty) {
      return s['cardRepair.scopeWorld'];
    }
    return s['cardRepair.scopeAll'];
  }

  String _fieldLabel(AppStrings s, String field) => switch (field) {
        'personality' => s['cardRepair.field.personality'],
        'background' => s['cardRepair.field.background'],
        _ => s['cardRepair.field.personaDescription'],
      };

  String _displayValue(String value, AppStrings s) =>
      value.isEmpty ? s['cardRepair.emptyValue'] : value;

  Widget _itemCard(BuildContext context, AppStrings s, CardFieldRepairItem item) {
    final ThemeData theme = Theme.of(context);
    final bool checked = _checked.contains(item.key);
    final String title = item.field == 'personaDescription' && item.personaName.isNotEmpty
        ? '${item.characterName} · ${item.personaName} · ${_fieldLabel(s, item.field)}'
        : '${item.characterName} · ${_fieldLabel(s, item.field)}';

    final String tagText;
    final Color tagBg;
    final Color tagFg;
    if (item.userModifiedSuspected) {
      tagText = s['cardRepair.manualEditTag'];
      tagBg = const Color(0xFFFFF3CD);
      tagFg = const Color(0xFF7A4D00);
    } else if (item.field == 'personaDescription') {
      tagText = s['cardRepair.personaDefaultOffTag'];
      tagBg = theme.colorScheme.surfaceContainerHighest;
      tagFg = theme.colorScheme.onSurfaceVariant;
    } else {
      tagText = s['cardRepair.defaultSelectedTag'];
      tagBg = theme.colorScheme.secondaryContainer;
      tagFg = theme.colorScheme.onSecondaryContainer;
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Checkbox(
                  key: ValueKey<String>('cardRepairCheckbox:${item.key}'),
                  value: checked,
                  onChanged: (bool? value) {
                    setState(() {
                      if (value == true) {
                        _checked.add(item.key);
                      } else {
                        _checked.remove(item.key);
                      }
                    });
                  },
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(title, style: theme.textTheme.titleSmall),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: tagBg,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(tagText, style: theme.textTheme.labelSmall?.copyWith(color: tagFg)),
                  ),
                  if (item.note.isNotEmpty || item.targetDescription.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      item.note.isNotEmpty ? item.note : item.targetDescription,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Text(
                    '${s['cardRepair.currentLabel']}: ${_displayValue(item.currentValue, s)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${s['cardRepair.restoredLabel']}: ${_displayValue(item.restoredValue, s)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
                  ExpansionTile(
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(s['cardRepair.showFullDiff'], style: theme.textTheme.bodySmall),
                    children: <Widget>[
                      Align(
                        alignment: Alignment.centerLeft,
                        child:
                            Text(s['cardRepair.currentLabel'], style: theme.textTheme.labelMedium),
                      ),
                      const SizedBox(height: 4),
                      Text(_displayValue(item.currentValue, s), style: theme.textTheme.bodySmall),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          s['cardRepair.restoredLabel'],
                          style: theme.textTheme.labelMedium,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(_displayValue(item.restoredValue, s), style: theme.textTheme.bodySmall),
                      const SizedBox(height: 8),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _applySelected(AppStrings s) {
    final List<CardFieldRepairItem> selected = _items
        .where((CardFieldRepairItem item) => _checked.contains(item.key))
        .toList(growable: false);
    if (selected.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      final CardRepairApplyResult result = _service.apply(selected);
      invalidateData(ref);
      setState(_reloadState);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t('cardRepair.applied', <String, Object?>{'n': result.appliedCount}),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmUndo(AppStrings s) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s['cardRepair.undoConfirmTitle']),
        content: Text(s['cardRepair.undoConfirmBody']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(44, 44)),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s['common.confirm']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final bool undone = _service.undoLast();
    setState(_reloadState);
    invalidateData(ref);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(undone ? s['cardRepair.undoDone'] : s['cardRepair.undoNone']),
      ),
    );
  }
}
