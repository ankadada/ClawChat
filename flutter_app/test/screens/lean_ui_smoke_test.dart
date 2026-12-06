import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:clawchat/app.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/models/workspace.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/browser_screen.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/chat_sessions_screen.dart';
import 'package:clawchat/screens/mermaid_preview_screen.dart';
import 'package:clawchat/screens/model_api_settings_screen.dart';
import 'package:clawchat/screens/schedules_screen.dart';
import 'package:clawchat/screens/settings_screen.dart';
import 'package:clawchat/screens/workspace_browser_screen.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/memory_service.dart';
import 'package:clawchat/services/memory_trust_store.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/workspace_file_service.dart';
import 'package:clawchat/services/workspace_git_service.dart';
import 'package:clawchat/widgets/claw_brand_mark.dart';
import 'package:clawchat/widgets/code_block.dart';
import 'package:clawchat/widgets/math_renderer.dart';
import 'package:clawchat/widgets/tool_call_card.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_ui_smoke_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ChatProvider>.value(value: provider),
        ChangeNotifierProvider<BrowserService>.value(
          value: provider.browserService,
        ),
      ],
      child: MaterialApp(
        builder: (context, inner) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
          ),
          child: inner ?? const SizedBox.shrink(),
        ),
        home: child,
      ),
    );
  }

  testWidgets('ChatScreen renders pocket-agent welcome starters, brand mark, and quick tools', (tester) async {
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    expect(find.byType(ClawBrandMark), findsOneWidget);
    expect(find.text('口袋本地 Agent'), findsOneWidget);
    expect(find.text('浏览器自动化'), findsOneWidget);
    expect(find.text('内置浏览器'), findsOneWidget);
    expect(find.text('Linux 终端'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('BrowserScreen renders clean idle launcher without requiring native WebView', (tester) async {
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const BrowserScreen()));
    await tester.pumpAndSettle();

    expect(find.text('内置 Agent 浏览器'), findsOneWidget);
    expect(find.text('Hacker News'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen renders cleanly with zero overflow on narrow 353dp cover screen at 1.3x scale', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(provider, const SettingsScreen(), textScale: 1.3),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-dual-column')), findsNothing);
    expect(find.byKey(const ValueKey('settings-model-entry')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-skills-entry')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-permissions-entry')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings-environment-entry')), findsOneWidget);

    final appearanceEntry =
        find.byKey(const ValueKey('settings-appearance-entry'));
    await tester.scrollUntilVisible(appearanceEntry, 250);
    await tester.ensureVisible(appearanceEntry);
    await tester.pumpAndSettle();
    expect(appearanceEntry, findsOneWidget);

    // Open Level-2 Appearance subpage and verify controls render cleanly at 1.3x.
    await tester.tap(appearanceEntry);
    await tester.pumpAndSettle();
    expect(find.text('主题外观'), findsOneWidget);
    expect(find.text('字体缩放'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen automatically splits into two parallel columns on unfolded 718dp foldable', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(718.67, 781.33);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-dual-column')), findsOneWidget);
    final leftHeader = tester.getTopLeft(find.text('核心配置'));
    final rightHeader = tester.getTopLeft(find.text('能力与安全'));
    expect(rightHeader.dx, greaterThan(leftHeader.dx + 200));
    expect(tester.takeException(), isNull);
  });

  testWidgets('ResponsiveHomeShell transitions seamlessly from 353dp folded to 718dp unfolded dual-pane', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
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

    // Folded cover screen: single pane ChatScreen only.
    expect(find.byKey(const ValueKey('responsive-dual-pane-shell')), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byType(ChatSessionsScreen), findsNothing);

    // Unfold to Honor Magic V2 inner screen (718.67 x 781.33 dp): automatic side-by-side!
    tester.view.physicalSize = const Size(718.67, 781.33);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('responsive-dual-pane-shell')), findsOneWidget);
    expect(find.byType(ChatSessionsScreen), findsOneWidget);
    expect(find.byType(ChatScreen), findsOneWidget);

    final sidebarRect = tester.getRect(find.byType(ChatSessionsScreen));
    final chatRect = tester.getRect(find.byType(ChatScreen));
    expect(chatRect.left, greaterThanOrEqualTo(sidebarRect.right));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'ResponsiveHomeShell unfolded sidebar defaults open, collapses to full-width chat, preserves draft, shows status badge when collapsed, and re-expands cleanly',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(718.67, 781.33);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final provider = (await tester.runAsync(() async {
        final p = await buildReadyProvider();
        await p.createNewSession(reuseEmpty: false);
        return p;
      }))!;
      addTearDown(provider.dispose);

      // Simulate another session waiting on tool approval so we can verify
      // the attention badge visibility across expanded vs collapsed states.
      final secondSession = provider.sessions.firstWhere(
        (s) => s.id != provider.currentSessionId,
      );
      final approvalFuture = provider.requestToolApprovalForTesting(
        const ToolApprovalRequest(
          toolName: 'write_file',
          arguments: {'path': 'report.md'},
          risk: ToolRisk.dangerous,
          operationId: 'op-collapse-badge-1',
        ),
        sessionId: secondSession.id,
        sessionTitle: secondSession.title,
      );

      await tester.pumpWidget(
        wrapWithProviders(provider, const ResponsiveHomeShell()),
      );
      await tester.pumpAndSettle();

      // 1) Expanded by default on unfolded foldable.
      expect(
        find.byKey(const ValueKey('responsive-dual-pane-shell')),
        findsOneWidget,
      );
      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      final toggleBtn = find.byKey(const ValueKey('chat-sidebar-toggle-button'));
      expect(toggleBtn, findsOneWidget);
      expect(
        tester.widget<IconButton>(toggleBtn).tooltip,
        '收起会话列表',
      );
      // Badge is omitted while the sidebar itself already displays active groups.
      expect(
        find.byKey(const ValueKey('chat-drawer-status-badge')),
        findsNothing,
      );

      final initialChatRect = tester.getRect(find.byType(ChatScreen));
      expect(initialChatRect.left, greaterThan(240));
      expect(initialChatRect.width, lessThan(500));

      // Type a draft in the chat composer to verify it survives collapse/expand.
      final chatComposer = find.descendant(
        of: find.byType(ChatScreen),
        matching: find.byType(TextField),
      );
      await tester.enterText(chatComposer, '保留宽屏草稿');
      await tester.pump();

      // 2) Tap collapse -> verify mid-animation has zero overflow, then settle.
      await tester.tap(toggleBtn);
      await tester.pump(const Duration(milliseconds: 90));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();

      // Sidebar is fully retracted; ChatScreen spans the entire 718.67dp width.
      expect(find.byType(ChatSessionsScreen), findsNothing);
      final fullWidthChatRect = tester.getRect(find.byType(ChatScreen));
      expect(fullWidthChatRect.left, closeTo(0.0, 0.5));
      expect(fullWidthChatRect.width, closeTo(718.67, 1.0));
      expect(
        tester.widget<IconButton>(toggleBtn).tooltip,
        '展开会话列表',
      );
      // Status badge surfaces on the collapsed toggle button so background
      // approvals / running tasks remain visible.
      expect(
        find.byKey(const ValueKey('chat-drawer-status-badge')),
        findsOneWidget,
      );
      // Draft text survived the layout transition intact.
      expect(
        tester.widget<TextField>(chatComposer).controller?.text,
        '保留宽屏草稿',
      );

      // 3) Fold to cover screen while collapsed -> uses normal mobile drawer,
      // then unfold again -> remembers collapsed full-width state.
      tester.view.physicalSize = const Size(353.3, 792.0);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('responsive-dual-pane-shell')),
        findsNothing,
      );
      expect(toggleBtn, findsNothing);
      expect(
        find.byKey(const ValueKey('chat-drawer-status-badge')),
        findsOneWidget,
      );

      tester.view.physicalSize = const Size(718.67, 781.33);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(
        tester.getRect(find.byType(ChatScreen)).width,
        closeTo(718.67, 1.0),
      );

      // 4) Tap expand -> sidebar glides back out and restores dual-pane.
      await tester.tap(toggleBtn);
      await tester.pump(const Duration(milliseconds: 90));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();

      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      final restoredSidebarRect = tester.getRect(
        find.byType(ChatSessionsScreen),
      );
      final restoredChatRect = tester.getRect(find.byType(ChatScreen));
      expect(restoredChatRect.left, greaterThanOrEqualTo(restoredSidebarRect.right));
      expect(
        tester.widget<IconButton>(toggleBtn).tooltip,
        '收起会话列表',
      );
      expect(
        find.byKey(const ValueKey('chat-drawer-status-badge')),
        findsNothing,
      );
      expect(
        tester.widget<TextField>(chatComposer).controller?.text,
        '保留宽屏草稿',
      );

      // 5) Rapid double-tap mid-animation and Ctrl+B shortcut stay clean.
      await tester.tap(toggleBtn);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(toggleBtn);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsNothing);

      provider.respondToToolApproval(false, sessionId: secondSession.id);
      expect(await approvalFuture, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ResponsiveHomeShell collapsible sidebar handles 600dp @ 1.3x scale, book-posture hinge, sidebar search focus, and reduced motion without overflow',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(600.0, 800.0);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final provider = (await tester.runAsync(buildReadyProvider))!;
      addTearDown(provider.dispose);

      // 1) Minimum dual-pane breakpoint (600dp) at 1.3x text scale.
      await tester.pumpWidget(
        wrapWithProviders(provider, const ResponsiveHomeShell(), textScale: 1.3),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsOneWidget);

      // Focus the sidebar search field, then collapse -> sidebar focus clears.
      final sidebarSearch = find.descendant(
        of: find.byType(ChatSessionsScreen),
        matching: find.byType(TextField),
      );
      await tester.tap(sidebarSearch);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, isNotNull);

      final toggleBtn = find.byKey(const ValueKey('chat-sidebar-toggle-button'));
      await tester.tap(toggleBtn);
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();

      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(tester.getRect(find.byType(ChatScreen)).width, closeTo(600.0, 1.0));
      expect(tester.takeException(), isNull);

      // 2) Book-posture vertical hinge (800x600 with 20dp hinge) + reduced motion.
      tester.view.physicalSize = const Size(800.0, 600.0);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ChatProvider>.value(value: provider),
            ChangeNotifierProvider<BrowserService>.value(
              value: provider.browserService,
            ),
          ],
          child: MaterialApp(
            builder: (context, inner) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: true,
                displayFeatures: const [
                  DisplayFeature(
                    bounds: Rect.fromLTWH(390, 0, 20, 600),
                    type: DisplayFeatureType.hinge,
                    state: DisplayFeatureState.postureFlat,
                  ),
                ],
              ),
              child: inner ?? const SizedBox.shrink(),
            ),
            home: const ResponsiveHomeShell(
              key: ValueKey('book-posture-shell'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Expanded by default with hinge gap between sidebar and chat.
      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      final hingeSidebarRect = tester.getRect(find.byType(ChatSessionsScreen));
      final hingeChatRect = tester.getRect(find.byType(ChatScreen));
      expect(hingeChatRect.left - hingeSidebarRect.right, closeTo(20.0, 1.0));

      // With disableAnimations: true, single tap collapses immediately to 800dp.
      await tester.tap(toggleBtn);
      await tester.pump();
      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(tester.getRect(find.byType(ChatScreen)).width, closeTo(800.0, 1.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Non-foldable phones keep exact single-pane drawer UX, avoid ghost drawer across portrait/landscape rotation, and handle landscape notch insets without overflow',
    (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390.0, 844.0);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final provider = (await tester.runAsync(() async {
        final p = await buildReadyProvider();
        await p.createNewSession(reuseEmpty: false);
        p.setVoiceConversationMode(true);
        return p;
      }))!;
      addTearDown(provider.dispose);

      // 1) Normal non-foldable phone portrait (390x844 @ 1.3x text scale + voice indicator).
      await tester.pumpWidget(
        wrapWithProviders(provider, const ResponsiveHomeShell(), textScale: 1.3),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('responsive-dual-pane-shell')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('chat-sidebar-toggle-button')),
        findsNothing,
      );
      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(find.byTooltip('会话列表'), findsOneWidget);

      // Ctrl+B is a no-op on single-pane phones.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsNothing);

      // Open drawer on portrait phone.
      await tester.tap(find.byTooltip('会话列表'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      expect(
        tester.state<ScaffoldState>(find.byType(Scaffold)).isDrawerOpen,
        isTrue,
      );

      // 2) Rotate to landscape WHILE drawer is open -> drawer closes cleanly,
      // embedded dual-pane appears without duplicate drawer.
      tester.view.physicalSize = const Size(844.0, 390.0);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('responsive-dual-pane-shell')),
        findsOneWidget,
      );
      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      expect(
        find.byKey(const ValueKey('chat-sidebar-toggle-button')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Rotate back to portrait -> drawer must stay CLOSED (no ghost reopen).
      tester.view.physicalSize = const Size(390.0, 844.0);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('responsive-dual-pane-shell')),
        findsNothing,
      );
      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(
        tester.state<ScaffoldState>(find.byType(Scaffold)).isDrawerOpen,
        isFalse,
      );
      expect(tester.takeException(), isNull);

      // Compact 320dp portrait phone @ 1.3x scale stays overflow-free.
      tester.view.physicalSize = const Size(320.0, 640.0);
      await tester.pumpAndSettle();
      expect(find.byTooltip('会话列表'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 3) Landscape non-foldable phone with 44dp left camera cutout (640x360 @ 1.3x).
      tester.view.physicalSize = const Size(640.0, 360.0);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ChatProvider>.value(value: provider),
            ChangeNotifierProvider<BrowserService>.value(
              value: provider.browserService,
            ),
          ],
          child: MaterialApp(
            builder: (context, inner) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
                padding: const EdgeInsets.only(left: 44.0, right: 16.0),
                viewPadding: const EdgeInsets.only(left: 44.0, right: 16.0),
              ),
              child: inner ?? const SizedBox.shrink(),
            ),
            home: const ResponsiveHomeShell(
              key: ValueKey('notched-landscape-shell'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Sidebar absorbs the 44dp left notch -> ChatScreen has 0 phantom left padding.
      expect(find.byType(ChatSessionsScreen), findsOneWidget);
      expect(
        MediaQuery.of(tester.element(find.byType(ChatScreen))).padding.left,
        closeTo(0.0, 0.1),
      );
      expect(tester.takeException(), isNull);

      // Collapse sidebar -> ChatScreen spans full 640dp and regains 44dp left notch padding.
      await tester.tap(find.byKey(const ValueKey('chat-sidebar-toggle-button')));
      await tester.pumpAndSettle();
      expect(find.byType(ChatSessionsScreen), findsNothing);
      expect(tester.getRect(find.byType(ChatScreen)).width, closeTo(640.0, 1.0));
      expect(
        MediaQuery.of(tester.element(find.byType(ChatScreen))).padding.left,
        closeTo(44.0, 0.1),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'WorkspaceImagePreview stays compact on narrow 320dp phone and expands smoothly on wide 718dp canvas',
    (tester) async {
      // Valid 1x1 PNG data URL (rendered inside an unconstrained aspect test container).
      const tinyPngDataUrl =
          'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2d8AAAAASUVORK5CYII=';
      const preview = WorkspaceImagePreview(
        image: ToolResultImage(
          ToolResultImageKind.data,
          tinyPngDataUrl,
        ),
      );

      // Narrow 320dp non-foldable phone column (288dp content width).
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 288, child: preview),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final narrowBox = tester.widget<ConstrainedBox>(
        find.descendant(
          of: find.byType(WorkspaceImagePreview),
          matching: find.byType(ConstrainedBox),
        ).first,
      );
      expect(narrowBox.constraints.maxWidth, closeTo(288.0, 0.5));
      expect(narrowBox.constraints.maxHeight, closeTo(280.0, 0.5));
      expect(tester.takeException(), isNull);

      // Wide 718dp unfolded canvas (686dp content width) -> expands to 680x420 cap.
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SizedBox(width: 686, child: preview),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final wideBox = tester.widget<ConstrainedBox>(
        find.descendant(
          of: find.byType(WorkspaceImagePreview),
          matching: find.byType(ConstrainedBox),
        ).first,
      );
      expect(wideBox.constraints.maxWidth, closeTo(680.0, 0.5));
      expect(wideBox.constraints.maxHeight, closeTo(420.0, 0.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('SettingsScreen with loaded skills and ModelApiSettingsScreen stay overflow-free at 718dp + 1.3x scale', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(718.67, 781.33);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      await p.importSkill(
        id: 'daily-brief',
        markdownContent:
            '---\nname: 每日简报助手\ndescription: 自动抓取日程、天气与关键技术新闻并生成简洁早报\n---\n\n## 步骤\n1. 读取日历\n',
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(provider, const SettingsScreen(), textScale: 1.3),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-dual-column')), findsOneWidget);
    // Level 1 shows concise skill count without dumping every skill inline.
    expect(find.textContaining('1 个技能'), findsOneWidget);
    expect(find.text('每日简报助手'), findsNothing);

    // Level 2 SkillsSettingsScreen shows full list and supports live search.
    await tester.tap(find.byKey(const ValueKey('settings-skills-entry')));
    await tester.pumpAndSettle();
    expect(find.text('每日简报助手'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('skills-search-field')),
      '简报',
    );
    await tester.pumpAndSettle();
    expect(find.text('每日简报助手'), findsOneWidget);
    Navigator.of(tester.element(find.text('本地 Skills 与密钥'))).pop();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(
      wrapWithProviders(provider, const ModelApiSettingsScreen(), textScale: 1.3),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Also stress test ResponsiveHomeShell unfolded at 1.3x text scale.
    await tester.pumpWidget(
      wrapWithProviders(provider, const ResponsiveHomeShell(), textScale: 1.3),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('responsive-dual-pane-shell')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ModelApiSettingsScreen handles long proxy-prefixed model names without overflow on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const longModelA =
        'company-ai-gateway/prod-region-us-east/anthropic/claude-sonnet-4-20250514-enterprise';
    const longModelB =
        'company-ai-gateway/prod-region-us-east/openai/gpt-5-codex-preview-2026-04';

    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          apiKey: 'sk-test-key',
          model: longModelA,
        ),
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(
        provider,
        ModelApiSettingsScreen(
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async =>
              const [longModelA, longModelB],
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap refresh icon to load the dropdown with long prefixed model IDs.
    final refreshBtn = find.byIcon(Icons.refresh).first;
    await tester.ensureVisible(refreshBtn);
    await tester.tap(refreshBtn);
    await tester.pumpAndSettle();

    expect(find.byType(DropdownButtonFormField<String>), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ModelApiSettingsScreen exposes Codex CLI mode with status panel and one-click install on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    CodexCliService.prootRunnerForTesting = (cmd, {int timeout = 30}) async =>
        'MISSING|aarch64||\n';
    addTearDown(() {
      CodexCliService.prootRunnerForTesting = null;
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(provider, const ModelApiSettingsScreen()),
    );
    await tester.pumpAndSettle();

    final codexSegment = find.text('Codex CLI');
    await tester.ensureVisible(codexSegment);
    await tester.tap(codexSegment);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('codex-cli-status-panel')), findsOneWidget);
    expect(find.byKey(const ValueKey('codex-cli-install-button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('One proxy profile supports configuring and switching multiple models in settings and chat picker', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const mClaude = 'corp-proxy/claude-sonnet-4';
    const mGemini = 'corp-proxy/gemini-2.5-pro';
    const mDeepSeek = 'corp-proxy/deepseek-r1';

    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          name: '公司统一代理',
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: 'sk-corp-key',
          baseUrl: 'https://proxy.corp.internal/v1',
          model: mClaude,
          savedModels: const [mClaude],
        ),
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    // 1) Open ModelApiSettingsScreen and attach multiple models under one proxy.
    await tester.pumpWidget(
      wrapWithProviders(
        provider,
        ModelApiSettingsScreen(
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async =>
              const [mClaude, mGemini, mDeepSeek],
        ),
      ),
    );
    await tester.pumpAndSettle();

    final manageBtn = find.byKey(const ValueKey('manage-profile-models-button'));
    await tester.ensureVisible(manageBtn);
    await tester.tap(manageBtn);
    await tester.pumpAndSettle();

    // Select Gemini & DeepSeek in the searchable dialog.
    await tester.tap(find.text(mGemini));
    await tester.pumpAndSettle();
    await tester.tap(find.text(mDeepSeek));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('multi-model-confirm-button')));
    await tester.pumpAndSettle();

    expect(
      provider.activeProfile.selectableModels,
      containsAll(<String>[mClaude, mGemini, mDeepSeek]),
    );
    expect(tester.takeException(), isNull);

    // 2) Switch models under the same proxy directly from ChatScreen's picker.
    provider.currentSession!.codexThreadId = 'thr_old';
    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.text(mClaude));
    await tester.pumpAndSettle();

    expect(find.text(mGemini), findsOneWidget);
    expect(find.text(mDeepSeek), findsOneWidget);

    await tester.tap(find.text(mGemini));
    await tester.pumpAndSettle();

    expect(provider.currentModelLabel, mGemini);
    expect(provider.activeProfile.model, mGemini);
    expect(provider.currentSession!.codexThreadId, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ModelApiSettingsScreen configures multimodal models without overflow on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          name: '公司代理',
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: 'sk-corp-media',
          baseUrl: 'https://proxy.corp.internal/v1',
          model: 'deepseek-chat',
        ),
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(
        provider,
        ModelApiSettingsScreen(
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async =>
              const [
            'deepseek-chat',
            'gemini-3-pro-image',
            'gpt-image-2',
            'qwen/qwen-audio-3.1-tts-plus',
            'elevenlabs/scribe_v2',
            'doubao-seedance-2-0-260128',
          ],
        ),
        textScale: 1.2,
      ),
    );
    await tester.pumpAndSettle();

    final imageRow = find.byKey(const ValueKey('media-row-image'));
    await tester.scrollUntilVisible(
      imageRow,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(imageRow);
    await tester.pumpAndSettle();

    // Recommended image category should show gpt-image-2 and gemini-3-pro-image.
    expect(find.text('gpt-image-2'), findsOneWidget);
    expect(find.text('gemini-3-pro-image'), findsOneWidget);
    await tester.tap(find.text('gpt-image-2'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('gemini-3-pro-image'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('media-model-confirm-button')));
    await tester.pumpAndSettle();

    expect(
      provider.prefs.imageGenModels,
      ['gpt-image-2', 'gemini-3-pro-image'],
    );
    expect(provider.prefs.imageGenModel, 'gpt-image-2');

    // Tap backup chip to promote it to default model.
    await tester.tap(find.text('gemini-3-pro-image'));
    await tester.pumpAndSettle();
    expect(provider.prefs.imageGenModel, 'gemini-3-pro-image');
    expect(
      provider.prefs.imageGenModels,
      ['gemini-3-pro-image', 'gpt-image-2'],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('dark-mode user bubble uses calm slate fill and visible selection highlight', (tester) async {
    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      p.currentSession!.messages.add(
        ChatMessage(
          role: 'user',
          content: [TextContent('测试深色模式气泡与选字复制')],
        ),
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ChatProvider>.value(value: provider),
          ChangeNotifierProvider<BrowserService>.value(
            value: provider.browserService,
          ),
        ],
        child: MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const ChatScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bubbleFinder = find.byKey(const ValueKey('user-message-bubble'));
    expect(bubbleFinder, findsOneWidget);
    final container = tester.widget<Container>(bubbleFinder);
    final decoration = container.decoration! as BoxDecoration;
    expect(decoration.color, AppColors.darkUserBubble);

    final selectableFinder = find.descendant(
      of: bubbleFinder,
      matching: find.byType(SelectableText),
    );
    expect(selectableFinder, findsOneWidget);
    final selCtx = tester.element(selectableFinder);
    expect(
      Theme.of(selCtx).textSelectionTheme.selectionColor,
      AppColors.darkSelection,
    );
    expect(
      Theme.of(selCtx).textSelectionTheme.selectionColor,
      isNot(decoration.color),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('CodeBlock toggles word wrap and renders diff syntax lines cleanly', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 340,
            child: CodeBlock(
              language: 'diff',
              code: '@@ -1,2 +1,2 @@\n-old line value\n+new line value that is moderately long',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(SingleChildScrollView), findsOneWidget);
    final wrapToggle = find.byKey(const ValueKey('code-block-wrap-toggle'));
    expect(wrapToggle, findsOneWidget);

    await tester.tap(wrapToggle);
    await tester.pumpAndSettle();

    // Once wrapped, horizontal SingleChildScrollView is no longer used.
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen auto-collapses completed multi-tool turns and expands on tap', (tester) async {
    final provider = (await tester.runAsync(() async {
      final p = await buildReadyProvider();
      p.currentSession!.messages.addAll([
        ChatMessage(role: 'user', content: [TextContent('帮我查下状态')]),
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(id: 't1', name: 'bash', input: const {'command': 'ls'}),
            ToolUseContent(id: 't2', name: 'read_file', input: const {'path': '/root/workspace/a.txt'}),
            TextContent('已检查完毕'),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(toolUseId: 't1', output: 'a.txt'),
            ToolResultContent(toolUseId: 't2', output: 'hello'),
          ],
        ),
      ]);
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    final summaryBar = find.byKey(const ValueKey('collapsed-tool-steps'));
    expect(summaryBar, findsOneWidget);
    expect(find.textContaining('已完成 2 步操作'), findsOneWidget);
    expect(find.byType(ToolCallCard), findsNothing);

    await tester.tap(summaryBar);
    await tester.pumpAndSettle();

    expect(find.byType(ToolCallCard), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen switches between the 2 accent themes and opens diagnostics sheet', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'readDiagLog') return 'codex_diag sample line';
      return null;
    });
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      themeAccentNotifier.value = PreferencesService.themeAccentMistBlue;
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    // Open Level-2 EnvironmentSettingsScreen -> Diagnostics sheet.
    await tester.tap(find.byKey(const ValueKey('settings-environment-entry')));
    await tester.pumpAndSettle();

    final diagEntry = find.byKey(const ValueKey('settings-diagnostics-entry'));
    await tester.scrollUntilVisible(diagEntry, 250);
    await tester.ensureVisible(diagEntry);
    await tester.pumpAndSettle();
    await tester.tap(diagEntry);
    await tester.pumpAndSettle();

    expect(find.text('脱敏诊断快照'), findsOneWidget);
    expect(find.textContaining('codex_diag sample line'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
    Navigator.of(tester.element(find.text('脱敏诊断快照'))).pop();
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('Linux 沙箱与数据'))).pop();
    await tester.pumpAndSettle();

    // Open Level-2 AppearanceSettingsScreen -> Accent toggle.
    final appearanceEntry =
        find.byKey(const ValueKey('settings-appearance-entry'));
    await tester.scrollUntilVisible(appearanceEntry, 250);
    await tester.ensureVisible(appearanceEntry);
    await tester.pumpAndSettle();
    await tester.tap(appearanceEntry);
    await tester.pumpAndSettle();

    final accentToggle = find.byKey(const ValueKey('settings-theme-accent-segmented'));
    expect(accentToggle, findsOneWidget);
    expect(find.text('雾蓝'), findsOneWidget);
    expect(find.text('石墨'), findsOneWidget);

    await tester.tap(find.text('石墨'));
    await tester.pumpAndSettle();
    expect(provider.prefs.themeAccent, PreferencesService.themeAccentGraphite);
    expect(themeAccentNotifier.value, PreferencesService.themeAccentGraphite);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen manages encrypted environment variables for skills on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('settings-skills-entry')));
    await tester.pumpAndSettle();

    final envEntry = find.byKey(const ValueKey('settings-env-vars-entry'));
    await tester.ensureVisible(envEntry);
    await tester.pumpAndSettle();
    await tester.tap(envEntry);
    await tester.pumpAndSettle();

    expect(find.text('暂无环境变量'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('env-vars-add-button')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('env-var-name-field')),
      'JIRA_API_TOKEN',
    );
    await tester.enterText(
      find.byKey(const ValueKey('env-var-value-field')),
      'secret_jira_value_123',
    );
    await tester.tap(find.byKey(const ValueKey('env-var-save-button')));
    await tester.pumpAndSettle();

    expect(provider.prefs.envVars['JIRA_API_TOKEN'], 'secret_jira_value_123');
    expect(find.text('JIRA_API_TOKEN'), findsOneWidget);
    expect(find.text('••••••'), findsOneWidget);
    // Secret value must never appear in the UI list.
    expect(find.textContaining('secret_jira_value_123'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('env-var-delete-JIRA_API_TOKEN')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();

    expect(provider.prefs.envVars.containsKey('JIRA_API_TOKEN'), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen displays battery optimization status and requests exemption on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var isOptimized = true;
    var requestCount = 0;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'isBatteryOptimized') return isOptimized;
      if (call.method == 'requestBatteryOptimization') {
        requestCount++;
        isOptimized = false;
        return true;
      }
      return null;
    });
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('settings-permissions-entry')));
    await tester.pumpAndSettle();

    final batteryEntry =
        find.byKey(const ValueKey('settings-battery-optimization-entry'));
    await tester.scrollUntilVisible(batteryEntry, 250);
    await tester.ensureVisible(batteryEntry);
    await tester.pumpAndSettle();

    expect(find.text('后台运行保活（忽略电池优化）'), findsOneWidget);
    expect(find.textContaining('受系统省电限制'), findsOneWidget);

    await tester.tap(batteryEntry);
    await tester.pumpAndSettle();

    expect(requestCount, 1);
    expect(find.textContaining('已设为无限制'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen import skill dialog validates inline and infers Skill ID from frontmatter on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('settings-skills-entry')));
    await tester.pumpAndSettle();

    final importBtn = find.byKey(const ValueKey('skills-import-button'));
    await tester.tap(importBtn);
    await tester.pumpAndSettle();

    // Entering an invalid ID shows a Chinese inline error inside the dialog.
    await tester.enterText(
      find.byKey(const ValueKey('import-skill-id-field')),
      '中文非法!!',
    );
    await tester.tap(find.byKey(const ValueKey('import-skill-save-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('import-skill-error-text')), findsOneWidget);

    // Clearing the ID field falls back to frontmatter `name: my-skill` and saves cleanly.
    await tester.enterText(
      find.byKey(const ValueKey('import-skill-id-field')),
      '',
    );
    await tester.tap(find.byKey(const ValueKey('import-skill-save-button')));
    for (var i = 0;
        i < 60 &&
            (!provider.skills.any((s) => s.id == 'my-skill') ||
                find
                    .byKey(const ValueKey('import-skill-save-button'))
                    .evaluate()
                    .isNotEmpty);
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pumpAndSettle();
    }
    await tester.pumpAndSettle();

    expect(provider.skills.any((s) => s.id == 'my-skill'), isTrue);
    expect(find.byKey(const ValueKey('import-skill-save-button')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen always displays mic button and supports system speech recognition with setup fallback on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var speechUnavailable = false;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'startSpeechRecognition') {
        if (speechUnavailable) {
          throw PlatformException(
            code: 'SPEECH_UNAVAILABLE',
            message: 'No speech recognition available',
          );
        }
        return '帮我总结今天的待办事项';
      }
      return null;
    });
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    // Even without an STT API model configured, the mic button is visible.
    expect(provider.prefs.sttModel, isEmpty);
    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    final voiceBtn = find.byKey(const ValueKey('composer-voice-button'));
    expect(voiceBtn, findsOneWidget);

    await tester.tap(voiceBtn);
    await tester.pumpAndSettle();

    expect(find.text('帮我总结今天的待办事项'), findsOneWidget);
    expect(
      provider.draftForSession(provider.currentSessionId!),
      '帮我总结今天的待办事项',
    );

    // Clear draft so right capsule button returns to mic, then test fallback
    // when system speech recognition is unavailable.
    await tester.enterText(find.byType(TextField).last, '');
    await tester.pumpAndSettle();
    speechUnavailable = true;
    await tester.tap(voiceBtn);
    await tester.pumpAndSettle();

    expect(find.textContaining('语音转写模型'), findsOneWidget);
    expect(find.text('去配置'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatSessionsScreen groups sessions into 需要你 / 运行中 / 最近 with inline approve and stop actions', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(290.0, 792.0);
    final runningController = StreamController<AgentEvent>();
    final provider = (await tester.runAsync(() async {
      final p = ChatProvider(
        draftStore: DraftStore(storage: _MemDraftStorage()),
        skillService: SkillService(
          userSkillsDirProvider: () async =>
              Directory('${tempDir.path}/skills')..createSync(recursive: true),
          extraScanDirsProvider: () async => const [],
          assetLoader: (_) async => throw StateError('skip'),
        ),
        codexRunnerFactory: () => _HoldCodexRunner(runningController),
      );
      await p.init();
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: '',
          baseUrl: '',
        ),
      );
      return p;
    }))!;
    addTearDown(() {
      if (!runningController.isClosed) runningController.close();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    final sApprove = provider.currentSession!;
    await tester.runAsync(() => provider.renameSession(sApprove.id, '待审批任务'));
    final sRun = (await tester.runAsync(() => provider.createNewSession(reuseEmpty: false)))!;
    await tester.runAsync(() => provider.renameSession(sRun.id, '后台编译'));
    final sRecent = (await tester.runAsync(() => provider.createNewSession(reuseEmpty: false)))!;
    await tester.runAsync(() => provider.renameSession(sRecent.id, '日常问答'));

    // Trigger pending approval on sApprove and running stream on sRun.
    final approvalFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git status'},
        risk: ToolRisk.dangerous,
        operationId: 'op-sidebar-1',
      ),
      sessionId: sApprove.id,
      sessionTitle: '待审批任务',
    );
    provider.selectSession(sRun.id);
    late Future<void> sendFuture;
    await tester.runAsync(() async {
      sendFuture = provider.sendMessage('编译项目');
      for (var i = 0;
          i < 300 &&
              (!runningController.hasListener ||
                  !provider.isSessionRunning(sRun.id));
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(runningController.hasListener, isTrue);
    expect(provider.isSessionRunning(sRun.id), isTrue);

    await tester.pumpWidget(
      wrapWithProviders(
        provider,
        const Scaffold(body: ChatSessionsScreen(embedded: true)),
      ),
    );
    await tester.pump();

    expect(find.byKey(const ValueKey('sessions-group-needs-you')), findsOneWidget);
    expect(find.byKey(const ValueKey('sessions-group-running')), findsOneWidget);
    expect(find.byKey(const ValueKey('sessions-group-recent')), findsOneWidget);
    expect(find.byKey(ValueKey('sidebar-approve-${sApprove.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('sidebar-stop-${sRun.id}')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Inline approve resolves pending approval directly from sidebar.
    await tester.tap(find.byKey(ValueKey('sidebar-approve-${sApprove.id}')));
    await tester.pump();
    expect(await approvalFuture, isTrue);
    expect(provider.pendingApprovalForSession(sApprove.id), isNull);

    // Inline stop cancels running session directly from sidebar.
    await tester.tap(find.byKey(ValueKey('sidebar-stop-${sRun.id}')));
    await tester.pump();
    await tester.runAsync(
      () => sendFuture.timeout(const Duration(seconds: 5)),
    );
    expect(provider.isSessionRunning(sRun.id), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen supports context breakdown, HTML/localhost preview chips, message fork, voice toggle, and bash allow-prefix', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    final session = provider.currentSession!;
    session.title = '前端调试';
    session.messages.addAll([
      ChatMessage(role: 'user', content: [TextContent('生成报告并起服务')]),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent(
            '已生成 /root/workspace/report.html ，服务已启动在 http://localhost:8080/app',
          ),
        ],
        inputTokens: 2000,
        outputTokens: 300,
        cacheReadInputTokens: 1600,
      ),
    ]);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    // One-tap preview chips for local HTML and localhost URL appear cleanly.
    expect(find.text('预览 report.html'), findsOneWidget);
    expect(find.text('打开 localhost:8080/app'), findsOneWidget);

    // Toggle voice conversation mode from AppBar overflow menu.
    await tester.tap(find.byKey(const ValueKey('chat-more-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-voice-conversation-toggle')));
    await tester.pumpAndSettle();
    expect(provider.voiceConversationMode, isTrue);
    expect(find.byKey(const ValueKey('chat-voice-active-indicator')), findsOneWidget);

    // Open model picker and check context composition + Prompt Cache hit %.
    await tester.tap(find.text(provider.currentModelLabel));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('model-picker-context-breakdown')), findsOneWidget);
    expect(find.textContaining('Prompt Cache 命中 80%'), findsOneWidget);
    expect(tester.takeException(), isNull);
    Navigator.of(tester.element(find.byKey(const ValueKey('model-picker-context-breakdown')))).pop();
    await tester.pumpAndSettle();

    // Fork from assistant turn creates an independent branch session.
    final forkBtn = find.byKey(const ValueKey('fork-message-1'));
    await tester.ensureVisible(forkBtn);
    await tester.tap(forkBtn);
    await tester.pumpAndSettle();
    expect(provider.sessions, hasLength(2));
    expect(provider.currentSession!.title, '前端调试 (分支)');
    expect(provider.currentSession!.parentSessionId, session.id);

    // Tool approval banner for safe bash command offers "始终允许 git".
    final approvalFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git status -sb'},
        risk: ToolRisk.dangerous,
        operationId: 'op-git-1',
      ),
      sessionId: provider.currentSessionId,
    );
    await tester.pumpAndSettle();
    final allowPrefixBtn = find.byKey(const ValueKey('approval-allow-prefix-button'));
    expect(allowPrefixBtn, findsOneWidget);
    expect(find.text('始终允许 git'), findsOneWidget);
    await tester.tap(allowPrefixBtn);
    await tester.pumpAndSettle();
    expect(await approvalFuture, isTrue);
    expect(provider.bashCommandAllowPrefixes, contains('git'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('SettingsScreen manages bash allow prefixes and local memories with undo on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final virtualFiles = <String, String>{};
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      switch (call.method) {
        case 'readRootfsFile':
          return virtualFiles[args['path']?.toString()];
        case 'writeRootfsFile':
          virtualFiles[args['path'].toString()] = args['content'].toString();
          return true;
        case 'deleteRootfsFile':
          virtualFiles.remove(args['path']?.toString());
          return true;
      }
      return null;
    });
    MemoryService.resetForTesting();
    MemoryService.setTrustStoreForTesting(_MemTrustStore());

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      MemoryService.resetForTesting();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    // 1) Manage allowed bash prefixes in Level-2 PermissionsSettingsScreen.
    await tester.tap(find.byKey(const ValueKey('settings-permissions-entry')));
    await tester.pumpAndSettle();

    final prefixEntry = find.byKey(const ValueKey('settings-bash-allow-prefixes-entry'));
    await tester.scrollUntilVisible(
      prefixEntry,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(prefixEntry);
    await tester.pumpAndSettle();
    await tester.tap(prefixEntry);
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const ValueKey('bash-prefix-input')), 'pytest');
    await tester.tap(find.byKey(const ValueKey('bash-prefix-add-button')));
    await tester.pumpAndSettle();
    expect(provider.bashCommandAllowPrefixes, contains('pytest'));
    expect(find.byKey(const ValueKey('allowed-bash-prefix-pytest')), findsOneWidget);
    Navigator.of(tester.element(find.byKey(const ValueKey('bash-prefix-input')))).pop();
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('权限、审批与保活'))).pop();
    await tester.pumpAndSettle();

    // 2) Manage local memories (add -> delete -> undo) in Level-2 EnvironmentSettingsScreen.
    await tester.tap(find.byKey(const ValueKey('settings-environment-entry')));
    await tester.pumpAndSettle();

    final memEntry = find.byKey(const ValueKey('settings-memory-manager-entry'));
    await tester.scrollUntilVisible(
      memEntry,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(memEntry);
    await tester.pumpAndSettle();
    await tester.tap(memEntry);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('memory-manager-input')),
      '喜欢简洁的中文回答',
    );
    await tester.tap(find.byKey(const ValueKey('memory-manager-add-button')));
    await tester.pumpAndSettle();
    expect(find.text('喜欢简洁的中文回答'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('memory-delete-0')));
    await tester.pumpAndSettle();
    expect(find.text('喜欢简洁的中文回答'), findsNothing);
    expect(find.byKey(const ValueKey('memory-manager-undo-button')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('memory-manager-undo-button')));
    await tester.pumpAndSettle();
    expect(find.text('喜欢简洁的中文回答'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ModelApiSettingsScreen configures auxModel and fallbackModels without overflow on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(
      wrapWithProviders(provider, const ModelApiSettingsScreen()),
    );
    await tester.pumpAndSettle();

    final auxField = find.byKey(const ValueKey('aux-model-field'));
    await tester.scrollUntilVisible(
      auxField,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(auxField, 'gpt-4o-mini');
    await tester.enterText(
      find.byKey(const ValueKey('fallback-models-field')),
      'deepseek-chat, claude-3-5-haiku',
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    expect(provider.prefs.auxModel, 'gpt-4o-mini');
    expect(
      provider.prefs.fallbackModels,
      ['deepseek-chat', 'claude-3-5-haiku'],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('v3.4.0 ChatScreen outline, compaction marker, export, quick templates (append only), handoff banner, math & tool duration on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    const nativeChannel = MethodChannel('com.anka.clawbot/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? exportedPath;
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      if (call.method == 'writeRootfsFile') {
        final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
        exportedPath = args['path']?.toString();
        return true;
      }
      return null;
    });

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(() {
      messenger.setMockMethodCallHandler(nativeChannel, null);
      if (provider.browserService.isAwaitingHumanHandoff) {
        provider.browserService.completeHumanHandoff(handedBack: false);
      }
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    final session = provider.currentSession!;
    session.title = '长对话测试';
    session.contextSummary = ContextSummary(
      version: 1,
      text: '早期上下文摘要',
      coveredMessageCount: 2,
      coveredDigest: 'd1',
      sourceEstimatedTokens: 1000,
      summaryEstimatedTokens: 120,
      createdAt: DateTime(2026, 11, 30, 8, 0),
      updatedAt: DateTime(2026, 11, 30, 8, 0),
    );
    session.messages.addAll([
      ChatMessage(
        role: 'user',
        content: [TextContent('第一轮：查看公式')],
        timestamp: DateTime(2026, 11, 30, 8, 1),
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('质能方程：\n\n\$\$E = mc^2\$\$\n\n以及行内 \$\\alpha + \\beta\$'),
        ],
        timestamp: DateTime(2026, 11, 30, 8, 2),
      ),
      ChatMessage(
        role: 'user',
        content: [TextContent('第二轮：跑两个工具')],
        timestamp: DateTime(2026, 11, 30, 8, 5),
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(id: 'dur-1', name: 'bash', input: const {'command': 'ls'}),
          ToolUseContent(id: 'dur-2', name: 'read_file', input: const {'path': '/root/workspace/a.txt'}),
          TextContent('工具执行完成'),
        ],
        timestamp: DateTime(2026, 11, 30, 8, 6),
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 'dur-1', output: 'a.txt', durationMs: 420),
          ToolResultContent(toolUseId: 'dur-2', output: 'hello', durationMs: 1380),
        ],
      ),
    ]);

    // Trigger human handoff banner on BrowserService.
    final handoffFuture =
        provider.browserService.requestHumanHandoff(reason: '请完成账号登录');

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    // 1) Browser handoff banner appears in ChatScreen.
    expect(find.byKey(const ValueKey('chat-browser-handoff-banner')), findsOneWidget);
    expect(find.text('请完成账号登录'), findsOneWidget);
    provider.browserService.completeHumanHandoff(handedBack: true);
    expect(await handoffFuture, isTrue);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-browser-handoff-banner')), findsNothing);

    // 2) MathFormulaBlock and collapsed tool duration (420 + 1380 = 1.8s) render cleanly.
    expect(find.byType(MathFormulaBlock), findsOneWidget);
    expect(find.textContaining('1.8s'), findsOneWidget);

    // 3) Expand tool group -> individual duration pill displays.
    await tester.tap(find.byKey(const ValueKey('collapsed-tool-steps')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('tool-duration-dur-1')), findsOneWidget);
    expect(find.text('420ms'), findsOneWidget);

    // 4) Open AppBar more menu -> Message Outline shows compaction marker and floors.
    await tester.tap(find.byKey(const ValueKey('chat-more-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-menu-outline')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chat-outline-sheet')), findsOneWidget);
    expect(find.byKey(const ValueKey('outline-compaction-marker')), findsOneWidget);
    expect(find.byKey(const ValueKey('outline-turn-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('outline-turn-2')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('outline-turn-0')));
    await tester.pumpAndSettle();

    // 5) Export conversation as Markdown.
    await tester.tap(find.byKey(const ValueKey('chat-more-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chat-menu-export-md')));
    for (var i = 0; i < 30 && exportedPath == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pumpAndSettle();
    }
    expect(exportedPath, isNotNull);
    expect(exportedPath, contains('/exports/'));
    expect(exportedPath, endsWith('.md'));

    // 6) Cindy-style wide capsule composer + contextual AI follow-up suggestion pill.
    ScaffoldMessenger.of(tester.element(find.byType(ChatScreen)))
        .clearSnackBars();
    await tester.pumpAndSettle();

    // Capsule keeps TextField generously wide and dead-center vertically aligned
    // with both + and mic buttons on 353dp screens.
    final textFieldRect = tester.getRect(find.byType(TextField).last);
    final attachRect =
        tester.getRect(find.byKey(const ValueKey('composer-attach-button')));
    final voiceRect =
        tester.getRect(find.byKey(const ValueKey('composer-voice-button')));
    expect(textFieldRect.width, greaterThanOrEqualTo(200));
    expect((attachRect.center.dy - textFieldRect.center.dy).abs(), lessThanOrEqualTo(1.0));
    expect((voiceRect.center.dy - textFieldRect.center.dy).abs(), lessThanOrEqualTo(1.0));
    expect((attachRect.center.dy - voiceRect.center.dy).abs(), lessThanOrEqualTo(0.5));
    expect(find.byKey(const ValueKey('composer-send-button')), findsNothing);
    expect(find.byKey(const ValueKey('composer-templates-button')), findsNothing);

    // Contextual AI suggestion floats above the capsule; tapping fills composer
    // WITHOUT auto-sending and morphs mic -> send button.
    final initialMessageCount = session.messages.length;
    provider.setFollowUpSuggestionsForTesting(
      session.id,
      const ['处理下下一个待办工单'],
    );
    await tester.pumpAndSettle();
    final suggestionPill = find.byKey(const ValueKey('followup-suggestion-0'));
    expect(suggestionPill, findsOneWidget);
    expect(find.text('处理下下一个待办工单'), findsOneWidget);

    await tester.tap(suggestionPill);
    await tester.pumpAndSettle();
    expect(session.messages.length, initialMessageCount);
    expect(find.byKey(const ValueKey('followup-suggestion-0')), findsNothing);
    final composerField = tester.widget<TextField>(find.byType(TextField).last);
    expect(composerField.controller?.text, '处理下下一个待办工单');
    expect(find.byKey(const ValueKey('composer-send-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('composer-voice-button')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WorkspaceBrowserScreen Git diff sheet, SchedulesScreen, SettingsScreen /sdcard switch & Mermaid CodeBlock preview work on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final tmpSchedDir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('claw_ui_sched_'),
    );
    final scheduleService = ScheduleService(
      storageDirProvider: () async => tmpSchedDir!,
    );
    final provider = (await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      final prefs = PreferencesService();
      await prefs.init();
      final tmp = await Directory.systemTemp.createTemp('claw_v340_ui_');
      final p = ChatProvider(
        prefs: prefs,
        draftStore: DraftStore(storage: _MemDraftStorage()),
        browserService: BrowserService(),
        skillService: SkillService(
          prefs: prefs,
          userSkillsDirProvider: () async =>
              Directory('${tmp.path}/skills')..createSync(recursive: true),
          extraScanDirsProvider: () async => const [],
          assetLoader: (_) async => throw StateError('skip'),
        ),
        scheduleService: scheduleService,
        enableScheduleTicker: false,
      );
      await p.init();
      return p;
    }))!;

    addTearDown(() async {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
      await tester.runAsync(() async {
        if (await tmpSchedDir!.exists()) {
          await tmpSchedDir.delete(recursive: true);
        }
      });
    });

    // 1) WorkspaceBrowserScreen Git status & diff sheet.
    final workspace = WorkspaceMetadata(
      id: 'ws-git',
      name: 'Demo Repo',
      rootPath: '/root/workspace',
    );
    final fakeGit = WorkspaceGitService(
      commandRunner: (_, {timeout = 15}) async => '''
__CLAW_GIT_BRANCH__
main
__CLAW_GIT_STATUS__
 M lib/app.dart
__CLAW_GIT_DIFF__
@@ -1,2 +1,2 @@
-old
+new
''',
    );
    final fakeFiles = WorkspaceFileService(
      workspace: workspace,
      list: ({
        required String path,
        required List<String> allowedRoots,
        required int maxEntries,
      }) async =>
          {
            'ok': true,
            'path': path,
            'entries': <Map<String, dynamic>>[],
            'truncated': false,
          },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: WorkspaceBrowserScreen(
          workspace: workspace,
          service: fakeFiles,
          gitService: fakeGit,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('workspace-git-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('workspace-git-sheet')), findsOneWidget);
    expect(find.textContaining('分支 main'), findsOneWidget);
    expect(find.byKey(const ValueKey('workspace-git-file-lib/app.dart')), findsOneWidget);
    expect(find.byType(CodeBlock), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 2) SchedulesScreen creates a scheduled task.
    await tester.pumpWidget(wrapWithProviders(provider, const SchedulesScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('schedules-add-button')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('schedule-title-input')),
      '每日早报',
    );
    await tester.enterText(
      find.byKey(const ValueKey('schedule-prompt-input')),
      '汇总今天的工作区待办',
    );
    await tester.tap(find.byKey(const ValueKey('schedule-save-button')));
    await tester.pumpAndSettle();
    for (var i = 0;
        i < 60 &&
            (find
                    .byKey(const ValueKey('schedule-save-button'))
                    .evaluate()
                    .isNotEmpty ||
                find.text('每日早报').evaluate().isEmpty);
        i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pumpAndSettle();
    }
    await tester.pumpAndSettle();
    expect(provider.scheduledTasks.length, 1);
    expect(find.text('每日早报'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 3) SettingsScreen opt-in /sdcard switch inside Level-2 EnvironmentSettingsScreen defaults to false and toggles cleanly.
    expect(provider.mountSharedStorage, isFalse);
    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-environment-entry')));
    await tester.pumpAndSettle();
    final mountTile =
        find.byKey(const ValueKey('settings-mount-shared-storage-tile'));
    await tester.scrollUntilVisible(
      mountTile,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(mountTile);
    await tester.pumpAndSettle();
    await tester.tap(mountTile);
    await tester.pumpAndSettle();
    expect(provider.mountSharedStorage, isTrue);
    expect(tester.takeException(), isNull);

    // 4) CodeBlock(language: 'mermaid') opens MermaidPreviewScreen diagram canvas.
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CodeBlock(
            language: 'mermaid',
            code: 'flowchart TD\n  A[Start] --> B[Finish]',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final previewBtn =
        find.byKey(const ValueKey('codeblock-mermaid-preview-button'));
    expect(previewBtn, findsOneWidget);
    await tester.tap(previewBtn);
    await tester.pumpAndSettle();
    expect(find.byType(MermaidPreviewScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('mermaid-diagram-canvas')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ChatScreen streams smoothly via streamingRevision with sticky auto-scroll and respects manual scroll-up',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 640.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final streamController = StreamController<AgentEvent>();
    addTearDown(() {
      if (!streamController.isClosed) streamController.close();
    });

    final provider = (await tester.runAsync(() async {
      final p = ChatProvider(
        draftStore: DraftStore(storage: _MemDraftStorage()),
        browserService: BrowserService(),
        skillService: SkillService(
          userSkillsDirProvider: () async =>
              Directory('${tempDir.path}/skills')..createSync(recursive: true),
          extraScanDirsProvider: () async => const [],
          assetLoader: (_) async => throw StateError('skip'),
        ),
        codexRunnerFactory: () => _HoldCodexRunner(streamController),
      );
      await p.init();
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: '',
          baseUrl: '',
        ),
      );
      return p;
    }))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    late Future<void> sendFuture;
    await tester.runAsync(() async {
      sendFuture = provider.sendMessage('列出全部项目');
      // Allow real disk saveSession I/O and CodexToolBridge startup to complete.
      for (var tries = 0; tries < 300 && !streamController.hasListener; tries++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(streamController.hasListener, isTrue);

    // Stream enough bullet lines to exceed viewport height.
    for (var i = 1; i <= 18; i++) {
      streamController.add(
        AgentTextDelta('- 项目第 $i 项：国内、海外、测试环境与渠道配置列表\n'),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pump(const Duration(milliseconds: 40));

    expect(find.byKey(const ValueKey('live-streaming-bubble')), findsOneWidget);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(100));
    // Sticky auto-scroll should keep viewport pinned right at the bottom.
    expect(
      scrollable.position.maxScrollExtent - scrollable.position.pixels,
      lessThanOrEqualTo(4.0),
    );

    // User manually drags upward to inspect earlier lines -> auto-scroll pauses.
    await tester.drag(find.byType(ListView), const Offset(0, 220));
    await tester.pump();
    final afterDragPixels = scrollable.position.pixels;
    expect(
      scrollable.position.maxScrollExtent - afterDragPixels,
      greaterThan(60),
    );

    // More streaming tokens arrive -> viewport must NOT yank user back down.
    for (var i = 19; i <= 24; i++) {
      streamController.add(
        AgentTextDelta('- 新增第 $i 项：追加说明与回归检查内容\n'),
      );
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pump(const Duration(milliseconds: 40));
    expect(
      scrollable.position.maxScrollExtent - scrollable.position.pixels,
      greaterThan(60),
    );

    await tester.runAsync(() async {
      streamController.add(AgentComplete('done'));
      await streamController.close();
      await sendFuture;
    });
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ChatScreen renders user image attachments, edit-resend, compact reasoning, coalesced multi-turn tools & distinct notices',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    // Minimal valid 1x1 transparent PNG.
    const png1x1Base64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    provider.currentSession!.messages.addAll([
      ChatMessage(
        role: 'user',
        content: [
          ImageContent(
            data: png1x1Base64,
            mediaType: 'image/png',
            filename: 'screen.png',
          ),
          TextContent('帮我看看这张截图'),
        ],
      ),
      // Two consecutive tool-only assistant turns should coalesce into one step group above final reply.
      ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(id: 'mt-1', name: 'bash', input: const {'command': 'ls'}),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [ToolResultContent(toolUseId: 'mt-1', output: 'ok', durationMs: 300)],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(id: 'mt-2', name: 'read_file', input: const {'path': '/root/workspace/a.txt'}),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [ToolResultContent(toolUseId: 'mt-2', output: 'done', durationMs: 700)],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent(
            '已经帮你核对完毕。',
            reasoningContent: '第一步检查目录，第二步读取文件内容并验证。',
          ),
        ],
        inputTokens: 125000,
        outputTokens: 1400,
      ),
      ChatMessage(
        role: 'assistant',
        content: [TextContent('主模型暂不可用，已自动切换备用模型继续')],
        isSystemNotice: true,
      ),
      ChatMessage(
        role: 'assistant',
        content: [TextContent('⚠️ 请求超时，请稍后重试')],
        isSystemNotice: true,
      ),
    ]);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    // 1) User image attachment renders inside user bubble.
    expect(find.byKey(const ValueKey('user-image-attachment-0-0')), findsOneWidget);

    // 2) Multi-turn tool steps coalesced into ONE collapsed summary bar with summed duration (1.0s).
    expect(find.byKey(const ValueKey('collapsed-tool-steps')), findsOneWidget);
    expect(find.textContaining('已完成 2 步操作'), findsOneWidget);
    expect(find.textContaining('1.0s'), findsOneWidget);

    // 3) Reasoning panel defaults to 1-line compact collapsed pill and expands on tap.
    final reasoningToggle =
        find.byKey(const ValueKey('reasoning-panel-compact-toggle'));
    expect(reasoningToggle, findsOneWidget);
    expect(find.textContaining('第一步检查目录'), findsNothing);
    await tester.tap(reasoningToggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('第一步检查目录'), findsOneWidget);

    // 4) Compact token formatting (125.0k↑ 1.4k↓ tok).
    expect(find.text('125.0k↑ 1.4k↓ tok'), findsOneWidget);

    // 5) Distinct info pill & red-tinted error notice with retry button.
    expect(find.byKey(const ValueKey('system-info-notice')), findsOneWidget);
    expect(find.byKey(const ValueKey('system-error-notice')), findsOneWidget);
    expect(find.byKey(const ValueKey('system-error-retry-button')), findsOneWidget);

    // 6) Quiet edit-resend button fills user text into composer.
    await tester.tap(find.byKey(const ValueKey('user-edit-0')));
    await tester.pumpAndSettle();
    final composerField = tester.widget<TextField>(find.byType(TextField));
    expect(composerField.controller?.text, '帮我看看这张截图');
    expect(tester.takeException(), isNull);
  });
}

class _HoldCodexRunner extends CodexCliRunner {
  _HoldCodexRunner(this._controller);
  final StreamController<AgentEvent> _controller;

  @override
  Stream<AgentEvent> run({
    required String prompt,
    required String model,
    required String apiKey,
    String baseUrl = '',
    int thinkingBudget = 0,
    String cwd = '/root/workspace',
    String? threadId,
    Map<String, String> envVars = const {},
    CodexToolBridge? toolBridge,
    void Function(String threadId)? onThreadId,
    String? codexHomeGuest,
  }) =>
      _controller.stream;

  @override
  void cancel() {
    if (!_controller.isClosed) _controller.close();
  }
}

class _MemTrustStore implements MemoryTrustStore {
  String? _data;

  @override
  Future<String?> read() async => _data;

  @override
  Future<void> write(String content) async => _data = content;

  @override
  Future<void> deleteLegacy() async {}
}
