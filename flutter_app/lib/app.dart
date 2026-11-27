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

/// Fresh, airy minimalist palette paired with the sky-cobalt ClawChat mark.
class AppColors {
  AppColors._();

  static const Color accent = Color(0xFF2563EB);
  static const Color accentSky = Color(0xFF0EA5E9);
  static const Color accentSoft = Color(0x1A2563EB);
  static const Color darkBg = Color(0xFF0D1117);
  static const Color darkSurface = Color(0xFF161B26);
  static const Color darkSurfaceAlt = Color(0xFF1E2534);
  static const Color darkBorder = Color(0xFF273144);
  static const Color darkMutedText = Color(0xFF94A3B8);
  static const Color darkUserBubble = Color(0xFF1E2B3D);
  static const Color darkUserBubbleBorder = Color(0xFF2F415B);
  static const Color darkUserBubbleText = Color(0xFFF1F5F9);
  static const Color darkSelection = Color(0x7338BDF8);
  static const Color lightBg = Color(0xFFF6F8FB);
  static const Color lightSurface = Color(0xFFFFFFFF);
  static const Color lightSurfaceAlt = Color(0xFFEFF3F8);
  static const Color lightBorder = Color(0xFFE2E8F0);
  static const Color lightUserBubble = Color(0xFFE6F0FF);
  static const Color lightUserBubbleBorder = Color(0xFFCADCFE);
  static const Color lightUserBubbleText = Color(0xFF0F172A);
  static const Color lightSelection = Color(0x592563EB);
  static const Color statusGreen = Color(0xFF16A34A);
  static const Color statusAmber = Color(0xFFD97706);
  static const Color statusRed = Color(0xFFDC2626);
  static const Color statusGrey = Color(0xFF64748B);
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
      secondary: AppColors.accentSky,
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
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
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
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: AppColors.accent,
        selectionColor: AppColors.lightSelection,
        selectionHandleColor: AppColors.accent,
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
      primary: const Color(0xFF60A5FA),
      secondary: AppColors.accentSky,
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
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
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
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: Color(0xFF38BDF8),
        selectionColor: AppColors.darkSelection,
        selectionHandleColor: Color(0xFF38BDF8),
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
          borderSide: const BorderSide(color: Color(0xFF60A5FA), width: 1.5),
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

/// Responsive root container: single-pane Chat on narrow/folded screens,
/// automatic side-by-side Sessions + Chat on unfolded foldables (>= 600dp or
/// book posture) and tablets.
class ResponsiveHomeShell extends StatefulWidget {
  const ResponsiveHomeShell({super.key});

  @override
  State<ResponsiveHomeShell> createState() => _ResponsiveHomeShellState();
}

class _ResponsiveHomeShellState extends State<ResponsiveHomeShell> {
  // Keep ChatScreen's state alive across fold/unfold transitions so drafts,
  // focus, and scroll position survive smoothly.
  final GlobalKey _chatKey = GlobalKey(debugLabel: 'responsive-chat-screen');

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return AppHardwareShortcuts(
      onNewChat: () {
        context.read<ChatProvider>().createNewSession();
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest.isFinite
              ? constraints.biggest
              : mq.size;
          final foldable = FoldableLayout.resolve(
            size,
            mq.displayFeatures,
            bottomInset: mq.viewInsets.bottom,
          );
          final dualPane = foldable.useDualPane(size);
          if (!dualPane) {
            return ChatScreen(key: _chatKey, showDrawerButton: true);
          }

          final sidebarWidth = foldable.leftPaneWidth(
            size,
            minWidth: 248.0,
            maxWidth: 316.0,
            fraction: 0.36,
          );
          final hingeGap = foldable.hingeGapWidth;

          return Material(
            key: const ValueKey('responsive-dual-pane-shell'),
            color: Theme.of(context).scaffoldBackgroundColor,
            child: Row(
              children: [
                SizedBox(
                  width: sidebarWidth,
                  child: const ChatSessionsScreen(embedded: true),
                ),
                if (hingeGap > 0)
                  SizedBox(
                    width: hingeGap,
                    child: const Center(child: VerticalDivider(width: 1)),
                  )
                else
                  const VerticalDivider(width: 1),
                Expanded(
                  child: ChatScreen(key: _chatKey, showDrawerButton: false),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
