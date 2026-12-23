import 'package:clawchat/constants.dart';
import 'package:clawchat/models/model_capabilities.dart';
import 'package:clawchat/services/agent_service.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tools/android_ui_tool.dart';
import 'package:clawchat/services/tools/browser_tool.dart';
import 'package:clawchat/services/tools/phone_tools.dart';
import 'package:clawchat/services/tools/todo_write_tool.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/services/tools/tool_registry.dart';
import 'package:clawchat/services/workspace_rules_loader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CapturingLlmService extends LlmService {
  _CapturingLlmService({bool supportsTools = true})
      : super(LlmConfig(
          format: ApiFormat.anthropic,
          apiKey: 'sk-test',
          model: 'claude-sonnet-4-20250514',
          baseUrl: 'http://127.0.0.1',
          capabilityOverride:
              supportsTools ? null : const CapabilityOverride(supportsTools: false),
        ));

  final List<String> capturedSystemPrompts = [];

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    required List<ToolDefinition> tools,
  }) async* {
    capturedSystemPrompts.add(system);
    yield StreamDone(const LlmResponse(
      content: [ContentBlock(type: 'text', text: 'ok')],
      stopReason: 'end_turn',
    ));
  }
}

class _FakeTool extends Tool {
  _FakeTool(this._name, {this.mutating = false});

  final String _name;
  final bool mutating;

  @override
  String get name => _name;

  @override
  bool get isMutating => mutating;

  @override
  String get description => 'Fake $_name tool';

  @override
  Map<String, dynamic> get inputSchema => const {'type': 'object', 'properties': {}};

  @override
  Future<String> execute(Map<String, dynamic> input) async => 'ok';
}

int _countOccurrences(String haystack, String needle) {
  var count = 0;
  var index = 0;
  while (true) {
    final next = haystack.indexOf(needle, index);
    if (next < 0) break;
    count++;
    index = next + needle.length;
  }
  return count;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late PreferencesService prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    prefs = PreferencesService();
    await prefs.init();
  });

  tearDown(() {
    NativeBridge.setAccessibilityActionBrokerForTesting(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
  });

  group('Non-screen-first tool routing', () {
    test('AgentService injects toolRoutingHint once when android_ui is exposed (default and custom prompts)', () async {
      final registry = ToolRegistry()
        ..register(_FakeTool('read_file'), risk: ToolRisk.safe)
        ..register(_FakeTool('android_ui', mutating: true), risk: ToolRisk.dangerous);

      for (final basePrompt in [AppConstants.defaultSystemPrompt, 'Custom prompt', '']) {
        final llm = _CapturingLlmService();
        final agent = AgentService(
          llm: llm,
          tools: registry,
          policy: const ToolPolicy(agentMode: AgentMode.action),
          workspaceRulesLoader: WorkspaceRulesLoader(
            readFile: (_, {allowedRoots = const {'/root/workspace'}}) async => null,
          ),
          todoStore: SessionTodoStore(),
        );
        await agent.run(
          messages: const [{'role': 'user', 'content': 'hi'}],
          systemPrompt: basePrompt,
          sessionId: 'route-sess',
          memoryEnabled: false,
        ).toList();
        expect(
          _countOccurrences(llm.capturedSystemPrompts.single, AppConstants.toolRoutingHint),
          1,
        );
      }
    });

    test('AgentService omits toolRoutingHint when android_ui is absent or pruned in Plan mode', () async {
      final noUiRegistry = ToolRegistry()..register(_FakeTool('read_file'), risk: ToolRisk.safe);
      final withUiRegistry = ToolRegistry()
        ..register(_FakeTool('read_file'), risk: ToolRisk.safe)
        ..register(_FakeTool('android_ui', mutating: true), risk: ToolRisk.dangerous);

      for (final (registry, mode, enableTools, denied, supportsTools) in [
        (noUiRegistry, AgentMode.action, true, const <String>{}, true),
        (withUiRegistry, AgentMode.plan, true, const <String>{}, true),
        (withUiRegistry, AgentMode.action, false, const <String>{}, true),
        (withUiRegistry, AgentMode.action, true, const {'android_ui'}, true),
        (withUiRegistry, AgentMode.action, true, const <String>{}, false),
      ]) {
        final llm = _CapturingLlmService(supportsTools: supportsTools);
        final agent = AgentService(
          llm: llm,
          tools: registry,
          policy: ToolPolicy(agentMode: mode, deniedToolNames: denied),
          workspaceRulesLoader: WorkspaceRulesLoader(
            readFile: (_, {allowedRoots = const {'/root/workspace'}}) async => null,
          ),
          todoStore: SessionTodoStore(),
        );
        await agent.run(
          messages: const [{'role': 'user', 'content': 'hi'}],
          systemPrompt: 'Base',
          sessionId: 'route-omit',
          enableTools: enableTools,
          memoryEnabled: false,
        ).toList();
        expect(llm.capturedSystemPrompts.single, isNot(contains(AppConstants.toolRoutingHint)));
      }
    });

    test('CodexCliService includes routing hint only when android_ui is exposed', () {
      final withUi = ['phone_read', 'browser', 'android_ui'];
      final withoutUi = ['phone_read', 'browser'];

      expect(
        _countOccurrences(
          CodexCliService.buildManagedDeveloperInstructions(withUi),
          AppConstants.toolRoutingHint,
        ),
        1,
      );
      expect(
        CodexCliService.buildManagedDeveloperInstructions(withoutUi),
        isNot(contains(AppConstants.toolRoutingHint)),
      );
      expect(
        CodexCliService.buildManagedAgentsMd(withUi),
        contains('last resort'),
      );
      expect(
        CodexCliService.buildManagedAgentsMd(withoutUi),
        isNot(contains('`android_ui`:')),
      );
    });

    test('tool descriptions steer away from android_ui while preserving native actions', () async {
      final uiTool = AndroidUiTool(prefs: prefs);
      expect(uiTool.description, contains('last resort'));
      expect(BrowserTool().description, contains('without taking over'));
      expect(PhoneReadTool().description, contains('prefer direct Android data reads'));
      expect(PhoneActTool().description, contains('prefer supported intents/APIs'));

      prefs.allowAccessibilityUi = true;
      final actions = <String>[];
      NativeBridge.setAccessibilityActionBrokerForTesting((action, params) async {
        actions.add(action);
        return {'ok': true, 'message': 'ok'};
      });
      expect((await uiTool.executeResult({'action': 'click', 'node_id': 1})).metadata['isError'], isNot(isTrue));
      expect((await uiTool.executeResult({'action': 'type', 'node_id': 1, 'text': 'hi'})).metadata['isError'], isNot(isTrue));
      expect(actions, ['click', 'dump', 'type', 'dump']);
    });
  });
}
