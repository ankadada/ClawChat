import 'dart:io';

import 'package:clawchat/constants.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
}
