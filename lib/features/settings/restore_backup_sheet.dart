// Import a `.astb` backup as brand-new stories.
//
// Restoring must never damage the shelf: the file is decrypted in memory,
// shown for confirmation, and the whole import runs inside one database
// transaction. Every story, world, branch and message is re-keyed with fresh
// ids so an existing story with the same id is left untouched.
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/domain/plugin.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/backup_restore_service.dart';
import '../../l10n/strings.dart';

Future<void> showRestoreBackupSheet(BuildContext context) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: const _RestoreSheet(),
    ),
  );
}

class _PreviewStory {
  const _PreviewStory({
    required this.json,
    required this.title,
    required this.world,
    required this.messages,
  });

  final Map<String, Object?> json;
  final String title;
  final String world;
  final int messages;
}

class _RestoreSheet extends ConsumerStatefulWidget {
  const _RestoreSheet();

  @override
  ConsumerState<_RestoreSheet> createState() => _RestoreSheetState();
}

class _RestoreSheetState extends ConsumerState<_RestoreSheet> {
  final TextEditingController _password = TextEditingController();

  Uint8List? _bytes;
  String? _fileName;
  List<_PreviewStory>? _preview;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<_PreviewStory>? preview = _preview;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s['settings.restore'], style: theme.textTheme.titleLarge),
            const SizedBox(height: 4),
            Text(
              s['settings.restoreHint'],
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _busy ? null : _pickFile,
              icon: const Icon(Icons.folder_open, size: 18),
              label: Text(_fileName ?? s['backup.chooseFile']),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _password,
              obscureText: true,
              enabled: !_busy,
              decoration: InputDecoration(labelText: s['backup.password']),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
            const SizedBox(height: 12),
            if (preview != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  s.t('backup.previewTitle', <String, Object?>{'n': preview.length}),
                  style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
                ),
              ),
            if (preview != null)
              for (final _PreviewStory item in preview)
                Card(
                  margin: const EdgeInsets.only(bottom: 6),
                  child: ListTile(
                    dense: true,
                    leading: const Icon(Icons.auto_stories_outlined),
                    title: Text(item.title),
                    subtitle: Text(
                      s.t('backup.previewLine', <String, Object?>{
                        'world': item.world,
                        'count': item.messages,
                      }),
                    ),
                  ),
                ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                TextButton(
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                  child: Text(s['common.cancel']),
                ),
                const SizedBox(width: 8),
                if (preview == null)
                  FilledButton(
                    onPressed: _busy ? null : _inspect,
                    child: Text(s['backup.preview']),
                  )
                else
                  FilledButton.icon(
                    onPressed: _busy ? null : _restore,
                    icon: const Icon(Icons.restore, size: 18),
                    label: Text(s['backup.restoreConfirm']),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _pickFile() async {
    final AppStrings s = ref.read(stringsProvider);
    setState(() => _error = null);
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['astb'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final PlatformFile file = result.files.single;
      final Uint8List? data = file.bytes;
      if (data == null) {
        setState(() => _error = s['backup.needFile']);
        return;
      }
      setState(() {
        _bytes = data;
        _fileName = file.name;
        _preview = null;
      });
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _inspect() async {
    final AppStrings s = ref.read(stringsProvider);
    if (_bytes == null) {
      setState(() => _error = s['backup.needFile']);
      return;
    }
    if (_password.text.isEmpty) {
      setState(() => _error = s['backup.needPassword']);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final Map<String, Object?> payload = await ref
          .read(backupServiceProvider)
          .decryptBackupAsync(_bytes!, _password.text);
      if (!mounted) return;
      final String minApp = _str(payload['minAppVersion']);
      if (minApp.isNotEmpty && _compareVersions(minApp, kPluginAppVersion) > 0) {
        setState(() {
          _busy = false;
          _error = s.t('backup.tooNew', <String, Object?>{'version': minApp});
        });
        return;
      }
      final List<_PreviewStory> list = _readStories(payload);
      if (list.isEmpty) {
        setState(() {
          _busy = false;
          _error = s['backup.noStories'];
        });
        return;
      }
      setState(() {
        _busy = false;
        _preview = list;
      });
    } on AppException catch (e) {
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _restore() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<_PreviewStory>? preview = _preview;
    final AppRuntime runtime = ref.read(runtimeProvider);
    if (preview == null || preview.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final Directory docs = await getApplicationDocumentsDirectory();
      final String imageDir = runtime.imageDir(docs.path);
      late RestoreSummary summary;
      runtime.db.write<void>(() {
        summary = BackupRestoreService(runtime).restoreStories(
          <Map<String, Object?>>[for (final _PreviewStory e in preview) e.json],
          imageDir: imageDir,
        );
      });
      ref.invalidate(storiesProvider);
      ref.invalidate(worldsProvider);
      ref.read(dataRevisionProvider.notifier).state++;
      if (!mounted) return;
      setState(() => _busy = false);
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(s.t('backup.restored', <String, Object?>{'n': summary.stories})),
        ),
      );
    } on AppException catch (e) {
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } catch (e) {
      setState(() {
        _busy = false;
        _error = e.toString();
      });
    }
  }

  List<_PreviewStory> _readStories(Map<String, Object?> payload) {
    final Object? raw = payload['stories'];
    final List<_PreviewStory> out = <_PreviewStory>[];
    if (raw is! List) return out;
    for (final Object? entry in raw) {
      final Map<String, Object?> json = _obj(entry);
      if (json.isEmpty) continue;
      final Map<String, Object?> story = _obj(json['story']);
      final Map<String, Object?> world = _obj(json['world']);
      final Object? messages = json['messages'];
      out.add(_PreviewStory(
        json: json,
        title: _str(story['title'], 'Untitled'),
        world: _str(world['title'], '—'),
        messages: messages is List ? messages.length : 0,
      ));
    }
    return out;
  }

}

Map<String, Object?> _obj(Object? value) {
  if (value is Map) {
    return value.map<String, Object?>(
      (Object? k, Object? v) => MapEntry<String, Object?>('$k', v),
    );
  }
  return <String, Object?>{};
}

String _str(Object? value, [String fallback = '']) {
  if (value == null) return fallback;
  if (value is String) return value;
  return '$value';
}

int _compareVersions(String a, String b) {
  final List<int> av = a.split(RegExp(r'[.+-]')).map((String e) => int.tryParse(e) ?? 0).toList();
  final List<int> bv = b.split(RegExp(r'[.+-]')).map((String e) => int.tryParse(e) ?? 0).toList();
  for (int i = 0; i < 3; i += 1) {
    final int left = i < av.length ? av[i] : 0;
    final int right = i < bv.length ? bv[i] : 0;
    if (left != right) return left.compareTo(right);
  }
  return 0;
}
