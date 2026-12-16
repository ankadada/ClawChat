import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clawchat/app.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/model_channel.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/app_http.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_run_guard.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/engine_handoff_service.dart';
import 'package:clawchat/services/file_attachment_service.dart';
import 'package:clawchat/services/floating_assist_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/model_channel_service.dart';
import 'package:clawchat/services/performance_policy.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/session_storage.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/media_tools.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:clawchat/services/ui_feel_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RealHttpOverrides extends HttpOverrides {}

class _InMemoryDraftStorage implements DraftProtectedStorage {
  String? _data;

  @override
  Future<String?> read(String key) async => _data;

  @override
  Future<void> write(String key, String value) async => _data = value;

  @override
  Future<void> delete(String key) async => _data = null;
}

class _SequencedCodexRunner extends CodexCliRunner {
  _SequencedCodexRunner(
    this._controller, {
    required this.onPrompt,
    super.readOnlySandboxSupported = false,
  });

  final StreamController<AgentEvent> _controller;
  final void Function(String prompt) onPrompt;
  int runCalls = 0;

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
    runCalls++;
    onPrompt(prompt);
    return _controller.stream;
  }

  @override
  void cancel() {
    if (!_controller.isClosed) _controller.close();
  }
}

class _CountingMutatingTool extends Tool {
  int executions = 0;

  @override
  String get name => 'test_side_effect_tool';

  @override
  String get description => 'Side-effect test tool';

  @override
  Map<String, dynamic> get inputSchema => const {'type': 'object'};

  @override
  bool get isMutating => true;

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    executions++;
    return 'executed';
  }
}

class _FastClock implements LlmTimeoutScheduler {
  @override
  DateTime now() => DateTime.utc(2026);

  @override
  Timer schedule(Duration duration, void Function() callback) =>
      Timer(duration, callback);

  @override
  Future<void> delay(Duration duration) async {}

  @override
  void Function()? registerLifecycleListener(
          void Function(LlmLifecycleTransition) listener) =>
      null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('com.anka.clawbot/native');
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Map<String, String> secureStorage;
  late Directory tempDir;
  late List<String> nativeMethods;

  setUp(() async {
    secureStorage = {};
    nativeMethods = [];
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    UiFeelPrefs.instance.resetForTesting();
    PerformancePolicy.instance.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_dual_review_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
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
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      nativeMethods.add(call.method);
      switch (call.method) {
        case 'getDevicePerformanceStatus':
        case 'setRefreshRateMode':
          return {
            'thermalStatus': 2, // moderate -> triggers thermal auto-degrade
            'thermalLevel': 'moderate',
            'shouldDegradeVisuals': true,
            'shouldThrottleAnimations': false,
            'refreshRateMode': 'auto',
            'currentRefreshRate': 120.0,
            'maxSupportedRefreshRate': 120.0,
            'isPowerSaveMode': false,
          };
        case 'probeHapticMotor':
          return {'supported': true, 'tier': 'composed'};
      }
      return null;
    });
  });

  tearDown(() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(nativeChannel, null);
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    UiFeelPrefs.instance.resetForTesting();
    PerformancePolicy.instance.resetForTesting();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<void> until(bool Function() cond) async {
    for (var i = 0; i < 300 && !cond(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(cond(), isTrue, reason: 'condition did not become true');
  }

  test('#1 queued follow-up automatically starts and completes after turn 1',
      () async {
    final controllers = <StreamController<AgentEvent>>[];
    final prompts = <String>[];
    final provider = ChatProvider(
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: prompts.add);
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final turn1 = provider.sendMessage('first turn');
    await until(() => controllers.length == 1 && controllers.first.hasListener);

    // Queue a second message while turn 1 is still running.
    final queueStatus = await provider.sendMessage('second follow-up');
    expect(queueStatus, SendMessageStatus.queued);

    // Finish turn 1 -> queued follow-up MUST launch turn 2 automatically.
    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await until(() => controllers.length == 2 && controllers[1].hasListener);
    expect(prompts.last, contains('second follow-up'));

    controllers[1].add(AgentTextDelta('done 2'));
    controllers[1].add(AgentComplete('done 2'));
    await controllers[1].close();
    await until(() => !provider.isRunning);

    final texts = provider.currentSession!.messages
        .where((m) => m.role == 'assistant')
        .map((m) => m.textContent)
        .toList();
    expect(texts, containsAll(['done 1', 'done 2']));
  });

  test('#2 cancelled CodexToolBridge during started persistence skips execution',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final tool = _CountingMutatingTool();
      final registry = ToolRegistry()..register(tool, risk: ToolRisk.moderate);
      final startedEntered = Completer<void>();
      final releaseStarted = Completer<void>();

      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: ToolPolicy(onApprovalRequired: (_) async => true),
        onToolAttemptUpdated: (attempt) async {
          if (attempt.lifecycle == ToolAttemptLifecycle.started) {
            startedEntered.complete();
            await releaseStarted.future;
          }
        },
      );
      addTearDown(bridge.close);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final req = await client.postUrl(Uri.parse(bridge.endpointUrl));
      req.headers.set(
          HttpHeaders.authorizationHeader, 'Bearer ${bridge.bearerToken}');
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {'name': tool.name, 'arguments': {}},
      }));
      final respFuture = req.close();

      await startedEntered.future.timeout(const Duration(seconds: 2));
      bridge.cancelActiveTools();
      releaseStarted.complete();

      final resp = await respFuture.timeout(const Duration(seconds: 2));
      final body = await resp.transform(utf8.decoder).join();
      expect(body, contains('cancelled'));
      expect(tool.executions, 0);
    }, _RealHttpOverrides());
  });

  test('#3 ModelChannelService clears old key on endpoint change & avoids hijacking unrelated Codex profile',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final direct = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'https://old.provider.example',
      apiKey: 'sk-old-secret',
    );
    final unrelatedCodex = ProviderProfile(
      id: 'unrelated_codex',
      name: 'Existing Codex',
      apiFormat: ProviderProfile.codexCliFormat,
      baseUrl: 'https://existing-codex.example',
      apiKey: 'sk-existing-codex',
      model: 'gpt-5.3-codex',
      maxTokens: 4096,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([direct, unrelatedCodex]);
    await prefs.setActiveProfileId(direct.id);

    final service = ModelChannelService(preferencesService: prefs);
    final channel = ModelChannel(
      id: 'ch_keyless',
      name: 'New Endpoint',
      baseUrl: 'https://new.provider.example',
      apiFormat: ProviderProfile.openaiFormat,
      models: const ['gpt-4o'],
      syncToCodex: true,
    );
    await service.saveChannel(channel); // no API key saved

    final result = await service.syncChannelToProfiles(
      channel.id,
      targetDirectProfileId: direct.id,
    );

    final updatedDirect =
        prefs.profiles.firstWhere((p) => p.id == direct.id);
    expect(updatedDirect.baseUrl, 'https://new.provider.example');
    expect(updatedDirect.apiKey, isEmpty);

    // Unrelated Codex profile must remain untouched; a dedicated Codex profile is created.
    final preservedCodex =
        prefs.profiles.firstWhere((p) => p.id == 'unrelated_codex');
    expect(preservedCodex.baseUrl, 'https://existing-codex.example');
    expect(preservedCodex.apiKey, 'sk-existing-codex');
    expect(result.codexProfileId, isNot('unrelated_codex'));
    expect(result.createdCount, 1);
  });

  test('#4 FloatingAssist blocks Codex CLI in Plan mode fail-closed', () async {
    var codexRunInvocations = 0;
    final pushed = <({String type, String text})>[];
    final coordinator = FloatingAssistCoordinator(
      profileProvider: () => ProviderProfile(
        id: 'codex_p',
        name: 'Codex',
        apiFormat: ProviderProfile.codexCliFormat,
        apiKey: '',
        baseUrl: '',
        model: 'gpt-5.3-codex',
        maxTokens: 4096,
        thinkingBudget: 0,
        temperature: 0.7,
      ),
      baseUrlResolver: (_) => '',
      modelResolver: (p) => p.effectiveModel,
      apiFormatResolver: (_) => ApiFormat.openai,
      envVarsProvider: () => const {},
      workspaceRootProvider: () => '/root/workspace',
      llmFactory: LlmService.new,
      codexFactory: () {
        final ctrl = StreamController<AgentEvent>();
        return _SequencedCodexRunner(
          ctrl,
          onPrompt: (_) => codexRunInvocations++,
          readOnlySandboxSupported: false,
        );
      },
      agentModeProvider: () => AgentMode.plan,
      pushEvent: ({
        required String requestId,
        required String type,
        required String text,
        String? modelLabel,
      }) async {
        pushed.add((type: type, text: text));
        return true;
      },
    );

    await coordinator.handleRequest(const FloatingAssistRequest(
      requestId: 'req-plan-1',
      mode: FloatingAssistMode.ask,
      prompt: 'summarize screen',
      screenText: 'screen content',
      packageName: 'com.example.app',
      includeScreen: false,
    ));

    expect(codexRunInvocations, 0);
    expect(pushed.any((e) => e.type == 'error' && e.text.contains('Plan')),
        isTrue);
  });

  test('#5 preserveDraft & explicit empty attachments keep pending files and draft intact',
      () async {
    final controllers = <StreamController<AgentEvent>>[];
    final provider = ChatProvider(
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final sid = provider.currentSession!.id;
    await provider.saveDraft(sid, 'unsent user draft');
    provider.addAttachments([
      PreparedAttachment(
        inputText: 'secret.txt',
        content: TextContent('secret attachment'),
        includeAsContentBlock: true,
      ),
    ]);

    final run = provider.sendMessage(
      'structured handoff prompt',
      attachments: const [],
      sessionId: sid,
      preserveDraft: true,
    );
    await until(() => controllers.length == 1 && controllers.first.hasListener);
    controllers.first.add(AgentComplete('continued'));
    await controllers.first.close();
    await run;

    expect(provider.draftForSession(sid), 'unsent user draft');
    expect(provider.pendingAttachments, hasLength(1));
    final sentUserMsg = provider.currentSession!.messages
        .firstWhere((m) => m.role == 'user');
    expect(sentUserMsg.textContent, 'structured handoff prompt');
    expect(sentUserMsg.textContent, isNot(contains('secret attachment')));
  });

  test('#6 cancelling during initial persistence skips startAgentService',
      () async {
    final enteredPersist = Completer<void>();
    final releasePersist = Completer<void>();
    var initialized = false;
    late ChatProvider provider;
    final storage = SessionStorage(beforeCommitForTesting: (_) async {
      if (initialized &&
          provider.currentSession?.inFlightAgentRun != null &&
          !enteredPersist.isCompleted) {
        enteredPersist.complete();
        await releasePersist.future;
      }
    });

    provider = ChatProvider(
      storage: storage,
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () => _SequencedCodexRunner(
        StreamController<AgentEvent>(),
        onPrompt: (_) {},
      ),
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));
    initialized = true;
    nativeMethods.clear();

    final run = provider.sendMessage('cancel during initial marker');
    await enteredPersist.future.timeout(const Duration(seconds: 2));
    expect(provider.currentSession!.inFlightAgentRun, isNotNull);
    provider.cancelAgent();
    releasePersist.complete();
    await run.timeout(const Duration(seconds: 2));

    expect(nativeMethods, isNot(contains('startAgentService')));
  });

  test('#7 CodexHomeCoordinator migrates legacy thread files and falls back when absent',
      () async {
    final rootfs = Directory('${tempDir.path}/rootfs')..createSync();
    final legacySessions = Directory(
      '${rootfs.path}${CodexCliService.managedCodexHomeGuest}/sessions/2026/12/16',
    )..createSync(recursive: true);
    final rollout = File('${legacySessions.path}/rollout-thread_abc.jsonl');
    await rollout.writeAsString('{"thread":"thread_abc"}\n');

    final homeA = CodexHomeCoordinator.sessionCodexHomeGuest('sess_migrated');
    final migratedOk = await CodexHomeCoordinator.prepareSessionHome(
      rootfsDir: rootfs.path,
      effectiveCodexHome: homeA,
      threadId: 'thread_abc',
    );
    expect(migratedOk, isTrue);
    expect(
      File('${rootfs.path}$homeA/sessions/2026/12/16/rollout-thread_abc.jsonl')
          .existsSync(),
      isTrue,
    );

    final homeB = CodexHomeCoordinator.sessionCodexHomeGuest('sess_missing');
    final missingFirst = await CodexHomeCoordinator.prepareSessionHome(
      rootfsDir: rootfs.path,
      effectiveCodexHome: homeB,
      threadId: 'thread_nonexistent',
    );
    expect(missingFirst, isFalse);

    // Consecutive attempt for the same missing thread (e.g. after cancelled
    // fallback) must STILL return false, never falsely treated as ready.
    final missingSecond = await CodexHomeCoordinator.prepareSessionHome(
      rootfsDir: rootfs.path,
      effectiveCodexHome: homeB,
      threadId: 'thread_nonexistent',
    );
    expect(missingSecond, isFalse);

    // Once a real thread ID is recorded, it IS recognized as ready.
    await CodexHomeCoordinator.recordKnownThread(
      rootfsDir: rootfs.path,
      effectiveCodexHome: homeB,
      threadId: 'thread_fresh_1',
    );
    final freshReady = await CodexHomeCoordinator.prepareSessionHome(
      rootfsDir: rootfs.path,
      effectiveCodexHome: homeB,
      threadId: 'thread_fresh_1',
    );
    expect(freshReady, isTrue);
  });

  test('#8 & #9 AndroidManifest declares VIBRATE and POST_PROMOTED_NOTIFICATIONS',
      () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android.permission.VIBRATE'));
    expect(manifest, contains('android.permission.POST_PROMOTED_NOTIFICATIONS'));
  });

  test('#11 EngineHandoffService excludes failed tool calls from completed work',
      () {
    final session = ChatSession(
      id: 'handoff_err',
      title: 'Handoff Error Filtering',
      messages: [
        ChatMessage.user('Edit app.dart and update todos'),
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 't_ok_todo',
              name: 'todo_write',
              input: {
                'todos': [
                  {'content': 'Real task', 'status': 'pending'},
                ],
              },
            ),
            ToolUseContent(
              id: 't_err_todo',
              name: 'todo_write',
              input: {
                'todos': [
                  {'content': 'Bogus failed task', 'status': 'completed'},
                ],
              },
            ),
            ToolUseContent(
              id: 't_denied_write',
              name: 'write_file',
              input: {'path': 'lib/denied.dart', 'content': 'bad'},
            ),
            ToolUseContent(
              id: 't_failed_read',
              name: 'read_file',
              input: {'path': 'lib/missing.dart'},
            ),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(toolUseId: 't_ok_todo', output: 'ok'),
            ToolResultContent(
              toolUseId: 't_err_todo',
              output: 'Error: denied',
              isError: true,
            ),
            ToolResultContent(
              toolUseId: 't_denied_write',
              output: 'User denied write_file',
              isError: true,
            ),
            ToolResultContent(
              toolUseId: 't_failed_read',
              output: 'Error: not found',
              isError: true,
            ),
          ],
        ),
      ],
    );

    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.direct,
    );

    expect(packet.pendingTodos.map((t) => t.content), ['Real task']);
    expect(packet.completedTodos, isEmpty);
    expect(packet.filesChanged, isEmpty);
    expect(packet.filesRead, isEmpty);
    expect(
      packet.verifications.where((v) => !v.passed).length,
      greaterThanOrEqualTo(3),
    );
  });

  testWidgets('#12 ClawChatApp startup loads UiFeelPrefs and applies PerformancePolicy',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      UiFeelPrefs.keyRefreshRateMode: UiFeelPrefs.refreshRateMax,
      UiFeelPrefs.keyThermalAutoDegrade: true,
    });
    UiFeelPrefs.instance.resetForTesting(loaded: false);
    PerformancePolicy.instance.resetForTesting();

    final runtimeInfo = AppRuntimeInfo.forTesting();
    final httpRegistry = AppHttpClientRegistry(runtimeInfo: runtimeInfo);
    addTearDown(httpRegistry.dispose);

    await tester.pumpWidget(
      ClawChatApp(
        runtimeInfo: runtimeInfo,
        httpRegistry: httpRegistry,
        homeForTesting: const SizedBox.shrink(),
      ),
    );
    await tester.pumpAndSettle();

    expect(UiFeelPrefs.instance.isLoaded, isTrue);
    expect(PerformancePolicy.instance.snapshot.refreshRateMode,
        RefreshRateMode.max);
    // Mock native thermalStatus=2 (moderate) clamps max -> auto when thermalAutoDegrade=true.
    expect(PerformancePolicy.instance.snapshot.isThermallyThrottled, isTrue);
    expect(PerformancePolicy.instance.snapshot.effectiveRefreshRateMode,
        RefreshRateMode.auto);
    expect(nativeMethods, contains('getDevicePerformanceStatus'));
    expect(nativeMethods, contains('setRefreshRateMode'));
  });

  test('#13 OpenAI 400 compat fallback followed by 429 stays within 4 total HTTP requests',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0;
      server.listen((req) async {
        await req.drain();
        requests++;
        if (requests == 1) {
          req.response.statusCode = 400;
          req.response.write(
              'Unsupported parameter: max_tokens, use max_completion_tokens');
        } else {
          req.response.statusCode = 429;
          req.response.write('rate limited');
        }
        await req.response.close();
      });

      final llm = LlmService(
        LlmConfig.openai(
          apiKey: 'test',
          model: 'gpt-4o-mini',
          baseUrl: 'http://127.0.0.1:${server.port}',
        ),
        timeoutScheduler: _FastClock(),
      );
      addTearDown(llm.dispose);

      final events = await llm
          .chatStream(system: '', messages: const [], tools: const [])
          .toList();
      expect(events.last, isA<StreamError>());
      expect(requests, greaterThanOrEqualTo(2));
      expect(requests, lessThanOrEqualTo(4));
    }, _RealHttpOverrides());
  });

  test('follow-up #1 blank base URL sync across Anthropic -> OpenAI clears old API key',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final anthropicDefault = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.anthropicFormat,
      baseUrl: '',
      apiKey: 'sk-ant-secret-key',
    );
    await prefs.updateActiveProfile(anthropicDefault);

    final service = ModelChannelService(preferencesService: prefs);
    final openaiBlankChannel = ModelChannel(
      id: 'ch_openai_blank',
      name: 'OpenAI Default',
      baseUrl: '',
      apiFormat: ProviderProfile.openaiFormat,
      models: const ['gpt-4o'],
      syncToCodex: false,
      syncToMedia: false,
    );
    await service.saveChannel(openaiBlankChannel); // keyless

    await service.syncChannelToProfiles(
      openaiBlankChannel.id,
      targetDirectProfileId: anthropicDefault.id,
    );

    final updated = prefs.profiles.firstWhere((p) => p.id == anthropicDefault.id);
    expect(updated.apiFormat, ProviderProfile.openaiFormat);
    expect(updated.apiKey, isEmpty);
  });

  test('follow-up #3 rejected automatic follow-up restores queued text and attachments',
      () async {
    final controllers = <StreamController<AgentEvent>>[];
    final provider = ChatProvider(
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final sid = provider.currentSession!.id;
    final turn1 = provider.sendMessage('turn 1');
    await until(() => controllers.length == 1 && controllers.first.hasListener);

    final qStatus = await provider.sendMessage(
      'queued text must not be lost',
      attachments: [
        PreparedAttachment(
          inputText: 'doc.txt',
          content: TextContent('doc body'),
          includeAsContentBlock: true,
        ),
      ],
      sessionId: sid,
    );
    expect(qStatus, SendMessageStatus.queued);

    // Switch to a keyless OpenAI profile so automatic follow-up gets rejected.
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      apiKey: '',
      baseUrl: 'https://api.openai.com',
    ));

    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await until(() => provider.currentQueuedMessage != null);
    expect(provider.currentQueuedMessage, contains('queued text must not be lost'));
    expect(provider.currentQueuedMessage, contains('+1 个附件'));
    // Restore valid Codex profile and steer to verify both text & attachment survived.
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));
    final steered = provider.steerWithQueuedMessage();
    await until(() => controllers.length == 2 && controllers[1].hasListener);
    controllers[1].add(AgentTextDelta('done after restore'));
    controllers[1].add(AgentComplete('done after restore'));
    await controllers[1].close();
    await steered;
    final restoredUser = provider.currentSession!.messages
        .where((m) => m.role == 'user')
        .last;
    expect(restoredUser.textContent, contains('queued text must not be lost'));
    expect(restoredUser.textContent, contains('doc body'));
  });

  test('follow-up #6 EngineHandoffService matches reused tool IDs chronologically across turns',
      () {
    final session = ChatSession(
      id: 'reused_ids',
      title: 'Reused Tool IDs',
      messages: [
        ChatMessage.user('Edit a.dart then b.dart'),
        // Turn 1: item_1 succeeds on lib/a.dart, item_2 fails on lib/c.dart
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 'item_1',
              name: 'edit_file',
              input: {'path': 'lib/a.dart'},
            ),
            ToolUseContent(
              id: 'item_2',
              name: 'edit_file',
              input: {'path': 'lib/c.dart'},
            ),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(toolUseId: 'item_1', output: 'ok'),
            ToolResultContent(
              toolUseId: 'item_2',
              output: 'Error: failed',
              isError: true,
            ),
          ],
        ),
        // Turn 2: item_1 fails on lib/b.dart, item_2 succeeds on lib/d.dart
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 'item_1',
              name: 'edit_file',
              input: {'path': 'lib/b.dart'},
            ),
            ToolUseContent(
              id: 'item_2',
              name: 'edit_file',
              input: {'path': 'lib/d.dart'},
            ),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(
              toolUseId: 'item_1',
              output: 'Error: denied',
              isError: true,
            ),
            ToolResultContent(toolUseId: 'item_2', output: 'ok'),
          ],
        ),
      ],
    );

    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.codexCli,
    );
    final changedPaths = packet.filesChanged.map((f) => f.path).toSet();
    expect(changedPaths, {'lib/a.dart', 'lib/d.dart'});
    final failedCommands =
        packet.verifications.where((v) => !v.passed).map((v) => v.command).toSet();
    expect(failedCommands, containsAll(['edit_file(lib/c.dart)', 'edit_file(lib/b.dart)']));
  });

  test('round3 #1 blank Anthropic channel never binds mediaProfileId & media rejects blank Anthropic profile',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final antProfile = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.anthropicFormat,
      baseUrl: 'https://api.anthropic.com',
      apiKey: 'sk-ant-explicit-key',
    );
    await prefs.updateActiveProfile(antProfile);
    prefs.mediaProfileId = antProfile.id;

    final service = ModelChannelService(preferencesService: prefs);
    final blankAntChannel = ModelChannel(
      id: 'ch_ant_blank',
      name: 'Anthropic Official',
      baseUrl: '',
      apiFormat: ProviderProfile.anthropicFormat,
      models: const ['claude-sonnet-4'],
      syncToCodex: false,
      syncToMedia: true,
    );
    await service.saveChannel(blankAntChannel); // keyless

    final result = await service.syncChannelToProfiles(
      blankAntChannel.id,
      targetDirectProfileId: antProfile.id,
    );
    expect(result.mediaProfileId, isNull);
    expect(prefs.mediaProfileId, isNull);

    // Even if explicitly forced, media tools refuse blank-URL Anthropic profiles
    // instead of sending the Anthropic key to OpenAI's default endpoint.
    prefs.mediaProfileId = antProfile.id;
    prefs.imageGenModels = const ['gpt-image-1'];
    final mediaErr = await ImageGenTool(prefs).execute({'prompt': 'cat'});
    expect(mediaErr, contains('Anthropic'));

    // Round 4 #1: keyed blank-URL Anthropic channel with both syncToCodex &
    // syncToMedia enabled must NEVER copy the Anthropic key into Codex or bind
    // mediaProfileId.
    final keyedBlankAnt = ModelChannel(
      id: 'ch_ant_keyed_blank',
      name: 'Keyed Official Anthropic',
      baseUrl: '',
      apiFormat: ProviderProfile.anthropicFormat,
      models: const ['claude-sonnet-4'],
      syncToCodex: true,
      syncToMedia: true,
    );
    await service.saveChannel(keyedBlankAnt, apiKey: 'sk-ant-real-secret');
    final keyedResult = await service.syncChannelToProfiles(keyedBlankAnt.id);
    expect(keyedResult.codexProfileId, isNull);
    expect(keyedResult.mediaProfileId, isNull);
    expect(
      prefs.profiles.where((p) => p.apiFormat == ProviderProfile.codexCliFormat),
      isEmpty,
    );

    // Round 4 #2: unrelated bindCodexProfileToChannel must NOT clear an
    // explicit blank-URL Anthropic mediaProfileId selection.
    prefs.mediaProfileId = antProfile.id;
    final codexProfile = ProviderProfile(
      id: 'codex_unrelated',
      name: 'Codex Unrelated',
      apiFormat: ProviderProfile.codexCliFormat,
      baseUrl: 'https://gw.example/v1',
      apiKey: 'sk-gw',
      model: 'gpt-5-codex',
      maxTokens: 4096,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([...prefs.profiles, codexProfile]);
    final gwChannel = ModelChannel(
      id: 'ch_gw_codex',
      name: 'GW Codex',
      baseUrl: 'https://gw.example/v1',
      apiFormat: ProviderProfile.openaiFormat,
      models: const ['gpt-5-codex'],
      syncToCodex: true,
      syncToMedia: false,
    );
    await service.saveChannel(gwChannel, apiKey: 'sk-gw-2');
    await service.bindCodexProfileToChannel(
      channelId: gwChannel.id,
      codexProfileId: codexProfile.id,
    );
    expect(prefs.mediaProfileId, antProfile.id);
  });

  test('round3 #2 endpoint comparison preserves query parameters across tenants',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final tenantA = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'https://gateway.example/v1?tenant=A',
      apiKey: 'sk-tenant-a-secret',
    );
    await prefs.updateActiveProfile(tenantA);

    final service = ModelChannelService(preferencesService: prefs);
    final tenantBChannel = ModelChannel(
      id: 'ch_tenant_b',
      name: 'Gateway Tenant B',
      baseUrl: 'https://gateway.example/v1?tenant=B',
      apiFormat: ProviderProfile.openaiFormat,
      models: const ['gpt-4o'],
      syncToCodex: false,
      syncToMedia: false,
    );
    await service.saveChannel(tenantBChannel); // keyless

    await service.syncChannelToProfiles(
      tenantBChannel.id,
      targetDirectProfileId: tenantA.id,
    );
    final updated = prefs.profiles.firstWhere((p) => p.id == tenantA.id);
    expect(updated.baseUrl, 'https://gateway.example/v1?tenant=B');
    expect(updated.apiKey, isEmpty);
  });

  test('round3 #3 post-admission save failure on automatic follow-up surfaces error without duplicating queue',
      () async {
    final saveFailed = Completer<void>();
    late ChatProvider provider;
    final storage = SessionStorage(beforeCommitForTesting: (_) async {
      final hasFollowUp = provider.currentSession?.messages.any(
            (m) => m.role == 'user' && m.textContent == 'follow-up admitted once',
          ) ??
          false;
      if (hasFollowUp && !saveFailed.isCompleted) {
        saveFailed.complete();
        throw const FileSystemException('simulated post-admission disk error');
      }
    });
    final controllers = <StreamController<AgentEvent>>[];
    provider = ChatProvider(
      storage: storage,
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final sid = provider.currentSession!.id;
    final turn1 = provider.sendMessage('turn 1');
    await until(() => controllers.length == 1 && controllers.first.hasListener);
    await provider.sendMessage('follow-up admitted once', sessionId: sid);

    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await saveFailed.future.timeout(const Duration(seconds: 2));
    await until(() => provider.agentStatus == AgentStatus.error);

    // No second runner started, error surfaced cleanly, message appended once
    // and NOT duplicated back into the queue.
    expect(controllers.length, 1);
    expect(provider.errorMessage, contains('自动发送排队消息失败'));
    final userTexts = provider.currentSession!.messages
        .where((m) => m.role == 'user')
        .map((m) => m.textContent)
        .toList();
    expect(userTexts.where((t) => t == 'follow-up admitted once').length, 1);
    expect(provider.currentQueuedMessage, isNull);
  });

  test('round3 #4 incomplete earlier tool call cannot steal a later turn result with same ID',
      () {
    final session = ChatSession(
      id: 'incomplete_steal',
      title: 'Incomplete Tool Call',
      messages: [
        ChatMessage.user('Try edit 1'),
        // Turn 1: incomplete edit_file (no ToolResultContent)
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 'item_1',
              name: 'edit_file',
              input: {'path': 'lib/first_incomplete.dart'},
            ),
          ],
        ),
        ChatMessage.user('Try edit 2'),
        // Turn 2: failed edit_file reusing item_1
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 'item_1',
              name: 'edit_file',
              input: {'path': 'lib/second_failed.dart'},
            ),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(
              toolUseId: 'item_1',
              output: 'Error: permission denied',
              isError: true,
            ),
          ],
        ),
      ],
    );

    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.codexCli,
    );
    expect(packet.filesChanged, isEmpty);
    final failedEdit = packet.verifications.firstWhere((v) => !v.passed);
    expect(failedEdit.command, 'edit_file(lib/second_failed.dart)');
    expect(failedEdit.provenance.messageIndex, 3);
  });

  test('round5 #1+#2 scheme-less/malformed & explicit official Anthropic URLs are blocked for Codex & Media',
      () async {
    final prefs = PreferencesService();
    await prefs.init();

    // Start with a media-bound gateway profile that will later be updated to
    // explicit https://api.anthropic.com.
    final gatewayProfile = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'https://gateway.corp.example/v1',
      apiKey: 'sk-gateway-initial',
    );
    await prefs.updateActiveProfile(gatewayProfile);
    prefs.mediaProfileId = gatewayProfile.id;
    prefs.imageGenModels = const ['gpt-image-1'];

    final service = ModelChannelService(preferencesService: prefs);

    // 1. Scheme-less & malformed Anthropic URLs + malformed OpenAI URL must be
    // rejected for Codex & Media and report explicit skipped flags.
    for (final (id, format, url) in const [
      ('ch_ant_schemeless', ProviderProfile.anthropicFormat, 'api.anthropic.com'),
      ('ch_ant_fqdn_dot', ProviderProfile.anthropicFormat, 'https://api.anthropic.com.'),
      ('ch_ant_bad_url', ProviderProfile.anthropicFormat, 'not a url'),
      ('ch_oai_schemeless', ProviderProfile.openaiFormat, 'proxy.example.com'),
    ]) {
      final ch = ModelChannel(
        id: id,
        name: id,
        baseUrl: url,
        apiFormat: format,
        models: const ['claude-sonnet-4'],
        syncToCodex: true,
        syncToMedia: true,
      );
      expect(ModelChannelService.isOpenAiCompatibleChannel(ch), isFalse);
      await service.saveChannel(ch, apiKey: 'sk-secret-$id');
      final res = await service.syncChannelToProfiles(
        ch.id,
        syncDirect: false,
        syncCodex: true,
        syncMedia: true,
      );
      expect(res.codexProfileId, isNull);
      expect(res.mediaProfileId, isNull);
      expect(res.codexSkippedIncompatible, isTrue);
      expect(res.mediaSkippedIncompatible, isTrue);
      expect(res.hasSkippedTargets, isTrue);
      expect(res.totalAffectedProfiles, 0);
    }
    expect(
      prefs.profiles.where((p) => p.apiFormat == ProviderProfile.codexCliFormat),
      isEmpty,
    );

    // 2. Updating the media-bound gateway profile to explicit official
    // https://api.anthropic.com unbinds mediaProfileId and media tools refuse it.
    final explicitOfficialAnt = ModelChannel(
      id: 'ch_ant_explicit_official',
      name: 'Official Anthropic Explicit',
      baseUrl: 'https://api.anthropic.com',
      apiFormat: ProviderProfile.anthropicFormat,
      models: const ['claude-sonnet-4'],
      syncToCodex: true,
      syncToMedia: true,
    );
    await service.saveChannel(explicitOfficialAnt, apiKey: 'sk-ant-official-key');
    final explicitRes = await service.syncChannelToProfiles(
      explicitOfficialAnt.id,
      targetDirectProfileId: gatewayProfile.id,
    );
    expect(explicitRes.codexProfileId, isNull);
    expect(explicitRes.mediaProfileId, isNull);
    expect(explicitRes.codexSkippedIncompatible, isTrue);
    expect(explicitRes.mediaSkippedIncompatible, isTrue);
    expect(prefs.mediaProfileId, isNull);

    // Even if forced back to that explicit official Anthropic profile,
    // ImageGenTool refuses to route to it.
    prefs.mediaProfileId = gatewayProfile.id;
    final officialMediaErr = await ImageGenTool(prefs).execute({'prompt': 'cat'});
    expect(officialMediaErr, contains('Anthropic'));

    // Also verify malformed OpenAI URL is rejected by media tools.
    final badOpenAi = gatewayProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'proxy.example.com',
      apiKey: 'sk-proxy',
    );
    await prefs.updateActiveProfile(badOpenAi);
    prefs.mediaProfileId = badOpenAi.id;
    final badUrlMediaErr = await ImageGenTool(prefs).execute({'prompt': 'cat'});
    expect(badUrlMediaErr, contains('Base URL'));
  });

  test('round5 #4 late queued-send save failure after cancelAgent preserves cancelled state',
      () async {
    final saveReached = Completer<void>();
    final releaseSave = Completer<void>();
    late ChatProvider provider;
    final storage = SessionStorage(beforeCommitForTesting: (_) async {
      final hasFollowUp = provider.currentSession?.messages.any(
            (m) => m.role == 'user' && m.textContent == 'queued before cancel',
          ) ??
          false;
      if (hasFollowUp && !saveReached.isCompleted) {
        saveReached.complete();
        await releaseSave.future;
        throw const FileSystemException('late disk error after cancel');
      }
    });
    final controllers = <StreamController<AgentEvent>>[];
    provider = ChatProvider(
      storage: storage,
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final sid = provider.currentSession!.id;
    final turn1 = provider.sendMessage('turn 1');
    await until(() => controllers.length == 1 && controllers.first.hasListener);
    await provider.sendMessage('queued before cancel', sessionId: sid);

    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await saveReached.future.timeout(const Duration(seconds: 2));
    provider.cancelAgent(sessionId: sid);
    releaseSave.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(controllers.length, 1);
    expect(provider.statusForSession(sid), AgentStatus.idle);
    expect(provider.errorForSession(sid), isNull);
  });

  test('round5 #4 late queued-send save failure after deleteSession does not recreate run state or error',
      () async {
    final saveReached = Completer<void>();
    final releaseSave = Completer<void>();
    late ChatProvider provider;
    late String deletedId;
    final storage = SessionStorage(beforeCommitForTesting: (sessionId) async {
      final session =
          provider.sessions.where((s) => s.id == sessionId).firstOrNull;
      final hasFollowUp = session?.messages.any(
            (m) => m.role == 'user' && m.textContent == 'queued before delete',
          ) ??
          false;
      if (hasFollowUp && !saveReached.isCompleted) {
        saveReached.complete();
        await releaseSave.future;
        throw const FileSystemException('session tombstoned on delete');
      }
    });
    final controllers = <StreamController<AgentEvent>>[];
    provider = ChatProvider(
      storage: storage,
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    deletedId = provider.currentSession!.id;
    final turn1 = provider.sendMessage('turn 1');
    await until(() => controllers.length == 1 && controllers.first.hasListener);
    await provider.sendMessage('queued before delete', sessionId: deletedId);

    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await saveReached.future.timeout(const Duration(seconds: 2));
    final deleteFuture = provider.deleteSession(deletedId);
    releaseSave.complete();
    await deleteFuture;
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(controllers.length, 1);
    expect(provider.sessions.any((s) => s.id == deletedId), isFalse);
    expect(provider.statusForSession(deletedId), AgentStatus.idle);
    expect(provider.errorForSession(deletedId), isNull);
  });

  test('round6 #1 unbinding incompatible media profile never auto-falls back to blank-URL Anthropic active profile',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final blankAnthropicActive = prefs.activeProfile.copyWith(
      name: 'Official Anthropic Active',
      apiFormat: ProviderProfile.anthropicFormat,
      baseUrl: '',
      apiKey: 'sk-ant-active-secret',
    );
    final gatewayProfile = ProviderProfile(
      id: 'prof_gateway_media',
      name: 'Corporate Gateway',
      apiFormat: ProviderProfile.anthropicFormat,
      baseUrl: 'https://gateway.corp.example/v1',
      apiKey: 'sk-gw-initial',
      model: 'claude-sonnet-4',
      maxTokens: 4096,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([blankAnthropicActive, gatewayProfile]);
    await prefs.setActiveProfileId(blankAnthropicActive.id);
    prefs.mediaProfileId = gatewayProfile.id;
    prefs.imageGenModels = const ['gpt-image-1'];

    final service = ModelChannelService(preferencesService: prefs);
    final updatedOfficial = ModelChannel(
      id: 'ch_became_official_ant',
      name: 'Now Official Anthropic',
      apiFormat: ProviderProfile.anthropicFormat,
      baseUrl: 'https://api.anthropic.com',
      models: const ['claude-sonnet-4'],
      syncToCodex: true,
      syncToMedia: true,
    );
    await service.saveChannel(updatedOfficial, apiKey: 'sk-ant-updated');
    await service.syncChannelToProfiles(
      updatedOfficial.id,
      targetDirectProfileId: gatewayProfile.id,
    );

    expect(prefs.mediaProfileId, isNull);
    expect(prefs.resolveMediaProfile(), isNull);
    final mediaErr = await ImageGenTool(prefs).execute({'prompt': 'cat'});
    expect(mediaErr, contains('未找到可用的 API 代理配置'));
  });

  test('round6 #2 persistInitialMarker failure on queued follow-up surfaces error instead of going idle',
      () async {
    final markerFailed = Completer<void>();
    late ChatProvider provider;
    final storage = SessionStorage(beforeCommitForTesting: (sessionId) async {
      final session =
          provider.sessions.where((s) => s.id == sessionId).firstOrNull;
      final hasFollowUp = session?.messages.any(
            (m) => m.role == 'user' && m.textContent == 'queued marker fail',
          ) ??
          false;
      // Allow the queued user message save to succeed, then fail specifically
      // when _runAgentForSession persists the initial recovery marker.
      if (hasFollowUp &&
          session?.inFlightAgentRun != null &&
          !markerFailed.isCompleted) {
        markerFailed.complete();
        throw const FileSystemException('simulated persistInitialMarker failure');
      }
    });
    final controllers = <StreamController<AgentEvent>>[];
    provider = ChatProvider(
      storage: storage,
      enableScheduleTicker: false,
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final ctrl = StreamController<AgentEvent>();
        controllers.add(ctrl);
        return _SequencedCodexRunner(ctrl, onPrompt: (_) {});
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(provider.activeProfile.copyWith(
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
    ));

    final sid = provider.currentSession!.id;
    final turn1 = provider.sendMessage('turn 1');
    await until(() => controllers.length == 1 && controllers.first.hasListener);
    await provider.sendMessage('queued marker fail', sessionId: sid);

    controllers.first.add(AgentTextDelta('done 1'));
    controllers.first.add(AgentComplete('done 1'));
    await controllers.first.close();
    await turn1;

    await markerFailed.future.timeout(const Duration(seconds: 2));
    await until(() => provider.agentStatus == AgentStatus.error);

    expect(controllers.length, 1);
    expect(provider.agentStatus, AgentStatus.error);
    expect(provider.errorMessage, contains('persistInitialMarker'));
  });

  test('round6 #3 remote HTTP gateways are rejected while localhost/loopback HTTP stays accepted',
      () async {
    final prefs = PreferencesService();
    await prefs.init();
    final existingMedia = prefs.activeProfile.copyWith(
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'https://valid.gateway.example/v1',
      apiKey: 'sk-valid',
    );
    await prefs.updateActiveProfile(existingMedia);
    prefs.mediaProfileId = existingMedia.id;
    prefs.imageGenModels = const ['gpt-image-1'];

    // Local development hosts remain compatible across Anthropic & OpenAI.
    for (final localUrl in const [
      'http://localhost:8080/v1',
      'http://127.0.0.1:8080/v1',
      'http://[::1]:8080/v1',
    ]) {
      expect(
        ProviderProfile.supportsOpenAiCompatibleEndpoint(
          apiFormat: ProviderProfile.openaiFormat,
          baseUrl: localUrl,
        ),
        isTrue,
      );
      expect(
        ProviderProfile.supportsOpenAiCompatibleEndpoint(
          apiFormat: ProviderProfile.anthropicFormat,
          baseUrl: localUrl,
        ),
        isTrue,
      );
    }

    // Remote cleartext HTTP gateway must be rejected for Codex & Media sync.
    final remoteHttpChannel = ModelChannel(
      id: 'ch_remote_http',
      name: 'Insecure Remote HTTP',
      apiFormat: ProviderProfile.openaiFormat,
      baseUrl: 'http://gateway.example/v1',
      models: const ['gpt-image-1'],
      syncToCodex: true,
      syncToMedia: true,
    );
    expect(
      ModelChannelService.isOpenAiCompatibleChannel(remoteHttpChannel),
      isFalse,
    );
    final service = ModelChannelService(preferencesService: prefs);
    await service.saveChannel(remoteHttpChannel, apiKey: 'sk-remote-http');
    final res = await service.syncChannelToProfiles(remoteHttpChannel.id);
    expect(res.codexProfileId, isNull);
    expect(res.mediaProfileId, isNull);
    expect(res.codexSkippedIncompatible, isTrue);
    expect(res.mediaSkippedIncompatible, isTrue);
    // Existing valid media binding is untouched.
    expect(prefs.mediaProfileId, existingMedia.id);

    // If a remote HTTP profile is explicitly forced as mediaProfileId,
    // ImageGenTool returns a clean config error instead of throwing uncaught.
    final remoteHttpProfile = existingMedia.copyWith(
      baseUrl: 'http://gateway.example/v1',
    );
    await prefs.updateActiveProfile(remoteHttpProfile);
    prefs.mediaProfileId = remoteHttpProfile.id;
    final err = await ImageGenTool(prefs).execute({'prompt': 'cat'});
    expect(err, startsWith('Error: '));
    expect(err, contains('https://'));
  });
}
