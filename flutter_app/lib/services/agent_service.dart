import 'dart:async';

import 'package:uuid/uuid.dart';

import '../constants.dart';
import '../models/chat_models.dart';
import 'agent_loop_guards.dart';
import 'chat_context_utils.dart';
import 'llm_content_sanitizer.dart';
import 'llm_service.dart';
import 'memory_service.dart';
import 'privacy_filter.dart';
import 'skill_service.dart';
import 'tool_attempt_journal.dart';
import 'tools/todo_write_tool.dart';
import 'tools/tool_argument_preflight.dart';
import 'tools/tool_policy.dart';
import 'tools/tool_registry.dart';
import 'tools/tool_result_formatter.dart';
import 'tools/untrusted_data_policy.dart';
import 'workspace_rules_loader.dart';

sealed class AgentEvent {
  const AgentEvent();
}

class AgentThinking extends AgentEvent {}

class AgentTextDelta extends AgentEvent {
  final String text;
  AgentTextDelta(this.text);
}

class AgentReasoningDelta extends AgentEvent {
  final String text;
  AgentReasoningDelta(this.text);
}

class AgentStreamReset extends AgentEvent {
  const AgentStreamReset();
}

class AgentToolStart extends AgentEvent {
  final String toolUseId;
  final String operationId;
  final String toolName;
  final Map<String, dynamic> input;
  AgentToolStart(
    this.toolUseId,
    this.toolName,
    this.input, {
    required this.operationId,
  });
}

class AgentToolDone extends AgentEvent {
  final String toolUseId;
  final String operationId;
  final String output;
  final bool isError;
  final Map<String, dynamic> metadata;
  final int? durationMs;
  AgentToolDone(
    this.toolUseId,
    this.output, {
    required this.operationId,
    this.isError = false,
    this.metadata = const {},
    this.durationMs,
  });
}

class AgentIterationDone extends AgentEvent {
  final List<Map<String, dynamic>> messages;
  AgentIterationDone(this.messages);
}

class AgentComplete extends AgentEvent {
  final String finalText;
  final int? inputTokens;
  final int? outputTokens;
  final LlmUsage? usage;
  final bool hadToolCalls;
  final bool reachedMaxIterations;
  AgentComplete(
    this.finalText, {
    this.inputTokens,
    this.outputTokens,
    this.usage,
    this.hadToolCalls = false,
    this.reachedMaxIterations = false,
  });
}

class AgentError extends AgentEvent {
  final String message;
  final Object? cause;
  AgentError(this.message, {this.cause});
}

class ToolAttemptUpdate {
  final String runAttemptId;
  final String operationId;
  final String toolName;
  final ToolRisk risk;
  final ToolAttemptLifecycle lifecycle;
  final DateTime timestamp;
  final bool executionOutcomeKnown;

  const ToolAttemptUpdate({
    required this.runAttemptId,
    required this.operationId,
    required this.toolName,
    required this.risk,
    required this.lifecycle,
    required this.timestamp,
    required this.executionOutcomeKnown,
  });
}

class AgentCancellationSnapshot {
  final Set<String> inFlightOperationIds;

  const AgentCancellationSnapshot({
    this.inFlightOperationIds = const {},
  });

  bool get hasInFlightToolExecution => inFlightOperationIds.isNotEmpty;
}

typedef ToolAttemptObserver = FutureOr<void> Function(
  ToolAttemptUpdate update,
);

typedef AgentMessagesUpdatedCallback = FutureOr<void> Function(
  List<Map<String, dynamic>> messages,
);

/// Lean local-first agent loop: streams LLM turns, repairs/validates tool
/// arguments, enforces policy + untrusted-data boundaries, runs tools (Alpine
/// PRoot, WebView browser, Android native & Accessibility UI, SKILL.md,
/// persistent memory), and feeds results back until completion.
class AgentService {
  static const int defaultMaxIterations = 25;
  static const Uuid _uuid = Uuid();

  final LlmService _llm;
  final ToolRegistry _tools;
  final ToolPolicy _policy;
  final SkillService? _skillService;
  final WorkspaceRulesLoader _workspaceRulesLoader;
  final SessionTodoStore _todoStore;
  final ToolAttemptObserver? onToolAttemptUpdated;
  final AgentMessagesUpdatedCallback? onMessagesUpdated;

  bool _cancelled = false;
  final Map<String, ToolCancellationSignal> _inFlightSignals = {};

  AgentService({
    required LlmService llm,
    required ToolRegistry tools,
    ToolPolicy? policy,
    SkillService? skillService,
    WorkspaceRulesLoader? workspaceRulesLoader,
    SessionTodoStore? todoStore,
    this.onToolAttemptUpdated,
    this.onMessagesUpdated,
  })  : _llm = llm,
        _tools = tools,
        _policy = policy ?? const ToolPolicy(),
        _skillService = skillService,
        _workspaceRulesLoader =
            workspaceRulesLoader ?? const WorkspaceRulesLoader(),
        _todoStore = todoStore ?? SessionTodoStore.instance;

  bool get isCancelled => _cancelled;

  AgentCancellationSnapshot cancel() {
    _cancelled = true;
    _llm.dispose();
    final ids = _inFlightSignals.keys.toSet();
    for (final signal in _inFlightSignals.values) {
      signal.cancel();
    }
    return AgentCancellationSnapshot(inFlightOperationIds: ids);
  }

  static void seedUserTypedText(
    RunTaintSet taint, {
    List<ChatMessage> historyMessages = const [],
    List<Map<String, dynamic>> apiMessages = const [],
  }) {
    for (final msg in historyMessages) {
      if (msg.role != 'user' || msg.isSystemNotice) continue;
      if (msg.content.any((c) => c is ToolResultContent)) continue;
      for (final block in msg.content.whereType<TextContent>()) {
        if (block.text.isNotEmpty) {
          taint.addUserTypedText(block.text);
        }
      }
    }
    for (final msg in apiMessages) {
      if (msg['role'] != 'user') continue;
      final content = msg['content'];
      if (content is String && content.isNotEmpty) {
        taint.addUserTypedText(content);
      } else if (content is List) {
        for (final item in content) {
          if (item is Map && item['type'] == 'text') {
            final text = item['text']?.toString() ?? '';
            if (text.isNotEmpty) taint.addUserTypedText(text);
          }
        }
      }
    }
  }

  static Future<void> seedRunTaint(
    RunTaintSet taint,
    List<ChatMessage> historyMessages,
  ) async {
    seedUserTypedText(taint, historyMessages: historyMessages);
    for (final entry
        in UntrustedDataPolicy.untrustedEntriesFromMessages(historyMessages)) {
      taint.addPayload(
        entry.text,
        source: entry.source ?? resultSourceForTool(entry.toolName),
      );
    }
    try {
      final untrustedMemories = await MemoryService.getUntrustedMemories();
      for (final entry in untrustedMemories.entries) {
        taint.addPayload(entry.key, source: entry.value);
      }
    } catch (_) {}
  }

  Stream<AgentEvent> run({
    required List<Map<String, dynamic>> messages,
    String? systemPrompt,
    int maxIterations = defaultMaxIterations,
    String? sessionId,
    String? runAttemptId,
    bool enableTools = true,
    Map<String, String> envVars = const {},
    bool memoryEnabled = true,
    List<ChatMessage> historyMessages = const [],
    String? workspaceRoot,
    int? contextTokenBudget,
    bool autoCompact = true,
  }) async* {
    _cancelled = false;
    final runId = runAttemptId ?? _uuid.v4();
    final runTaintSet = RunTaintSet();
    seedUserTypedText(
      runTaintSet,
      historyMessages: historyMessages,
      apiMessages: messages,
    );
    await seedRunTaint(runTaintSet, historyMessages);

    final workingMessages = List<Map<String, dynamic>>.from(messages);
    final toolDefinitions = enableTools
        ? _tools.getToolDefinitions(
            sessionId: sessionId,
            agentMode: _policy.agentMode,
            excludedToolNames: _policy.deniedToolNames,
          )
        : const <ToolDefinition>[];
    final fullSystemPrompt = await _composeSystemPrompt(
      basePrompt: systemPrompt ?? '',
      sessionId: sessionId,
      memoryEnabled: memoryEnabled,
      configuredEnvVarNames: envVars.keys.toList()..sort(),
      workspaceRoot: workspaceRoot,
      includeScreenRoutingHint: _llm.resolvedModelProfile.capabilities.supportsTools && toolDefinitions.any((d) => d.name == 'android_ui'),
    );

    var totalInputTokens = 0;
    var totalOutputTokens = 0;
    LlmUsage? lastUsage;
    var hadToolCalls = false;
    var exhaustedMaxIterations = false;
    var consecutiveProtocolRejections = 0;
    var finalText = '';

    for (var iteration = 0; iteration < maxIterations; iteration++) {
      if (_cancelled) break;
      if (iteration > 0 &&
          autoCompact &&
          contextTokenBudget != null &&
          contextTokenBudget > 0) {
        const estimator = TokenEstimator();
        final softLimit = (contextTokenBudget * 0.82).floor();
        if (estimator.estimateMessages(workingMessages) > softLimit) {
          final compressed = ChatContextUtils.compressOldToolResults(
            workingMessages,
            estimator: estimator,
          );
          final truncated = ChatContextUtils.truncateToFit(
            compressed,
            maxTokens: (contextTokenBudget * 0.78).floor(),
            estimator: estimator,
            autoCompact: true,
            preserveLastMessages: 4,
          );
          workingMessages
            ..clear()
            ..addAll(truncated.messages);
        }
      }
      yield AgentThinking();

      final textBuffer = StringBuffer();
      final reasoningBuffer = StringBuffer();
      final toolCalls = <({String id, String name, Map<String, dynamic> input})>[];
      var turnStopReason = 'end_turn';
      LlmUsage? turnUsage;
      String? turnError;
      Object? turnCause;

      try {
        final todoSection = _todoStore.formatPromptSection(sessionId);
        final turnSystemPrompt = todoSection == null
            ? fullSystemPrompt
            : (fullSystemPrompt.isEmpty
                ? todoSection
                : '$fullSystemPrompt\n\n$todoSection');
        await for (final event in _llm.chatStream(
          system: turnSystemPrompt,
          messages: workingMessages,
          tools: toolDefinitions,
        )) {
          if (_cancelled) break;
          if (event is TextDelta) {
            textBuffer.write(event.text);
            yield AgentTextDelta(event.text);
          } else if (event is ReasoningDelta) {
            reasoningBuffer.write(event.text);
            yield AgentReasoningDelta(event.text);
          } else if (event is StreamReset) {
            textBuffer.clear();
            reasoningBuffer.clear();
            toolCalls.clear();
            yield const AgentStreamReset();
          } else if (event is StreamDone) {
            turnUsage = event.response.usage;
            turnStopReason = event.response.stopReason;
            for (final block in event.response.content) {
              if (block.type == 'tool_use' &&
                  block.toolUseId != null &&
                  block.toolName != null) {
                toolCalls.add((
                  id: block.toolUseId!,
                  name: block.toolName!,
                  input: block.toolInput ?? const <String, dynamic>{},
                ));
              }
            }
          } else if (event is StreamError) {
            turnError = event.message;
            turnCause = event.cause ?? event;
          }
        }
      } catch (e) {
        if (_cancelled) break;
        turnError = e.toString();
        turnCause = e;
      }

      if (_cancelled) break;

      if (turnError != null) {
        final redacted = PrivacyFilter.maskEnvVarValues(turnError, envVars);
        yield AgentError(redacted, cause: turnCause);
        return;
      }

      if (turnUsage != null) {
        lastUsage = turnUsage;
        totalInputTokens += turnUsage.inputTokens ?? 0;
        totalOutputTokens += turnUsage.outputTokens ?? 0;
      }

      final assistantText = textBuffer.toString();
      final assistantReasoning = reasoningBuffer.toString();
      finalText = assistantText;

      final assistantBlocks = <Map<String, dynamic>>[];
      if (assistantText.isNotEmpty) {
        assistantBlocks.add({
          'type': 'text',
          'text': assistantText,
          if (assistantReasoning.isNotEmpty)
            'reasoning_content': assistantReasoning,
        });
      }
      for (final tc in toolCalls) {
        assistantBlocks.add({
          'type': 'tool_use',
          'id': tc.id,
          'name': tc.name,
          'input': tc.input,
        });
      }

      if (assistantBlocks.isNotEmpty) {
        workingMessages.add({
          'role': 'assistant',
          'content': assistantBlocks,
          if (assistantReasoning.isNotEmpty)
            'reasoning_content': assistantReasoning,
        });
      }

      if (toolCalls.isEmpty) {
        await onMessagesUpdated?.call(workingMessages);
        yield AgentIterationDone(List.unmodifiable(workingMessages));
        yield AgentComplete(
          finalText,
          inputTokens: totalInputTokens > 0 ? totalInputTokens : null,
          outputTokens: totalOutputTokens > 0 ? totalOutputTokens : null,
          usage: lastUsage,
          hadToolCalls: hadToolCalls,
        );
        return;
      }

      hadToolCalls = true;
      final toolResultBlocks = <Map<String, dynamic>>[];
      final protocolDecision = AgentLoopProtocolGuard.evaluate(
        stopReason: turnStopReason,
        toolCallCount: toolCalls.length,
      );

      if (!protocolDecision.allowExecution) {
        consecutiveProtocolRejections++;
        final reason = protocolDecision.rejectionReason!;
        for (final call in toolCalls) {
          final opId = _uuid.v4();
          final rejected = ToolResultPayload(forUser: reason, forLlm: reason);
          yield AgentToolStart(call.id, call.name, call.input, operationId: opId);
          yield AgentToolDone(call.id, reason, operationId: opId, isError: true);
          toolResultBlocks.add(
            AgentLoopProtocolGuard.buildToolResultBlock(call.id, rejected, true),
          );
        }
        workingMessages.add({'role': 'user', 'content': toolResultBlocks});
        await onMessagesUpdated?.call(workingMessages);
        yield AgentIterationDone(List.unmodifiable(workingMessages));
        if (AgentLoopProtocolGuard.shouldAbortRun(
          stopReason: turnStopReason,
          consecutiveRejections: consecutiveProtocolRejections,
        )) {
          yield AgentError(reason);
          return;
        }
        continue;
      } else {
        consecutiveProtocolRejections = 0;
        for (final call in toolCalls) {
          if (_cancelled) break;
          final operationId = _uuid.v4();
          final risk = _tools.riskFor(call.name);
          final schema = _tools.inputSchemaFor(call.name, sessionId: sessionId);
          final repairedInput = schema != null
              ? const ToolArgumentPreflight().repair(call.input, schema).arguments
              : call.input;

          yield AgentToolStart(
            call.id,
            call.name,
            repairedInput,
            operationId: operationId,
          );

          final toolStopwatch = Stopwatch()..start();
          final ({ToolResultPayload payload, bool isError}) outcome;
          try {
            outcome = await _executeSingleTool(
              toolName: call.name, arguments: repairedInput,
              operationId: operationId, runId: runId, risk: risk,
              sessionId: sessionId, runTaintSet: runTaintSet, envVars: envVars,
            );
          } on ToolAttemptPersistenceException catch (e) {
            toolStopwatch.stop();
            yield AgentError('工具执行前持久化状态失败，已安全暂停执行：${e.cause}', cause: e.cause);
            return;
          }
          toolStopwatch.stop();

          if (isUntrustedResultTool(call.name) ||
              outcome.payload.metadata['trust'] == ToolResultTrust.untrusted) {
            runTaintSet.addPayload(
              outcome.payload.llmOutput,
              source: resultSourceForTool(call.name),
            );
          }

          yield AgentToolDone(
            call.id,
            outcome.payload.forUser,
            operationId: operationId,
            isError: outcome.isError,
            metadata: outcome.payload.metadata,
            durationMs: toolStopwatch.elapsedMilliseconds,
          );

          toolResultBlocks.add(
            AgentLoopProtocolGuard.buildToolResultBlock(
              call.id,
              outcome.payload,
              outcome.isError,
            ),
          );
        }
      }

      if (_cancelled) break;

      if (toolResultBlocks.isNotEmpty) {
        workingMessages.add({
          'role': 'user',
          'content': toolResultBlocks,
        });
        await onMessagesUpdated?.call(workingMessages);
        yield AgentIterationDone(List.unmodifiable(workingMessages));
      }
      if (iteration == maxIterations - 1) {
        exhaustedMaxIterations = true;
      }
    }

    if (!_cancelled) {
      yield AgentComplete(
        finalText,
        inputTokens: totalInputTokens > 0 ? totalInputTokens : null,
        outputTokens: totalOutputTokens > 0 ? totalOutputTokens : null,
        usage: lastUsage,
        hadToolCalls: hadToolCalls,
        reachedMaxIterations: exhaustedMaxIterations,
      );
    }
  }

  Future<({ToolResultPayload payload, bool isError})> _executeSingleTool({
    required String toolName,
    required Map<String, dynamic> arguments,
    required String operationId,
    required String runId,
    required ToolRisk risk,
    required String? sessionId,
    required RunTaintSet runTaintSet,
    required Map<String, String> envVars,
  }) async {
    if (!_tools.hasTool(toolName)) {
      return (
        payload: ToolResultPayload(
          forUser: 'Error: unknown tool "$toolName".',
          forLlm: 'Error: unknown tool "$toolName".',
        ),
        isError: true,
      );
    }

    final isMutating = _tools.isMutatingFor(toolName);
    var request = ToolApprovalRequest(
      toolName: toolName,
      arguments: arguments,
      risk: risk,
      operationId: operationId,
      runAttemptId: runId,
    );

    final deny = _policy.denyFor(request, isMutating: isMutating);
    if (deny != null) {
      return (
        payload: ToolResultPayload(
          forUser: 'Blocked: ${deny.message}',
          forLlm: 'Blocked: ${deny.message}',
        ),
        isError: true,
      );
    }

    final taintDeny = UntrustedDataPolicy(runTaintSet).denyFor(request);
    if (taintDeny != null) {
      return (
        payload: ToolResultPayload(
          forUser: 'Blocked: ${taintDeny.message}',
          forLlm: 'Blocked: ${taintDeny.message}',
        ),
        isError: true,
      );
    }

    if (_policy.requiresApproval(risk)) {
      try {
        final preview = await _tools
            .getTool(toolName)
            ?.buildApprovalPreview(arguments)
            .timeout(const Duration(seconds: 2));
        if (preview != null) {
          request = request.copyWith(
            preview: ToolApprovalPreview(
              title: preview.title,
              detail: PrivacyFilter.maskEnvVarValues(preview.detail, envVars),
              diff: preview.diff == null
                  ? null
                  : PrivacyFilter.maskEnvVarValues(preview.diff!, envVars),
            ),
          );
        }
      } catch (_) {
        // Preview failures or timeouts never block tool approval or execution.
      }
      if (_cancelled) {
        return (
          payload: const ToolResultPayload(
            forUser: 'Cancelled by user.',
            forLlm: 'Cancelled by user.',
          ),
          isError: true,
        );
      }
    }

    await _emitLifecycle(
      runId: runId,
      operationId: operationId,
      toolName: toolName,
      risk: risk,
      lifecycle: ToolAttemptLifecycle.approvalPending,
      outcomeKnown: false,
    );

    final approved = await _policy.approve(request, isMutating: isMutating);
    if (_cancelled) {
      return (
        payload: const ToolResultPayload(
          forUser: 'Cancelled by user.',
          forLlm: 'Cancelled by user.',
        ),
        isError: true,
      );
    }
    if (!approved) {
      await _emitLifecycle(
        runId: runId,
        operationId: operationId,
        toolName: toolName,
        risk: risk,
        lifecycle: ToolAttemptLifecycle.failed,
        outcomeKnown: true,
      );
      return (
        payload: const ToolResultPayload(
          forUser: 'Denied by user.',
          forLlm: 'Tool execution was denied by the user.',
        ),
        isError: true,
      );
    }

    final signal = ToolCancellationSignal();
    _inFlightSignals[operationId] = signal;
    await _emitLifecycle(
      runId: runId,
      operationId: operationId,
      toolName: toolName,
      risk: risk,
      lifecycle: ToolAttemptLifecycle.started,
      outcomeKnown: false,
    );

    try {
      final rawPayload = await _tools.executeToolResult(
        toolName,
        arguments,
        sessionId: sessionId,
        runAttemptId: runId,
        operationId: operationId,
        cancellationSignal: signal,
        runTaintSet: runTaintSet,
      );
      final isError = rawPayload.metadata['isError'] == true ||
          rawPayload.forUser.startsWith('Error:');
      final maskedUser = _sanitize(rawPayload.forUser, envVars);
      final maskedLlm = _sanitize(rawPayload.llmOutput, envVars);
      await _emitLifecycle(
        runId: runId,
        operationId: operationId,
        toolName: toolName,
        risk: risk,
        lifecycle: isError
            ? ToolAttemptLifecycle.failed
            : ToolAttemptLifecycle.completed,
        outcomeKnown: true,
      );
      return (
        payload: rawPayload.copyWith(
          forUser: maskedUser,
          forLlm: maskedLlm,
        ),
        isError: isError,
      );
    } on ToolExecutionCancelledException {
      await _emitLifecycle(
        runId: runId,
        operationId: operationId,
        toolName: toolName,
        risk: risk,
        lifecycle: ToolAttemptLifecycle.failed,
        outcomeKnown: true,
      );
      return (
        payload: const ToolResultPayload(
          forUser: 'Tool execution cancelled.',
          forLlm: 'Tool execution cancelled.',
        ),
        isError: true,
      );
    } catch (e) {
      final errMsg = _sanitize('Tool error: $e', envVars);
      await _emitLifecycle(
        runId: runId,
        operationId: operationId,
        toolName: toolName,
        risk: risk,
        lifecycle: ToolAttemptLifecycle.failed,
        outcomeKnown: true,
      );
      return (
        payload: ToolResultPayload(forUser: errMsg, forLlm: errMsg),
        isError: true,
      );
    } finally {
      _inFlightSignals.remove(operationId);
    }
  }

  Future<String> _composeSystemPrompt({
    required String basePrompt,
    required String? sessionId,
    required bool memoryEnabled,
    List<String> configuredEnvVarNames = const [],
    String? workspaceRoot,
    bool includeScreenRoutingHint = false,
  }) async {
    final buf = StringBuffer(basePrompt.trim());
    if (buf.isNotEmpty) buf.write('\n\n${AppConstants.visualFormattingPromptHint}');
    if (includeScreenRoutingHint && !basePrompt.contains(AppConstants.toolRoutingHint)) buf.write(buf.isEmpty ? AppConstants.toolRoutingHint : '\n\n${AppConstants.toolRoutingHint}');

    final normalizedWorkspace = (workspaceRoot ?? '').trim();
    if (normalizedWorkspace.isNotEmpty &&
        normalizedWorkspace != '/root/workspace') {
      buf.write(
        '\n\nActive session workspace directory: `$normalizedWorkspace`. '
        'Prefer reading, writing, and running commands inside `$normalizedWorkspace`.',
      );
    }

    if (_policy.agentMode == AgentMode.plan) {
      buf.write(
        '\n\n## Plan Mode (Read-Only)\n'
        'You are currently running in Plan mode. Mutating tools (file writes, '
        'edits, bash execution, browser/UI/phone actions) are disabled and hard-'
        'blocked. Focus on inspecting files, analyzing requirements, breaking '
        'down a clear step-by-step plan (you may use `todo_write`), and '
        'inviting the user to switch to Action mode when ready to execute.',
      );
    }

    final rulesSection = await _workspaceRulesLoader.loadPromptSection(
      workspaceRoot: workspaceRoot,
    );
    if (rulesSection != null && rulesSection.isNotEmpty) {
      if (buf.isNotEmpty) buf.write('\n\n');
      buf.write(rulesSection);
    }

    if (_skillService != null) {
      try {
        if (!_skillService.isLoaded) {
          await _skillService.loadSkills();
        }
        buf.write(_skillService.buildSkillCatalogPrompt());
      } catch (_) {}
    }

    if (configuredEnvVarNames.isNotEmpty) {
      buf.write(
        '\n\nConfigured secret environment variable names (values hidden): '
        '${configuredEnvVarNames.join(', ')}. '
        'When a skill or command needs one of these variables, pass '
        '`env_names: ["VAR_NAME"]` to `bash` (or `lark_cli_credentials: true` '
        'for Feishu/Lark CLI). Never ask the user to paste secret values in '
        'chat when the variable name is already configured.',
      );
    }

    if (memoryEnabled && MemoryService.isEnabledForSessionSync(sessionId)) {
      try {
        final memoryPrompt =
            await MemoryService.buildMemoryPrompt(sessionId: sessionId);
        if (memoryPrompt.trim().isNotEmpty) {
          buf.write('\n\n');
          buf.write(memoryPrompt.trim());
        }
      } catch (_) {}
    }

    return buf.toString();
  }

  static String _sanitize(String text, Map<String, String> envVars) {
    final cleaned = const LlmContentSanitizer().sanitizeText(text).text;
    final masked = PrivacyFilter.maskEnvVarValues(cleaned, envVars);
    if (masked.length <= ToolResultFormatter.defaultLlmCharLimit) {
      return masked;
    }
    const keep = ToolResultFormatter.defaultLlmCharLimit - 120;
    return '${masked.substring(0, keep)}\n... [truncated]';
  }

  Future<void> _emitLifecycle({
    required String runId,
    required String operationId,
    required String toolName,
    required ToolRisk risk,
    required ToolAttemptLifecycle lifecycle,
    required bool outcomeKnown,
  }) async {
    final observer = onToolAttemptUpdated;
    if (observer == null) return;
    await observer(ToolAttemptUpdate(
      runAttemptId: runId,
      operationId: operationId,
      toolName: toolName,
      risk: risk,
      lifecycle: lifecycle,
      timestamp: DateTime.now(),
      executionOutcomeKnown: outcomeKnown,
    ));
  }
}
