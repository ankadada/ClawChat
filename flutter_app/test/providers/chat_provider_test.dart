import 'dart:async';
import 'dart:io';

import 'package:clawchat/constants.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/provider_error_classifier.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControllableCodexRunner extends CodexCliRunner {
  _ControllableCodexRunner(this._controller);

  final StreamController<AgentEvent> _controller;
  bool cancelled = false;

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
    cancelled = true;
    if (!_controller.isClosed) {
      _controller.close();
    }
  }
}

class _FakeLlmService extends LlmService {
  _FakeLlmService(
    super.config, {
    required this.onStream,
    this.onChat,
  });

  final Stream<StreamEvent> Function(LlmConfig config) onStream;
  final Future<LlmResponse> Function(LlmConfig config)? onChat;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) =>
      onStream(config);

  @override
  Future<LlmResponse> chat({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) async {
    if (onChat != null) return onChat!(config);
    return const LlmResponse(
      stopReason: 'end_turn',
      content: [ContentBlock(type: 'text', text: '智能会话标题')],
    );
  }
}

class _FakeCodexRunner extends CodexCliRunner {
  _FakeCodexRunner(this._events);

  final List<AgentEvent> _events;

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
    for (final event in _events) {
      yield event;
    }
  }
}

class _InMemoryDraftStorage implements DraftProtectedStorage {
  String? _value;

  @override
  Future<String?> read(String key) async => _value;

  @override
  Future<void> write(String key, String value) async => _value = value;

  @override
  Future<void> delete(String key) async => _value = null;
}

class _ManualTimer implements Timer {
  _ManualTimer(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _tick++;
    _callback();
  }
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
    tempDir = await Directory.systemTemp.createTemp('clawchat_provider_');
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
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  ChatProvider createProvider() {
    return ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip assets in unit test'),
      ),
    );
  }

  Future<void> waitUntil(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final stopwatch = Stopwatch()..start();
    while (!condition() && stopwatch.elapsed < timeout) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: 'condition did not become true in time');
  }

  test('reuses unused empty session and creates a new session once current has content', () async {
    final provider = createProvider();
    await provider.init();

    expect(provider.isInitialized, isTrue);
    expect(provider.sessions, hasLength(1));
    final firstId = provider.currentSessionId!;

    // Tapping "new chat" repeatedly on an already-empty session must not spawn duplicates.
    final reusedCurrent = await provider.createNewSession();
    expect(reusedCurrent.id, firstId);
    expect(provider.sessions, hasLength(1));

    // Once the session is renamed or has messages, creating a new session adds a fresh one.
    await provider.renameSession(firstId, '研究笔记');
    expect(provider.currentSession?.title, '研究笔记');

    final second = await provider.createNewSession();
    expect(second.id, isNot(firstId));
    expect(provider.sessions, hasLength(2));
    expect(provider.currentSessionId, second.id);

    // Switching back to the non-empty/named session and tapping "new chat"
    // reuses the existing unused empty session instead of spawning a third one.
    provider.selectSession(firstId);
    expect(provider.currentSessionId, firstId);
    final reusedExisting = await provider.createNewSession();
    expect(reusedExisting.id, second.id);
    expect(provider.sessions, hasLength(2));
    expect(provider.currentSessionId, second.id);

    await provider.deleteSession(second.id);
    expect(provider.sessions, hasLength(1));
    expect(provider.currentSessionId, firstId);

    provider.dispose();
  });

  test('persists drafts per session and clears cleanly', () async {
    final provider = createProvider();
    await provider.init();
    final sid = provider.currentSessionId!;

    await provider.saveDraft(sid, '未发送的草稿');
    expect(provider.draftForSession(sid), '未发送的草稿');

    await provider.clearAllDrafts();
    expect(provider.draftForSession(sid), isEmpty);
    provider.dispose();
  });

  test('surfaces friendly error when sending without configured API key', () async {
    final provider = createProvider();
    await provider.init();

    await provider.sendMessage('hello');
    expect(provider.agentStatus, AgentStatus.error);
    expect(provider.errorMessage, contains('API Key'));
    provider.dispose();
  });

  test('toggles accessibility automation preference and imports local skill', () async {
    final provider = createProvider();
    await provider.init();

    expect(provider.prefs.allowAccessibilityUi, isFalse);
    provider.setAllowAccessibilityUi(true);
    expect(provider.prefs.allowAccessibilityUi, isTrue);

    final imported = await provider.importSkill(
      id: 'quick-note',
      markdownContent: '---\nname: Quick Note\ndescription: Save notes\n---\nBody',
    );
    expect(imported.id, 'quick-note');
    expect(provider.skills.any((s) => s.id == 'quick-note'), isTrue);

    provider.dispose();
  });

  test('parseDirectMediaSlashCommand parses /image and /video shortcuts and ignores plain prompts', () {
    final img = ChatProvider.parseDirectMediaSlashCommand('/image 一只在雨夜霓虹下的黑猫');
    expect(img, isNotNull);
    expect(img!.kind, 'image');
    expect(img.prompt, '一只在雨夜霓虹下的黑猫');

    final imgCn = ChatProvider.parseDirectMediaSlashCommand('/画图 极简线条图标');
    expect(imgCn, isNotNull);
    expect(imgCn!.kind, 'image');
    expect(imgCn.prompt, '极简线条图标');

    final vid = ChatProvider.parseDirectMediaSlashCommand('/video 海边日落延时摄影');
    expect(vid, isNotNull);
    expect(vid!.kind, 'video');
    expect(vid.prompt, '海边日落延时摄影');

    final vidCn = ChatProvider.parseDirectMediaSlashCommand('/视频 无人机航拍雪山');
    expect(vidCn, isNotNull);
    expect(vidCn!.kind, 'video');

    expect(ChatProvider.parseDirectMediaSlashCommand('/image   '), isNull);
    expect(ChatProvider.parseDirectMediaSlashCommand('/video'), isNull);
    expect(ChatProvider.parseDirectMediaSlashCommand('帮我画一张图'), isNull);
    expect(ChatProvider.parseDirectMediaSlashCommand('/unknown foo'), isNull);
  });

  test('queues and clears a follow-up message per session', () async {
    final provider = createProvider();
    await provider.init();

    expect(provider.currentQueuedMessage, isNull);
    provider.queueMessage('顺便把结果总结成三点');
    expect(provider.currentQueuedMessage, '顺便把结果总结成三点');

    provider.clearQueuedMessage();
    expect(provider.currentQueuedMessage, isNull);
    provider.dispose();
  });

  test('PreferencesService persists only the two accent theme presets', () async {
    final prefs = PreferencesService();
    await prefs.init();

    expect(prefs.themeAccent, PreferencesService.themeAccentMistBlue);
    prefs.themeAccent = PreferencesService.themeAccentGraphite;
    expect(prefs.themeAccent, PreferencesService.themeAccentGraphite);

    // Unsupported value safely normalizes back to mist_blue.
    prefs.themeAccent = 'neon_rainbow';
    expect(prefs.themeAccent, PreferencesService.themeAccentMistBlue);
  });

  test('Codex managed config preserves user skill env vars while blocking internal API keys', () {
    final toml = CodexCliService.buildManagedConfigToml(
      model: 'gpt-5-codex',
      baseUrl: 'https://proxy.example/v1',
      developerInstructions: CodexCliService.buildManagedDeveloperInstructions(
        const ['phone_read'],
        configuredEnvVarNames: const ['GITHUB_TOKEN', 'JIRA_API_TOKEN'],
      ),
    );
    expect(toml, contains('[shell_environment_policy]'));
    expect(toml, contains('inherit = "all"'));
    expect(toml, contains('ignore_default_excludes = true'));
    expect(
      toml,
      contains('exclude = ["CLAWCHAT_*", "CODEX_API_KEY", "OPENAI_API_KEY"]'),
    );
    expect(toml, contains('GITHUB_TOKEN, JIRA_API_TOKEN'));
  });

  test('background agent run updates live progress and fires redacted completion alert only when backgrounded', () async {
    const nativeChannel = MethodChannel(AppConstants.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'startAgentService' ||
          call.method == 'stopAgentServiceForSession' ||
          call.method == 'updateAgentNotification') {
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(nativeChannel, null));

    const secretToken = 'ghp_AbCdEfGhIjKlMnOpQrStUvWxYz1234567890';
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip assets in unit test'),
      ),
      codexRunnerFactory: () => _FakeCodexRunner([
        AgentThinking(),
        AgentToolStart(
          'tu-1',
          'bash',
          {'command': 'curl -H "Authorization: $secretToken" https://api.example'},
          operationId: 'op-1',
        ),
        AgentToolDone('tu-1', 'ok', operationId: 'op-1'),
        AgentTextDelta('任务已完成，使用令牌 $secretToken 写入了结果。'),
        AgentComplete('任务已完成，使用令牌 $secretToken 写入了结果。', inputTokens: 10, outputTokens: 20),
      ]),
    );
    addTearDown(provider.dispose);
    await provider.init();
    provider.prefs.envVars = {'GITHUB_TOKEN': secretToken};
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.codexCliFormat,
        apiKey: '',
        baseUrl: '',
        model: 'gpt-5-codex',
      ),
    );

    // 1) Foreground run: live notification updates happen, but NO completion alert.
    provider.setAppInBackground(false);
    await provider.sendMessage('前台运行测试');
    expect(
      nativeCalls.where((c) => c.method == 'startAgentService'),
      hasLength(1),
    );
    expect(
      nativeCalls.where((c) => c.method == 'stopAgentServiceForSession'),
      hasLength(1),
    );
    final toolUpdates = nativeCalls
        .where((c) =>
            c.method == 'updateAgentNotification' &&
            (c.arguments as Map)['status'] == 'tooling')
        .toList();
    expect(toolUpdates, isNotEmpty);
    expect(
      (toolUpdates.first.arguments as Map)['previewText'].toString(),
      isNot(contains(secretToken)),
    );
    expect(
      nativeCalls.where((c) => c.method == 'showAgentCompleteNotification'),
      isEmpty,
    );

    // 2) Background run: completion notification fires with redacted summary.
    nativeCalls.clear();
    provider.setAppInBackground(true);
    await provider.sendMessage('后台运行测试');
    final completeCalls = nativeCalls
        .where((c) => c.method == 'showAgentCompleteNotification')
        .toList();
    expect(completeCalls, hasLength(1));
    final args = Map<String, dynamic>.from(completeCalls.single.arguments as Map);
    expect(args['sessionId'], provider.currentSessionId);
    expect(args['preview'].toString(), contains('任务已完成'));
    expect(args['preview'].toString(), isNot(contains(secretToken)));

    // 3) Direct /image slash command also runs under ForegroundService protection
    //    and posts a completion notification when finishing in background.
    nativeCalls.clear();
    await provider.sendMessage('/image 雨夜霓虹黑猫');
    expect(
      nativeCalls.where((c) => c.method == 'startAgentService'),
      hasLength(1),
    );
    expect(
      nativeCalls.where((c) => c.method == 'stopAgentServiceForSession'),
      hasLength(1),
    );
    expect(
      nativeCalls.where((c) => c.method == 'showAgentCompleteNotification'),
      hasLength(1),
    );
  });

  test('background tool approval posts redacted notification and resolves via native callback', () async {
    const nativeChannel = MethodChannel(AppConstants.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'showToolApprovalNotification' ||
          call.method == 'clearToolApprovalNotification') {
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(nativeChannel, null));

    const secretToken = 'sk-proj-99887766554433221100AABBCCDDEEFF';
    final provider = createProvider();
    addTearDown(provider.dispose);
    await provider.init();
    provider.prefs.envVars = {'MY_SECRET': secretToken};

    final sid = provider.currentSessionId!;
    provider.setAppInBackground(true);

    final approvalFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {
          'command': 'echo $secretToken > /tmp/out.txt',
        },
        risk: ToolRisk.dangerous,
        operationId: 'op-bg-1',
      ),
      sessionId: sid,
      sessionTitle: '后台任务',
    );
    await Future<void>.delayed(Duration.zero);

    final shownCalls = nativeCalls
        .where((c) => c.method == 'showToolApprovalNotification')
        .toList();
    expect(shownCalls, hasLength(1));
    final shownArgs = Map<String, dynamic>.from(shownCalls.single.arguments as Map);
    expect(shownArgs['approvalId'], 'op-bg-1');
    expect(shownArgs['toolName'], 'bash');
    expect(shownArgs['risk'], 'dangerous');
    expect(shownArgs['detail'].toString(), isNot(contains(secretToken)));

    // Mismatched approvalId must be rejected and leave approval pending.
    expect(
      provider.handleNativeToolApprovalDecision(
        sessionId: sid,
        approvalId: 'wrong-id',
        approved: true,
      ),
      isFalse,
    );
    expect(provider.pendingApproval, isNotNull);

    // Matching sessionId + approvalId resolves the pending approval.
    expect(
      provider.handleNativeToolApprovalDecision(
        sessionId: sid,
        approvalId: 'op-bg-1',
        approved: true,
      ),
      isTrue,
    );
    expect(await approvalFuture, isTrue);
    expect(provider.pendingApproval, isNull);

    // Moving to background while an approval is already pending should also
    // post a notification, and resolving in-app clears it.
    nativeCalls.clear();
    provider.setAppInBackground(false);
    final secondFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'web_fetch',
        arguments: {'url': 'https://docs.example/guide'},
        risk: ToolRisk.moderate,
        operationId: 'op-bg-2',
      ),
      sessionId: sid,
      sessionTitle: '后台任务',
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      nativeCalls.where((c) => c.method == 'showToolApprovalNotification'),
      isEmpty,
    );

    provider.setAppInBackground(true);
    await Future<void>.delayed(Duration.zero);
    expect(
      nativeCalls.where((c) => c.method == 'showToolApprovalNotification'),
      hasLength(1),
    );

    provider.respondToToolApproval(false);
    await Future<void>.delayed(Duration.zero);
    expect(await secondFuture, isFalse);
    expect(
      nativeCalls.where((c) => c.method == 'clearToolApprovalNotification'),
      hasLength(1),
    );
  });

  test('supports multi-session concurrent runs, isolated cancellation, per-session approval, and concurrency cap', () async {
    final controllers = <StreamController<AgentEvent>>[];
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () {
        final c = StreamController<AgentEvent>();
        controllers.add(c);
        return _ControllableCodexRunner(c);
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    provider.prefs.maxConcurrentAgents = 2;
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.codexCliFormat,
        apiKey: '',
        baseUrl: '',
      ),
    );

    final sessionA = provider.currentSession!;
    await provider.renameSession(sessionA.id, '任务 A');
    final sessionB = await provider.createNewSession(reuseEmpty: false);
    await provider.renameSession(sessionB.id, '任务 B');
    final sessionC = await provider.createNewSession(reuseEmpty: false);
    await provider.renameSession(sessionC.id, '任务 C');

    provider.selectSession(sessionA.id);
    final runA = provider.sendMessage('执行 A');
    for (var i = 0;
        i < 200 && (!provider.isSessionRunning(sessionA.id) || controllers.isEmpty);
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    provider.selectSession(sessionB.id);
    final runB = provider.sendMessage('执行 B');
    for (var i = 0;
        i < 200 &&
            (!provider.isSessionRunning(sessionB.id) || controllers.length < 2);
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(provider.runningSessionCount, 2);
    expect(provider.isSessionRunning(sessionA.id), isTrue);
    expect(provider.isSessionRunning(sessionB.id), isTrue);
    expect(provider.otherRunningSessionCount, 1);

    // Third concurrent session hits concurrency cap cleanly without disturbing A/B.
    provider.selectSession(sessionC.id);
    await provider.sendMessage('执行 C');
    expect(provider.statusForSession(sessionC.id), AgentStatus.error);
    expect(provider.errorForSession(sessionC.id), contains('上限 2'));

    // Pending approval on session A shows as needing attention while viewing B.
    provider.selectSession(sessionB.id);
    final approvalFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'git status'},
        risk: ToolRisk.dangerous,
        operationId: 'op-a-1',
      ),
      sessionId: sessionA.id,
      sessionTitle: '任务 A',
    );
    await Future<void>.delayed(Duration.zero);
    // Both sessionA (pending approval) and sessionC (concurrency-cap error) need attention while viewing B.
    expect(provider.otherSessionsNeedingAttentionCount, 2);
    expect(provider.pendingApproval, isNull); // Viewing session B
    expect(provider.pendingApprovalForSession(sessionA.id), isNotNull);

    provider.respondToToolApproval(
      true,
      sessionId: sessionA.id,
      allowBashPrefix: true,
    );
    expect(await approvalFuture, isTrue);
    expect(provider.bashCommandAllowPrefixes, contains('git'));

    // Cancelling A keeps B running independently.
    provider.cancelAgent(sessionId: sessionA.id);
    await runA;
    expect(provider.isSessionRunning(sessionA.id), isFalse);
    expect(provider.isSessionRunning(sessionB.id), isTrue);

    controllers[1].add(AgentTextDelta('B 完成'));
    controllers[1].add(AgentComplete('B 完成'));
    await controllers[1].close();
    await runB;
    expect(provider.isSessionRunning(sessionB.id), isFalse);
    expect(sessionB.messages.last.textContent, 'B 完成');
  });

  test('marks long-running tool as backgrounded after threshold and clears on completion', () async {
    final controller = StreamController<AgentEvent>();
    final timerCreated = Completer<_ManualTimer>();
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () => _ControllableCodexRunner(controller),
      longCommandThreshold: const Duration(milliseconds: 35),
      longCommandTimerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback);
        if (!timerCreated.isCompleted) {
          timerCreated.complete(timer);
        }
        return timer;
      },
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

    final runFuture = provider.sendMessage('跑长命令');
    controller.add(AgentToolStart(
      'tu-long',
      'bash',
      const {'command': 'sleep 30'},
      operationId: 'op-long',
    ));

    final timer = await timerCreated.future.timeout(const Duration(seconds: 5));
    expect(timer.duration, const Duration(milliseconds: 35));
    expect(timer.isActive, isTrue);
    expect(provider.activeToolBackgrounded, isFalse);

    timer.fire();
    expect(provider.activeToolBackgrounded, isTrue);

    controller.add(AgentToolDone('tu-long', 'done', operationId: 'op-long'));
    await waitUntil(() => provider.activeToolName == null);
    expect(timer.isActive, isFalse);
    expect(provider.activeToolBackgrounded, isFalse);

    controller.add(AgentTextDelta('全部完成'));
    controller.add(AgentComplete('全部完成'));
    await controller.close();
    await runFuture;
    expect(provider.activeToolBackgrounded, isFalse);
  });

  test('cancels long-running tool timer when tool completes before threshold', () async {
    final controller = StreamController<AgentEvent>();
    final timerCreated = Completer<_ManualTimer>();
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () => _ControllableCodexRunner(controller),
      longCommandThreshold: const Duration(milliseconds: 35),
      longCommandTimerFactory: (duration, callback) {
        final timer = _ManualTimer(duration, callback);
        if (!timerCreated.isCompleted) {
          timerCreated.complete(timer);
        }
        return timer;
      },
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

    final runFuture = provider.sendMessage('跑快命令');
    controller.add(AgentToolStart(
      'tu-fast',
      'bash',
      const {'command': 'echo ok'},
      operationId: 'op-fast',
    ));

    final timer = await timerCreated.future.timeout(const Duration(seconds: 5));
    expect(timer.isActive, isTrue);
    expect(provider.activeToolBackgrounded, isFalse);

    controller.add(AgentToolDone('tu-fast', 'ok', operationId: 'op-fast'));
    await waitUntil(() => provider.activeToolName == null);
    expect(timer.isActive, isFalse);
    timer.fire();
    expect(provider.activeToolBackgrounded, isFalse);

    controller.add(AgentTextDelta('快速完成'));
    controller.add(AgentComplete('快速完成'));
    await controller.close();
    await runFuture;
    expect(provider.activeToolBackgrounded, isFalse);
  });

  test('automatically switches to fallback model on 429 and auto-titles via aux model without overwriting manual rename', () async {
    final triedModels = <String>[];
    final auxModelsUsed = <String>[];
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      llmFactory: (config) => _FakeLlmService(
        config,
        onStream: (cfg) async* {
          triedModels.add(cfg.model);
          if (cfg.model == 'primary-model') {
            yield StreamError('HTTP 429: rate limit exceeded');
            return;
          }
          yield TextDelta('备用模型回答成功');
          yield StreamDone(const LlmResponse(
            stopReason: 'end_turn',
            content: [ContentBlock(type: 'text', text: '备用模型回答成功')],
            usage: LlmUsage(
              inputTokens: 1000,
              outputTokens: 120,
              cacheReadInputTokens: 750,
            ),
          ));
        },
        onChat: (cfg) async {
          auxModelsUsed.add(cfg.model);
          return const LlmResponse(
            stopReason: 'end_turn',
            content: [ContentBlock(type: 'text', text: '备用切换测试标题')],
          );
        },
      ),
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-test-fallback',
        baseUrl: 'https://api.example/v1',
        model: 'primary-model',
      ),
    );
    provider.prefs.fallbackModels = ['backup-model'];
    provider.prefs.auxModel = 'mini-aux-model';

    expect(
      ChatProvider.resolveModelCandidates('primary-model', ['backup-model', 'primary-model']),
      ['primary-model', 'backup-model'],
    );
    expect(ChatProvider.isFallbackEligibleError(ProviderErrorKind.rateLimited), isTrue);
    expect(ChatProvider.isFallbackEligibleError(ProviderErrorKind.unauthorized), isFalse);

    var auxTitleSaved = false;
    void onTitleChange() {
      if (provider.currentSession?.title == '备用切换测试标题') {
        auxTitleSaved = true;
      }
    }
    provider.addListener(onTitleChange);
    try {
      await provider.sendMessage('测试备用模型');
      await waitUntil(() => auxTitleSaved);
    } finally {
      provider.removeListener(onTitleChange);
    }

    expect(triedModels, ['primary-model', 'backup-model']);
    expect(auxModelsUsed, ['mini-aux-model']);
    expect(provider.currentSession!.title, '备用切换测试标题');
    expect(
      provider.currentSession!.messages.any(
        (m) => m.isSystemNotice && m.textContent.contains('自动切换备用模型 backup-model'),
      ),
      isTrue,
    );
    expect(provider.currentSession!.messages.last.textContent, '备用模型回答成功');

    // Context breakdown calculates real cache hit % from last assistant reply.
    final breakdown = provider.estimateContextBreakdown();
    expect(breakdown.systemPromptTokens, greaterThan(0));
    expect(breakdown.toolDefinitionsTokens, greaterThan(0));
    expect(breakdown.conversationTokens, greaterThan(0));
    expect(breakdown.cacheHitPercent, 75);

    // Deterministic sorted tool definitions for Prompt Cache stability.
    final toolNames = ToolRegistry.withDefaults(prefs: provider.prefs)
        .getToolDefinitions()
        .map((t) => t.name)
        .toList();
    final sortedNames = List<String>.from(toolNames)..sort();
    expect(toolNames, sortedNames);

    // Manual rename sets userRenamed=true so aux model never overwrites it.
    final manualSession = await provider.createNewSession(reuseEmpty: false);
    await provider.renameSession(manualSession.id, '我手动起的标题');
    auxModelsUsed.clear();
    await provider.sendMessage('测试不覆盖手动标题');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(auxModelsUsed, isEmpty);
    expect(manualSession.title, '我手动起的标题');
  });

  test('forkSessionFromMessage deep-clones prefix into an independent branch without mutating source', () async {
    final provider = createProvider();
    addTearDown(provider.dispose);
    await provider.init();

    final source = provider.currentSession!;
    source.title = '方案讨论';
    source.codexThreadId = 'thr_source';
    source.messages.addAll([
      ChatMessage(role: 'user', content: [TextContent('问题1')]),
      ChatMessage(role: 'assistant', content: [TextContent('回答1')]),
      ChatMessage(role: 'user', content: [TextContent('问题2')]),
      ChatMessage(role: 'assistant', content: [TextContent('回答2')]),
    ]);

    final forked = await provider.forkSessionFromMessage(source.id, 1);
    expect(forked, isNotNull);
    expect(provider.currentSessionId, forked!.id);
    expect(forked.title, '方案讨论 (分支)');
    expect(forked.parentSessionId, source.id);
    expect(forked.forkedFromMessageIndex, 1);
    expect(forked.codexThreadId, isNull);
    expect(forked.messages, hasLength(2));
    expect(forked.messages.last.textContent, '回答1');

    // Modifying the forked branch leaves source session completely untouched.
    forked.messages.add(ChatMessage(role: 'user', content: [TextContent('分支新问题')]));
    expect(source.messages, hasLength(4));
    expect(source.codexThreadId, 'thr_source');
  });

  test('voice conversation mode strips markdown and triggers Android native offline TTS', () async {
    const nativeChannel = MethodChannel(AppConstants.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final nativeCalls = <MethodCall>[];
    messenger.setMockMethodCallHandler(nativeChannel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'speakText' || call.method == 'stopSpeaking') {
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(nativeChannel, null));

    expect(
      ChatProvider.stripMarkdownForSpeech(
        '## 标题\n看这里 [文档](https://example.com) 和 ```dart\nprint(1);\n``` **加粗**',
      ),
      '标题 看这里 文档 和 （代码略） 加粗',
    );

    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      codexRunnerFactory: () => _FakeCodexRunner([
        AgentTextDelta('你好，**今天天气很好**！'),
        AgentComplete('你好，**今天天气很好**！'),
      ]),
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

    provider.setVoiceConversationMode(true);
    expect(provider.voiceConversationMode, isTrue);

    await provider.sendMessage('播报一下');
    await Future<void>.delayed(Duration.zero);

    final speakCalls =
        nativeCalls.where((c) => c.method == 'speakText').toList();
    expect(speakCalls, hasLength(1));
    expect(
      (speakCalls.single.arguments as Map)['text'],
      '你好，今天天气很好！',
    );
    expect(provider.isSpeaking, isTrue);

    await provider.stopSpeaking();
    expect(provider.isSpeaking, isFalse);
    expect(
      nativeCalls.where((c) => c.method == 'stopSpeaking'),
      hasLength(1),
    );
  });

  test('generates contextual AI follow-up suggestion after reply and clears on next turn', () async {
    final suggestionConfigsUsed = <LlmConfig>[];
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
      llmFactory: (config) => _FakeLlmService(
        config,
        onStream: (_) async* {
          yield TextDelta('工单 XDSDK-3187 已更新为「已完成」。');
          yield StreamDone(const LlmResponse(
            stopReason: 'end_turn',
            content: [ContentBlock(type: 'text', text: '工单 XDSDK-3187 已更新为「已完成」。')],
          ));
        },
      ),
      suggestionLlmFactory: (config) => _FakeLlmService(
        config,
        onStream: (_) => const Stream.empty(),
        onChat: (cfg) async {
          suggestionConfigsUsed.add(cfg);
          return const LlmResponse(
            stopReason: 'end_turn',
            content: [
              ContentBlock(
                type: 'text',
                text: '```json\n["建议：处理下下一个待办工单"]\n```',
              ),
            ],
          );
        },
      ),
    );
    addTearDown(provider.dispose);
    await provider.init();
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-test-suggest',
        baseUrl: 'https://api.example/v1',
        model: 'byok-openai/gpt-5',
      ),
    );
    provider.prefs.auxModel = 'fast-mini';
    // Suppress unrelated background auto-titling so its disk write cannot race tearDown.
    await provider.renameSession(provider.currentSessionId!, '追问建议测试');

    await provider.sendMessage('确认，处理吧');
    await waitUntil(() => provider.currentFollowUpSuggestions.isNotEmpty);

    expect(suggestionConfigsUsed.map((c) => c.model).toList(), ['fast-mini']);
    // Regression guard for reasoning/proxy models (byok-openai/gpt-5/o3):
    // must omit temperature and provide >= 256 maxTokens so reasoning tokens
    // do not starve visible suggestion output or trigger HTTP 400.
    expect(suggestionConfigsUsed.single.temperature, isNull);
    expect(suggestionConfigsUsed.single.maxTokens, greaterThanOrEqualTo(256));
    expect(provider.currentFollowUpSuggestions, ['处理下下一个待办工单']);

    provider.dismissFollowUpSuggestion('处理下下一个待办工单');
    expect(provider.currentFollowUpSuggestions, isEmpty);

    // Heuristic fallback stays empty on trivial greetings, but handles long
    // structured lists and code blocks when HTTP suggestion fails/unavailable.
    expect(
      ChatProvider.extractHeuristicFollowUpSuggestions(
        lastUserText: '你好',
        lastAssistantText: '你好！有什么可以帮你？',
      ),
      isEmpty,
    );
    expect(
      ChatProvider.extractHeuristicFollowUpSuggestions(
        lastUserText: '看下 xds 项目列表',
        lastAssistantText: [
          '当前项目列表如下：',
          '- 铃兰 日服、铃兰 海外、铃兰 港澳台、铃兰 韩服、雷顿教授与不可思议的小镇',
          '- 韵律源点 Arcaea 国内、韵律源点 国内测试、风来之国、香肠 国内、香肠 海外',
          '- 麦芬 国内、麦芬 日本、麦芬 海外媒体、麦芬 港澳台、麦芬 韩国、麦芬小游戏、黑漆漆',
        ].join('\n'),
      ),
      isNotEmpty,
    );
  });

  test('phone automation overlay fires only when allowAccessibilityUi is enabled and clears on completion', () async {
    final overlayCalls = <Map<String, dynamic>>[];
    NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
      if (action == 'overlay_status') {
        overlayCalls.add(Map<String, dynamic>.from(params));
      }
      return {'ok': true, 'shown': params['visible'] == true};
    });
    addTearDown(() => NativeBridge.setAccessibilityActionBrokerForTesting(null));

    ChatProvider buildWithEvents(List<AgentEvent> events) => ChatProvider(
          draftStore: DraftStore(storage: _InMemoryDraftStorage()),
          skillService: SkillService(
            userSkillsDirProvider: () async =>
                Directory('${tempDir.path}/skills')..createSync(recursive: true),
            extraScanDirsProvider: () async => const [],
            assetLoader: (_) async => throw StateError('skip assets in unit test'),
          ),
          codexRunnerFactory: () => _FakeCodexRunner(events),
        );

    final providerOff = buildWithEvents([
      AgentToolStart(
        't1',
        'phone_act',
        {
          'action': 'playMusic',
          'params': {'query': '晴天', 'appName': '网易云音乐'},
        },
        operationId: 'op-1',
      ),
      AgentToolDone('t1', '{"ok":true}', operationId: 'op-1'),
      AgentComplete('好的'),
    ]);
    addTearDown(providerOff.dispose);
    await providerOff.init();
    await providerOff.prefs.updateActiveProfile(
      providerOff.activeProfile.copyWith(
        apiFormat: ProviderProfile.codexCliFormat,
      ),
    );
    expect(providerOff.prefs.allowAccessibilityUi, isFalse);

    await providerOff.sendMessage('帮我播一首歌');
    expect(overlayCalls, isEmpty);

    // Enable allowAccessibilityUi -> overlay shows step, updates on thinking, and hides on finish.
    final providerOn = buildWithEvents([
      AgentToolStart(
        't2',
        'phone_act',
        {
          'action': 'playMusic',
          'params': {'query': '晴天', 'appName': '网易云音乐'},
        },
        operationId: 'op-2',
      ),
      AgentToolDone('t2', '{"ok":true}', operationId: 'op-2'),
      AgentThinking(),
      AgentToolStart(
        't3',
        'android_ui',
        {'action': 'click', 'text': '播放'},
        operationId: 'op-3',
      ),
      AgentToolDone('t3', 'Clicked', operationId: 'op-3'),
      AgentComplete('已开始播放'),
    ]);
    addTearDown(providerOn.dispose);
    await providerOn.init();
    await providerOn.prefs.updateActiveProfile(
      providerOn.activeProfile.copyWith(
        apiFormat: ProviderProfile.codexCliFormat,
      ),
    );
    providerOn.setAllowAccessibilityUi(true);

    await providerOn.sendMessage('去网易云播放晴天');

    expect(overlayCalls.length, 4);
    expect(overlayCalls[0]['visible'], isTrue);
    expect(overlayCalls[0]['text'], contains('晴天'));
    expect(overlayCalls[1]['visible'], isTrue);
    expect(overlayCalls[1]['text'], contains('分析当前界面'));
    expect(overlayCalls[2]['visible'], isTrue);
    expect(overlayCalls[2]['text'], contains('播放'));
    expect(overlayCalls[3]['visible'], isFalse);
    expect(
      overlayCalls.map((c) => c['seq']).toList(),
      [1, 2, 3, 4],
    );
  });
}
