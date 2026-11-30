import 'dart:async';
import 'dart:io';

import 'package:clawchat/constants.dart';
import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/models/scheduled_task.dart';
import 'package:clawchat/models/workspace.dart';
import 'package:clawchat/models/workspace_file.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/chat_sessions_screen.dart';
import 'package:clawchat/screens/schedules_screen.dart';
import 'package:clawchat/screens/workspace_browser_screen.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/chat_context_utils.dart';
import 'package:clawchat/services/context_summary_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/file_attachment_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:clawchat/services/session_storage.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tools/bash_tool.dart';
import 'package:clawchat/services/workspace_file_service.dart';
import 'package:clawchat/widgets/streaming_text.dart';
import 'package:file_picker/file_picker.dart';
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

class _FakeScheduleService extends ScheduleService {
  final List<ScheduledTask> _tasks = [];
  final List<ScheduleRunRecord> _history = [];

  @override
  List<ScheduledTask> get tasks => List.unmodifiable(_tasks);

  @override
  List<ScheduleRunRecord> get history => List.unmodifiable(_history);

  @override
  Future<void> load() async {}

  @override
  Future<ScheduledTask> upsertTask(ScheduledTask task, {DateTime? now}) async {
    _tasks.removeWhere((t) => t.id == task.id);
    _tasks.add(task);
    return task;
  }

  @override
  Future<ScheduleRunRecord> recordRunStart(
    ScheduledTask task, {
    required String sessionId,
    DateTime? now,
    bool advanceSchedule = true,
  }) async {
    final record = ScheduleRunRecord(
      id: 'run-${_history.length + 1}',
      taskId: task.id,
      taskTitle: task.title,
      sessionId: sessionId,
      startedAt: now ?? DateTime.now(),
      status: 'running',
    );
    _history.insert(0, record);
    return record;
  }

  @override
  Future<void> recordRunFinish(
    String recordId, {
    required String status,
    String? summary,
    DateTime? now,
  }) async {}
}

class _ScriptedLlmService extends LlmService {
  _ScriptedLlmService(
    super.config, {
    this.onStream,
  });

  final Stream<StreamEvent> Function(
    String system,
    List<Map<String, dynamic>> messages,
    List<ToolDefinition> tools,
  )? onStream;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) {
    if (onStream != null) return onStream!(system, messages, tools);
    return Stream<StreamEvent>.fromIterable([
      TextDelta('ok'),
      StreamDone(const LlmResponse(
        stopReason: 'end_turn',
        content: [ContentBlock(type: 'text', text: 'ok')],
      )),
    ]);
  }

  @override
  Future<LlmResponse> chat({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) async {
    return const LlmResponse(
      stopReason: 'end_turn',
      content: [ContentBlock(type: 'text', text: '## Summary\nConcise summary')],
    );
  }
}

class _FakeWorkspaceFileService extends WorkspaceFileService {
  _FakeWorkspaceFileService({
    required super.workspace,
    required this.entries,
    this.truncated = false,
  });

  final List<WorkspaceFileEntry> entries;
  final bool truncated;

  @override
  Future<WorkspaceFileListing> list(String directoryPath) async {
    return WorkspaceFileListing(
      entries: entries,
      truncated: truncated,
    );
  }

  @override
  Future<WorkspaceFilePreview> preview(WorkspaceFileEntry entry) async {
    return const WorkspaceFilePreview(
      kind: WorkspaceFilePreviewKind.text,
      text: 'hello world',
    );
  }
}

class _InMemorySessionStorage extends SessionStorage {
  final Map<String, ChatSession> _sessions = {};

  @override
  Future<void> init() async {}

  @override
  Future<List<ChatSession>> getAllSessions() async => _sessions.values.toList();

  @override
  Future<void> saveSession(
    ChatSession session, {
    int? expectedGeneration,
    SessionCommitGuard? commitGuard,
  }) async {
    _sessions[session.id] = session;
  }

  @override
  Future<void> deleteSession(String id) async {
    _sessions.remove(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel(AppConstants.channelName);
  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory tempDir;
  late Map<String, String> secureStore;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secureStore = <String, String>{};
    tempDir = await Directory.systemTemp.createTemp('clawchat_corner_fixes_');
    NativeBridge.setImportIdentityProbeForTesting((_) async => 'stable-file');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      final key = args['key']?.toString();
      switch (call.method) {
        case 'read':
          return key == null ? null : secureStore[key];
        case 'write':
          if (key != null && args['value'] != null) {
            secureStore[key] = args['value'].toString();
          }
          return null;
        case 'delete':
          if (key != null) secureStore.remove(key);
          return null;
        case 'readAll':
          return Map<String, String>.from(secureStore);
        case 'deleteAll':
          secureStore.clear();
          return null;
        default:
          return null;
      }
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (call) async {
      switch (call.method) {
        case 'getFilesDir':
          return tempDir.path;
        case 'isAccessibilityServiceEnabled':
          return false;
        case 'startAgentService':
        case 'updateAgentService':
        case 'stopAgentServiceForSession':
        case 'syncScheduledTaskWakeup':
        case 'writeRootfsFile':
        case 'writeRootfsBytes':
          return true;
        case 'runInProot':
          return '';
        default:
          return null;
      }
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    FileAttachmentService.resetInlineReadStreamForTesting();
    FileAttachmentService.resetPickerForTesting();
    NativeBridge.resetImportReadStreamForTesting();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<ChatProvider> createTestProvider({
    ProviderProfile? profile,
    LlmService Function(LlmConfig config)? llmFactory,
    ScheduleService? scheduleService,
  }) async {
    final prefs = PreferencesService();
    await prefs.init();
    if (profile != null) {
      await prefs.setProfiles([profile]);
      await prefs.setActiveProfileId(profile.id);
    } else {
      await prefs.updateActiveProfile(
        prefs.activeProfile.copyWith(
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: 'sk-test-corner',
          baseUrl: 'https://api.example.com/v1',
          model: 'deepseek/deepseek-reasoner',
        ),
      );
    }
    final provider = ChatProvider(
      prefs: prefs,
      storage: _InMemorySessionStorage(),
      skillService: SkillService(prefs: prefs),
      browserService: BrowserService(),
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      scheduleService: scheduleService ?? _FakeScheduleService(),
      llmFactory: llmFactory ??
          (config) => _ScriptedLlmService(config),
      enableScheduleTicker: false,
    );
    await provider.init();
    return provider;
  }

  Widget wrapWithProviders(ChatProvider provider, Widget home) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ChatProvider>.value(value: provider),
        ChangeNotifierProvider<BrowserService>.value(
          value: provider.browserService,
        ),
      ],
      child: MaterialApp(home: home),
    );
  }

  testWidgets(
      'Fix #1: consecutive pure-tool turns WITH reasoning coalesce into ONE step group & merged reasoning panel',
      (tester) async {
    final provider = (await tester.runAsync(createTestProvider))!;
    addTearDown(provider.dispose);

    final session = provider.currentSession!;
    session.messages.addAll([
      ChatMessage.user('分析最近 7 天数据'),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('', reasoningContent: '思考步骤 1：检查目录文件'),
          ToolUseContent(id: 't-1', name: 'bash', input: {'command': 'ls'}),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 't-1', output: 'data.csv', durationMs: 300),
        ],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('', reasoningContent: '思考步骤 2：读取数据前 5 行'),
          ToolUseContent(
            id: 't-2',
            name: 'read_file',
            input: {'path': '/root/workspace/data.csv'},
          ),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 't-2', output: 'col1,col2', durationMs: 400),
        ],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('', reasoningContent: '思考步骤 3：跑统计脚本'),
          ToolUseContent(
            id: 't-3',
            name: 'bash',
            input: {'command': 'python3 analyze.py'},
          ),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 't-3', output: 'total=42', durationMs: 500),
        ],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent(
            '分析完成，总计 42 条。',
            reasoningContent: '思考步骤 4：汇总最终结论',
          ),
        ],
      ),
    ]);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    // All 3 intermediate tool turns collapse into ONE step group (not 3 separate cards).
    expect(find.byKey(const ValueKey('collapsed-tool-steps')), findsOneWidget);
    expect(find.textContaining('已完成 3 步操作'), findsOneWidget);
    expect(find.textContaining('1.2s'), findsOneWidget);

    // All 4 reasoning segments merge into ONE compact collapsed reasoning pill.
    final reasoningToggle =
        find.byKey(const ValueKey('reasoning-panel-compact-toggle'));
    expect(reasoningToggle, findsOneWidget);
    await tester.tap(reasoningToggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('思考步骤 1：检查目录文件'), findsOneWidget);
    expect(find.textContaining('思考步骤 3：跑统计脚本'), findsOneWidget);
    expect(find.textContaining('思考步骤 4：汇总最终结论'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Fix #2: WorkspaceBrowserScreen shows real truncated count and inserts reference into composer',
      (tester) async {
    final workspace = WorkspaceMetadata.defaultWorkspace();
    final fakeService = _FakeWorkspaceFileService(
      workspace: workspace,
      truncated: true,
      entries: const [
        WorkspaceFileEntry(
          name: 'report.md',
          path: '/root/workspace/report.md',
          isDirectory: false,
          sizeBytes: 120,
        ),
        WorkspaceFileEntry(
          name: 'notes.txt',
          path: '/root/workspace/notes.txt',
          isDirectory: false,
          sizeBytes: 64,
        ),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        home: WorkspaceBrowserScreen(
          workspace: workspace,
          service: fakeService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('条目较多，只显示前 2 个'), findsOneWidget);
    expect(find.textContaining('Instance of'), findsNothing);
  });

  testWidgets(
      'Fix #2 & #3: external draft append (share intent & workspace insert) updates active ChatScreen input without session switch',
      (tester) async {
    final provider = (await tester.runAsync(createTestProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    final textFieldFinder = find.byType(TextField);
    expect(tester.widget<TextField>(textFieldFinder).controller?.text, isEmpty);

    // Simulate incoming share text or workspace file reference on the SAME open session.
    await tester.runAsync(
      () => provider.appendToCurrentDraft('https://example.com/shared-article'),
    );
    await tester.pump();
    expect(
      tester.widget<TextField>(textFieldFinder).controller?.text,
      'https://example.com/shared-article',
    );

    // Second append joins cleanly with newline.
    await tester.runAsync(
      () => provider.appendToCurrentDraft('工作区文件：/root/workspace/report.md'),
    );
    await tester.pump();
    expect(
      tester.widget<TextField>(textFieldFinder).controller?.text,
      'https://example.com/shared-article\n工作区文件：/root/workspace/report.md',
    );

    // Clearing all drafts clears the active composer too.
    await tester.runAsync(provider.clearAllDrafts);
    await tester.pump();
    expect(tester.widget<TextField>(textFieldFinder).controller?.text, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Fix #2b: ChatSessionsScreen sidebar workspace button awaits popped reference and inserts into composer',
      (tester) async {
    final provider = (await tester.runAsync(createTestProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(
      wrapWithProviders(
        provider,
        const Row(
          children: [
            SizedBox(width: 280, child: ChatSessionsScreen(embedded: true)),
            Expanded(child: ChatScreen(showDrawerButton: false)),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('工作区').first);
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceBrowserScreen), findsOneWidget);

    // Pop WorkspaceBrowserScreen with a file reference (same as tapping 插入输入框).
    final navState = tester.state<NavigatorState>(find.byType(Navigator));
    navState.pop('工作区文件：/root/workspace/sales.csv');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();

    final composerField = find.descendant(
      of: find.byType(ChatScreen),
      matching: find.byType(TextField),
    );
    expect(
      tester.widget<TextField>(composerField).controller?.text,
      '工作区文件：/root/workspace/sales.csv',
    );
  });

  test(
      'Fix #4: pendingAttachments are isolated per session and never leak across sessions',
      () async {
    final provider = await createTestProvider();
    addTearDown(provider.dispose);

    final sessionA = provider.currentSession!;
    final attA = PreparedAttachment(
      content: TextContent('secret from session A'),
      inputText: 'secret from session A',
      includeAsContentBlock: false,
    );
    provider.addAttachments([attA]);
    expect(provider.pendingAttachments.length, 1);

    // Switch to a fresh Session B -> Session A's attachment must NOT appear.
    final sessionB = await provider.createNewSession(reuseEmpty: false);
    expect(provider.currentSessionId, sessionB.id);
    expect(provider.pendingAttachments, isEmpty);

    // Sending in Session B must NOT attach Session A's file.
    await provider.sendMessage('hello session B');
    final bUserMsg = sessionB.messages.firstWhere((m) => m.role == 'user');
    expect(bUserMsg.textContent, 'hello session B');
    expect(bUserMsg.textContent, isNot(contains('secret from session A')));

    // Switching back to Session A still preserves its unsent attachment.
    provider.selectSession(sessionA.id);
    expect(provider.pendingAttachments.length, 1);
    expect(provider.pendingAttachments.first.inputText, 'secret from session A');

    // Deleting Session A clears its attachment entry.
    await provider.deleteSession(sessionA.id);
    expect(provider.pendingAttachmentsForSession(sessionA.id), isEmpty);
  });

  test(
      'Fix #5: prepareForMessageWithWorkspaceFallback imports >100KB and non-UTF-8 text files into workspace',
      () async {
    // 1) Small UTF-8 CSV still inlines cleanly.
    final smallFile = File('${tempDir.path}/small.csv');
    await smallFile.writeAsString('a,b\n1,2\n');
    final smallRes =
        await FileAttachmentService.prepareForMessageWithWorkspaceFallback(
      PlatformFile(name: 'small.csv', size: await smallFile.length(), path: smallFile.path),
    );
    expect(smallRes.importedToWorkspaceFallback, isFalse);
    expect(smallRes.attachment.inputText, contains('a,b'));

    // 2) >100 KB CSV automatically imports to workspace instead of throwing.
    final bigFile = File('${tempDir.path}/big.csv');
    await bigFile.writeAsString('row,value\n' * 15000);
    final bigRes =
        await FileAttachmentService.prepareForMessageWithWorkspaceFallback(
      PlatformFile(name: 'big.csv', size: await bigFile.length(), path: bigFile.path),
    );
    expect(bigRes.importedToWorkspaceFallback, isTrue);
    expect(bigRes.attachment.workspaceImportReceipt, isNotNull);
    expect(bigRes.attachment.inputText, contains('/root/workspace/uploads/big_'));

    // 3) GBK (invalid UTF-8) CSV automatically imports to workspace instead of throwing.
    final gbkFile = File('${tempDir.path}/gbk_export.csv');
    await gbkFile.writeAsBytes(const [0xC4, 0xE3, 0xBA, 0xC3, 0x2C, 0x31, 0x30, 0x30]);
    final gbkRes =
        await FileAttachmentService.prepareForMessageWithWorkspaceFallback(
      PlatformFile(name: 'gbk_export.csv', size: await gbkFile.length(), path: gbkFile.path),
    );
    expect(gbkRes.importedToWorkspaceFallback, isTrue);
    expect(gbkRes.attachment.workspaceImportReceipt, isNotNull);
    expect(gbkRes.attachment.inputText, contains('/root/workspace/uploads/gbk_export_'));
  });

  testWidgets(
      'Fix #6: SchedulesScreen Run Now immediately opens the new live session before agent completes',
      (tester) async {
    final streamController = StreamController<StreamEvent>();
    final provider = (await tester.runAsync(
      () => createTestProvider(
        llmFactory: (config) => _ScriptedLlmService(
          config,
          onStream: (_, __, ___) => streamController.stream,
        ),
      ),
    ))!;
    addTearDown(() async {
      if (!streamController.isClosed) await streamController.close();
      provider.dispose();
    });

    await tester.runAsync(
      () => provider.saveScheduledTask(
        ScheduledTask(
          id: 'sched-live',
          title: '日报汇总',
          prompt: '帮我汇总今日工作',
          cadence: ScheduleCadence.daily,
          hour: 9,
          minute: 0,
          enabled: true,
          createdAt: DateTime(2026, 11, 30, 8, 0),
        ),
      ),
    );
    final initialSessionId = provider.currentSessionId!;

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    // Push SchedulesScreen onto ChatScreen's navigator.
    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      nav.push(MaterialPageRoute<void>(builder: (_) => const SchedulesScreen())),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SchedulesScreen), findsOneWidget);

    // Tap "立即执行" while the LLM stream has NOT finished yet.
    await tester.tap(find.byKey(const ValueKey('schedule-run-now-sched-live')));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    // Must already have popped back to ChatScreen and selected the new running session!
    expect(find.byType(SchedulesScreen), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    expect(provider.currentSessionId, isNot(initialSessionId));
    expect(provider.currentSession?.title, '定时 · 日报汇总');
    expect(provider.isRunning, isTrue);

    // Finish the stream cleanly.
    streamController.add(TextDelta('今日汇报已完成'));
    streamController.add(StreamDone(const LlmResponse(
      stopReason: 'end_turn',
      content: [ContentBlock(type: 'text', text: '今日汇报已完成')],
    )));
    await tester.runAsync(() async {
      await streamController.close();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(provider.isRunning, isFalse);
  });

  test('Fix #7a: extractReplyPreviewTargets handles Unicode/Chinese HTML filenames and punctuation', () {
    const reply = '''
已生成两份页面：
1. `/root/workspace/分析报告_2026.html`
2. **/root/workspace/子目录/火炬之光日报.htm**
3. 「/root/workspace/看板.html」，可直接预览
4. /root/workspace/../etc/evil.html（应被忽略）
''';
    final targets = extractReplyPreviewTargets(reply);
    expect(
      targets.map((t) => t.target).toList(),
      [
        '/root/workspace/分析报告_2026.html',
        '/root/workspace/子目录/火炬之光日报.htm',
        '/root/workspace/看板.html',
      ],
    );
    expect(targets.map((t) => t.label).toList(), [
      '分析报告_2026.html',
      '火炬之光日报.htm',
      '看板.html',
    ]);
  });

  test(
      'Fix #7b: ContextSummaryService omits temperature & adds token headroom for reasoning models while preserving non-reasoning behavior',
      () async {
    final observed = <LlmConfig>[];
    final service = ContextSummaryService(
      llmFactory: (config) {
        observed.add(config);
        return _ScriptedLlmService(config);
      },
    );

    const msgs = [
      {'role': 'user', 'content': 'Summarize this conversation'},
    ];
    final digest = ChatContextUtils.digestMessages(msgs);

    // Reasoning model (gpt-6 / deepseek-reasoner / openai/o3): omit temperature, >= 2048 maxTokens.
    for (final model in const [
      'deepseek/deepseek-reasoner',
      'byok-openai-codex/gpt-6.1-terra',
      'openai/o3-mini',
    ]) {
      await service.generateSummary(
        ContextSummaryRequest(
          messages: msgs,
          llmConfig: LlmConfig(
            format: ApiFormat.openai,
            apiKey: 'sk-test',
            model: model,
            baseUrl: 'https://api.example.com/v1',
          ),
          summaryBudget: 512,
          coveredDigest: digest,
          coveredMessageCount: 1,
          sourceEstimatedTokens: 100,
          estimator: const TokenEstimator(),
        ),
      );
      expect(observed.last.temperature, isNull, reason: 'model=$model');
      expect(observed.last.maxTokens, greaterThanOrEqualTo(2048), reason: 'model=$model');
    }

    // Standard non-reasoning model: keeps temperature 0.2 and exact summaryBudget.
    await service.generateSummary(
      ContextSummaryRequest(
        messages: msgs,
        llmConfig: const LlmConfig(
          format: ApiFormat.anthropic,
          apiKey: 'sk-test',
          model: 'claude-sonnet-4-20250514',
          baseUrl: 'https://api.anthropic.com',
        ),
        summaryBudget: 512,
        coveredDigest: digest,
        coveredMessageCount: 1,
        sourceEstimatedTokens: 100,
        estimator: const TokenEstimator(),
      ),
    );
    expect(observed.last.temperature, 0.2);
    expect(observed.last.maxTokens, 512);
  });

  testWidgets(
      'Fix #7c: Codex CLI OAuth profile without API key is treated as configured and hides setup CTA',
      (tester) async {
    final oauthProfile = ProviderProfile(
      id: 'codex-oauth',
      name: 'Codex OAuth',
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
      model: 'gpt-5.3-codex',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    final byokProfile = oauthProfile.copyWith(
      id: 'codex-byok',
      baseUrl: 'https://proxy.example.com/v1',
      apiKey: '',
    );

    expect(oauthProfile.requiresApiKey, isFalse);
    expect(oauthProfile.hasUsableCredentials, isTrue);
    expect(byokProfile.requiresApiKey, isTrue);
    expect(byokProfile.hasUsableCredentials, isFalse);

    final provider = (await tester.runAsync(
      () => createTestProvider(profile: oauthProfile),
    ))!;
    addTearDown(provider.dispose);

    expect(provider.hasConfiguredApiKey, isTrue);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();
    expect(find.text('先配置模型 API Key'), findsNothing);
  });

  test('Fix #7d: BashTool description accurately reflects mountSharedStorage preference', () async {
    final prefs = PreferencesService();
    await prefs.init();

    prefs.mountSharedStorage = false;
    final unmountedTool = BashTool(prefs: prefs);
    expect(unmountedTool.description, contains('Shared Android storage is not mounted'));

    prefs.mountSharedStorage = true;
    final mountedTool = BashTool(prefs: prefs);
    expect(mountedTool.description, contains('Shared Android storage is mounted at /sdcard'));
  });

  testWidgets(
      'Fix #1b: standalone completed thinking+tool turns (e.g. stopped at max iterations) still coalesce into ONE step group & reasoning pill',
      (tester) async {
    final provider = (await tester.runAsync(createTestProvider))!;
    addTearDown(provider.dispose);

    final session = provider.currentSession!;
    session.messages.addAll([
      ChatMessage.user('执行检查'),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('', reasoningContent: '第 1 步思考'),
          ToolUseContent(id: 's-1', name: 'bash', input: {'command': 'pwd'}),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 's-1', output: '/root/workspace', durationMs: 100),
        ],
      ),
      ChatMessage(
        role: 'assistant',
        content: [
          TextContent('', reasoningContent: '第 2 步思考'),
          ToolUseContent(id: 's-2', name: 'bash', input: {'command': 'ls'}),
        ],
      ),
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(toolUseId: 's-2', output: 'a.txt', durationMs: 200),
        ],
      ),
      ChatMessage(
        role: 'assistant',
        content: [TextContent('已达到单次最大工具轮数上限')],
        isSystemNotice: true,
      ),
    ]);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('collapsed-tool-steps')), findsOneWidget);
    expect(find.textContaining('已完成 2 步操作'), findsOneWidget);
    final toggle = find.byKey(const ValueKey('reasoning-panel-compact-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('第 1 步思考'), findsOneWidget);
    expect(find.textContaining('第 2 步思考'), findsOneWidget);
  });

  testWidgets(
      'Fix #2c: ChatScreen empty-state workspace button awaits popped reference and fills composer',
      (tester) async {
    final provider = (await tester.runAsync(createTestProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('工作区'));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceBrowserScreen), findsOneWidget);

    final navState = tester.state<NavigatorState>(find.byType(Navigator));
    navState.pop('工作区文件：/root/workspace/empty_state.md');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();

    final composerField = find.byType(TextField);
    expect(
      tester.widget<TextField>(composerField).controller?.text,
      '工作区文件：/root/workspace/empty_state.md',
    );
  });
}
