import 'dart:io';

import 'package:clawchat/app.dart';
import 'package:clawchat/constants.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/model_api_settings_screen.dart';
import 'package:clawchat/screens/settings_screen.dart';
import 'package:clawchat/screens/workspace_browser_screen.dart';
import 'package:clawchat/services/app_http.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/widgets/smooth_page_transitions.dart';
import 'package:clawchat/widgets/smooth_popup_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemDraftStorage implements DraftProtectedStorage {
  String? _val;

  @override
  Future<String?> read(String key) async => _val;

  @override
  Future<void> write(String key, String value) async => _val = value;

  @override
  Future<void> delete(String key) async => _val = null;
}

class _PostTransitionProbePage extends StatefulWidget {
  const _PostTransitionProbePage({required this.onFired});

  final VoidCallback onFired;

  @override
  State<_PostTransitionProbePage> createState() =>
      _PostTransitionProbePageState();
}

class _PostTransitionProbePageState extends State<_PostTransitionProbePage> {
  bool _scheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduled) return;
    _scheduled = true;
    runAfterRouteTransition(context, widget.onFired);
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: Center(child: Text('Probe')));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel(AppConstants.channelName);
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_smooth_ui_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (_) async => tempDir.path,
    );
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      switch (call.method) {
        case 'getFilesDir':
          return tempDir.path;
        case 'isAccessibilityServiceEnabled':
        case 'isBatteryOptimized':
          return false;
        case 'runInProot':
          return '';
        default:
          return null;
      }
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, null);
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<ChatProvider> buildReadyProvider() async {
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _MemDraftStorage()),
      browserService: BrowserService(),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
    );
    await provider.init();
    return provider;
  }

  Widget wrapWithProviders(
    ChatProvider provider,
    Widget child, {
    double textScale = 1.0,
    bool disableAnimations = false,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ChatProvider>.value(value: provider),
        ChangeNotifierProvider<BrowserService>.value(
          value: provider.browserService,
        ),
      ],
      child: MaterialApp(
        theme: ThemeData(
          useMaterial3: true,
          pageTransitionsTheme: const PageTransitionsTheme(
            builders: {
              TargetPlatform.android: SmoothSlidePageTransitionsBuilder(),
              TargetPlatform.iOS: SmoothSlidePageTransitionsBuilder(),
              TargetPlatform.macOS: SmoothSlidePageTransitionsBuilder(),
              TargetPlatform.linux: SmoothSlidePageTransitionsBuilder(),
              TargetPlatform.windows: SmoothSlidePageTransitionsBuilder(),
            },
          ),
        ),
        builder: (context, inner) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: disableAnimations,
          ),
          child: inner ?? const SizedBox.shrink(),
        ),
        home: child,
      ),
    );
  }

  group('SmoothPopupMenuButton', () {
    testWidgets(
      'uses pure GPU ScaleTransition + FadeTransition, handles enabled/disabled/cancel, and flips upward near bottom',
      (tester) async {
        tester.view.physicalSize = const Size(353, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        String? selected;
        var cancelCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              appBar: AppBar(
                actions: [
                  SmoothPopupMenuButton<String>(
                    key: const ValueKey('top-menu'),
                    tooltip: '更多操作',
                    onSelected: (v) => selected = v,
                    onCanceled: () => cancelCount++,
                    itemBuilder: (_) => const [
                      SmoothPopupMenuItem(
                        key: ValueKey('item-enabled'),
                        value: 'ok',
                        child: Text('开启语音对话模式'),
                      ),
                      SmoothPopupMenuItem(
                        key: ValueKey('item-disabled'),
                        value: 'nope',
                        enabled: false,
                        child: Text('导出对话 (.md)'),
                      ),
                    ],
                  ),
                ],
              ),
              body: Align(
                alignment: Alignment.bottomRight,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: SmoothPopupMenuButton<String>(
                    key: const ValueKey('bottom-menu'),
                    onSelected: (v) => selected = v,
                    itemBuilder: (_) => const [
                      SmoothPopupMenuItem(
                        key: ValueKey('bottom-item-1'),
                        value: 'rename',
                        child: Text('重命名'),
                      ),
                      SmoothPopupMenuItem(
                        key: ValueKey('bottom-item-2'),
                        value: 'delete',
                        child: Text('删除'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

        // 1) Open top-right menu and inspect mid-animation widget tree.
        await tester.tap(find.byKey(const ValueKey('top-menu')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));

        expect(find.byType(ScaleTransition), findsWidgets);
        expect(find.byType(FadeTransition), findsWidgets);
        expect(find.byKey(const ValueKey('item-enabled')), findsOneWidget);

        await tester.pumpAndSettle();
        final topAnchorRect =
            tester.getRect(find.byKey(const ValueKey('top-menu')));
        final firstItemRect =
            tester.getRect(find.byKey(const ValueKey('item-enabled')));
        expect(firstItemRect.top, greaterThan(topAnchorRect.bottom));

        // 2) Tapping disabled item does nothing and keeps menu open.
        await tester.tap(find.byKey(const ValueKey('item-disabled')));
        await tester.pumpAndSettle();
        expect(selected, isNull);
        expect(find.byKey(const ValueKey('item-enabled')), findsOneWidget);

        // 3) Tapping outside dismisses smoothly and invokes onCanceled.
        await tester.tapAt(const Offset(24, 400));
        await tester.pumpAndSettle();
        expect(cancelCount, 1);
        expect(find.byKey(const ValueKey('item-enabled')), findsNothing);

        // 4) Reopen and select enabled item.
        await tester.tap(find.byKey(const ValueKey('top-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('item-enabled')));
        await tester.pumpAndSettle();
        expect(selected, 'ok');

        // 5) Bottom-right anchor automatically flips menu upward above button.
        await tester.tap(find.byKey(const ValueKey('bottom-menu')));
        await tester.pumpAndSettle();
        final bottomAnchorRect =
            tester.getRect(find.byKey(const ValueKey('bottom-menu')));
        final bottomItemRect =
            tester.getRect(find.byKey(const ValueKey('bottom-item-2')));
        expect(bottomItemRect.bottom, lessThan(bottomAnchorRect.top));
        await tester.tap(find.byKey(const ValueKey('bottom-item-1')));
        await tester.pumpAndSettle();
        expect(selected, 'rename');
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ChatScreen top-right more menu renders cleanly at 2.0x text scale on 353dp screen without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(353, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(
            provider,
            const ChatScreen(),
            textScale: 2.0,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('chat-more-menu')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-voice-conversation-toggle')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('chat-menu-outline')), findsOneWidget);
        expect(
          find.byKey(const ValueKey('chat-menu-export-md')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tapAt(const Offset(20, 400));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('chat-voice-conversation-toggle')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Non-foldable Drawer & Modal transitions', () {
    testWidgets(
      'tapping 设置 from Drawer slides SettingsScreen directly over stable Drawer (no flash) and closes Drawer silently underneath so Back lands on ChatScreen',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(provider, const ResponsiveHomeShell()),
        );
        await tester.pumpAndSettle();

        final scaffoldState = tester.state<ScaffoldState>(
          find.descendant(
            of: find.byType(ChatScreen),
            matching: find.byType(Scaffold),
          ),
        );
        expect(scaffoldState.isDrawerOpen, isFalse);

        // Open the Drawer on single-pane phone.
        await tester.tap(find.byTooltip('会话列表'));
        await tester.pumpAndSettle();
        expect(scaffoldState.isDrawerOpen, isTrue);

        // Tap 设置 inside the Drawer.
        final drawerSettingsTile = find.descendant(
          of: find.byType(Drawer),
          matching: find.text('设置'),
        );
        expect(drawerSettingsTile, findsOneWidget);
        await tester.tap(drawerSettingsTile);

        // Mid-transition (50ms): SettingsScreen is sliding in while the Drawer
        // remains stably open underneath (no simultaneous Drawer close flash!).
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(scaffoldState.isDrawerOpen, isTrue);

        // Once the slide completes, SettingsScreen is settled and the hidden
        // Drawer has been cleanly closed & reset offstage.
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(scaffoldState.isDrawerOpen, isFalse);

        // Popping back from SettingsScreen lands directly on ChatScreen with
        // the Drawer already closed even on the very first reverse frame.
        Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(scaffoldState.isDrawerOpen, isFalse);

        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsNothing);
        expect(find.byType(ChatScreen), findsOneWidget);
        expect(scaffoldState.isDrawerOpen, isFalse);

        // Re-opening the Drawer afterwards still works cleanly.
        await tester.tap(find.byTooltip('会话列表'));
        await tester.pumpAndSettle();
        expect(scaffoldState.isDrawerOpen, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tapping 工作区 from Drawer returns file reference to ChatScreen composer with Drawer closed',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(provider, const ResponsiveHomeShell()),
        );
        await tester.pumpAndSettle();

        final scaffoldState = tester.state<ScaffoldState>(
          find.descendant(
            of: find.byType(ChatScreen),
            matching: find.byType(Scaffold),
          ),
        );

        await tester.tap(find.byTooltip('会话列表'));
        await tester.pumpAndSettle();
        expect(scaffoldState.isDrawerOpen, isTrue);

        await tester.tap(
          find.descendant(
            of: find.byType(Drawer),
            matching: find.text('工作区'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(WorkspaceBrowserScreen), findsOneWidget);
        expect(scaffoldState.isDrawerOpen, isFalse);

        final navState = tester.state<NavigatorState>(find.byType(Navigator));
        navState.pop('工作区文件：/root/workspace/chart.csv');
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();

        expect(scaffoldState.isDrawerOpen, isFalse);
        final composerField = find.descendant(
          of: find.byType(ChatScreen),
          matching: find.byType(TextField),
        );
        expect(
          tester.widget<TextField>(composerField).controller?.text,
          '工作区文件：/root/workspace/chart.csv',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Model Picker bottom sheet 管理代理与模型 replaces sheet smoothly so Back returns directly to ChatScreen',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(provider, const ChatScreen()),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(provider.currentModelLabel));
        await tester.pumpAndSettle();
        expect(find.text('管理代理与模型'), findsOneWidget);

        await tester.tap(find.text('管理代理与模型'));
        await tester.pumpAndSettle();
        expect(find.byType(ModelApiSettingsScreen), findsOneWidget);
        expect(find.text('切换模型'), findsNothing);

        Navigator.of(tester.element(find.byType(ModelApiSettingsScreen))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(ModelApiSettingsScreen), findsNothing);
        expect(find.text('切换模型'), findsNothing);
        expect(find.byType(ChatScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Theme transitions, runAfterRouteTransition & composer isolation', () {
    testWidgets(
      'ClawChatApp installs SmoothSlidePageTransitionsBuilder on Android for light and dark themes',
      (tester) async {
        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);
        final runtimeInfo = AppRuntimeInfo.forTesting();
        final httpRegistry = AppHttpClientRegistry(runtimeInfo: runtimeInfo);
        addTearDown(httpRegistry.dispose);

        await tester.pumpWidget(
          ClawChatApp(
            runtimeInfo: runtimeInfo,
            httpRegistry: httpRegistry,
            chatProviderForTesting: provider,
            homeForTesting: const SizedBox.shrink(),
          ),
        );
        await tester.pump();

        final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
        expect(
          app.theme!.pageTransitionsTheme.builders[TargetPlatform.android],
          isA<SmoothSlidePageTransitionsBuilder>(),
        );
        expect(
          app.darkTheme!.pageTransitionsTheme.builders[TargetPlatform.android],
          isA<SmoothSlidePageTransitionsBuilder>(),
        );
      },
    );

    testWidgets(
      'runAfterRouteTransition defers work until pushed route completes',
      (tester) async {
        var fired = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: FilledButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _PostTransitionProbePage(
                            onFired: () => fired = true,
                          ),
                        ),
                      );
                    },
                    child: const Text('Push'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Push'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(fired, isFalse);

        await tester.pumpAndSettle();
        expect(fired, isTrue);
      },
    );

    testWidgets(
      'typing into ChatScreen composer updates send button cleanly without errors',
      (tester) async {
        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(provider, const ChatScreen()),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('composer-send-button')), findsNothing);
        await tester.enterText(find.byType(TextField).last, '你好');
        await tester.pump();
        expect(
          find.byKey(const ValueKey('composer-send-button')),
          findsOneWidget,
        );

        await tester.enterText(find.byType(TextField).last, '');
        await tester.pump();
        expect(find.byKey(const ValueKey('composer-send-button')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Drawer -> 设置 works under disableAnimations=true and when unfolding to dual-pane while on SettingsScreen',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final provider = (await tester.runAsync(buildReadyProvider))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          wrapWithProviders(
            provider,
            const ResponsiveHomeShell(),
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();

        final scaffoldState = tester.state<ScaffoldState>(
          find.descendant(
            of: find.byType(ChatScreen),
            matching: find.byType(Scaffold),
          ),
        );

        await tester.tap(find.byTooltip('会话列表'));
        await tester.pumpAndSettle();
        expect(scaffoldState.isDrawerOpen, isTrue);

        await tester.tap(
          find.descendant(
            of: find.byType(Drawer),
            matching: find.text('设置'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(scaffoldState.isDrawerOpen, isFalse);

        // Unfold to dual-pane width while SettingsScreen is on top, then pop back.
        tester.view.physicalSize = const Size(718, 844);
        await tester.pumpAndSettle();

        Navigator.of(tester.element(find.byType(SettingsScreen))).pop();
        await tester.pumpAndSettle();

        expect(find.byType(SettingsScreen), findsNothing);
        expect(
          find.byKey(const ValueKey('responsive-dual-pane-shell')),
          findsOneWidget,
        );
        expect(find.byType(Drawer), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
