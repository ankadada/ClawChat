import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/codex_tool_bridge.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:flutter_test/flutter_test.dart';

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
  void emitStderr(String text) => stderrCtrl.add(utf8.encode(text));

  Future<void> finish(int code) async {
    await stdoutCtrl.close();
    await stderrCtrl.close();
    if (!exitCompleter.isCompleted) exitCompleter.complete(code);
  }
}

void main() {
  tearDown(() {
    CodexCliService.prootRunnerForTesting = null;
  });

  group('CodexCliService config & command helpers', () {
    test('normalizeBaseUrl appends /v1 for bare host and preserves proxy paths', () {
      expect(CodexCliService.normalizeBaseUrl(''), '');
      expect(
        CodexCliService.normalizeBaseUrl('https://proxy.corp.internal/'),
        'https://proxy.corp.internal/v1',
      );
      expect(
        CodexCliService.normalizeBaseUrl('https://proxy.corp.internal/v1/'),
        'https://proxy.corp.internal/v1',
      );
      expect(
        CodexCliService.normalizeBaseUrl('https://proxy.corp.internal/ai/openai/v1'),
        'https://proxy.corp.internal/ai/openai/v1',
      );
      expect(CodexCliService.normalizeBaseUrl('ftp://invalid.host'), '');
    });

    test('buildManagedConfigToml generates custom proxy provider without embedding API key', () {
      final toml = CodexCliService.buildManagedConfigToml(
        model: 'corp-prefix/gpt-5-codex',
        baseUrl: 'https://proxy.corp.internal',
        thinkingBudget: 10000,
      );
      expect(toml, contains('model = "corp-prefix/gpt-5-codex"'));
      expect(toml, contains('model_reasoning_effort = "medium"'));
      expect(toml, contains('sandbox_mode = "danger-full-access"'));
      expect(toml, contains('model_provider = "clawchat_configured"'));
      expect(toml, contains('base_url = "https://proxy.corp.internal/v1"'));
      expect(toml, contains('wire_api = "responses"'));
      expect(toml, contains('env_key = "CLAWCHAT_CODEX_API_KEY"'));
      expect(toml, isNot(contains('sk-')));
    });

    test('buildManagedConfigToml omits custom provider when baseUrl is empty', () {
      final toml = CodexCliService.buildManagedConfigToml(
        model: 'gpt-5-codex',
      );
      expect(toml, contains('model = "gpt-5-codex"'));
      expect(toml, isNot(contains('[model_providers.')));
    });

    test('buildExecCommand switches cleanly between exec and exec resume', () {
      final fresh = CodexCliService.buildExecCommand(cwd: '/root/workspace');
      expect(fresh, [
        'codex',
        'exec',
        '--json',
        '--skip-git-repo-check',
        '--dangerously-bypass-approvals-and-sandbox',
        '-C',
        '/root/workspace',
        '-',
      ]);

      final resumed = CodexCliService.buildExecCommand(
        cwd: '/root/workspace',
        threadId: '0199a213-81c0-7800-8aa1-bbab2a035a53',
      );
      expect(resumed, [
        'codex',
        'exec',
        'resume',
        '0199a213-81c0-7800-8aa1-bbab2a035a53',
        '--json',
        '--skip-git-repo-check',
        '--dangerously-bypass-approvals-and-sandbox',
        '-',
      ]);
    });

    test('checkInstallation parses FOUND and MISSING probes', () async {
      CodexCliService.prootRunnerForTesting = (cmd, {int timeout = 30}) async =>
          'FOUND|aarch64|/usr/local/bin/codex|codex-cli 0.172.0|1\n';
      final found = await CodexCliService.checkInstallation();
      expect(found.installed, isTrue);
      expect(found.codeModeHostInstalled, isTrue);
      expect(found.arch, 'aarch64');
      expect(found.binaryPath, '/usr/local/bin/codex');
      expect(found.version, 'codex-cli 0.172.0');

      CodexCliService.prootRunnerForTesting = (cmd, {int timeout = 30}) async =>
          'FOUND|aarch64|/usr/local/bin/codex|codex-cli 0.172.0|0\n';
      final missingHost = await CodexCliService.checkInstallation();
      expect(missingHost.installed, isTrue);
      expect(missingHost.codeModeHostInstalled, isFalse);

      CodexCliService.prootRunnerForTesting = (cmd, {int timeout = 30}) async =>
          'MISSING|aarch64|||\n';
      final missing = await CodexCliService.checkInstallation();
      expect(missing.installed, isFalse);
      expect(missing.codeModeHostInstalled, isFalse);
      expect(missing.arch, 'aarch64');
    });

    test('ensureCodeModeHostInstalled downloads version-matched host binary', () async {
      String? capturedScript;
      CodexCliService.prootRunnerForTesting = (cmd, {int timeout = 30}) async {
        capturedScript = cmd;
        return 'INSTALLED_HOST:/usr/local/bin/codex-code-mode-host\n';
      };
      final ok = await CodexCliService.ensureCodeModeHostInstalled();
      expect(ok, isTrue);
      expect(capturedScript, contains('codex-code-mode-host-'));
      expect(capturedScript, contains('releases/download/rust-v'));
      expect(capturedScript, contains('codex-code-mode-host'));
    });
  });

  group('CodexJsonlParser', () {
    test('parses incremental updates without duplicating text and maps tools + usage', () {
      final parser = CodexJsonlParser();

      expect(
        parser.parseLine('{"type":"thread.started","thread_id":"thr_123"}'),
        isEmpty,
      );
      expect(parser.threadId, 'thr_123');

      final started = parser.parseLine('{"type":"turn.started"}');
      expect(started.single, isA<AgentThinking>());

      final r1 = parser.parseLine(
        '{"type":"item.updated","item":{"id":"r1","type":"reasoning","text":"Checking"}}',
      );
      expect((r1.single as AgentReasoningDelta).text, 'Checking');

      final r2 = parser.parseLine(
        '{"type":"item.completed","item":{"id":"r1","type":"reasoning","text":"Checking files"}}',
      );
      expect((r2.single as AgentReasoningDelta).text, ' files');

      final toolStart = parser.parseLine(
        '{"type":"item.started","item":{"id":"c1","type":"command_execution","command":"ls -la"}}',
      );
      expect((toolStart.single as AgentToolStart).toolName, 'codex_bash');

      final toolDone = parser.parseLine(
        '{"type":"item.completed","item":{"id":"c1","type":"command_execution","command":"ls -la","aggregated_output":"README.md","exit_code":0}}',
      );
      final doneEvt = toolDone.single as AgentToolDone;
      expect(doneEvt.output, 'README.md');
      expect(doneEvt.isError, isFalse);

      final m1 = parser.parseLine(
        '{"type":"item.updated","item":{"id":"m1","type":"agent_message","text":"Hello"}}',
      );
      expect(m1.length, 2);
      expect(m1[0], isA<AgentIterationDone>());
      expect((m1[1] as AgentTextDelta).text, 'Hello');

      final m2 = parser.parseLine(
        '{"type":"item.completed","item":{"id":"m1","type":"agent_message","text":"Hello world!"}}',
      );
      expect((m2.single as AgentTextDelta).text, ' world!');
      expect(parser.finalText, 'Hello world!');

      parser.parseLine(
        '{"type":"turn.completed","usage":{"input_tokens":120,"output_tokens":34,"cached_input_tokens":50}}',
      );
      expect(parser.usage?.inputTokens, 120);
      expect(parser.usage?.outputTokens, 34);
      expect(parser.usage?.cacheReadInputTokens, 50);
      expect(parser.hadToolCalls, isTrue);
    });

    test('parses incremental item.delta events and deduplicates item.completed', () {
      final parser = CodexJsonlParser();
      final d1 = parser.parseLine(
        '{"type":"item.delta","item_id":"m9","delta":"你好"}',
      );
      final d2 = parser.parseLine(
        '{"type":"agent_message_delta","item_id":"m9","delta":"，世界"}',
      );
      final done = parser.parseLine(
        '{"type":"item.completed","item":{"id":"m9","type":"agent_message","text":"你好，世界"}}',
      );

      expect((d1.single as AgentTextDelta).text, '你好');
      expect((d2.single as AgentTextDelta).text, '，世界');
      expect(done, isEmpty);
      expect(parser.finalText, '你好，世界');
    });

    test('buildCrossEngineApiMessages folds codex_* tool calls cleanly for DeepSeek/Anthropic switching', () {
      final messages = <ChatMessage>[
        ChatMessage(role: 'user', content: [TextContent('检查一下目录')]),
        ChatMessage(
          role: 'assistant',
          content: [
            ToolUseContent(
              id: 'item_1',
              name: 'codex_bash',
              input: const {'command': 'ls'},
            ),
          ],
        ),
        ChatMessage(
          role: 'user',
          content: [
            ToolResultContent(toolUseId: 'item_1', output: 'README.md\nlib/'),
          ],
        ),
        ChatMessage(
          role: 'assistant',
          content: [TextContent('目录里有 README.md 和 lib/')],
        ),
        ChatMessage(
          role: 'user',
          content: [TextContent('现在用 DeepSeek 帮我总结')],
        ),
      ];

      final apiMessages = ChatProvider.buildCrossEngineApiMessages(messages);
      // Must strictly alternate user -> assistant -> user with zero codex_bash tool_use blocks.
      expect(apiMessages.map((m) => m['role']).toList(), [
        'user',
        'assistant',
        'user',
      ]);
      final assistantBlocks = apiMessages[1]['content'] as List;
      expect(
        assistantBlocks.every((b) => (b as Map)['type'] == 'text'),
        isTrue,
      );
      final combinedAssistant = assistantBlocks
          .map((b) => (b as Map)['text'].toString())
          .join('\n');
      expect(combinedAssistant, contains('codex_bash'));
      expect(combinedAssistant, contains('README.md'));
      expect(combinedAssistant, contains('目录里有 README.md'));
    });
  });

  group('CodexCliRunner end-to-end', () {
    late Directory tempRootfs;

    setUp(() async {
      tempRootfs = await Directory.systemTemp.createTemp('clawchat_codex_test_');
    });

    tearDown(() {
      if (tempRootfs.existsSync()) tempRootfs.deleteSync(recursive: true);
    });

    test('writes key-free managed config.toml, injects key via env only, and streams completion', () async {
      final fakeProc = _FakeCodexProcess();
      List<String>? capturedArgs;
      Map<String, String>? capturedEnv;
      String? capturedThreadId;

      final runner = CodexCliRunner(
        prootConfigProvider: () async => {
          'executable': '/fake/libproot.so',
          'rootfsDir': tempRootfs.path,
          'tmpDir': '${tempRootfs.path}/tmp',
          'configDir': '${tempRootfs.path}/cfg',
          'homeDir': '${tempRootfs.path}/home',
          'libDir': '${tempRootfs.path}/lib',
          'nativeLibDir': '/fake',
          'storageGranted': 'false',
          'PROOT_TMP_DIR': '${tempRootfs.path}/tmp',
          'PROOT_LOADER': '/fake/libprootloader.so',
          'PROOT_LOADER_32': '/fake/libprootloader32.so',
          'LD_LIBRARY_PATH': '/fake',
          'machine': 'aarch64',
        },
        processStarter: (exe, args, env) async {
          capturedArgs = args;
          capturedEnv = env;
          scheduleMicrotask(() async {
            fakeProc.emitStdoutLine('{"type":"thread.started","thread_id":"thr_abc"}');
            fakeProc.emitStdoutLine('{"type":"item.completed","item":{"id":"m1","type":"agent_message","text":"All set"}}');
            fakeProc.emitStdoutLine('{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":5}}');
            await fakeProc.finish(0);
          });
          return fakeProc;
        },
      );

      const secretKey = 'sk-super-secret-company-key-12345';
      final events = await runner
          .run(
            prompt: 'Inspect workspace',
            model: 'corp/gpt-5-codex',
            apiKey: secretKey,
            baseUrl: 'https://proxy.corp.internal',
            onThreadId: (tid) => capturedThreadId = tid,
          )
          .toList();

      // Managed config.toml was created with proxy config and ZERO API key.
      final configFile = File('${tempRootfs.path}/root/.clawchat-codex/config.toml');
      expect(configFile.existsSync(), isTrue);
      final configText = configFile.readAsStringSync();
      expect(configText, contains('base_url = "https://proxy.corp.internal/v1"'));
      expect(configText, isNot(contains(secretKey)));

      // API key is injected via OS process env, NEVER in CLI argv.
      expect(capturedEnv?[CodexCliService.managedApiKeyEnvName], secretKey);
      expect(capturedEnv?['CODEX_API_KEY'], secretKey);
      expect(capturedEnv?['NO_PROXY'], contains('127.0.0.1'));
      expect(capturedEnv?['NO_PROXY'], contains('localhost'));
      expect(capturedEnv?['no_proxy'], contains('127.0.0.1'));
      expect(capturedArgs!.join(' '), isNot(contains(secretKey)));
      expect(fakeProc.stdinSink.written.toString(), 'Inspect workspace');
      expect(fakeProc.stdinSink.closed, isTrue);

      expect(capturedThreadId, 'thr_abc');
      expect(events.whereType<AgentTextDelta>().map((e) => e.text).join(), 'All set');
      final complete = events.whereType<AgentComplete>().single;
      expect(complete.finalText, 'All set');
      expect(complete.inputTokens, 10);
      expect(complete.outputTokens, 5);
    });

    test('redacts API key from stderr error output on non-zero exit', () async {
      final fakeProc = _FakeCodexProcess();
      const secretKey = 'sk-do-not-leak-99999';

      final runner = CodexCliRunner(
        prootConfigProvider: () async => {
          'executable': '/fake/libproot.so',
          'rootfsDir': tempRootfs.path,
          'tmpDir': '${tempRootfs.path}/tmp',
          'configDir': '${tempRootfs.path}/cfg',
          'homeDir': '${tempRootfs.path}/home',
          'libDir': '${tempRootfs.path}/lib',
          'nativeLibDir': '/fake',
          'storageGranted': 'false',
          'PROOT_TMP_DIR': '${tempRootfs.path}/tmp',
          'PROOT_LOADER': '/fake/libprootloader.so',
          'PROOT_LOADER_32': '/fake/libprootloader32.so',
          'LD_LIBRARY_PATH': '/fake',
          'machine': 'aarch64',
        },
        processStarter: (exe, args, env) async {
          scheduleMicrotask(() async {
            fakeProc.emitStderr('auth failed for token $secretKey');
            await fakeProc.finish(1);
          });
          return fakeProc;
        },
      );

      final events = await runner
          .run(
            prompt: 'hi',
            model: 'gpt-5-codex',
            apiKey: secretKey,
          )
          .toList();

      final err = events.whereType<AgentError>().single;
      expect(err.message, isNot(contains(secretKey)));
      expect(err.message, contains('退出码 1'));
    });

    test('ProviderProfile and ChatSession round-trip codex_cli format and codexThreadId', () {
      final profile = ProviderProfile(
        name: 'Company Codex',
        apiFormat: ProviderProfile.codexCliFormat,
        apiKey: 'sk-test',
        baseUrl: 'https://proxy.corp.internal',
        model: 'corp/gpt-5-codex',
        maxTokens: 8192,
        thinkingBudget: 0,
        temperature: 0.7,
      );
      final restoredProfile = ProviderProfile.fromJson(profile.toJson());
      expect(restoredProfile.apiFormat, ProviderProfile.codexCliFormat);

      final session = ChatSession(
        id: 'sess-1',
        codexThreadId: 'thr_0199a213',
      );
      final restoredSession = ChatSession.fromJson(session.toJson());
      expect(restoredSession.codexThreadId, 'thr_0199a213');
    });

    test('writes [mcp_servers.clawchat] and AGENTS.md while keeping MCP token env-only',
        () async {
      final registry = ToolRegistry.withDefaults();
      final bridge = await CodexToolBridge.start(
        tools: registry,
        policy: const ToolPolicy(approvalRequiredFor: {}),
      );
      addTearDown(bridge.close);

      final fakeProc = _FakeCodexProcess();
      List<String>? capturedArgs;
      Map<String, String>? capturedEnv;

      final runner = CodexCliRunner(
        prootConfigProvider: () async => {
          'executable': '/fake/libproot.so',
          'rootfsDir': tempRootfs.path,
          'tmpDir': '${tempRootfs.path}/tmp',
          'configDir': '${tempRootfs.path}/cfg',
          'homeDir': '${tempRootfs.path}/home',
          'libDir': '${tempRootfs.path}/lib',
          'nativeLibDir': '/fake',
          'storageGranted': 'false',
          'PROOT_TMP_DIR': '${tempRootfs.path}/tmp',
          'PROOT_LOADER': '/fake/libprootloader.so',
          'PROOT_LOADER_32': '/fake/libprootloader32.so',
          'LD_LIBRARY_PATH': '/fake',
          'machine': 'aarch64',
        },
        processStarter: (exe, args, env) async {
          capturedArgs = args;
          capturedEnv = env;
          scheduleMicrotask(() async {
            fakeProc.emitStdoutLine(jsonEncode({
              'type': 'item.started',
              'item': {
                'id': 'mcp_1',
                'type': 'mcp_tool_call',
                'tool': 'generate_image',
                'arguments': {'prompt': 'cat'},
              },
            }));
            fakeProc.emitStdoutLine(jsonEncode({
              'type': 'item.completed',
              'item': {
                'id': 'mcp_1',
                'type': 'mcp_tool_call',
                'tool': 'generate_image',
                'status': 'completed',
                'result': {
                  'content': [
                    {
                      'type': 'text',
                      'text': '图像已生成：/root/workspace/generated/img_1.png',
                    }
                  ],
                },
              },
            }));
            fakeProc.emitStdoutLine(jsonEncode({
              'type': 'item.completed',
              'item': {
                'id': 'msg_1',
                'type': 'agent_message',
                'text': '已经生成好了。',
              },
            }));
            await fakeProc.finish(0);
          });
          return fakeProc;
        },
      );

      final events = await runner
          .run(
            prompt: '画一只猫',
            model: 'gpt-5-codex',
            apiKey: 'sk-key',
            baseUrl: 'https://proxy.corp.internal',
            toolBridge: bridge,
          )
          .toList();

      final configFile =
          File('${tempRootfs.path}/root/.clawchat-codex/config.toml');
      final configText = configFile.readAsStringSync();
      expect(configText, contains('unified_exec_tty = false'));
      expect(configText, contains('image_generation = false'));
      expect(
        configText,
        contains('path = "/root/.clawchat-codex/skills/.system/imagegen/SKILL.md"'),
      );
      expect(configText, contains('enabled = false'));
      expect(configText, contains('developer_instructions = '));
      expect(configText, contains('[mcp_servers.clawchat]'));
      expect(configText, contains('url = "${bridge.endpointUrl}"'));
      expect(configText, contains('bearer_token_env_var = "CLAWCHAT_MCP_TOKEN"'));
      expect(configText, contains('tool_timeout_sec = 300.0'));
      // Security invariant: bearer token NEVER written to disk or CLI argv.
      expect(configText, isNot(contains(bridge.bearerToken)));
      expect(capturedArgs!.join(' '), isNot(contains(bridge.bearerToken)));
      expect(capturedArgs!.join(' '), contains('SHELL=/bin/bash'));
      expect(capturedEnv?[CodexToolBridge.mcpEnvVarName], bridge.bearerToken);

      final agentsMd =
          File('${tempRootfs.path}/root/.clawchat-codex/AGENTS.md');
      expect(agentsMd.existsSync(), isTrue);
      expect(agentsMd.readAsStringSync(), contains('clawchat'));

      final toolDone = events.whereType<AgentToolDone>().single;
      expect(toolDone.output, '图像已生成：/root/workspace/generated/img_1.png');
      expect(toolDone.isError, isFalse);
    });
  });
}
