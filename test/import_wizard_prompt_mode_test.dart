import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/import/import_wizard_page.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('导入向导提供 promptMode 选择且新导入默认酒馆兼容', (WidgetTester tester) async {
    final AppDatabase db = AppDatabase.inMemory();
    final AppRuntime rt = AppRuntime.fromDatabase(db, secrets: MemorySecretStore());
    addTearDown(() {
      rt.close();
      db.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[
          runtimeProvider.overrideWithValue(rt),
          stringsProvider.overrideWithValue(AppStrings.zh),
        ],
        child: const MaterialApp(home: ImportWizardPage()),
      ),
    );
    await tester.pump();

    expect(find.text('酒馆兼容（按预设 prompt_order）'), findsWidgets);
    final Finder dropdownFinder =
        find.byWidgetPredicate((Widget w) => w is DropdownButtonFormField<PromptMode>);
    final DropdownButtonFormField<PromptMode> dropdown = tester.widget(dropdownFinder);
    expect(dropdown.initialValue, PromptMode.tavernCompat);

    await tester.tap(dropdownFinder);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Aster 增强').last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Aster 增强'), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}
