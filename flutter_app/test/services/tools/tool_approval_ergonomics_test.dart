import 'dart:io';

import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/settings_subpages.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemoryDraftStorage implements DraftProtectedStorage {
  String? _value;

  @override
  Future<String?> read(String key) async => _value;

  @override
  Future<void> write(String key, String value) async => _value = value;

  @override
  Future<void> delete(String key) async => _value = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Map<String, String> secureStorage;
  late Directory tempDir;

  setUp(() async {
    secureStorage = {};
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_approval_test_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (_) async {
      return tempDir.path;
    });
    messenger.setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      final key = args['key']?.toString();
      switch (call.method) {
        case 'read':
          return key == null ? null : secureStorage[key];
        case 'write':
          if (key != null) secureStorage[key] = args['value']?.toString() ?? '';
          return null;
        case 'delete':
          if (key != null) secureStorage.remove(key);
          return null;
        case 'deleteAll':
          secureStorage.clear();
          return null;
        case 'readAll':
          return Map<String, String>.from(secureStorage);
      }
      return null;
    });
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<ChatProvider> buildProvider() async {
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      enableScheduleTicker: false,
    );
    await provider.init();
    return provider;
  }

  test('ToolRegistry.withDefaults assigns calm risk tiers for routine tools while keeping high-impact tools guarded', () async {
    final prefs = PreferencesService();
    await prefs.init();
    prefs.allowSms = true;
    prefs.allowAccessibilityUi = true;
    prefs.imageGenModel = 'img-1';
    prefs.ttsModel = 'tts-1';
    prefs.videoGenModel = 'vid-1';

    final registry = ToolRegistry.withDefaults(prefs: prefs);

    // Routine read-only / local-memory / media tools are safe (no prompts).
    for (final safeTool in [
      'read_file',
      'web_search',
      'web_fetch',
      'browser',
      'load_skill',
      'memory_get',
      'memory_write',
      'memory_delete',
      'generate_image',
      'text_to_speech',
      'generate_video',
    ]) {
      expect(
        registry.riskFor(safeTool),
        ToolRisk.safe,
        reason: '$safeTool should be ToolRisk.safe',
      );
    }

    // Workspace-scoped writes & moderate phone/env ops are moderate.
    for (final modTool in [
      'write_file',
      'set_env_var',
      'phone_read',
      'phone_act',
    ]) {
      expect(
        registry.riskFor(modTool),
        ToolRisk.moderate,
        reason: '$modTool should be ToolRisk.moderate',
      );
    }

    // Shell, external SMS/call, and cross-app UI control stay dangerous.
    for (final dangerTool in ['bash', 'phone_send', 'android_ui']) {
      expect(
        registry.riskFor(dangerTool),
        ToolRisk.dangerous,
        reason: '$dangerTool should stay ToolRisk.dangerous',
      );
    }
  });

  test('auto ("仅高危") mode honors session approval for dangerous tools while still prompting for phone_send', () async {
    final provider = await buildProvider();
    addTearDown(provider.dispose);
    final sid = provider.currentSessionId!;

    provider.setToolApprovalPolicy(PreferencesService.toolApprovalAuto);

    // Moderate write_file auto-approves without prompting in "仅高危".
    final writeApproved = await provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'write_file',
        arguments: {'path': '/root/workspace/a.py', 'content': 'print(1)'},
        risk: ToolRisk.moderate,
        operationId: 'op-write-1',
      ),
      sessionId: sid,
    );
    expect(writeApproved, isTrue);
    expect(provider.pendingApproval, isNull);

    // First bash prompts; approving with allowForSession remembers bash!
    final firstBash = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'python3 a.py'},
        risk: ToolRisk.dangerous,
        operationId: 'op-bash-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'bash');
    provider.respondToToolApproval(true, allowForSession: true, sessionId: sid);
    expect(await firstBash, isTrue);

    // Second bash in the SAME session must NOT prompt again in "仅高危"!
    final secondBash = await provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'python3 b.py'},
        risk: ToolRisk.dangerous,
        operationId: 'op-bash-2',
      ),
      sessionId: sid,
    );
    expect(secondBash, isTrue);
    expect(provider.pendingApproval, isNull);

    // phone_send NEVER remembers session even if allowForSession is passed.
    final firstSms = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'phone_send',
        arguments: {'action': 'sms', 'to': '10086'},
        risk: ToolRisk.dangerous,
        operationId: 'op-sms-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'phone_send');
    provider.respondToToolApproval(true, allowForSession: true, sessionId: sid);
    expect(await firstSms, isTrue);

    final secondSms = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'phone_send',
        arguments: {'action': 'sms', 'to': '10086'},
        risk: ToolRisk.dangerous,
        operationId: 'op-sms-2',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'phone_send');
    provider.respondToToolApproval(false, sessionId: sid);
    expect(await secondSms, isFalse);
  });

  test('sandbox_auto auto-approves bash/write_file, still guards phone_send/android_ui, and unblocks pending bash when switched mid-run', () async {
    final provider = await buildProvider();
    addTearDown(provider.dispose);
    final sid = provider.currentSessionId!;

    // Start in session_first with a pending bash approval.
    final pendingBash = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'python3 analyze.py'},
        risk: ToolRisk.dangerous,
        operationId: 'op-switch-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'bash');

    // Switching to sandbox_auto immediately approves the pending bash call.
    provider.setToolApprovalPolicy(PreferencesService.toolApprovalSandboxAuto);
    expect(await pendingBash, isTrue);
    expect(provider.pendingApproval, isNull);

    // Subsequent bash calls pass immediately without prompting.
    expect(
      await provider.requestToolApprovalForTesting(
        const ToolApprovalRequest(
          toolName: 'bash',
          arguments: {'command': 'cd /root/workspace && python3 next.py'},
          risk: ToolRisk.dangerous,
          operationId: 'op-switch-2',
        ),
        sessionId: sid,
      ),
      isTrue,
    );

    // android_ui still prompts in sandbox_auto (and honors session memory).
    final a11yFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'tap', 'x': 100, 'y': 200},
        risk: ToolRisk.dangerous,
        operationId: 'op-a11y-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'android_ui');
    provider.respondToToolApproval(true, allowForSession: true, sessionId: sid);
    expect(await a11yFuture, isTrue);

    // phone_send still prompts even in sandbox_auto.
    final smsFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'phone_send',
        arguments: {'action': 'call', 'to': '10086'},
        risk: ToolRisk.dangerous,
        operationId: 'op-call-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'phone_send');
    // Re-applying sandbox_auto must NOT auto-resolve phone_send.
    provider.setToolApprovalPolicy(PreferencesService.toolApprovalSandboxAuto);
    expect(provider.pendingApproval?.toolName, 'phone_send');
    provider.respondToToolApproval(false, sessionId: sid);
    expect(await smsFuture, isFalse);
  });

  test('mid-run allowBashPrefix takes effect immediately on the next compound bash call', () async {
    final provider = await buildProvider();
    addTearDown(provider.dispose);
    final sid = provider.currentSessionId!;

    final firstFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {
          'command': 'cd /root/workspace && python3 report.py 2>&1 | head -n 40',
        },
        risk: ToolRisk.dangerous,
        operationId: 'op-py-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApproval?.toolName, 'bash');

    provider.respondToToolApproval(
      true,
      allowBashPrefix: true,
      sessionId: sid,
    );
    expect(await firstFuture, isTrue);
    expect(provider.bashCommandAllowPrefixes, contains('python3'));

    // Next compound python3 command auto-passes immediately (even in a fresh session).
    final otherSession = await provider.createNewSession(reuseEmpty: false);
    final nextApproved = await provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {
          'command': 'cd /root/workspace && python3 other.py 2>&1 | tail -n 20',
        },
        risk: ToolRisk.dangerous,
        operationId: 'op-py-2',
      ),
      sessionId: otherSession.id,
    );
    expect(nextApproved, isTrue);
    expect(provider.pendingApprovalForSession(otherSession.id), isNull);
  });

  test('notification approval only allows the single targeted call', () async {
    final provider = await buildProvider();
    addTearDown(provider.dispose);
    final sid = provider.currentSessionId!;

    provider.setToolApprovalPolicy(PreferencesService.toolApprovalAuto);
    final first = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'echo 1'},
        risk: ToolRisk.dangerous,
        operationId: 'op-notif-1',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      provider.handleNativeToolApprovalDecision(
        sessionId: sid,
        approvalId: 'op-notif-1',
        approved: true,
      ),
      isTrue,
    );
    expect(await first, isTrue);

    // Second bash call in the same session MUST still require explicit approval.
    final second = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'echo 2'},
        risk: ToolRisk.dangerous,
        operationId: 'op-notif-2',
      ),
      sessionId: sid,
    );
    await Future<void>.delayed(Duration.zero);
    expect(provider.pendingApprovalForSession(sid)?.approvalId, 'op-notif-2');
    provider.respondToToolApproval(false, sessionId: sid);
    expect(await second, isFalse);
  });

  testWidgets('ChatScreen approval banner promotes 本会话允许, supports compound prefix, and switches to 沙盒自动 on 353dp screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ChatProvider>.value(value: provider),
          ChangeNotifierProvider<BrowserService>.value(
            value: provider.browserService,
          ),
        ],
        child: const MaterialApp(home: ChatScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Pending compound bash request shows "本会话允许" as FilledButton,
    // "始终允许 python3", and the policy pill.
    final approvalFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {
          'command': 'cd /root/workspace && python3 run.py 2>&1 | head -n 30',
        },
        risk: ToolRisk.dangerous,
        operationId: 'op-ui-1',
      ),
      sessionId: provider.currentSessionId,
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('approval-allow-session-button')),
      findsOneWidget,
    );
    expect(find.text('始终允许 python3'), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-policy-pill')), findsOneWidget);

    // Tap the policy pill and switch directly to 沙盒自动 -> auto-approves!
    await tester.tap(find.byKey(const ValueKey('approval-policy-pill')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('approval-policy-option-sandbox_auto')),
    );
    await tester.pumpAndSettle();

    expect(await approvalFuture, isTrue);
    expect(
      provider.toolApprovalPolicy,
      PreferencesService.toolApprovalSandboxAuto,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('PermissionsSettingsScreen renders 4 approval ChoiceChips cleanly on 353dp folded screen', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(353.3, 792.0);
    final provider = (await tester.runAsync(buildProvider))!;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      provider.dispose();
    });

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ChatProvider>.value(value: provider),
          ChangeNotifierProvider<BrowserService>.value(
            value: provider.browserService,
          ),
        ],
        child: const MaterialApp(home: PermissionsSettingsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settings-approval-always')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-approval-session_first')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settings-approval-auto')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-approval-sandbox_auto')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('settings-approval-sandbox_auto')),
    );
    await tester.pumpAndSettle();
    expect(
      provider.toolApprovalPolicy,
      PreferencesService.toolApprovalSandboxAuto,
    );
    expect(tester.takeException(), isNull);
  });
}
