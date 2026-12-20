import 'dart:async';

import '../../models/chat_models.dart';
import '../../services/llm_service.dart';
import '../browser_service.dart';
import '../llm_content_sanitizer.dart';
import '../memory_service.dart';
import '../preferences_service.dart';
import '../skill_service.dart';
import 'android_ui_tool.dart';
import 'bash_tool.dart';
import 'browser_tool.dart';
import 'edit_file_tool.dart';
import 'env_var_tool.dart';
import 'gui_control_coordinator.dart';
import 'load_skill_tool.dart';
import 'media_tools.dart';
import 'memory_tools.dart';
import 'phone_tools.dart';
import 'read_file_tool.dart';
import 'todo_write_tool.dart';
import 'tool_policy.dart';
import 'tool_result_formatter.dart';
import 'untrusted_data_policy.dart';
import 'web_fetch_tool.dart';
import 'web_search_tool.dart';
import 'workspace_search_tools.dart';
import 'write_file_tool.dart';

class ToolCancellationSignal {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancellationRequested => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
  }

  void throwIfCancellationRequested({
    bool sideEffectsPrevented = true,
  }) {
    if (!isCancellationRequested) return;
    throw ToolExecutionCancelledException(
      sideEffectsPrevented: sideEffectsPrevented,
    );
  }
}

class ToolExecutionCancelledException implements Exception {
  final bool sideEffectsPrevented;

  const ToolExecutionCancelledException({
    required this.sideEffectsPrevented,
  });

  @override
  String toString() => 'Tool execution cancelled';
}

abstract class Tool {
  String get name;
  String get description;
  Map<String, dynamic> get inputSchema;

  /// Whether executing this tool can mutate workspace files, run arbitrary
  /// commands, trigger side effects, or modify persistent state.
  ///
  /// Tools with `isMutating == true` are pruned from LLM tool schemas and
  /// hard-blocked at execution time when [AgentMode.plan] is active.
  bool get isMutating => false;

  /// Short human-readable summary shown in tool cards and approval UIs.
  String summarize(Map<String, dynamic> input) => name;

  /// Optional rich preview (such as a contextual unified diff) built just
  /// before prompting the user for approval.
  Future<ToolApprovalPreview?> buildApprovalPreview(
    Map<String, dynamic> input,
  ) async =>
      null;

  Future<String> execute(Map<String, dynamic> input);

  Future<String> executeWithContext(
    Map<String, dynamic> input, {
    String? sessionId,
  }) {
    return execute(input);
  }

  Future<ToolResultPayload> executeResult(
    Map<String, dynamic> input, {
    String? sessionId,
    RunTaintSet? runTaintSet,
  }) async {
    final output = await executeWithContext(input, sessionId: sessionId);
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
    );
  }

  Future<ToolResultPayload> executeResultWithOperation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    RunTaintSet? runTaintSet,
  }) {
    return executeResult(
      input,
      sessionId: sessionId,
      runTaintSet: runTaintSet,
    );
  }

  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) {
    cancellationSignal.throwIfCancellationRequested();
    return executeResultWithOperation(
      input,
      sessionId: sessionId,
      operationId: operationId,
      runTaintSet: runTaintSet,
    );
  }

  ToolDefinition toDefinition() => ToolDefinition(
        name: name,
        description: description,
        inputSchema: inputSchema,
      );
}

/// Lean OpenMinis-inspired tool registry: Linux shell & files, built-in
/// interactive WebView browser, web fetch/search, persistent memory, on-demand
/// SKILL.md loader, Android native phone APIs, and opt-in Accessibility UI.
class ToolRegistry {
  final Map<String, Tool> _tools = {};
  final Map<String, ToolRisk> _risks = {};
  final Set<String> _hiddenTools = {};
  final Map<String, bool Function()> _visibleWhen = {};
  final GuiControlCoordinator _guiCoordinator;

  ToolRegistry({GuiControlCoordinator? guiCoordinator})
      : _guiCoordinator = guiCoordinator ?? GuiControlCoordinator.instance;

  factory ToolRegistry.withDefaults({
    PreferencesService? prefs,
    SkillService? skillService,
    BrowserService? browserService,
    String? workspaceRoot,
    ToolApprovalCallback? onEscalateConfirmation,
    PhoneTakeoverStateCallback? onTakeoverStateChanged,
    GuiControlCoordinator? guiCoordinator,
  }) {
    final registry = ToolRegistry(guiCoordinator: guiCoordinator);
    final resolvedPrefs = prefs ?? PreferencesService();
    registry.register(
      BashTool(prefs: prefs, workingDir: workspaceRoot),
      risk: ToolRisk.dangerous,
    );
    registry.register(
      ReadFileTool(workspaceRoot: workspaceRoot),
      risk: ToolRisk.safe,
    );
    registry.register(
      ListDirTool(workspaceRoot: workspaceRoot),
      risk: ToolRisk.safe,
    );
    registry.register(
      GrepTool(workspaceRoot: workspaceRoot),
      risk: ToolRisk.safe,
    );
    registry.register(
      WriteFileTool(workspaceRoot: workspaceRoot),
      risk: ToolRisk.moderate,
    );
    registry.register(
      EditFileTool(workspaceRoot: workspaceRoot),
      risk: ToolRisk.moderate,
    );
    registry.register(
      TodoWriteTool(),
      risk: ToolRisk.safe,
    );
    registry.register(
      BrowserTool(browser: browserService),
      risk: ToolRisk.safe,
    );
    registry.register(WebFetchTool(), risk: ToolRisk.safe);
    registry.register(WebSearchTool(), risk: ToolRisk.safe);
    registry.register(
      LoadSkillTool(skillService: skillService),
      risk: ToolRisk.safe,
    );
    registry.register(EnvVarTool(resolvedPrefs), risk: ToolRisk.moderate);
    registry.register(MemoryGetTool(), risk: ToolRisk.safe);
    registry.register(MemoryWriteTool(), risk: ToolRisk.safe);
    registry.register(MemoryDeleteTool(), risk: ToolRisk.safe);
    if (prefs != null) {
      registry.register(PhoneReadTool(), risk: ToolRisk.moderate);
      registry.register(PhoneActTool(), risk: ToolRisk.moderate);
      registry.register(
        PhoneSendTool(prefs),
        risk: ToolRisk.dangerous,
        visibleWhen: () => prefs.allowPhoneCall || prefs.allowSms,
      );
      registry.register(
        AndroidUiTool(
          prefs: prefs,
          onEscalateConfirmation: onEscalateConfirmation,
          onTakeoverStateChanged: onTakeoverStateChanged,
        ),
        risk: ToolRisk.dangerous,
        visibleWhen: () => prefs.allowAccessibilityUi,
      );
      registry.register(
        ImageGenTool(prefs),
        risk: ToolRisk.safe,
        visibleWhen: () => prefs.imageGenModel.isNotEmpty,
      );
      registry.register(
        TextToSpeechTool(prefs),
        risk: ToolRisk.safe,
        visibleWhen: () => prefs.ttsModel.isNotEmpty,
      );
      registry.register(
        TranscribeAudioTool(prefs),
        risk: ToolRisk.safe,
        visibleWhen: () => prefs.sttModel.isNotEmpty,
      );
      registry.register(
        VideoGenTool(prefs),
        risk: ToolRisk.safe,
        visibleWhen: () => prefs.videoGenModel.isNotEmpty,
      );
    }
    return registry;
  }

  void register(
    Tool tool, {
    ToolRisk risk = ToolRisk.dangerous,
    bool hidden = false,
    bool Function()? visibleWhen,
  }) {
    _tools[tool.name] = tool;
    _risks[tool.name] = risk;
    if (hidden) {
      _hiddenTools.add(tool.name);
    } else {
      _hiddenTools.remove(tool.name);
    }
    if (visibleWhen != null) {
      _visibleWhen[tool.name] = visibleWhen;
    } else {
      _visibleWhen.remove(tool.name);
    }
  }

  void unregister(String name) {
    _tools.remove(name);
    _risks.remove(name);
    _hiddenTools.remove(name);
    _visibleWhen.remove(name);
  }

  bool _isVisible(String name) {
    if (_hiddenTools.contains(name)) return false;
    final predicate = _visibleWhen[name];
    if (predicate == null) return true;
    try {
      return predicate();
    } catch (_) {
      return false;
    }
  }

  List<ToolDefinition> getToolDefinitions({
    String? sessionId,
    AgentMode agentMode = AgentMode.action,
    Set<String> excludedToolNames = const {},
  }) {
    final defs = _tools.values
        .where(
          (tool) =>
              _isVisible(tool.name) &&
              _isToolAvailableForSession(tool, sessionId) &&
              !excludedToolNames.contains(tool.name) &&
              !(agentMode == AgentMode.plan && tool.isMutating),
        )
        .map((t) => t.toDefinition())
        .toList();
    // Deterministic alphabetical ordering preserves byte-identical tool schema
    // prefixes across turns for higher provider prompt-cache hit rates.
    defs.sort((a, b) => a.name.compareTo(b.name));
    return defs;
  }

  bool isHidden(String name) => _hiddenTools.contains(name);

  Future<void> dispose() async {}

  Map<String, dynamic>? inputSchemaFor(String name, {String? sessionId}) {
    final tool = _tools[name];
    if (tool == null || !_isToolAvailableForSession(tool, sessionId)) {
      return null;
    }
    return tool.inputSchema;
  }

  Future<String> executeTool(
    String name,
    Map<String, dynamic> input, {
    String? sessionId,
  }) async {
    final payload = await executeToolResult(
      name,
      input,
      sessionId: sessionId,
    );
    return payload.forUser;
  }

  Future<ToolResultPayload> executeToolResult(
    String name,
    Map<String, dynamic> input, {
    String? sessionId,
    String? runAttemptId,
    String? operationId,
    ToolCancellationSignal? cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    final tool = _tools[name];
    if (tool == null) throw Exception('Unknown tool: $name');

    Future<ToolResultPayload> invoke() {
      if (operationId != null) {
        if (cancellationSignal != null) {
          return tool.executeResultWithOperationAndCancellation(
            input,
            sessionId: sessionId,
            operationId: operationId,
            cancellationSignal: cancellationSignal,
            runTaintSet: runTaintSet,
          );
        }
        return tool.executeResultWithOperation(
          input,
          sessionId: sessionId,
          operationId: operationId,
          runTaintSet: runTaintSet,
        );
      }
      return tool.executeResult(
        input,
        sessionId: sessionId,
        runTaintSet: runTaintSet,
      );
    }

    Future<ToolResultPayload> invokeWithScopes() {
      if (name == 'browser') {
        return BrowserService.runWithHandoffScope(
          sessionId: sessionId,
          runId: runAttemptId,
          action: invoke,
        );
      }
      return invoke();
    }

    if (GuiControlCoordinator.requiresGuiLock(name, input)) {
      final ownerId = (sessionId != null && sessionId.isNotEmpty)
          ? sessionId
          : ((runAttemptId != null && runAttemptId.isNotEmpty)
              ? runAttemptId
              : (operationId ?? 'default'));
      return _guiCoordinator.runExclusive(
        ownerId: ownerId,
        cancellationSignal: cancellationSignal,
        action: invokeWithScopes,
      );
    }
    return invokeWithScopes();
  }

  static String sanitizeToolOutput(String output) {
    return const LlmContentSanitizer().sanitizeText(output).text;
  }

  bool hasTool(String name) => _tools.containsKey(name);

  Tool? getTool(String name) => _tools[name];

  bool isMutatingFor(String name) => _tools[name]?.isMutating ?? true;

  ToolRisk riskFor(String name) => _risks[name] ?? ToolRisk.dangerous;

  List<String> get availableTools => availableToolsForSession();

  List<String> availableToolsForSession({
    String? sessionId,
    AgentMode agentMode = AgentMode.action,
    Set<String> excludedToolNames = const {},
  }) =>
      _tools.values
          .where((tool) =>
              _isVisible(tool.name) &&
              _isToolAvailableForSession(tool, sessionId) &&
              !excludedToolNames.contains(tool.name) &&
              !(agentMode == AgentMode.plan && tool.isMutating))
          .map((tool) => tool.name)
          .toList();

  bool _isToolAvailableForSession(Tool tool, String? sessionId) {
    if (tool.name.startsWith('memory_')) {
      return MemoryService.isEnabledForSessionSync(sessionId);
    }
    return true;
  }
}
