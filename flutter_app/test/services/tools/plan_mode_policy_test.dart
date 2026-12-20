import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/tools/edit_file_tool.dart';
import 'package:clawchat/services/tools/todo_write_tool.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:clawchat/services/workspace_rules_loader.dart';
import 'package:flutter_test/flutter_test.dart';

class _CapturingLlmService extends LlmService {
  _CapturingLlmService(this.turns)
      : super(const LlmConfig(
          format: ApiFormat.anthropic,
          apiKey: 'sk-test',
          model: 'claude-sonnet-4-20250514',
          baseUrl: 'http://127.0.0.1',
        ));

  final List<List<StreamEvent>> turns;
  final List<List<String>> capturedToolNamesPerTurn = [];
  final List<String> capturedSystemPrompts = [];
  int _callCount = 0;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) async* {
    capturedSystemPrompts.add(system);
    capturedToolNamesPerTurn.add(tools.map((t) => t.name).toList());
    final idx = _callCount++;
    if (idx >= turns.length) return;
    for (final event in turns[idx]) {
      yield event;
    }
  }
}

class _MutatingFakeTool extends Tool {
  bool executed = false;

  @override
  String get name => 'bash';

  @override
  bool get isMutating => true;

  @override
  String get description => 'Fake mutating bash tool.';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'command': {'type': 'string'},
        },
        'required': ['command'],
      };

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    executed = true;
    return 'ran';
  }
}

class _ReadOnlyFakeTool extends Tool {
  bool executed = false;

  @override
  String get name => 'read_file';

  @override
  bool get isMutating => false;

  @override
  String get description => 'Fake read-only tool.';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
        },
        'required': ['path'],
      };

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    executed = true;
    return 'contents';
  }
}

void main() {
  group('Plan / Action dual-gate mode', () {
    test('ToolRegistry prunes mutating tools in Plan mode and keeps read-only tools',
        () {
      final registry = ToolRegistry.withDefaults();

      final actionNames = registry
          .getToolDefinitions(agentMode: AgentMode.action)
          .map((d) => d.name)
          .toSet();
      final planNames = registry
          .getToolDefinitions(agentMode: AgentMode.plan)
          .map((d) => d.name)
          .toSet();

      expect(actionNames, containsAll(['bash', 'write_file', 'edit_file', 'browser']));
      expect(planNames, isNot(contains('bash')));
      expect(planNames, isNot(contains('write_file')));
      expect(planNames, isNot(contains('edit_file')));
      expect(planNames, isNot(contains('set_env_var')));
      expect(planNames, isNot(contains('memory_write')));
      expect(planNames, isNot(contains('memory_delete')));
      expect(planNames, isNot(contains('browser')));

      expect(
        planNames,
        containsAll([
          'read_file',
          'list_dir',
          'grep',
          'web_fetch',
          'web_search',
          'load_skill',
          'todo_write',
        ]),
      );
    });

    test('ToolRegistry prunes excludedToolNames from definitions', () {
      final registry = ToolRegistry.withDefaults();
      final names = registry
          .getToolDefinitions(excludedToolNames: const {'web_search', 'bash'})
          .map((d) => d.name)
          .toSet();

      expect(names, isNot(contains('web_search')));
      expect(names, isNot(contains('bash')));
      expect(names, contains('read_file'));
    });

    test('ToolPolicy hard-denies mutating calls in Plan mode and allows read-only',
        () {
      const policy = ToolPolicy(agentMode: AgentMode.plan);
      const req = ToolApprovalRequest(
        toolName: 'edit_file',
        arguments: {'path': 'a.dart'},
        risk: ToolRisk.moderate,
        operationId: 'op-1',
      );

      final blocked = policy.denyFor(req, isMutating: true);
      expect(blocked, isNotNull);
      expect(blocked!.ruleType, 'agent_mode');
      expect(blocked.ruleId, 'plan_mode_read_only');

      final allowed = policy.denyFor(req, isMutating: false);
      expect(allowed, isNull);
    });

    test(
        'AgentService in Plan mode omits mutating schemas and hard-blocks hallucinated mutating calls',
        () async {
      final bashTool = _MutatingFakeTool();
      final readTool = _ReadOnlyFakeTool();
      final registry = ToolRegistry()
        ..register(bashTool, risk: ToolRisk.dangerous)
        ..register(readTool, risk: ToolRisk.safe);

      var approvalCalled = false;
      final llm = _CapturingLlmService([
        [
          StreamDone(const LlmResponse(
            content: [
              ContentBlock(
                type: 'tool_use',
                toolUseId: 'call-1',
                toolName: 'bash',
                toolInput: {'command': 'rm -rf /'},
              ),
            ],
            stopReason: 'tool_use',
          )),
        ],
        [
          TextDelta('I will stay read-only.'),
          StreamDone(const LlmResponse(
            content: [
              ContentBlock(type: 'text', text: 'I will stay read-only.'),
            ],
            stopReason: 'end_turn',
          )),
        ],
      ]);

      final service = AgentService(
        llm: llm,
        tools: registry,
        policy: ToolPolicy(
          agentMode: AgentMode.plan,
          onApprovalRequired: (_) {
            approvalCalled = true;
            return true;
          },
        ),
        workspaceRulesLoader: WorkspaceRulesLoader(
          readFile: (_, {allowedRoots = const {'/root/workspace'}}) async => null,
        ),
        todoStore: SessionTodoStore(),
      );

      final events = await service.run(
        messages: const [
          {'role': 'user', 'content': 'Plan a refactor'},
        ],
        systemPrompt: 'Base prompt',
        sessionId: 'plan-sess',
        memoryEnabled: false,
      ).toList();

      expect(llm.capturedToolNamesPerTurn.first, equals(['read_file']));
      expect(llm.capturedSystemPrompts.first, contains('Plan Mode (Read-Only)'));
      expect(bashTool.executed, isFalse);
      expect(approvalCalled, isFalse);

      final toolDone = events.whereType<AgentToolDone>().single;
      expect(toolDone.isError, isTrue);
      expect(toolDone.output, contains('Plan 模式为只读规划模式'));
    });

    test('AgentService masks secret envVars inside ToolApprovalPreview diff',
        () async {
      const secret = 'ghp_superSecretTokenValue123456';
      final files = <String, String>{
        'root/workspace/config.env': 'API_KEY=$secret\nMODE=dev\n',
      };
      final editTool = EditFileTool(
        readFile: (path, {allowedRoots = const {'/root/workspace'}}) async =>
            files[path],
        writeFile: (path, content,
            {allowedRoots = const {'/root/workspace'}}) async {
          files[path] = content;
        },
      );
      final registry = ToolRegistry()
        ..register(editTool, risk: ToolRisk.moderate);

      ToolApprovalRequest? capturedRequest;
      final llm = _CapturingLlmService([
        [
          StreamDone(const LlmResponse(
            content: [
              ContentBlock(
                type: 'tool_use',
                toolUseId: 'call-secret-1',
                toolName: 'edit_file',
                toolInput: {
                  'path': 'config.env',
                  'old_string': 'MODE=dev',
                  'new_string': 'MODE=prod',
                },
              ),
            ],
            stopReason: 'tool_use',
          )),
        ],
        [
          TextDelta('Done.'),
          StreamDone(const LlmResponse(
            content: [
              ContentBlock(type: 'text', text: 'Done.'),
            ],
            stopReason: 'end_turn',
          )),
        ],
      ]);

      final service = AgentService(
        llm: llm,
        tools: registry,
        policy: ToolPolicy(
          approvalRequiredFor: const {ToolRisk.moderate, ToolRisk.dangerous},
          onApprovalRequired: (req) {
            capturedRequest = req;
            return false;
          },
        ),
        workspaceRulesLoader: WorkspaceRulesLoader(
          readFile: (_, {allowedRoots = const {'/root/workspace'}}) async => null,
        ),
        todoStore: SessionTodoStore(),
      );

      await service.run(
        messages: const [
          {'role': 'user', 'content': 'Switch mode to prod'},
        ],
        systemPrompt: 'Base prompt',
        sessionId: 'secret-preview-sess',
        memoryEnabled: false,
        envVars: const {'GITHUB_TOKEN': secret},
      ).toList();

      expect(capturedRequest, isNotNull);
      expect(capturedRequest!.preview, isNotNull);
      expect(capturedRequest!.preview!.diff, isNotNull);
      expect(capturedRequest!.preview!.diff, isNot(contains(secret)));
      expect(capturedRequest!.preview!.diff, contains('- MODE=dev'));
      expect(capturedRequest!.preview!.diff, contains('+ MODE=prod'));
    });
  });
}
