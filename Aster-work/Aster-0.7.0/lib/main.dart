import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3_flutter_libs/sqlite3_flutter_libs.dart';

import 'app/app.dart';
import 'app/providers.dart';
import 'app/seed.dart';
import 'core/services/app_runtime.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await ensureSqlite3Loaded();

  final Directory support = await getApplicationSupportDirectory();
  final String dbPath = p.join(support.path, 'aster.db');
  final AppRuntime runtime = await AppRuntime.open(dbPath: dbPath);
  // Route framework and async errors into the app log instead of only stderr,
  // so the in-app log viewer can explain a crash after the fact.
  final FlutterExceptionHandler? defaultOnError = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    runtime.log.error('flutter', details.exceptionAsString(), details.stack);
    defaultOnError?.call(details);
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    runtime.log.error('async', error.toString(), stack);
    return true;
  };
  await seedIfEmpty(runtime);
  // Jobs cannot survive a process restart; mark them interrupted and clean
  // half-written temp files before the first screen reads the task history.
  try {
    final Directory docs = await getApplicationDocumentsDirectory();
    runtime.imageTaskService.recoverOnStartup(runtime.imageDir(docs.path));
  } on Object {
    // Recovery is best-effort; a failure must not block the app from opening.
  }

  runApp(
    ProviderScope(
      overrides: <Override>[runtimeProvider.overrideWithValue(runtime)],
      child: const AsterApp(),
    ),
  );
}

/// Loads the bundled SQLite before any database is opened.
///
/// `sqlite3_flutter_libs` ships the library inside the APK; on Android the system
/// copy is often older than the FTS5 tokenizers the schema relies on, so this
/// insists on the bundled one.
Future<void> ensureSqlite3Loaded() async {
  if (!Platform.isAndroid && !Platform.isIOS) return;
  await applyWorkaroundToOpenSqlite3OnOldAndroidVersions();
}
