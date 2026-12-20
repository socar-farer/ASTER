import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../features/home/home_page.dart';
import '../features/home/world_detail_page.dart';
import '../features/play/outline_editor_page.dart';
import '../features/play/play_page.dart';
import '../features/settings/settings_page.dart';
import '../features/workshop/workshop_page.dart';
import 'providers.dart';

final GlobalKey<NavigatorState> _rootKey = GlobalKey<NavigatorState>();

final Provider<GoRouter> routerProvider = Provider<GoRouter>((Ref ref) {
  return GoRouter(
    navigatorKey: _rootKey,
    routes: <RouteBase>[
      GoRoute(
        path: '/',
        builder: (BuildContext context, GoRouterState state) => const HomePage(),
      ),
      GoRoute(
        path: '/story/:id',
        builder: (BuildContext context, GoRouterState state) => PlayPage(
          storyId: state.pathParameters['id']!,
          initialSeq: int.tryParse(state.uri.queryParameters['seq'] ?? ''),
        ),
      ),
      GoRoute(
        path: '/story/:id/outline',
        builder: (BuildContext context, GoRouterState state) =>
            OutlineEditorPage(storyId: state.pathParameters['id']!),
      ),
      GoRoute(
        path: '/world/:id',
        builder: (BuildContext context, GoRouterState state) =>
            WorldDetailPage(worldId: state.pathParameters['id']!),
      ),
      GoRoute(
        path: '/settings',
        builder: (BuildContext context, GoRouterState state) => SettingsPage(
          initialStoryId: state.uri.queryParameters['story'],
        ),
      ),
      GoRoute(
        path: '/workshop',
        builder: (BuildContext context, GoRouterState state) => const WorkshopPage(),
      ),
    ],
  );
});

class AsterApp extends ConsumerWidget {
  const AsterApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final GoRouter router = ref.watch(routerProvider);
    final String locale = ref.watch(localeProvider);
    ref.watch(dataRevisionProvider);
    // A globally-scoped plugin may contribute an accent colour; it only ever
    // changes the theme, never the layout or stored prose.
    final int seed = ref.watch(runtimeProvider).pluginManager.themeSeedColor() ?? 0xFF7C9C8C;

    return MaterialApp.router(
      title: 'Aster',
      debugShowCheckedModeBanner: false,
      routerConfig: router,
      locale: Locale(locale),
      supportedLocales: const <Locale>[Locale('zh'), Locale('en')],
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      theme: _buildTheme(Brightness.dark, seed),
      darkTheme: _buildTheme(Brightness.dark, seed),
      themeMode: ThemeMode.dark,
    );
  }

  static ThemeData _buildTheme(Brightness brightness, int seedValue) {
    final Color seed = Color(seedValue);
    final ColorScheme scheme = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      surface: const Color(0xFF14161A),
    );
    final TextTheme base = ThemeData(brightness: brightness).textTheme;
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      textTheme: base.copyWith(
        bodyLarge: base.bodyLarge?.copyWith(fontSize: 16, height: 1.62),
        bodyMedium: base.bodyMedium?.copyWith(fontSize: 15, height: 1.6),
      ),
      cardTheme: CardThemeData(
        color: scheme.surfaceContainerHigh,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.surfaceContainerHighest,
        contentTextStyle: TextStyle(color: scheme.onSurface),
      ),
    );
  }
}
