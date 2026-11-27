import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'layout/foldable_layout.dart';
import 'providers/chat_provider.dart';
import 'screens/chat_screen.dart';
import 'screens/chat_sessions_screen.dart';
import 'screens/splash_screen.dart';
import 'services/app_http.dart';
import 'services/browser_service.dart';
import 'services/preferences_service.dart';
import 'widgets/app_hardware_shortcuts.dart';

final themeNotifier = ValueNotifier<ThemeMode>(ThemeMode.system);
final fontScaleNotifier = ValueNotifier<double>(1.0);

TextScaler composeAppTextScaler(TextScaler platformScaler, double appScale) {
  final clamped = appScale.clamp(0.85, 1.35);
  return TextScaler.linear(platformScaler.scale(1.0) * clamped);
}

Future<void> initThemeFromPreferences() async {
  final prefs = PreferencesService();
  await prefs.init();
  themeNotifier.value = switch (prefs.themeMode) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };
  fontScaleNotifier.value = prefs.fontScale;
}

/// Refined minimalist palette for a pocket-native AI agent client.
class AppColors {
  AppColors._();

  static const Color accent = Color(0xFF3B82F6);
  static const Color accentSoft = Color(0x1F3B82F6);
  static const Color darkBg = Color(0xFF0E1015);
  static const Color darkSurface = Color(0xFF161922);
  static const Color darkSurfaceAlt = Color(0xFF1E2230);
  static const Color darkBorder = Color(0xFF282D3E);
  static const Color darkMutedText = Color(0xFF94A3B8);
  static const Color lightBg = Color(0xFFFAF9F7);
  static const Color lightSurface = Color(0xFFFFFFFF);
  static const Color lightSurfaceAlt = Color(0xFFF3F4F6);
  static const Color lightBorder = Color(0xFFE5E7EB);
  static const Color statusGreen = Color(0xFF22C55E);
  static const Color statusAmber = Color(0xFFF59E0B);
  static const Color statusRed = Color(0xFFEF4444);
  static const Color statusGrey = Color(0xFF6B7280);
  static const Color mutedText = Color(0xFF64748B);
}

class AppRadii {
  AppRadii._();

  static const double s = 10.0;
  static const double m = 14.0;
  static const double l = 20.0;
  static const double xl = 28.0;
}

class ClawChatApp extends StatefulWidget {
  const ClawChatApp({
    super.key,
    required this.runtimeInfo,
    required this.httpRegistry,
    this.chatProviderForTesting,
    this.homeForTesting,
  });

  final AppRuntimeInfo runtimeInfo;
  final AppHttpClientRegistry httpRegistry;
  final ChatProvider? chatProviderForTesting;
  final Widget? homeForTesting;

  @override
  State<ClawChatApp> createState() => _ClawChatAppState();
}

class _ClawChatAppState extends State<ClawChatApp> {
  late final ChatProvider _chatProvider;
  late final bool _ownsProvider;

  @override
  void initState() {
    super.initState();
    final injected = widget.chatProviderForTesting;
    _ownsProvider = injected == null;
    _chatProvider = injected ?? ChatProvider();
  }

  @override
  void dispose() {
    if (_ownsProvider) {
      _chatProvider.dispose();
    }
    super.dispose();
  }

  ThemeData _buildLightTheme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: AppColors.accent,
      brightness: Brightness.light,
      surface: AppColors.lightSurface,
    ).copyWith(
      primary: AppColors.accent,
      surfaceContainerLowest: AppColors.lightBg,
      surfaceContainerLow: AppColors.lightSurface,
      surfaceContainer: AppColors.lightSurfaceAlt,
      outlineVariant: AppColors.lightBorder,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: scheme,
      scaffoldBackgroundColor: AppColors.lightBg,
      appBarTheme: const AppBarTheme(
        backgroundColor: AppColors.lightBg,
        foregroundColor: Color(0xFF0F172A),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: AppColors.lightSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          side: const BorderSide(color: AppColors.lightBorder),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: AppColors.lightBorder,
        thickness: 1,
        space: 1,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.lightSurface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.lightBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.lightBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.accent, width: 1.5),
        ),
      ),
    );
  }

  ThemeData _buildDarkTheme() {
    final scheme = ColorScheme.fromSeed(
      seedColor: AppColors.accent,
      brightness: Brightness.dark,
      surface: AppColors.darkSurface,
    ).copyWith(
      primary: AppColors.accent,
      surfaceContainerLowest: AppColors.darkBg,
      surfaceContainerLow: AppColors.darkSurface,
      surfaceContainer: AppColors.darkSurfaceAlt,
      outlineVariant: AppColors.darkBorder,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: AppColors.darkBg,
      appBarTheme: const AppBarTheme(
        backgroundColor: AppColors.darkBg,
        foregroundColor: Color(0xFFF8FAFC),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: AppColors.darkSurface,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          side: const BorderSide(color: AppColors.darkBorder),
        ),
      ),
      dividerTheme: const DividerThemeData(
        color: AppColors.darkBorder,
        thickness: 1,
        space: 1,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.darkSurface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.darkBorder),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.darkBorder),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: const BorderSide(color: AppColors.accent, width: 1.5),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ChatProvider>.value(value: _chatProvider),
        ChangeNotifierProvider<BrowserService>.value(
          value: _chatProvider.browserService,
        ),
      ],
      child: ValueListenableBuilder<ThemeMode>(
        valueListenable: themeNotifier,
        builder: (context, mode, _) {
          return ValueListenableBuilder<double>(
            valueListenable: fontScaleNotifier,
            builder: (context, scale, _) {
              return MaterialApp(
                title: 'ClawChat',
                debugShowCheckedModeBanner: false,
                themeMode: mode,
                theme: _buildLightTheme(),
                darkTheme: _buildDarkTheme(),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return MediaQuery(
                    data: mq.copyWith(
                      textScaler: composeAppTextScaler(mq.textScaler, scale),
                    ),
                    child: child ?? const SizedBox.shrink(),
                  );
                },
                home: widget.homeForTesting ?? const SplashScreen(),
              );
            },
          );
        },
      ),
    );
  }
}

/// Responsive root container: single-pane Chat on phones, dual-pane Sessions +
/// Chat on wide tablets and unfolded foldable screens.
class ResponsiveHomeShell extends StatelessWidget {
  const ResponsiveHomeShell({super.key});

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final foldable = FoldableLayout.resolve(
      mq.size,
      mq.displayFeatures,
      bottomInset: mq.viewInsets.bottom,
    );
    final isBook = foldable.posture == FoldablePosture.book &&
        foldable.auxiliary != null;
    final wide = isBook || mq.size.width >= 720;
    final sidebarWidth = isBook
        ? foldable.auxiliary!.width.clamp(240.0, 360.0)
        : 290.0;

    return AppHardwareShortcuts(
      onNewChat: () {
        context.read<ChatProvider>().createNewSession();
      },
      child: wide
          ? Row(
              children: [
                SizedBox(
                  width: sidebarWidth,
                  child: const ChatSessionsScreen(embedded: true),
                ),
                const VerticalDivider(width: 1),
                const Expanded(
                  child: ChatScreen(showDrawerButton: false),
                ),
              ],
            )
          : const ChatScreen(showDrawerButton: true),
    );
  }
}
