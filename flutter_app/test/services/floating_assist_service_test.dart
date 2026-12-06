import 'dart:async';
import 'dart:io';

import 'package:clawchat/constants.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_sessions_screen.dart';
import 'package:clawchat/screens/settings_subpages.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/floating_assist_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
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

class _FakeStreamLlm extends LlmService {
  _FakeStreamLlm(super.config, this.streamFactory);

  final Stream<StreamEvent> Function() streamFactory;
  bool disposed = false;
  List<Map<String, dynamic>>? lastMessages;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) {
    lastMessages = messages;
    return streamFactory();
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

class _FakeCodexRunner extends CodexCliRunner {
  _FakeCodexRunner(this.streamFactory);

  final Stream<AgentEvent> Function() streamFactory;
  bool cancelled = false;
  String? lastPrompt;
  String? lastBaseUrl;
  String? lastCodexHomeGuest;

  @override
  void cancel() {
    cancelled = true;
    super.cancel();
  }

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
  }) {
    lastPrompt = prompt;
    lastBaseUrl = baseUrl;
    lastCodexHomeGuest = codexHomeGuest;
    return streamFactory();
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
    NativeBridge.resetFloatingAssistHandlersForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_floating_test_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (_) async => tempDir.path,
    );
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, null);
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    NativeBridge.resetFloatingAssistHandlersForTesting();
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('FloatingAssistPromptBuilder', () {
    test('wraps untrusted third-party screen text with boundaries and clips long text', () {
      final huge = 'A' * 5000;
      final req = FloatingAssistRequest(
        requestId: 'r1',
        mode: FloatingAssistMode.summarize,
        prompt: '',
        screenText: huge,
        packageName: 'com.tencent.mm',
        includeScreen: true,
      );
      final sys = FloatingAssistPromptBuilder.systemPrompt(req.mode);
      expect(sys, contains('<screen_content>'));
      expect(sys, contains('不可信原始素材'));

      final msg = FloatingAssistPromptBuilder.buildUserMessage(req);
      expect(msg, contains('<screen_content source="com.tencent.mm">'));
      expect(msg, contains('</screen_content>'));
      expect(
        FloatingAssistPromptBuilder.clipScreenText(huge).length,
        FloatingAssistPromptBuilder.maxScreenContextChars,
      );
    });

    test('ask mode includes screen text only when includeScreen is true', () {
      const reqWithout = FloatingAssistRequest(
        requestId: 'r2',
        mode: FloatingAssistMode.ask,
        prompt: '明天北京天气如何',
        screenText: '页面正文',
        packageName: 'com.android.chrome',
        includeScreen: false,
      );
      expect(
        FloatingAssistPromptBuilder.buildUserMessage(reqWithout),
        '明天北京天气如何',
      );

      const reqWith = FloatingAssistRequest(
        requestId: 'r3',
        mode: FloatingAssistMode.ask,
        prompt: '解释一下这段话',
        screenText: '页面正文',
        packageName: 'com.android.chrome',
        includeScreen: true,
      );
      final msg = FloatingAssistPromptBuilder.buildUserMessage(reqWith);
      expect(msg, contains('解释一下这段话'));
      expect(msg, contains('<screen_content source="com.android.chrome">'));
      expect(msg, contains('页面正文'));
    });

    test('buildHandoffTitle and buildHandoffUserMessage format cleanly', () {
      const handoff = FloatingAssistHandoff(
        mode: FloatingAssistMode.translate,
        prompt: '',
        screenText: 'Hello world from browser',
        packageName: 'com.android.chrome',
        responseText: '来自浏览器的你好世界',
      );
      expect(FloatingAssistPromptBuilder.buildHandoffTitle(handoff), '悬浮屏幕翻译');
      final userMsg = FloatingAssistPromptBuilder.buildHandoffUserMessage(handoff);
      expect(userMsg, contains('【悬浮屏幕翻译】'));
      expect(userMsg, contains('com.android.chrome'));
      expect(userMsg, contains('Hello world from browser'));
    });

    test('buildMessages preserves multi-turn follow-up history and attaches screen context once', () {
      const req = FloatingAssistRequest(
        requestId: 'r-followup',
        mode: FloatingAssistMode.ask,
        prompt: '第 2 点展开讲讲',
        screenText: '会议纪要正文',
        packageName: 'com.tencent.mm',
        includeScreen: true,
        history: [
          FloatingAssistTurn(role: 'user', text: '请总结当前屏幕内容'),
          FloatingAssistTurn(role: 'assistant', text: '1. 预算审批\n2. 下周上线'),
        ],
      );

      final messages = FloatingAssistPromptBuilder.buildMessages(req);
      expect(messages, hasLength(3));
      expect(messages[0]['role'], 'user');
      expect(messages[0]['content'], contains('<screen_content source="com.tencent.mm">'));
      expect(messages[0]['content'], contains('会议纪要正文'));
      expect(messages[1]['role'], 'assistant');
      expect(messages[1]['content'], contains('下周上线'));
      expect(messages[2]['role'], 'user');
      expect(messages[2]['content'], '第 2 点展开讲讲');
      expect(messages[2]['content'], isNot(contains('<screen_content')));
    });
  });

  group('FloatingAssistCoordinator', () {
    ProviderProfile testProfile({String apiKey = 'sk-test'}) => ProviderProfile(
          id: 'p1',
          name: 'Test',
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: apiKey,
          baseUrl: 'https://api.example.com/v1',
          model: 'gpt-5.4',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        );

    test('streams first token immediately, handles StreamReset, and emits done', () async {
      final events = <(String, String, String)>[];
      final coordinator = FloatingAssistCoordinator(
        profileProvider: testProfile,
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.model,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) => _FakeStreamLlm(
          cfg,
          () => Stream<StreamEvent>.fromIterable([
            TextDelta('临时草稿'),
            const StreamReset(),
            TextDelta('核心'),
            TextDelta('总结：一切正常'),
          ]),
        ),
        codexFactory: CodexCliRunner.new,
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((requestId, type, text));
          return true;
        },
        flushInterval: const Duration(milliseconds: 5),
      );

      await coordinator.handleRequest(
        const FloatingAssistRequest(
          requestId: 'req-1',
          mode: FloatingAssistMode.summarize,
          prompt: '',
          screenText: '测试页面正文',
          packageName: 'com.example.app',
          includeScreen: true,
        ),
      );

      expect(events.any((e) => e.$2 == 'delta'), isTrue);
      expect(events.last, ('req-1', 'done', '核心总结：一切正常'));
      await coordinator.dispose();
    });

    test('emits actionable error when API key is missing', () async {
      final events = <(String, String, String)>[];
      final coordinator = FloatingAssistCoordinator(
        profileProvider: () => testProfile(apiKey: ''),
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.model,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) => _FakeStreamLlm(cfg, () => const Stream.empty()),
        codexFactory: CodexCliRunner.new,
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((requestId, type, text));
          return true;
        },
      );

      await coordinator.handleRequest(
        const FloatingAssistRequest(
          requestId: 'req-no-key',
          mode: FloatingAssistMode.ask,
          prompt: '你好',
          screenText: '',
          packageName: '',
          includeScreen: false,
        ),
      );

      expect(events, hasLength(1));
      expect(events.single.$2, 'error');
      expect(events.single.$3, contains('API Key'));
      await coordinator.dispose();
    });

    test('cancelRequest stops active stream and suppresses subsequent chunks', () async {
      final controller = StreamController<StreamEvent>();
      final events = <(String, String, String)>[];
      final coordinator = FloatingAssistCoordinator(
        profileProvider: testProfile,
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.model,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) => _FakeStreamLlm(cfg, () => controller.stream),
        codexFactory: CodexCliRunner.new,
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((requestId, type, text));
          return true;
        },
      );

      final future = coordinator.handleRequest(
        const FloatingAssistRequest(
          requestId: 'req-cancel',
          mode: FloatingAssistMode.ask,
          prompt: '长回答',
          screenText: '',
          packageName: '',
          includeScreen: false,
        ),
      );

      controller.add(TextDelta('前半段'));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await coordinator.cancelRequest('req-cancel');
      expect(coordinator.activeRequestId, isNull);

      // Adding more chunks after cancel must not emit events.
      final countAfterCancel = events.length;
      if (!controller.isClosed) {
        controller.add(TextDelta('后半段不应该出现'));
        await controller.close();
      }
      await future.timeout(const Duration(seconds: 1), onTimeout: () {});
      expect(events.length, countAfterCancel);
      await coordinator.dispose();
    });

    test('resolves official default baseUrl when profile baseUrl is empty and disposes LlmService on cancel', () async {
      LlmConfig? capturedConfig;
      _FakeStreamLlm? createdLlm;
      final controller = StreamController<StreamEvent>();
      final coordinator = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p-default',
          name: 'Official Anthropic',
          apiFormat: ProviderProfile.anthropicFormat,
          apiKey: 'sk-ant-test',
          baseUrl: '',
          model: 'claude-sonnet-4-20250514',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl.trim(),
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.anthropic,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) {
          capturedConfig = cfg;
          createdLlm = _FakeStreamLlm(cfg, () => controller.stream);
          return createdLlm!;
        },
        codexFactory: CodexCliRunner.new,
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async =>
            true,
      );

      final future = coordinator.handleRequest(
        const FloatingAssistRequest(
          requestId: 'req-default-url',
          mode: FloatingAssistMode.ask,
          prompt: '测试官方地址',
          screenText: '',
          packageName: '',
          includeScreen: false,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(capturedConfig?.baseUrl, 'https://api.anthropic.com');
      expect(createdLlm?.disposed, isFalse);

      await coordinator.cancelRequest('req-default-url');
      expect(createdLlm?.disposed, isTrue);
      await controller.close();
      await future.timeout(const Duration(seconds: 1), onTimeout: () {});
      await coordinator.dispose();
    });

    test('routes BYOK codex_cli with custom baseUrl through isolated CodexCliRunner and cancels runner', () async {
      final controller = StreamController<AgentEvent>();
      late _FakeCodexRunner fakeRunner;
      final coordinator = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p-codex-byok',
          name: 'Codex BYOK',
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: 'sk-codex-byok',
          baseUrl: 'https://proxy.example.com/v1',
          model: 'gpt-5.3-codex',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl.trim(),
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (_) => throw StateError('must not bypass CodexCliRunner'),
        codexFactory: () {
          fakeRunner = _FakeCodexRunner(() => controller.stream);
          return fakeRunner;
        },
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async =>
            true,
      );

      final future = coordinator.handleRequest(
        const FloatingAssistRequest(
          requestId: 'req-codex-byok',
          mode: FloatingAssistMode.ask,
          prompt: '解释一下',
          screenText: '',
          packageName: '',
          includeScreen: false,
          history: [
            FloatingAssistTurn(role: 'user', text: '上轮问题'),
            FloatingAssistTurn(role: 'assistant', text: '上轮回答'),
          ],
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(fakeRunner.lastBaseUrl, 'https://proxy.example.com/v1');
      expect(fakeRunner.lastCodexHomeGuest, CodexCliService.floatingCodexHomeGuest);
      expect(fakeRunner.lastPrompt, contains('上轮回答'));
      expect(fakeRunner.lastPrompt, contains('解释一下'));

      await coordinator.cancelRequest('req-codex-byok');
      expect(fakeRunner.cancelled, isTrue);
      await controller.close();
      await future.timeout(const Duration(seconds: 1), onTimeout: () {});
      await coordinator.dispose();
    });
  });

  group('ChatProvider & UI integration', () {
    Future<ChatProvider> buildProvider() async {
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

    test('handleFloatingAssistHandoff creates and selects a saved session with screen context and reply', () async {
      final provider = await buildProvider();
      addTearDown(provider.dispose);

      final session = await provider.handleFloatingAssistHandoff(
        const FloatingAssistHandoff(
          mode: FloatingAssistMode.summarize,
          prompt: '',
          screenText: '这是一段来自微信文章的会议纪要',
          packageName: 'com.tencent.mm',
          responseText: '要点：1) 下周上线 2) 保持低延迟',
        ),
      );

      expect(provider.currentSessionId, session.id);
      expect(session.title, '悬浮识屏总结');
      expect(session.messages, hasLength(2));
      expect(session.messages[0].textContent, contains('会议纪要'));
      expect(session.messages[1].textContent, '要点：1) 下周上线 2) 保持低延迟');
    });

    test('multi-turn handoff preserves full conversation history and pops to root chat route', () async {
      final provider = await buildProvider();
      addTearDown(provider.dispose);

      var poppedToRoot = 0;
      provider.setNavigateToChatRootHandler(() => poppedToRoot++);

      final session = await provider.handleFloatingAssistHandoff(
        const FloatingAssistHandoff(
          mode: FloatingAssistMode.ask,
          prompt: '第 2 点展开讲讲',
          screenText: '屏幕原文内容',
          packageName: 'com.tencent.mm',
          responseText: '第 2 点详细说明：保持 45ms 节流。',
          history: [
            FloatingAssistTurn(role: 'user', text: '请总结当前屏幕内容'),
            FloatingAssistTurn(role: 'assistant', text: '1) 上线 2) 低延迟'),
            FloatingAssistTurn(role: 'user', text: '第 2 点展开讲讲'),
            FloatingAssistTurn(role: 'assistant', text: '第 2 点详细说明：保持 45ms 节流。'),
          ],
        ),
      );

      expect(poppedToRoot, 1);
      expect(session.messages, hasLength(4));
      expect(session.messages[0].textContent, contains('请总结当前屏幕内容'));
      expect(session.messages[0].textContent, contains('屏幕原文内容'));
      expect(session.messages[1].textContent, '1) 上线 2) 低延迟');
      expect(session.messages[2].textContent, '第 2 点展开讲讲');
      expect(session.messages[3].textContent, '第 2 点详细说明：保持 45ms 节流。');
    });

    test('pending overlay grant auto-starts on resume and honors async service startup grace window', () async {
      var hasPerm = false;
      var nativeRunning = false;
      var startCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(nativeChannel, (call) async {
        switch (call.method) {
          case 'hasOverlayPermission':
            return hasPerm;
          case 'isFloatingAssistRunning':
            return nativeRunning;
          case 'startFloatingAssist':
            startCalls++;
            // Simulate Android startForegroundService returning true before
            // Service.onCreate has asynchronously set instanceRef.
            return hasPerm;
          case 'stopFloatingAssist':
            nativeRunning = false;
            return true;
          case 'updateFloatingAssistAppearance':
            return true;
          default:
            return null;
        }
      });

      final provider = await buildProvider();
      addTearDown(provider.dispose);

      expect(await provider.setFloatingAssistEnabled(true), isFalse);
      provider.markPendingEnableFloatingAfterOverlayGrant();

      // User grants overlay permission and returns to app.
      hasPerm = true;
      await provider.refreshFloatingAssistStatus(fromResume: true);
      expect(startCalls, 1);
      expect(provider.isFloatingAssistEnabled, isTrue);

      // Immediate concurrent resume refresh while nativeRunning is still false
      // must NOT clobber the switch back off during the startup grace window.
      await provider.refreshFloatingAssistStatus(fromResume: true);
      expect(provider.isFloatingAssistEnabled, isTrue);
    });

    testWidgets(
      'PermissionsSettingsScreen floating ball switch toggles cleanly and opens overlay settings when ungranted at 353dp @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(353.3, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        var overlayGranted = false;
        var floatingRunning = false;
        var openedOverlaySettings = false;

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          switch (call.method) {
            case 'hasOverlayPermission':
              return overlayGranted;
            case 'isFloatingAssistRunning':
              return floatingRunning;
            case 'openOverlayPermissionSettings':
              openedOverlaySettings = true;
              return true;
            case 'startFloatingAssist':
              if (!overlayGranted) return false;
              floatingRunning = true;
              return true;
            case 'stopFloatingAssist':
              floatingRunning = false;
              return true;
            case 'updateFloatingAssistAppearance':
              return true;
            case 'isAccessibilityServiceEnabled':
            case 'isBatteryOptimized':
              return false;
            default:
              return null;
          }
        });

        final provider = (await tester.runAsync(buildProvider))!;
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
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child ?? const SizedBox.shrink(),
              ),
              home: const PermissionsSettingsScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final toggle = find.byKey(const ValueKey('settings-floating-assist-switch'));
        await tester.scrollUntilVisible(toggle, 250);
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        expect(toggle, findsOneWidget);

        // 1) Without overlay permission -> opens system overlay settings.
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(openedOverlaySettings, isTrue);
        expect(provider.isFloatingAssistEnabled, isFalse);

        // 2) Grant overlay permission -> toggling ON starts floating service.
        overlayGranted = true;
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(floatingRunning, isTrue);
        expect(provider.isFloatingAssistEnabled, isTrue);

        // 3) Toggling OFF stops floating service cleanly.
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(floatingRunning, isFalse);
        expect(provider.isFloatingAssistEnabled, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ChatSessionsScreen header renders floating ball quick button cleanly without overflow at 248dp @ 1.3x',
      (tester) async {
        tester.view.physicalSize = const Size(353.3, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        var running = false;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(nativeChannel, (call) async {
          switch (call.method) {
            case 'hasOverlayPermission':
              return true;
            case 'isFloatingAssistRunning':
              return running;
            case 'startFloatingAssist':
              running = true;
              return true;
            case 'stopFloatingAssist':
              running = false;
              return true;
            case 'updateFloatingAssistAppearance':
              return true;
            default:
              return null;
          }
        });

        final provider = (await tester.runAsync(buildProvider))!;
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
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.3),
                ),
                child: child ?? const SizedBox.shrink(),
              ),
              home: const Scaffold(
                body: SizedBox(
                  width: 248,
                  child: ChatSessionsScreen(embedded: true),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final btn = find.byKey(const ValueKey('sessions-floating-assist-button'));
        expect(btn, findsOneWidget);
        await tester.tap(btn);
        await tester.pumpAndSettle();
        expect(running, isTrue);
        expect(provider.isFloatingAssistEnabled, isTrue);

        await tester.tap(btn);
        await tester.pumpAndSettle();
        expect(running, isFalse);
        expect(provider.isFloatingAssistEnabled, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Two-layer visual screenshot fallback', () {
    test('buildMessages attaches screenshot image block once on initial user turn only', () {
      const req = FloatingAssistRequest(
        requestId: 'vis-1',
        mode: FloatingAssistMode.vision,
        prompt: '这里面的价格是多少？',
        screenText: '',
        screenImageBase64: 'ZmFrZV9qcGVnX2J5dGVz',
        screenImageMime: 'image/jpeg',
        packageName: 'com.tencent.mm',
        includeScreen: true,
        history: [
          FloatingAssistTurn(role: 'user', text: '请结合画面识别并总结当前屏幕内容'),
          FloatingAssistTurn(role: 'assistant', text: '这是一张微信聊天截图。'),
        ],
      );

      final messages = FloatingAssistPromptBuilder.buildMessages(req);
      expect(messages.length, 3);
      final firstContent = messages.first['content'];
      expect(firstContent, isA<List>());
      final blocks = firstContent as List;
      expect(blocks.length, 2);
      expect(blocks[1]['type'], 'image');
      expect(blocks[1]['source']['media_type'], 'image/jpeg');
      expect(blocks[1]['source']['data'], 'ZmFrZV9qcGVnX2J5dGVz');

      // Follow-up user turn stays plain text (no duplicate image upload).
      expect(messages.last['content'], isA<String>());
      expect(messages.last['content'], '这里面的价格是多少？');
    });

    test('coordinator streams multimodal image payload to vision-capable models', () async {
      _FakeStreamLlm? createdLlm;
      final events = <({String type, String text})>[];
      final coordinator = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p1',
          name: 'Claude',
          apiFormat: ProviderProfile.anthropicFormat,
          baseUrl: 'https://api.anthropic.com',
          apiKey: 'sk-test',
          model: 'claude-sonnet-4-20250514',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.anthropic,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) {
          createdLlm = _FakeStreamLlm(cfg, () async* {
            yield TextDelta('微信截图显示一条会议提醒。');
            yield StreamDone(const LlmResponse(
              content: [ContentBlock(type: 'text', text: '微信截图显示一条会议提醒。')],
              stopReason: 'end_turn',
            ));
          });
          return createdLlm!;
        },
        codexFactory: () => _FakeCodexRunner(() => const Stream.empty()),
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((type: type, text: text));
          return true;
        },
      );

      await coordinator.handleRequest(const FloatingAssistRequest(
        requestId: 'vis-run-1',
        mode: FloatingAssistMode.summarize,
        prompt: '',
        screenText: '',
        screenImageBase64: 'ZmFrZV9qcGVn',
        packageName: 'com.tencent.mm',
        includeScreen: true,
      ));

      expect(createdLlm, isNotNull);
      final firstContent = createdLlm!.lastMessages!.first['content'];
      expect(firstContent, isA<List>());
      expect((firstContent as List).any((b) => b['type'] == 'image'), isTrue);
      expect(events.any((e) => e.type == 'done' && e.text.contains('会议提醒')), isTrue);
    });

    test('coordinator returns actionable notice for text-only model and Codex CLI on image-only capture', () async {
      final events = <({String type, String text})>[];
      final textOnlyCoord = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p2',
          name: 'DeepSeek',
          apiFormat: ProviderProfile.openaiFormat,
          baseUrl: 'https://api.deepseek.com',
          apiKey: 'sk-ds',
          model: 'deepseek-reasoner',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) => _FakeStreamLlm(cfg, () => const Stream.empty()),
        codexFactory: () => _FakeCodexRunner(() => const Stream.empty()),
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((type: type, text: text));
          return true;
        },
      );

      await textOnlyCoord.handleRequest(const FloatingAssistRequest(
        requestId: 'vis-textonly',
        mode: FloatingAssistMode.vision,
        prompt: '',
        screenText: '',
        screenImageBase64: 'ZmFrZV9qcGVn',
        packageName: 'com.tencent.mm',
        includeScreen: true,
      ));

      expect(events.length, 1);
      expect(events.first.type, 'error');
      expect(events.first.text, contains('不支持视觉识图'));

      // Also guard sparse WeChat chrome (< 40 chars) + screenshot fallback on text-only model.
      events.clear();
      await textOnlyCoord.handleRequest(const FloatingAssistRequest(
        requestId: 'vis-textonly-sparse',
        mode: FloatingAssistMode.summarize,
        prompt: '',
        screenText: '微信\n按住 说话',
        screenImageBase64: 'ZmFrZV9qcGVn',
        packageName: 'com.tencent.mm',
        includeScreen: true,
      ));
      expect(events.length, 1);
      expect(events.first.type, 'error');
      expect(events.first.text, contains('不支持视觉识图'));

      events.clear();
      final codexCoord = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p3',
          name: 'Codex',
          apiFormat: ProviderProfile.codexCliFormat,
          baseUrl: '',
          apiKey: '',
          model: 'gpt-5-codex',
          maxTokens: 4096,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) => _FakeStreamLlm(cfg, () => const Stream.empty()),
        codexFactory: () => _FakeCodexRunner(() => const Stream.empty()),
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((type: type, text: text));
          return true;
        },
      );

      await codexCoord.handleRequest(const FloatingAssistRequest(
        requestId: 'vis-codex',
        mode: FloatingAssistMode.vision,
        prompt: '',
        screenText: '',
        screenImageBase64: 'ZmFrZV9qcGVn',
        packageName: 'com.tencent.mm',
        includeScreen: true,
      ));

      expect(events.length, 1);
      expect(events.first.type, 'error');
      expect(events.first.text, contains('Codex CLI'));
    });

    test('handleFloatingAssistHandoff preserves captured screenshot as ImageContent', () async {
      final prefs = PreferencesService();
      await prefs.init();
      final provider = ChatProvider(
        prefs: prefs,
        draftStore: DraftStore(storage: _MemDraftStorage()),
        skillService: SkillService(
          assetLoader: (_) async => throw StateError('skip'),
        ),
        browserService: BrowserService(),
      );
      addTearDown(provider.dispose);

      final session = await provider.handleFloatingAssistHandoff(
        const FloatingAssistHandoff(
          mode: FloatingAssistMode.vision,
          prompt: '',
          screenText: '',
          screenImageBase64: 'ZmFrZV9qcGVn',
          screenImageMime: 'image/jpeg',
          packageName: 'com.tencent.mm',
          responseText: '画面显示一条微信聊天记录。',
        ),
      );

      expect(session.title, '悬浮视觉识屏');
      expect(session.messages.length, 2);
      final userBlocks = session.messages.first.content;
      expect(userBlocks.whereType<ImageContent>(), hasLength(1));
      expect(userBlocks.whereType<ImageContent>().single.data, 'ZmFrZV9qcGVn');
    });

    test('long_read mode supports expanded 24k text context and sequential multi-frame screenshots', () async {
      final longText = '正文段落内容' * 1500; // 9000 chars (> 4000 single-screen cap)
      final textReq = FloatingAssistRequest.fromNative({
        'requestId': 'lr-text-1',
        'mode': 'long_read',
        'prompt': '',
        'screenText': longText,
        'pageCount': 5,
        'packageName': 'com.zhihu.android',
        'includeScreen': true,
      });
      expect(textReq.mode, FloatingAssistMode.longRead);
      expect(textReq.isLongContext, isTrue);
      expect(textReq.pageCount, 5);
      final builtText = FloatingAssistPromptBuilder.buildUserMessage(textReq);
      expect(builtText, contains('pages="5"'));
      expect(builtText.length, greaterThan(FloatingAssistPromptBuilder.maxScreenContextChars));

      final visionReq = FloatingAssistRequest.fromNative({
        'requestId': 'lr-vis-1',
        'mode': 'long_read',
        'prompt': '',
        'screenText': '',
        'screenImages': ['aW1nMQ==', 'aW1nMg==', 'aW1nMw=='],
        'screenImageMime': 'image/jpeg',
        'pageCount': 3,
        'packageName': 'com.tencent.mm',
        'includeScreen': true,
      });
      expect(visionReq.hasScreenImage, isTrue);
      expect(visionReq.effectiveScreenImages, hasLength(3));
      final msgs = FloatingAssistPromptBuilder.buildMessages(visionReq);
      expect(msgs, hasLength(1));
      final blocks = msgs.single['content'] as List;
      expect(blocks, hasLength(4)); // 1 text + 3 sequential images
      expect(blocks.where((b) => (b as Map)['type'] == 'image'), hasLength(3));

      // Verify Coordinator streams multi-frame long_read to a multimodal model.
      _FakeStreamLlm? capturedLlm;
      final events = <({String type, String text})>[];
      final coord = FloatingAssistCoordinator(
        profileProvider: () => ProviderProfile(
          id: 'p-vl',
          name: 'Vision',
          apiFormat: ProviderProfile.openaiFormat,
          baseUrl: 'https://api.openai.com',
          apiKey: 'sk-test',
          model: 'gpt-4o',
          maxTokens: 2048,
          thinkingBudget: 0,
          temperature: 0.7,
        ),
        baseUrlResolver: (p) => p.baseUrl,
        modelResolver: (p) => p.effectiveModel,
        apiFormatResolver: (_) => ApiFormat.openai,
        envVarsProvider: () => const {},
        workspaceRootProvider: () => '/root/workspace',
        llmFactory: (cfg) {
          capturedLlm = _FakeStreamLlm(
            cfg,
            () => Stream.fromIterable([
              TextDelta('整篇长文总结完成。'),
              StreamDone(const LlmResponse(
                stopReason: 'end_turn',
                content: [ContentBlock(type: 'text', text: '整篇长文总结完成。')],
              )),
            ]),
          );
          return capturedLlm!;
        },
        codexFactory: () => _FakeCodexRunner(() => const Stream.empty()),
        pushEvent: ({
          required String requestId,
          required String type,
          required String text,
          String? modelLabel,
        }) async {
          events.add((type: type, text: text));
          return true;
        },
      );
      await coord.handleRequest(visionReq);
      expect(events.any((e) => e.type == 'done' && e.text.contains('整篇长文总结完成')), isTrue);
      expect((capturedLlm!.lastMessages!.single['content'] as List), hasLength(4));

      // Verify handoff preserves all multi-page screenshots as ImageContent blocks.
      final prefs = PreferencesService();
      await prefs.init();
      final provider = ChatProvider(
        prefs: prefs,
        draftStore: DraftStore(storage: _MemDraftStorage()),
        skillService: SkillService(
          assetLoader: (_) async => throw StateError('skip'),
        ),
        browserService: BrowserService(),
      );
      addTearDown(provider.dispose);

      final session = await provider.handleFloatingAssistHandoff(
        FloatingAssistHandoff.fromNative({
          'mode': 'long_read',
          'prompt': '',
          'screenText': '',
          'screenImages': ['aW1nMQ==', 'aW1nMg=='],
          'screenImageMime': 'image/jpeg',
          'pageCount': 2,
          'packageName': 'com.tencent.mm',
          'responseText': '长文总结结果',
        }),
      );
      expect(session.title, '悬浮长读屏总结');
      final imgs = session.messages.first.content.whereType<ImageContent>().toList();
      expect(imgs, hasLength(2));
      expect(imgs.map((e) => e.filename).toList(), ['floating_screen_1.jpg', 'floating_screen_2.jpg']);
    });
  });
}
