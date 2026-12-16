import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'layout/foldable_layout.dart';
import 'providers/chat_provider.dart';
import 'screens/chat_screen.dart';
import 'screens/chat_sessions_screen.dart';
import 'screens/splash_screen.dart';
import 'services/app_http.dart';
import 'services/browser_service.dart';
import 'services/haptics_service.dart';
import 'services/llm_lifecycle_bridge.dart';
import 'services/native_feel_and_live_bridge.dart';
import 'services/performance_policy.dart';
import 'services/preferences_service.dart';
import 'services/ui_feel_prefs.dart';
import 'widgets/app_hardware_shortcuts.dart';
import 'widgets/smooth_page_transitions.dart';

final themeNotifier = ValueNotifier<ThemeMode>(ThemeMode.system);
final themeAccentNotifier =
    ValueNotifier<String>(PreferencesService.themeAccentMistBlue);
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
  themeAccentNotifier.value = prefs.themeAccent;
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

/// Calm, high-contrast user bubble and selection tokens for the active accent
/// preset (`mist_blue` or `graphite`).
class AppBubblePalette extends ThemeExtension<AppBubblePalette> {
  const AppBubblePalette({
    required this.userBubble,
    required this.userBubbleBorder,
    required this.userBubbleText,
    required this.selectionColor,
    required this.selectionHandleColor,
  });

  final Color userBubble;
  final Color userBubbleBorder;
  final Color userBubbleText;
  final Color selectionColor;
  final Color selectionHandleColor;

  static const mistBlueLight = AppBubblePalette(
    userBubble: AppColors.lightUserBubble,
    userBubbleBorder: AppColors.lightUserBubbleBorder,
    userBubbleText: AppColors.lightUserBubbleText,
    selectionColor: AppColors.lightSelection,
    selectionHandleColor: AppColors.accent,
  );

  static const mistBlueDark = AppBubblePalette(
    userBubble: AppColors.darkUserBubble,
    userBubbleBorder: AppColors.darkUserBubbleBorder,
    userBubbleText: AppColors.darkUserBubbleText,
    selectionColor: AppColors.darkSelection,
    selectionHandleColor: Color(0xFF38BDF8),
  );

  static const graphiteLight = AppBubblePalette(
    userBubble: Color(0xFFEAECEF),
    userBubbleBorder: Color(0xFFD4D8DF),
    userBubbleText: Color(0xFF111827),
    selectionColor: Color(0x55475569),
    selectionHandleColor: Color(0xFF334155),
  );

  static const graphiteDark = AppBubblePalette(
    userBubble: Color(0xFF242933),
    userBubbleBorder: Color(0xFF363D4B),
    userBubbleText: Color(0xFFF1F5F9),
    selectionColor: Color(0x7394A3B8),
    selectionHandleColor: Color(0xFFCBD5E1),
  );

  static AppBubblePalette of(BuildContext context) {
    final ext = Theme.of(context).extension<AppBubblePalette>();
    if (ext != null) return ext;
    return Theme.of(context).brightness == Brightness.dark
        ? mistBlueDark
        : mistBlueLight;
  }

  @override
  AppBubblePalette copyWith({
    Color? userBubble,
    Color? userBubbleBorder,
    Color? userBubbleText,
    Color? selectionColor,
    Color? selectionHandleColor,
  }) {
    return AppBubblePalette(
      userBubble: userBubble ?? this.userBubble,
      userBubbleBorder: userBubbleBorder ?? this.userBubbleBorder,
      userBubbleText: userBubbleText ?? this.userBubbleText,
      selectionColor: selectionColor ?? this.selectionColor,
      selectionHandleColor: selectionHandleColor ?? this.selectionHandleColor,
    );
  }

  @override
  AppBubblePalette lerp(ThemeExtension<AppBubblePalette>? other, double t) {
    if (other is! AppBubblePalette) return this;
    return AppBubblePalette(
      userBubble: Color.lerp(userBubble, other.userBubble, t)!,
      userBubbleBorder: Color.lerp(userBubbleBorder, other.userBubbleBorder, t)!,
      userBubbleText: Color.lerp(userBubbleText, other.userBubbleText, t)!,
      selectionColor: Color.lerp(selectionColor, other.selectionColor, t)!,
      selectionHandleColor:
          Color.lerp(selectionHandleColor, other.selectionHandleColor, t)!,
    );
  }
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

class _ClawChatAppState extends State<ClawChatApp> with WidgetsBindingObserver {
  late final ChatProvider _chatProvider;
  late final bool _ownsProvider;
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final Map<String, ThemeData> _lightThemeCache = {};
  final Map<String, ThemeData> _darkThemeCache = {};

  ThemeData _lightThemeFor(String accentPreset) =>
      _lightThemeCache.putIfAbsent(accentPreset, () => _buildLightTheme(accentPreset));

  ThemeData _darkThemeFor(String accentPreset) =>
      _darkThemeCache.putIfAbsent(accentPreset, () => _buildDarkTheme(accentPreset));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final injected = widget.chatProviderForTesting;
    _ownsProvider = injected == null;
    _chatProvider = injected ?? ChatProvider();
    _chatProvider.setNavigateToChatRootHandler(_popToChatRoot);
    themeNotifier.addListener(_onThemeAppearanceChanged);
    themeAccentNotifier.addListener(_onThemeAppearanceChanged);
    UiFeelPrefs.instance.addListener(_onUiFeelPrefsChanged);
    unawaited(_syncRuntimeFeelAndPerformance(loadPrefs: true));
  }

  void _onUiFeelPrefsChanged() {
    unawaited(_syncRuntimeFeelAndPerformance(loadPrefs: false));
  }

  Future<void> _syncRuntimeFeelAndPerformance({required bool loadPrefs}) async {
    if (loadPrefs) {
      await UiFeelPrefs.instance.ensureLoaded();
      unawaited(HapticsService.instance.loadCapabilities());
    }
    final feel = UiFeelPrefs.instance;
    final policy = PerformancePolicy.instance;
    policy.setRefreshRateMode(
      RefreshRateMode.fromStorageKey(feel.refreshRateMode),
    );
    policy.setThermalAutoDegradeEnabled(feel.thermalAutoDegrade);
    final status = await NativeFeelAndLiveBridge.getDevicePerformanceStatus();
    if (status != null) {
      policy.updateAndroidThermalStatus(status.thermalStatus);
      policy.setBatterySaver(status.isPowerSaveMode);
    }
    final effectiveMode = policy.snapshot.effectiveRefreshRateMode.storageKey;
    await NativeFeelAndLiveBridge.setRefreshRateMode(effectiveMode);
  }

  void _popToChatRoot() {
    _navigatorKey.currentState?.popUntil((route) => route.isFirst);
  }

  void _onThemeAppearanceChanged() {
    _chatProvider.syncFloatingAssistAppearance();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    LlmLifecycleBridge.instance.updateAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.resumed:
        _chatProvider.setAppInBackground(false);
        _chatProvider.refreshFloatingAssistStatus(fromResume: true);
        unawaited(_syncRuntimeFeelAndPerformance(loadPrefs: false));
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _chatProvider.setAppInBackground(true);
        break;
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  void dispose() {
    _chatProvider.setNavigateToChatRootHandler(null);
    themeNotifier.removeListener(_onThemeAppearanceChanged);
    themeAccentNotifier.removeListener(_onThemeAppearanceChanged);
    UiFeelPrefs.instance.removeListener(_onUiFeelPrefsChanged);
    WidgetsBinding.instance.removeObserver(this);
    if (_ownsProvider) {
      _chatProvider.dispose();
    }
    super.dispose();
  }

  static const _pageTransitionsTheme = PageTransitionsTheme(
    builders: {
      TargetPlatform.android: SmoothSlidePageTransitionsBuilder(),
      TargetPlatform.iOS: SmoothSlidePageTransitionsBuilder(),
      TargetPlatform.macOS: SmoothSlidePageTransitionsBuilder(),
      TargetPlatform.linux: SmoothSlidePageTransitionsBuilder(),
      TargetPlatform.windows: SmoothSlidePageTransitionsBuilder(),
    },
  );

  ThemeData _buildLightTheme(String accentPreset) {
    final isGraphite = accentPreset == PreferencesService.themeAccentGraphite;
    final primary = isGraphite ? const Color(0xFF334155) : AppColors.accent;
    final secondary =
        isGraphite ? const Color(0xFF64748B) : AppColors.accentSky;
    final bg = isGraphite ? const Color(0xFFF7F8F9) : AppColors.lightBg;
    const surface = AppColors.lightSurface;
    final surfaceAlt =
        isGraphite ? const Color(0xFFEEF0F3) : AppColors.lightSurfaceAlt;
    final border =
        isGraphite ? const Color(0xFFE2E5EA) : AppColors.lightBorder;
    final bubble =
        isGraphite ? AppBubblePalette.graphiteLight : AppBubblePalette.mistBlueLight;

    final scheme = ColorScheme.fromSeed(
      seedColor: primary,
      brightness: Brightness.light,
      surface: surface,
    ).copyWith(
      primary: primary,
      secondary: secondary,
      surfaceContainerLowest: bg,
      surfaceContainerLow: surface,
      surfaceContainer: surfaceAlt,
      outlineVariant: border,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      colorScheme: scheme,
      extensions: [bubble],
      pageTransitionsTheme: _pageTransitionsTheme,
      scaffoldBackgroundColor: bg,
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadii.l)),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: bg,
        foregroundColor: const Color(0xFF0F172A),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          side: BorderSide(color: border),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: border,
        thickness: 1,
        space: 1,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: bubble.selectionHandleColor,
        selectionColor: bubble.selectionColor,
        selectionHandleColor: bubble.selectionHandleColor,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: primary, width: 1.5),
        ),
      ),
    );
  }

  ThemeData _buildDarkTheme(String accentPreset) {
    final isGraphite = accentPreset == PreferencesService.themeAccentGraphite;
    final primary =
        isGraphite ? const Color(0xFFCBD5E1) : const Color(0xFF60A5FA);
    final secondary =
        isGraphite ? const Color(0xFF94A3B8) : AppColors.accentSky;
    final bg = isGraphite ? const Color(0xFF0F1115) : AppColors.darkBg;
    final surface =
        isGraphite ? const Color(0xFF171A20) : AppColors.darkSurface;
    final surfaceAlt =
        isGraphite ? const Color(0xFF20242D) : AppColors.darkSurfaceAlt;
    final border = isGraphite ? const Color(0xFF2B313D) : AppColors.darkBorder;
    final bubble =
        isGraphite ? AppBubblePalette.graphiteDark : AppBubblePalette.mistBlueDark;

    final scheme = ColorScheme.fromSeed(
      seedColor: isGraphite ? const Color(0xFF64748B) : AppColors.accent,
      brightness: Brightness.dark,
      surface: surface,
    ).copyWith(
      primary: primary,
      onPrimary: isGraphite ? const Color(0xFF0F1115) : const Color(0xFF0B1220),
      secondary: secondary,
      surfaceContainerLowest: bg,
      surfaceContainerLow: surface,
      surfaceContainer: surfaceAlt,
      outlineVariant: border,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      extensions: [bubble],
      pageTransitionsTheme: _pageTransitionsTheme,
      scaffoldBackgroundColor: bg,
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadii.l)),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: bg,
        foregroundColor: const Color(0xFFF8FAFC),
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      cardTheme: CardThemeData(
        color: surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          side: BorderSide(color: border),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: border,
        thickness: 1,
        space: 1,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: bubble.selectionHandleColor,
        selectionColor: bubble.selectionColor,
        selectionHandleColor: bubble.selectionHandleColor,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppRadii.m),
          borderSide: BorderSide(color: primary, width: 1.5),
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
          return ValueListenableBuilder<String>(
            valueListenable: themeAccentNotifier,
            builder: (context, accentPreset, _) {
              return ValueListenableBuilder<double>(
                valueListenable: fontScaleNotifier,
                builder: (context, scale, _) {
                  return MaterialApp(
                    navigatorKey: _navigatorKey,
                    title: 'ClawChat',
                    debugShowCheckedModeBanner: false,
                    themeMode: mode,
                    theme: _lightThemeFor(accentPreset),
                    darkTheme: _darkThemeFor(accentPreset),
                builder: (context, child) {
                  final mq = MediaQuery.of(context);
                  return ListenableBuilder(
                    listenable: PerformancePolicy.instance,
                    builder: (context, _) {
                      final perf = PerformancePolicy.instance.snapshot;
                      return MediaQuery(
                        data: mq.copyWith(
                          textScaler: composeAppTextScaler(mq.textScaler, scale),
                          disableAnimations:
                              mq.disableAnimations || !perf.enableRichAnimations,
                        ),
                        child: child ?? const SizedBox.shrink(),
                      );
                    },
                  );
                },
                    home: widget.homeForTesting ?? const SplashScreen(),
                  );
                },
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

class _ResponsiveHomeShellState extends State<ResponsiveHomeShell>
    with SingleTickerProviderStateMixin {
  // Keep ChatScreen's state alive across fold/unfold transitions so drafts,
  // focus, and scroll position survive smoothly.
  final GlobalKey _chatKey = GlobalKey(debugLabel: 'responsive-chat-screen');
  final GlobalKey _sessionsKey = GlobalKey(
    debugLabel: 'responsive-sessions-screen',
  );

  // Expanded by default on unfolded foldables / tablets; user can collapse it
  // for full-width reading of charts, tables, and dense outputs.
  bool _sidebarCollapsed = false;
  late final AnimationController _sidebarController;
  late final CurvedAnimation _sidebarAnimation;

  @override
  void initState() {
    super.initState();
    _sidebarController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 200),
      value: 1.0,
    );
    _sidebarAnimation = CurvedAnimation(
      parent: _sidebarController,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  @override
  void dispose() {
    _sidebarAnimation.dispose();
    _sidebarController.dispose();
    super.dispose();
  }

  void _unfocusIfInsideSidebar() {
    final focusedContext = FocusManager.instance.primaryFocus?.context;
    final sessionsContext = _sessionsKey.currentContext;
    if (focusedContext == null || sessionsContext == null) return;
    var isInsideSidebar = identical(focusedContext, sessionsContext);
    if (!isInsideSidebar) {
      focusedContext.visitAncestorElements((element) {
        if (identical(element, sessionsContext)) {
          isInsideSidebar = true;
          return false;
        }
        return true;
      });
    }
    if (isInsideSidebar) {
      FocusManager.instance.primaryFocus?.unfocus();
    }
  }

  void _toggleSidebar() {
    final nextCollapsed = !_sidebarCollapsed;
    if (nextCollapsed) {
      _unfocusIfInsideSidebar();
    }
    setState(() => _sidebarCollapsed = nextCollapsed);
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (disableAnimations) {
      _sidebarController.value = nextCollapsed ? 0.0 : 1.0;
    } else if (nextCollapsed) {
      _sidebarController.reverse();
    } else {
      _sidebarController.forward();
    }
  }

  Widget _buildDualPane(
    BuildContext context,
    Size size,
    FoldableLayout foldable,
  ) {
    final mq = MediaQuery.of(context);
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final startInset = isRtl ? mq.padding.right : mq.padding.left;
    final hingeGap = foldable.hingeGapWidth;
    final dividerWidth = hingeGap > 0 ? (hingeGap < 1.0 ? 1.0 : hingeGap) : 1.0;
    final maxAllowedSidebar =
        (size.width - dividerWidth).clamp(0.0, double.infinity);

    final rawSidebarWidth = foldable.leftPaneWidth(
      size,
      minWidth: 248.0,
      maxWidth: 316.0,
      fraction: 0.36,
    );
    final notchAwareWidth = startInset > 0
        ? (rawSidebarWidth + startInset)
            .clamp(rawSidebarWidth, size.width * 0.48)
        : rawSidebarWidth;
    final sidebarWidth = notchAwareWidth > maxAllowedSidebar
        ? maxAllowedSidebar
        : notchAwareWidth;
    final totalSidebarWidth = sidebarWidth + dividerWidth;

    final sidebarPane = RepaintBoundary(
      child: SizedBox(
        width: totalSidebarWidth,
        child: Row(
          children: [
            SizedBox(
              width: sidebarWidth,
              child: ChatSessionsScreen(
                key: _sessionsKey,
                embedded: true,
              ),
            ),
            if (hingeGap > 0)
              SizedBox(
                width: dividerWidth,
                child: const Center(
                  child: VerticalDivider(width: 1),
                ),
              )
            else
              const VerticalDivider(width: 1),
          ],
        ),
      ),
    );

    final chatWidget = ChatScreen(
      key: _chatKey,
      showDrawerButton: false,
      isSidebarCollapsed: _sidebarCollapsed,
      onToggleSidebar: _toggleSidebar,
    );

    final hasStartInset = isRtl
        ? (mq.padding.right > 0 || mq.viewPadding.right > 0)
        : (mq.padding.left > 0 || mq.viewPadding.left > 0);

    return AnimatedBuilder(
      animation: _sidebarAnimation,
      child: chatWidget,
      builder: (context, child) {
        final factor = _sidebarAnimation.value.clamp(0.0, 1.0);
        final visibleSidebarWidth = totalSidebarWidth * factor;
        Widget chatPaneChild = child!;
        if (hasStartInset) {
          if (isRtl) {
            final remPad = (mq.padding.right - visibleSidebarWidth)
                .clamp(0.0, mq.padding.right);
            final remViewPad = (mq.viewPadding.right - visibleSidebarWidth)
                .clamp(0.0, mq.viewPadding.right);
            chatPaneChild = MediaQuery(
              data: mq.copyWith(
                padding: mq.padding.copyWith(right: remPad),
                viewPadding: mq.viewPadding.copyWith(right: remViewPad),
              ),
              child: chatPaneChild,
            );
          } else {
            final remPad = (mq.padding.left - visibleSidebarWidth)
                .clamp(0.0, mq.padding.left);
            final remViewPad = (mq.viewPadding.left - visibleSidebarWidth)
                .clamp(0.0, mq.viewPadding.left);
            chatPaneChild = MediaQuery(
              data: mq.copyWith(
                padding: mq.padding.copyWith(left: remPad),
                viewPadding: mq.viewPadding.copyWith(left: remViewPad),
              ),
              child: chatPaneChild,
            );
          }
        }
        return Material(
          key: const ValueKey('responsive-dual-pane-shell'),
          color: Theme.of(context).scaffoldBackgroundColor,
          child: Row(
            children: [
              if (factor > 0.0)
                ClipRect(
                  child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    widthFactor: factor,
                    child: IgnorePointer(
                      ignoring: _sidebarCollapsed,
                      child: ExcludeSemantics(
                        excluding: _sidebarCollapsed,
                        child: sidebarPane,
                      ),
                    ),
                  ),
                ),
              Expanded(child: chatPaneChild),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return LayoutBuilder(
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
        return AppHardwareShortcuts(
          onNewChat: () {
            context.read<ChatProvider>().createNewSession();
          },
          onToggleSidebar: dualPane ? _toggleSidebar : null,
          child: dualPane
              ? _buildDualPane(context, size, foldable)
              : ChatScreen(key: _chatKey, showDrawerButton: true),
        );
      },
    );
  }
}
