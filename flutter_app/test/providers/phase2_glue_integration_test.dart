import 'dart:async';
import 'dart:io';

import 'package:clawchat/app.dart';
import 'package:clawchat/constants.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/app_http.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/haptics_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/ui_feel_prefs.dart';
import 'package:clawchat/widgets/html_code_preview_card.dart';
import 'package:clawchat/widgets/streaming_text.dart';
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

class _RealHttpOverrides extends HttpOverrides {}

class _RecordingCodexRunner extends CodexCliRunner {
  _RecordingCodexRunner(this.onRun);

  final void Function(String prompt) onRun;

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
  }) async* {
    onRun(prompt);
    yield AgentThinking();
    yield AgentTextDelta('Codex resumed cleanly.');
    yield AgentComplete('Codex resumed cleanly.');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel(AppConstants.channelName);
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Map<String, String> secureStorage;
  late Directory tempDir;
  late List<MethodCall> nativeCalls;

  setUp(() async {
    secureStorage = {};
    nativeCalls = [];
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    AppHttpClientRegistry.resetForTesting();
    UiFeelPrefs.instance.resetForTesting();
    HapticsService.instance.resetForTesting();
    LlmLifecycleBridge.instance.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_phase2_glue_');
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
        case 'containsKey':
          return key != null && secureStorage.containsKey(key);
        case 'readAll':
          return Map<String, String>.from(secureStorage);
      }
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, null);
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    AppHttpClientRegistry.resetForTesting();
    UiFeelPrefs.instance.resetForTesting();
    HapticsService.instance.resetForTesting();
    LlmLifecycleBridge.instance.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  SkillService makeTestSkillService() => SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      );

  group('Glue 1: Background lifecycle -> default ChatProvider LlmService', () {
    testWidgets(
      'ClawChatApp propagates AppLifecycleState into LlmLifecycleBridge & ChatProvider',
      (tester) async {
        final provider = (await tester.runAsync(() async {
          final p = ChatProvider(
            enableScheduleTicker: false,
            browserService: BrowserService(),
            draftStore: DraftStore(storage: _InMemoryDraftStorage()),
            skillService: makeTestSkillService(),
          );
          await p.init();
          return p;
        }))!;
        addTearDown(provider.dispose);

        await tester.pumpWidget(
          ClawChatApp(
            runtimeInfo: AppRuntimeInfo.forTesting(),
            httpRegistry: AppHttpClientRegistry.instance,
            chatProviderForTesting: provider,
            homeForTesting: const SizedBox.shrink(),
          ),
        );

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        expect(LlmLifecycleBridge.instance.isBackground, isTrue);
        expect(provider.isAppInBackground, isTrue);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(LlmLifecycleBridge.instance.isBackground, isFalse);
        expect(provider.isAppInBackground, isFalse);
      },
    );

    test(
      'real default ChatProvider llmFactory runs across background/foreground resume and cleans up lifecycle listeners',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final requestReceived = Completer<void>();
          final releaseResponse = Completer<void>();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));

          var reqNum = 0;
          server.listen((req) async {
            final currentReq = ++reqNum;
            if (currentReq == 1) {
              if (!requestReceived.isCompleted) requestReceived.complete();
              await releaseResponse.future;
              req.response.statusCode = 200;
              req.response.headers.contentType =
                  ContentType('text', 'event-stream', charset: 'utf-8');
              req.response.write(
                'data: {"id":"cmpl-1","choices":[{"index":0,"delta":{"content":"Resumed ok"},"finish_reason":null}]}\n\n',
              );
              req.response.write(
                'data: {"id":"cmpl-1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n',
              );
              req.response.write('data: [DONE]\n\n');
              await req.response.close();
            } else {
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              req.response.write(
                '{"id":"aux","choices":[{"index":0,"message":{"role":"assistant","content":"Done"},"finish_reason":"stop"}]}',
              );
              await req.response.close();
            }
          });

          // Default ChatProvider without custom llmFactory!
          final provider = ChatProvider(
            enableScheduleTicker: false,
            browserService: BrowserService(),
            draftStore: DraftStore(storage: _InMemoryDraftStorage()),
            skillService: makeTestSkillService(),
          );
          addTearDown(provider.dispose);
          await provider.init();
          await provider.prefs.updateActiveProfile(
            provider.activeProfile.copyWith(
              apiFormat: ProviderProfile.openaiFormat,
              apiKey: 'sk-test-default-factory',
              baseUrl: 'http://127.0.0.1:${server.port}/v1',
              model: 'gpt-4o-mini',
            ),
          );

          // Start while backgrounded, then resume to foreground before response completes.
          provider.setAppInBackground(true);
          expect(LlmLifecycleBridge.instance.isBackground, isTrue);

          final sendFuture = provider.sendMessage('hello background');
          await requestReceived.future.timeout(const Duration(seconds: 3));
          expect(LlmLifecycleBridge.instance.listenerCount, greaterThan(0));

          provider.setAppInBackground(false);
          expect(LlmLifecycleBridge.instance.isBackground, isFalse);
          releaseResponse.complete();

          final status = await sendFuture.timeout(const Duration(seconds: 5));
          expect(status, SendMessageStatus.accepted);
          expect(
            provider.currentSession!.messages
                .any((m) => m.textContent.contains('Resumed ok')),
            isTrue,
          );
          for (var i = 0; i < 40 && LlmLifecycleBridge.instance.listenerCount > 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(LlmLifecycleBridge.instance.listenerCount, 0);
        }, _RealHttpOverrides());
      },
    );

    test(
      'LlmService with LlmLifecycleBridge enforces 30-minute wall-clock cap even while backgrounded',
      () async {
        final bridge = LlmLifecycleBridge(
          autoObserveBinding: false,
          initialIsBackground: true,
        );
        addTearDown(bridge.dispose);

        final service = LlmService(
          const LlmConfig(
            apiKey: 'sk-test',
            baseUrl: 'https://api.openai.com/v1',
            model: 'gpt-4o-mini',
            format: ApiFormat.openai,
          ),
          lifecycleBridge: bridge,
          requestTimeout: const Duration(milliseconds: 50),
          requestMaxWallClock: const Duration(milliseconds: 120),
        );
        addTearDown(service.dispose);

        expect(bridge.isBackground, isTrue);
        final startedAt = DateTime.now();
        await expectLater(
          service.withForegroundTimeoutForTesting((abort) async {
            await abort;
            throw StateError('aborted');
          }),
          throwsA(
            isA<TimeoutException>().having(
              (e) => e.message,
              'message',
              contains('maximum wall-clock timeout'),
            ),
          ),
        );
        // Must have survived past the 50ms foreground timeout while backgrounded,
        // then tripped on the hard wall-clock ceiling (production default: 30 min).
        expect(
          DateTime.now().difference(startedAt),
          greaterThanOrEqualTo(const Duration(milliseconds: 90)),
        );
        expect(bridge.listenerCount, 0);
      },
    );
  });

  group('Glue 2: Haptics, Live Updates approval status & draft flush', () {
    test('ChatProvider dispatches haptics and approval Live Update status',
        () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(nativeChannel, (call) async {
        nativeCalls.add(call);
        switch (call.method) {
          case 'performHaptic':
          case 'updateAgentNotification':
          case 'startAgentService':
          case 'stopAgentServiceForSession':
          case 'showAgentCompleteNotification':
          case 'showToolApprovalNotification':
          case 'clearToolApprovalNotification':
            return true;
          case 'isAccessibilityServiceEnabled':
          case 'hasOverlayPermission':
          case 'isFloatingAssistRunning':
            return false;
          default:
            return null;
        }
      });
      final provider = ChatProvider(
        enableScheduleTicker: false,
        draftStore: DraftStore(storage: _InMemoryDraftStorage()),
        skillService: makeTestSkillService(),
        codexRunnerFactory: () => _RecordingCodexRunner((_) {}),
      );
      addTearDown(provider.dispose);
      await provider.init();
      await provider.prefs.updateActiveProfile(
        provider.activeProfile.copyWith(
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: '',
          baseUrl: '',
        ),
      );

      final approvalFuture = provider.requestToolApprovalForTesting(
        const ToolApprovalRequest(
          toolName: 'bash',
          arguments: {'command': 'echo hi'},
          risk: ToolRisk.dangerous,
          operationId: 'op-glue-1',
          forcePromptOnce: true,
        ),
        sessionId: provider.currentSession!.id,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        nativeCalls.any(
          (c) =>
              c.method == 'performHaptic' &&
              (c.arguments as Map)['pattern'] == 'threshold',
        ),
        isTrue,
      );
      expect(
        nativeCalls.any(
          (c) =>
              c.method == 'updateAgentNotification' &&
              (c.arguments as Map)['status'] == 'approval',
        ),
        isTrue,
      );

      provider.respondToToolApproval(true);
      expect(await approvalFuture, isTrue);

      provider.setAppInBackground(true);
      await provider.sendMessage('run codex');
      expect(
        nativeCalls.any(
          (c) =>
              c.method == 'performHaptic' &&
              (c.arguments as Map)['pattern'] == 'done',
        ),
        isTrue,
      );
      final completeIdx = nativeCalls.indexWhere(
        (c) => c.method == 'showAgentCompleteNotification',
      );
      final stopIdx = nativeCalls.indexWhere(
        (c) => c.method == 'stopAgentServiceForSession',
      );
      expect(completeIdx, greaterThanOrEqualTo(0));
      expect(stopIdx, greaterThan(completeIdx));
    });

    testWidgets(
      'ChatScreen flushes debounced draft save on app background and session switch',
      (tester) async {
        final provider = (await tester.runAsync(() async {
          final p = ChatProvider(
            enableScheduleTicker: false,
            browserService: BrowserService(),
            draftStore: DraftStore(storage: _InMemoryDraftStorage()),
            skillService: makeTestSkillService(),
          );
          await p.init();
          return p;
        }))!;
        addTearDown(provider.dispose);
        final firstSid = provider.currentSession!.id;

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
        await tester.pump();

        await tester.enterText(find.byType(TextField).first, 'unsaved draft');
        // Debounce timer (300ms) has NOT fired yet; backgrounding must flush immediately.
        expect(provider.draftForSession(firstSid), '');
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(provider.draftForSession(firstSid), 'unsaved draft');

        // Resume to foreground, type more, then switch session before 300ms debounce expires -> must flush first!
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await tester.enterText(find.byType(TextField).first, 'updated draft');
        await tester.runAsync(() => provider.createNewSession(reuseEmpty: false));
        await tester.pump();
        expect(provider.draftForSession(firstSid), 'updated draft');
      },
    );
  });

  group('Glue 3: Engine handoff UI & HTML AI Fix forwarding', () {
    testWidgets(
      '「换引擎接着做」 opens EngineHandoffSheet, switches profile, and sends handoff prompt',
      (tester) async {
        final capturedPrompts = <String>[];
        final provider = (await tester.runAsync(() async {
          final p = ChatProvider(
            enableScheduleTicker: false,
            browserService: BrowserService(),
            draftStore: DraftStore(storage: _InMemoryDraftStorage()),
            skillService: makeTestSkillService(),
            codexRunnerFactory: () => _RecordingCodexRunner(capturedPrompts.add),
          );
          await p.init();
          final direct = p.activeProfile.copyWith(
            id: 'direct-1',
            name: 'Direct Claude',
            apiFormat: ProviderProfile.anthropicFormat,
            apiKey: 'sk-direct',
            model: 'claude-sonnet-4-20250514',
          );
          final codex = direct.copyWith(
            id: 'codex-1',
            name: 'Codex CLI',
            apiFormat: ProviderProfile.codexCliFormat,
            apiKey: '',
            baseUrl: '',
            model: 'gpt-5-codex',
          );
          await p.prefs.setProfiles([direct, codex]);
          await p.prefs.setActiveProfileId(direct.id);
          p.currentSession!.messages.add(
            ChatMessage.user('Build login screen and verify tests'),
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
            child: const MaterialApp(home: ChatScreen()),
          ),
        );
        await tester.pump();

        // Open more menu -> tap 「换引擎接着做」
        await tester.tap(find.byKey(const ValueKey('chat-more-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('chat-menu-engine-handoff')));
        await tester.pumpAndSettle();

        expect(find.text('结构化跨引擎交接'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('engine-handoff-confirm-button')),
        );
        await tester.pump();
        for (var i = 0;
            i < 300 && (capturedPrompts.isEmpty || provider.runningSessionCount > 0);
            i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }

        expect(provider.activeProfile.id, 'codex-1');
        expect(capturedPrompts, hasLength(1));
        expect(capturedPrompts.single, contains('# Cross-Engine Handoff'));
        expect(
          capturedPrompts.single,
          contains('Build login screen and verify tests'),
        );
      },
    );

    test(
      'switchProfile clears session apiFormatOverride even when target matches active profile',
      () async {
        final provider = ChatProvider(
          enableScheduleTicker: false,
          draftStore: DraftStore(storage: _InMemoryDraftStorage()),
          skillService: makeTestSkillService(),
        );
        addTearDown(provider.dispose);
        await provider.init();
        final codex = provider.activeProfile.copyWith(
          id: 'codex-active',
          name: 'Codex CLI',
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: '',
          baseUrl: '',
          model: 'gpt-5-codex',
        );
        await provider.prefs.setProfiles([codex]);
        await provider.prefs.setActiveProfileId(codex.id);
        final session = provider.currentSession!;
        session.apiFormatOverride = ProviderProfile.openaiFormat;
        session.modelOverride = 'gpt-4o';
        session.baseUrlOverride = 'https://api.openai.com/v1';

        await provider.switchProfile(codex.id);

        expect(session.apiFormatOverride, isNull);
        expect(session.modelOverride, isNull);
        expect(session.baseUrlOverride, isNull);
        expect(session.codexThreadId, isNull);
      },
    );

    testWidgets(
      'MessageBubble forwards onRequestHtmlFix through StreamingText into active session',
      (tester) async {
        final capturedPrompts = <String>[];
        final provider = (await tester.runAsync(() async {
          final p = ChatProvider(
            enableScheduleTicker: false,
            browserService: BrowserService(),
            draftStore: DraftStore(storage: _InMemoryDraftStorage()),
            skillService: makeTestSkillService(),
            codexRunnerFactory: () => _RecordingCodexRunner(capturedPrompts.add),
          );
          await p.init();
          await p.prefs.updateActiveProfile(
            p.activeProfile.copyWith(
              apiFormat: ProviderProfile.codexCliFormat,
              apiKey: '',
              baseUrl: '',
            ),
          );
          p.currentSession!.messages.add(
            ChatMessage.assistant(const [
              {
                'type': 'text',
                'text':
                    'Here is the preview:\n```html\n<!doctype html><html><body><script>brokenCall()</script></body></html>\n```',
              },
            ]),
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
            child: const MaterialApp(home: ChatScreen()),
          ),
        );
        await tester.pump();

        final streamingWidget = tester.widget<StreamingText>(
          find.byType(StreamingText).first,
        );
        expect(streamingWidget.onRequestHtmlFix, isNotNull);

        // Invoke the forwarded callback (as HtmlCodePreviewCard's 「一键让 AI 修复」 button does).
        final summary = formatHtmlPreviewErrorSummary([
          HtmlPreviewRuntimeError(
            kind: 'onerror',
            message: 'ReferenceError: brokenCall is not defined',
            line: 1,
          ),
        ]);
        await tester.runAsync(() async {
          streamingWidget.onRequestHtmlFix!(
            '<!doctype html><html><body><script>brokenCall()</script></body></html>',
            summary,
          );
          for (var i = 0; i < 50 && capturedPrompts.isEmpty; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });
        await tester.pump();

        expect(capturedPrompts, hasLength(1));
        expect(
          capturedPrompts.single,
          contains('ReferenceError: brokenCall is not defined'),
        );
        expect(capturedPrompts.single, contains('brokenCall()'));
      },
    );
  });
}
