import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/models/scheduled_task.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_run_guard.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:clawchat/services/session_storage.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:clawchat/services/tool_attempt_journal.dart';
import 'package:clawchat/services/tools/gui_control_coordinator.dart';
import 'package:clawchat/services/tools/media_tools.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:clawchat/services/tools/untrusted_data_policy.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControllableCodexRunner extends CodexCliRunner {
  _ControllableCodexRunner(
    this._controller, {
    super.readOnlySandboxSupported = false,
  });

  final StreamController<AgentEvent> _controller;
  bool cancelled = false;
  int runCalls = 0;
  String? lastCodexHomeGuest;
  CodexToolBridge? lastToolBridge;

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
    lastCodexHomeGuest = codexHomeGuest;
    lastToolBridge = toolBridge;
    return _controller.stream;
  }

  @override
  void cancel() {
    cancelled = true;
    if (!_controller.isClosed) {
      _controller.close();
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

class _MemorySink implements IOSink {
  final StringBuffer written = StringBuffer();
  bool closed = false;
  final Completer<void> _done = Completer<void>();

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) => written.write(encoding.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future close() async {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future get done => _done.future;

  @override
  Future flush() async {}

  @override
  void write(Object? object) => written.write(object);

  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      written.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => written.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => written.writeln(object);
}

class _FakeCodexProcess implements CodexManagedProcess {
  final StreamController<List<int>> stdoutCtrl = StreamController<List<int>>();
  final StreamController<List<int>> stderrCtrl = StreamController<List<int>>();
  final _MemorySink stdinSink = _MemorySink();
  final Completer<int> exitCompleter = Completer<int>();
  bool killed = false;

  @override
  Stream<List<int>> get stdout => stdoutCtrl.stream;

  @override
  Stream<List<int>> get stderr => stderrCtrl.stream;

  @override
  IOSink get stdin => stdinSink;

  @override
  Future<int> get exitCode => exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!stdoutCtrl.isClosed) stdoutCtrl.close();
    if (!stderrCtrl.isClosed) stderrCtrl.close();
    if (!exitCompleter.isCompleted) exitCompleter.complete(143);
    return true;
  }

  void emitStdoutLine(String line) => stdoutCtrl.add(utf8.encode('$line\n'));

  Future<void> finish(int code) async {
    if (!stdoutCtrl.isClosed) await stdoutCtrl.close();
    if (!stderrCtrl.isClosed) await stderrCtrl.close();
    if (!exitCompleter.isCompleted) exitCompleter.complete(code);
  }
}

class _ScriptedLlm extends LlmService {
  _ScriptedLlm(super.config, this._turns);

  final List<List<StreamEvent>> _turns;
  int _index = 0;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) async* {
    final i = _index++;
    if (i >= _turns.length) return;
    for (final e in _turns[i]) {
      yield e;
    }
  }
}

class _BlockingGuiTool extends Tool {
  _BlockingGuiTool({
    required this.onEnter,
    required this.gate,
  });

  final void Function(String? sessionId) onEnter;
  final Completer<void> gate;

  @override
  String get name => 'android_ui';

  @override
  bool get isMutating => true;

  @override
  String get description => 'Fake blocking android_ui tool';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'action': {'type': 'string'},
        },
        'required': ['action'],
      };

  @override
  Future<String> execute(Map<String, dynamic> input) async => 'ok';

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    onEnter(sessionId);
    await Future.any<void>([gate.future, cancellationSignal.whenCancelled]);
    cancellationSignal.throwIfCancellationRequested(sideEffectsPrevented: false);
    return const ToolResultPayload(forUser: 'gui-ok', forLlm: 'gui-ok');
  }
}

class _RecordingMutatingTool extends Tool {
  int executions = 0;

  @override
  String get name => 'write_file';

  @override
  bool get isMutating => true;

  @override
  String get description => 'Fake mutating write_file tool';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
        },
      };

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    executions++;
    return 'written';
  }
}

Map<String, String> _fakeProotConfig(Directory rootfs) => {
      'executable': '/fake/libproot.so',
      'rootfsDir': rootfs.path,
      'tmpDir': '${rootfs.path}/tmp',
      'configDir': '${rootfs.path}/cfg',
      'homeDir': '${rootfs.path}/home',
      'libDir': '${rootfs.path}/lib',
      'nativeLibDir': '/fake',
      'storageGranted': 'false',
      'PROOT_TMP_DIR': '${rootfs.path}/tmp',
      'PROOT_LOADER': '/fake/libprootloader.so',
      'PROOT_LOADER_32': '/fake/libprootloader32.so',
      'LD_LIBRARY_PATH': '/fake',
      'machine': 'aarch64',
    };

class _RealHttpOverrides extends HttpOverrides {}

Future<String> _postLoopbackJson(
  String url, {
  required String bearerToken,
  required Map<String, dynamic> body,
}) {
  return HttpOverrides.runWithHttpOverrides(() async {
    final client = HttpClient();
    try {
      final req = await client.postUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final resp = await req.close();
      return await resp.transform(utf8.decoder).join();
    } finally {
      client.close(force: true);
    }
  }, _RealHttpOverrides());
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
    GuiControlCoordinator.instance.resetForTesting();
    CodexHomeCoordinator.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_review_reg_');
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
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    GuiControlCoordinator.instance.resetForTesting();
    CodexHomeCoordinator.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  final now = DateTime(2026, 12, 16, 10);

  ScheduledTask makeTask(String id, {String prompt = 'test'}) => ScheduledTask(
        id: id,
        title: id,
        prompt: prompt,
        cadence: ScheduleCadence.once,
        hour: 10,
        minute: 0,
        createdAt: now,
      );

  Future<
      ({
        ChatProvider provider,
        List<StreamController<AgentEvent>> controllers,
        List<_ControllableCodexRunner> runners,
      })> setupCodexProvider({
    SessionStorage? storage,
    ScheduleService? scheduleService,
    int maxConcurrent = 1,
    bool readOnlySandboxSupported = false,
  }) async {
    final controllers = <StreamController<AgentEvent>>[];
    final runners = <_ControllableCodexRunner>[];
    final provider = ChatProvider(
      storage: storage,
      scheduleService: scheduleService,
      enableScheduleTicker: false,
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
        final r = _ControllableCodexRunner(
          c,
          readOnlySandboxSupported: readOnlySandboxSupported,
        );
        runners.add(r);
        return r;
      },
    );
    addTearDown(provider.dispose);
    await provider.init();
    provider.prefs.maxConcurrentAgents = maxConcurrent;
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.codexCliFormat,
        apiKey: '',
        baseUrl: '',
      ),
    );
    return (provider: provider, controllers: controllers, runners: runners);
  }

  Future<void> until(bool Function() cond) async {
    for (var i = 0; i < 300 && !cond(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(cond(), isTrue, reason: 'condition did not become true in time');
  }

  group('P0-1 Plan mode across all entrypoints (#08)', () {
    test('direct /image and /video are blocked before tool execution in Plan mode',
        () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      p.setAgentMode(AgentMode.plan);

      await p.sendMessage('/image red fox');
      await p.sendMessage('/video ocean waves');

      final tools = p.currentSession!.messages
          .expand((m) => m.toolUses)
          .map((t) => t.name)
          .toList();
      expect(tools, isEmpty);
      expect(
        p.currentSession!.messages.where((m) => m.isSystemNotice).length,
        2,
      );
      expect(env.runners, isEmpty);
    });

    test('Codex CLI fails closed in Plan mode when PRoot read-only sandbox unsupported',
        () async {
      var starts = 0;
      final runner = CodexCliRunner(
        agentMode: AgentMode.plan,
        readOnlySandboxSupported: false,
        prootConfigProvider: () async => _fakeProotConfig(tempDir),
        processStarter: (_, __, ___) async {
          starts++;
          return _FakeCodexProcess();
        },
      );
      final events = await runner
          .run(prompt: 'edit a file', model: 'gpt-5-codex', apiKey: 'sk-test')
          .toList();
      expect(starts, 0);
      expect(events.whereType<AgentError>(), isNotEmpty);
      expect(
        events.whereType<AgentError>().first.message,
        contains('Plan 模式'),
      );
    });

    test('Codex CLI uses --sandbox read-only and never danger-full-access when read-only supported',
        () async {
      final freshCmd = CodexCliService.buildExecCommand(
        cwd: '/root/workspace',
        agentMode: AgentMode.plan,
      );
      expect(freshCmd, containsAllInOrder(['--sandbox', 'read-only']));
      expect(freshCmd, isNot(contains('--dangerously-bypass-approvals-and-sandbox')));

      final resumeCmd = CodexCliService.buildExecCommand(
        cwd: '/root/workspace',
        threadId: 'thr_1',
        agentMode: AgentMode.plan,
      );
      expect(resumeCmd, containsAllInOrder(['-c', 'sandbox_mode="read-only"']));
      expect(resumeCmd, isNot(contains('--dangerously-bypass-approvals-and-sandbox')));

      final toml = CodexCliService.buildManagedConfigToml(
        model: 'gpt-5-codex',
        agentMode: AgentMode.plan,
      );
      expect(toml, contains('sandbox_mode = "read-only"'));
      expect(toml, isNot(contains('danger-full-access')));
    });

    test('ChatProvider fails closed on Codex CLI in Plan mode and isolates runningTurnAgentMode',
        () async {
      final env = await setupCodexProvider(readOnlySandboxSupported: false);
      final p = env.provider;
      p.setAgentMode(AgentMode.plan);
      await p.sendMessage('Inspect workspace');
      expect(env.runners.single.runCalls, 0);
      expect(p.errorMessage, contains('Plan 模式'));

      // Switch to Action, start a turn, then toggle global mode to Plan mid-run.
      p.setAgentMode(AgentMode.action);
      final run = p.sendMessage('Continue in action');
      await until(() => env.controllers.length >= 2 && env.controllers.last.hasListener);
      expect(p.runningTurnAgentMode(p.currentSession!.id), AgentMode.action);

      p.setAgentMode(AgentMode.plan);
      expect(p.agentMode, AgentMode.plan);
      expect(p.runningTurnAgentMode(p.currentSession!.id), AgentMode.action);

      env.controllers.last.add(AgentComplete('done'));
      await env.controllers.last.close();
      await run;
      expect(p.runningTurnAgentMode(p.currentSession!.id), isNull);
    });

    test('CodexToolBridge omits and hard-denies mutating tools in Plan mode',
        () async {
      final writeTool = _RecordingMutatingTool();
      final registry = ToolRegistry()..register(writeTool, risk: ToolRisk.moderate);
      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: const ToolPolicy(agentMode: AgentMode.plan),
        sessionId: 's-plan',
      );
      addTearDown(bridge.close);

      expect(bridge.exposedToolNames, isNot(contains('write_file')));
      final respBody = await _postLoopbackJson(
        bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        body: {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'tools/call',
          'params': {
            'name': 'write_file',
            'arguments': {'path': '/root/workspace/a.txt'},
          },
        },
      );
      final decoded = jsonDecode(respBody) as Map<String, dynamic>;
      expect((decoded['result'] as Map)['isError'], isTrue);
      expect(writeTool.executions, 0);
    });
  });

  group('P0-2 Codex cancel race & run generation guard (#12)', () {
    test('cancel while loading PRoot prevents process launch', () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var starts = 0;
      final runner = CodexCliRunner(
        prootConfigProvider: () async {
          entered.complete();
          await release.future;
          return _fakeProotConfig(tempDir);
        },
        processStarter: (_, __, ___) async {
          starts++;
          return _FakeCodexProcess();
        },
      );

      final run = runner.run(prompt: 'hi', model: 'm', apiKey: '').toList();
      await entered.future.timeout(const Duration(seconds: 2));
      runner.cancel();
      release.complete();
      await run.timeout(const Duration(seconds: 2));
      expect(starts, 0);
    });

    test('cancel while processStarter is in flight immediately kills late process without writing stdin',
        () async {
      final spawnEntered = Completer<void>();
      final releaseSpawn = Completer<void>();
      final fakeProc = _FakeCodexProcess();
      final runner = CodexCliRunner(
        prootConfigProvider: () async => _fakeProotConfig(tempDir),
        processStarter: (_, __, ___) async {
          spawnEntered.complete();
          await releaseSpawn.future;
          return fakeProc;
        },
      );

      final run = runner.run(prompt: 'secret prompt', model: 'm', apiKey: '').toList();
      await spawnEntered.future.timeout(const Duration(seconds: 2));
      runner.cancel();
      releaseSpawn.complete();
      await run.timeout(const Duration(seconds: 2));

      expect(fakeProc.killed, isTrue);
      expect(fakeProc.stdinSink.written.isEmpty, isTrue);
    });

    test('cancelling run 1 and immediately starting run 2 never lets run 1 finally clear run 2 state',
        () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      final sid = p.currentSession!.id;

      final run1 = p.sendMessage('first', sessionId: sid);
      await until(() => env.controllers.length == 1 && env.controllers[0].hasListener);

      p.cancelAgent(sessionId: sid);
      final run2 = p.sendMessage('second', sessionId: sid);
      await until(() => env.controllers.length == 2 && env.controllers[1].hasListener);
      await run1;

      expect(p.isSessionRunning(sid), isTrue);
      expect(p.runningSessionCount, 1);

      env.controllers[1].add(AgentTextDelta('second-reply'));
      env.controllers[1].add(AgentComplete('second-reply'));
      await env.controllers[1].close();
      await run2;

      expect(p.isSessionRunning(sid), isFalse);
      expect(p.runningSessionCount, 0);
      expect(
        p.currentSession!.messages.any((m) => m.textContent.contains('second-reply')),
        isTrue,
      );
    });
  });

  group('P0-3 Tool execution durability before execution (#05)', () {
    test('AgentToolStart persists valid toolInFlight attempt immediately on disk',
        () async {
      final storage = SessionStorage();
      final env = await setupCodexProvider(storage: storage);
      final p = env.provider;

      final run = p.sendMessage('run tool');
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);

      env.controllers.first.add(
        AgentToolStart('t1', 'mock_tool', const {}, operationId: 'op-1'),
      );
      await until(() =>
          p.currentSession!.inFlightAgentRun?.phase ==
          AgentRunRecoveryPhase.toolInFlight);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final disk =
          (await storage.getSession(p.currentSession!.id))!.inFlightAgentRun!;
      expect(disk.phase, AgentRunRecoveryPhase.toolInFlight);
      expect(disk.metadataCorrupted, isFalse);
      expect(disk.toolAttempts.length, 1);
      expect(disk.toolAttempts.single.operationId, 'op-1');
      expect(disk.recoveryKind, InterruptedRunRecoveryKind.unknownOutcome);

      p.cancelAgent();
      await run;
    });

    test('pre-execution durability persistence failure aborts BEFORE executing side-effectful tool',
        () async {
      final writeTool = _RecordingMutatingTool();
      final registry = ToolRegistry()..register(writeTool, risk: ToolRisk.safe);
      final llm = _ScriptedLlm(
        const LlmConfig(
          apiKey: 'sk-test',
          baseUrl: 'http://127.0.0.1',
          model: 'test-model',
          format: ApiFormat.anthropic,
        ),
        [
          [
            StreamDone(const LlmResponse(
              stopReason: 'tool_use',
              content: [
                ContentBlock(
                  type: 'tool_use',
                  toolUseId: 'tu-1',
                  toolName: 'write_file',
                  toolInput: {'path': '/root/workspace/x.txt'},
                ),
              ],
            )),
          ],
        ],
      );

      final service = AgentService(
        llm: llm,
        tools: registry,
        policy: const ToolPolicy(approvalRequiredFor: {}),
        onToolAttemptUpdated: (update) async {
          if (update.lifecycle == ToolAttemptLifecycle.started) {
            throw const ToolAttemptPersistenceException(
              FileSystemException('disk full'),
            );
          }
        },
      );

      final events = await service.run(
        messages: const [
          {'role': 'user', 'content': 'write file'},
        ],
        memoryEnabled: false,
      ).toList();

      expect(writeTool.executions, 0);
      expect(events.whereType<AgentError>(), isNotEmpty);
      expect(events.whereType<AgentError>().first.message, contains('持久化'));
    });

    test('ToolAttemptJournal transitions cleanly across approvalPending -> started -> resultPersisted',
        () async {
      final storage = SessionStorage();
      await storage.init();
      final session = ChatSession(id: 'sess-durability');
      await storage.saveSession(session);
      final journal = ToolAttemptJournal(
        storage: storage,
        session: session,
        runAttemptId: 'run-1',
        isActiveRun: () => true,
      );
      await journal.persistInitialMarker();

      // 1) Before approval -> reauthorizeAction
      await journal.recordLifecycleUpdate(ToolAttemptUpdate(
        runAttemptId: 'run-1',
        operationId: 'op-a',
        toolName: 'bash',
        risk: ToolRisk.dangerous,
        lifecycle: ToolAttemptLifecycle.approvalPending,
        timestamp: DateTime.now(),
        executionOutcomeKnown: false,
      ));
      var disk = (await storage.getSession(session.id))!.inFlightAgentRun!;
      expect(disk.metadataCorrupted, isFalse);
      expect(disk.phase, AgentRunRecoveryPhase.toolInFlight);
      expect(disk.recoveryKind, InterruptedRunRecoveryKind.reauthorizeAction);

      // 2) Started -> unknownOutcome
      await journal.recordLifecycleUpdate(ToolAttemptUpdate(
        runAttemptId: 'run-1',
        operationId: 'op-a',
        toolName: 'bash',
        risk: ToolRisk.dangerous,
        lifecycle: ToolAttemptLifecycle.started,
        timestamp: DateTime.now(),
        executionOutcomeKnown: false,
      ));
      disk = (await storage.getSession(session.id))!.inFlightAgentRun!;
      expect(disk.metadataCorrupted, isFalse);
      expect(disk.phase, AgentRunRecoveryPhase.toolInFlight);
      expect(disk.recoveryKind, InterruptedRunRecoveryKind.unknownOutcome);

      // 3) Result persisted -> modelPending / retryModelTurn
      journal.markAttemptsResultPersisted(const ['op-a']);
      await storage.saveSession(session);
      disk = (await storage.getSession(session.id))!.inFlightAgentRun!;
      expect(disk.metadataCorrupted, isFalse);
      expect(disk.phase, AgentRunRecoveryPhase.modelPending);
      expect(disk.recoveryKind, InterruptedRunRecoveryKind.retryModelTurn);
    });
  });

  group('P1 Concurrency cap, storage-failure slot release & schedules (#01, #02, #03, #04, #09)',
      () {
    test('#01 simultaneous tick schedule runs get distinct UUIDs and preserve both summaries',
        () async {
      final s = ScheduleService(storageDirProvider: () async => tempDir);
      await s.upsertTask(makeTask('A'), now: now);
      await s.upsertTask(makeTask('B'), now: now);

      final a = await s.recordRunStart(makeTask('A'), sessionId: 'a', now: now);
      final b = await s.recordRunStart(makeTask('B'), sessionId: 'b', now: now);
      expect(a.id, isNot(b.id));

      await s.recordRunFinish(b.id, status: 'error', summary: 'beta');
      await s.recordRunFinish(a.id, status: 'ok', summary: 'alpha');

      expect(s.history.firstWhere((r) => r.taskId == 'A').status, 'ok');
      expect(s.history.firstWhere((r) => r.taskId == 'A').summary, 'alpha');
      expect(s.history.firstWhere((r) => r.taskId == 'B').status, 'error');
      expect(s.history.firstWhere((r) => r.taskId == 'B').summary, 'beta');
    });

    test('ScheduleService shares load Future, marks leftover running as interrupted, and surfaces write errors',
        () async {
      final s1 = ScheduleService(storageDirProvider: () async => tempDir);
      await s1.upsertTask(makeTask('T1'), now: now);
      await s1.recordRunStart(makeTask('T1'), sessionId: 's1', now: now);

      // Simulate restart: load concurrently from two callers.
      final s2 = ScheduleService(storageDirProvider: () async => tempDir);
      await Future.wait([s2.load(), s2.load()]);
      expect(s2.history.single.status, 'interrupted');
      expect(s2.tasks.single.lastStatus, 'interrupted');

      // Surface write errors when target directory cannot be created.
      Object? surfacedError;
      final badFile = File('${tempDir.path}/not_a_dir')..writeAsStringSync('x');
      final s3 = ScheduleService(
        storageDirProvider: () async => Directory(badFile.path),
        onWriteError: (e) => surfacedError = e,
      );
      await expectLater(
        () => s3.upsertTask(makeTask('T2'), now: now),
        throwsA(isA<FileSystemException>()),
      );
      expect(surfacedError, isA<FileSystemException>());
      expect(s3.lastWriteError, isA<FileSystemException>());
    });

    test('#02 simultaneous sends respect concurrency cap of 1', () async {
      final env = await setupCodexProvider(maxConcurrent: 1);
      final p = env.provider;
      final a = p.currentSession!.id;
      final b = (await p.createNewSession(reuseEmpty: false)).id;

      final fA = p.sendMessage('A', sessionId: a);
      final fB = p.sendMessage('B', sessionId: b);
      await until(() => env.controllers.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(p.runningSessionCount, 1);
      expect(env.controllers.length, 1);

      p.cancelAgent(sessionId: a);
      p.cancelAgent(sessionId: b);
      final statuses = await Future.wait([fA, fB]);
      expect(statuses, [SendMessageStatus.accepted, SendMessageStatus.rejected]);
      expect(p.runningSessionCount, 0);
    });

    test('#03 cancelled scheduled run records cancelled instead of ok', () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      await p.saveScheduledTask(makeTask('A'));

      final future = p.runScheduledTaskNow('A');
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);
      p.cancelAgent(sessionId: p.scheduleHistory.first.sessionId);
      await future;

      expect(p.scheduleHistory.first.status, 'cancelled');
    });

    test('#04 storage write failure on initial recovery marker releases slot and allows retry',
        () async {
      var commits = 0;
      final storage = SessionStorage(beforeCommitForTesting: (_) async {
        if (++commits == 3) {
          throw const FileSystemException('simulated full disk');
        }
      });
      final env = await setupCodexProvider(storage: storage);
      final p = env.provider;

      try {
        await p.sendMessage('A');
      } on FileSystemException {
        // Expected on commit #3.
      }
      expect(p.runningSessionCount, 0);

      // Next send succeeds once disk space returns.
      final retry = p.sendMessage('B');
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);
      env.controllers.first.add(AgentComplete('recovered'));
      await env.controllers.first.close();
      expect(await retry, SendMessageStatus.accepted);
      expect(p.runningSessionCount, 0);
    });

    test('#09 direct media error maps scheduled run status to error', () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      expect(p.prefs.imageGenModels, isEmpty);
      await p.saveScheduledTask(makeTask('img', prompt: '/image sunset'));
      await p.runScheduledTaskNow('img');
      expect(p.scheduleHistory.first.status, 'error');
    });

    test('scheduled task does not advance nextRunAt when concurrency cap is full',
        () async {
      final env = await setupCodexProvider(maxConcurrent: 1);
      final p = env.provider;
      final dueTime = DateTime(2026, 12, 16, 10, 0);
      final scheduled = ScheduledTask(
        id: 'due-1',
        title: 'Due Task',
        prompt: 'check',
        cadence: ScheduleCadence.daily,
        hour: 10,
        minute: 0,
        createdAt: dueTime.subtract(const Duration(days: 1)),
        nextRunAt: dueTime,
      );
      await p.saveScheduledTask(scheduled);
      final beforeNextRun = p.scheduledTasks.single.nextRunAt;

      // Occupy the only slot with a manual send.
      final manual = p.sendMessage('occupy slot');
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);

      await p.checkDueScheduledTasks(now: dueTime.add(const Duration(minutes: 1)));
      expect(p.scheduleHistory, isEmpty);
      expect(p.scheduledTasks.single.nextRunAt, beforeNextRun);

      p.cancelAgent();
      await manual;
    });
  });

  group('P1 Approvals queue (#11), GUI lock (#06 + cross-engine), Browser handoff (#07)',
      () {
    test('#11 concurrent approvals queue FIFO and cancel resolves all completers',
        () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      final sid = p.currentSession!.id;

      Future<bool> ask(String op) => p.requestToolApprovalForTesting(
            ToolApprovalRequest(
              toolName: 'mock_tool',
              arguments: const {},
              operationId: op,
              risk: ToolRisk.dangerous,
              forcePromptOnce: true,
            ),
            sessionId: sid,
          );

      final a = ask('op-1');
      final b = ask('op-2');
      expect(p.pendingApprovalForSession(sid)?.approvalId, 'op-1');
      expect(p.pendingApprovalsForSession(sid).length, 2);

      p.cancelAgent(sessionId: sid);
      expect(await Future.wait([a, b]), [false, false]);
      expect(p.pendingApprovalsForSession(sid), isEmpty);

      // FIFO approval ordering: approving op-3 surfaces op-4 next.
      final c = ask('op-3');
      final d = ask('op-4');
      expect(p.pendingApprovalForSession(sid)?.approvalId, 'op-3');
      p.respondToToolApproval(true, sessionId: sid);
      expect(await c, isTrue);
      expect(p.pendingApprovalForSession(sid)?.approvalId, 'op-4');
      p.respondToToolApproval(false, sessionId: sid);
      expect(await d, isFalse);
    });

    test('#06 overlapping same-owner GUI actions release lock in both completion orders and wake waiters',
        () async {
      // Order 1: first completes before second.
      final lock1 = GuiControlCoordinator();
      final a1 = Completer<void>();
      final b1 = Completer<void>();
      var waiter1Entered = false;
      final first1 = lock1.runExclusive(ownerId: 'A', action: () => a1.future);
      final second1 = lock1.runExclusive(ownerId: 'A', action: () => b1.future);
      final waiter1 = lock1.runExclusive(
        ownerId: 'B',
        action: () async => waiter1Entered = true,
      );
      a1.complete();
      await first1;
      expect(waiter1Entered, isFalse);
      b1.complete();
      await second1;
      await waiter1;
      expect(waiter1Entered, isTrue);
      expect(lock1.currentHolderOwnerId, isNull);

      // Order 2: second completes before first.
      final lock2 = GuiControlCoordinator();
      final a2 = Completer<void>();
      final b2 = Completer<void>();
      final first2 = lock2.runExclusive(ownerId: 'A', action: () => a2.future);
      final second2 = lock2.runExclusive(ownerId: 'A', action: () => b2.future);
      b2.complete();
      await second2;
      expect(lock2.currentHolderOwnerId, 'A');
      a2.complete();
      await first2;
      expect(lock2.currentHolderOwnerId, isNull);
    });

    test('cross-engine GUI lock serializes HTTP AgentService and CodexToolBridge on shared ToolRegistry',
        () async {
      final sharedCoord = GuiControlCoordinator();
      final entered = <String>[];
      final gate1 = Completer<void>();
      final gate2 = Completer<void>();
      var callCount = 0;

      final registry = ToolRegistry(guiCoordinator: sharedCoord)
        ..register(
          _BlockingGuiTool(
            onEnter: (sid) {
              entered.add(sid ?? 'none');
              callCount++;
            },
            gate: gate1,
          ),
          risk: ToolRisk.safe,
        );

      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: const ToolPolicy(approvalRequiredFor: {}),
        sessionId: 'codex-session',
      );
      addTearDown(bridge.close);

      // Start GUI action from HTTP AgentService (session A).
      final httpRun = registry.executeToolResult(
        'android_ui',
        const {'action': 'click', 'text': 'Submit'},
        sessionId: 'http-session',
        operationId: 'op-http',
        cancellationSignal: ToolCancellationSignal(),
      );
      await until(() => entered.length == 1);
      expect(entered, ['http-session']);

      // Concurrently invoke android_ui through CodexToolBridge (session B).
      final bridgeFuture = _postLoopbackJson(
        bridge.endpointUrl,
        bearerToken: bridge.bearerToken,
        body: {
          'jsonrpc': '2.0',
          'id': 7,
          'method': 'tools/call',
          'params': {
            'name': 'android_ui',
            'arguments': {'action': 'click', 'text': 'Other'},
          },
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      // Bridge must wait while HTTP session holds the shared GUI lock.
      expect(callCount, 1);

      gate1.complete();
      await httpRun;
      final respBody = await bridgeFuture;
      expect(jsonDecode(respBody)['result'], isNotNull);
      expect(entered, ['http-session', 'codex-session']);
      expect(sharedCoord.currentHolderOwnerId, isNull);
      expect(gate2.isCompleted, isFalse);
    });

    test('#07 browser handoff is scoped by sessionId/runId/requestId', () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      final a = p.currentSession!.id;
      final b = (await p.createNewSession(reuseEmpty: false)).id;

      final handoffA = p.browserService.requestHumanHandoff(
        reason: 'login A',
        sessionId: a,
        runId: 'run-a',
      );
      final reqId = p.browserService.handoffRequestId;
      expect(reqId, isNotNull);

      // Cancelling unrelated session B must not cancel A's handoff.
      final runB = p.sendMessage('B', sessionId: b);
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);
      p.cancelAgent(sessionId: b);
      await runB;
      expect(p.browserService.isAwaitingHumanHandoff, isTrue);

      // Mismatched requestId/sessionId cannot cancel A's handoff.
      expect(
        p.browserService.cancelHumanHandoff(sessionId: b),
        isFalse,
      );
      expect(
        p.browserService.cancelHumanHandoff(requestId: 'wrong-id'),
        isFalse,
      );

      // Matching session/request cancels A's handoff cleanly.
      expect(
        p.browserService.cancelHumanHandoff(sessionId: a, requestId: reqId),
        isTrue,
      );
      expect(await handoffA, isFalse);
    });
  });

  group('P1 Codex home isolation, media cancellation & send-rejection UX', () {
    test('concurrent Codex sessions receive distinct per-session CODEX_HOME paths',
        () async {
      final env = await setupCodexProvider(maxConcurrent: 2);
      final p = env.provider;
      final a = p.currentSession!.id;
      final b = (await p.createNewSession(reuseEmpty: false)).id;

      final fA = p.sendMessage('hello A', sessionId: a);
      final fB = p.sendMessage('hello B', sessionId: b);
      await until(() => env.controllers.length == 2);

      final homes = env.runners.map((r) => r.lastCodexHomeGuest).toSet();
      expect(
        homes,
        {
          CodexHomeCoordinator.sessionCodexHomeGuest(a),
          CodexHomeCoordinator.sessionCodexHomeGuest(b),
        },
      );

      for (final c in env.controllers) {
        c.add(AgentComplete('ok'));
        await c.close();
      }
      await Future.wait([fA, fB]);
    });

    test('concurrent CodexCliRunner runs sharing the same CODEX_HOME serialize cleanly',
        () async {
      final proc1 = _FakeCodexProcess();
      final proc2 = _FakeCodexProcess();
      final startedPrompts = <String>[];
      var idx = 0;

      final runner1 = CodexCliRunner(
        prootConfigProvider: () async => _fakeProotConfig(tempDir),
        processStarter: (_, __, ___) async {
          startedPrompts.add('run-${++idx}');
          return idx == 1 ? proc1 : proc2;
        },
      );
      final runner2 = CodexCliRunner(
        prootConfigProvider: () async => _fakeProotConfig(tempDir),
        processStarter: (_, __, ___) async {
          startedPrompts.add('run-${++idx}');
          return idx == 1 ? proc1 : proc2;
        },
      );

      final r1 = runner1
          .run(prompt: 'p1', model: 'm1', apiKey: '', codexHomeGuest: '/root/.shared')
          .toList();
      await until(() => startedPrompts.length == 1);

      final r2 = runner2
          .run(prompt: 'p2', model: 'm2', apiKey: '', codexHomeGuest: '/root/.shared')
          .toList();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(startedPrompts, ['run-1']);

      await proc1.finish(0);
      await r1;
      await until(() => startedPrompts.length == 2);
      await proc2.finish(0);
      await r2;
      expect(startedPrompts, ['run-1', 'run-2']);
    });

    test('ImageGenTool honours request-level cancellation and bounds error response body',
        () async {
      final prefs = PreferencesService();
      await prefs.init();
      await prefs.updateActiveProfile(
        prefs.activeProfile.copyWith(
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: 'sk-media-secret',
          baseUrl: 'https://api.example.com/v1',
        ),
      );
      prefs.imageGenModels = const ['gpt-image-1'];

      // 1) Request-level cancellation aborts an in-flight HTTP request.
      final reqStarted = Completer<void>();
      final abortObserved = Completer<void>();
      final blockingClient = MockClient.streaming((request, _) async {
        reqStarted.complete();
        if (request is http.AbortableRequest && request.abortTrigger != null) {
          unawaited(request.abortTrigger!.then((_) {
            if (!abortObserved.isCompleted) abortObserved.complete();
          }));
          await request.abortTrigger;
          throw http.RequestAbortedException(request.url);
        }
        return http.StreamedResponse(const Stream.empty(), 200);
      });

      final tool = ImageGenTool(
        prefs,
        httpClient: blockingClient,
        rootfsDirProvider: () async => tempDir.path,
      );
      final signal = ToolCancellationSignal();
      final future = tool.executeResultWithOperationAndCancellation(
        const {'prompt': 'mountain'},
        operationId: 'op-cancel',
        cancellationSignal: signal,
      );
      final cancelExpectation =
          expectLater(future, throwsA(isA<ToolExecutionCancelledException>()));
      await reqStarted.future.timeout(const Duration(seconds: 2));
      signal.cancel();
      await abortObserved.future.timeout(const Duration(seconds: 2));
      await cancelExpectation;

      // 2) Oversized error response body is bounded and never causes unbounded read.
      var chunksRead = 0;
      Stream<List<int>> hugeErrorStream() async* {
        for (var i = 0; i < 60; i++) {
          chunksRead++;
          yield List<int>.filled(4096, 65);
        }
      }

      final hugeErrClient = MockClient.streaming((request, _) async {
        return http.StreamedResponse(hugeErrorStream(), 500);
      });
      final errTool = ImageGenTool(
        prefs,
        httpClient: hugeErrClient,
        rootfsDirProvider: () async => tempDir.path,
      );
      final errOut = await errTool.execute(const {'prompt': 'cat'});
      expect(errOut, startsWith('Error:'));
      // ImageGenTool tries at most 2 endpoints; each must stop around 64 KiB (~17 chunks).
      expect(chunksRead, lessThan(40));
    });

    test('sendMessage reports rejected/accepted/queued cleanly and preserves draft when rejected',
        () async {
      final env = await setupCodexProvider();
      final p = env.provider;
      final sid = p.currentSession!.id;

      // Switch to OpenAI without API key -> send must be rejected and draft intact.
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          apiFormat: ProviderProfile.openaiFormat,
          apiKey: '',
          baseUrl: 'https://api.example.com/v1',
        ),
      );
      await p.saveDraft(sid, 'unsent draft text');
      SendMessageStatus? admitted;
      final rejectedStatus = await p.sendMessage(
        'unsent draft text',
        sessionId: sid,
        onAdmission: (s) => admitted = s,
      );
      expect(rejectedStatus, SendMessageStatus.rejected);
      expect(admitted, SendMessageStatus.rejected);
      expect(p.draftForSession(sid), 'unsent draft text');

      // Switch back to Codex CLI -> accepted clears draft, second message queues.
      await p.prefs.updateActiveProfile(
        p.activeProfile.copyWith(
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: '',
          baseUrl: '',
        ),
      );
      SendMessageStatus? firstAdmitted;
      final run = p.sendMessage(
        'first message',
        sessionId: sid,
        onAdmission: (s) => firstAdmitted = s,
      );
      await until(() => env.controllers.isNotEmpty && env.controllers.first.hasListener);
      expect(firstAdmitted, SendMessageStatus.accepted);
      expect(p.draftForSession(sid), '');

      SendMessageStatus? secondAdmitted;
      final queuedStatus = await p.sendMessage(
        'follow-up',
        sessionId: sid,
        onAdmission: (s) => secondAdmitted = s,
      );
      expect(queuedStatus, SendMessageStatus.queued);
      expect(secondAdmitted, SendMessageStatus.queued);

      p.cancelAgent(sessionId: sid);
      await run;
    });
  });
}
