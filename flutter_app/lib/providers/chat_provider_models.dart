part of 'chat_provider.dart';

class ContextBreakdown {
  final int systemPromptTokens;
  final int skillsCatalogTokens;
  final int toolDefinitionsTokens;
  final int conversationTokens;
  final int toolResultsTokens;
  final int budgetTokens;
  final int? lastInputTokens;
  final int? lastOutputTokens;
  final int? lastCacheReadTokens;
  final int? lastCacheCreationTokens;

  const ContextBreakdown({
    required this.systemPromptTokens,
    required this.skillsCatalogTokens,
    required this.toolDefinitionsTokens,
    required this.conversationTokens,
    required this.toolResultsTokens,
    required this.budgetTokens,
    this.lastInputTokens,
    this.lastOutputTokens,
    this.lastCacheReadTokens,
    this.lastCacheCreationTokens,
  });

  int get estimatedTotalTokens =>
      systemPromptTokens +
      skillsCatalogTokens +
      toolDefinitionsTokens +
      conversationTokens +
      toolResultsTokens;

  double get budgetUsageRatio => budgetTokens <= 0
      ? 0.0
      : (estimatedTotalTokens / budgetTokens).clamp(0.0, 1.0);

  /// Real Prompt Cache hit percentage from the last completed assistant reply,
  /// or `null` when cache read telemetry is unavailable.
  int? get cacheHitPercent {
    final read = lastCacheReadTokens;
    if (read == null || read <= 0) return null;
    final input = lastInputTokens ?? 0;
    final denom =
        input >= read ? input : input + read + (lastCacheCreationTokens ?? 0);
    if (denom <= 0) return null;
    return ((read / denom) * 100).round().clamp(0, 100);
  }
}

/// Pending user approval request for a moderate/dangerous tool call.
class PendingToolApproval {
  final ToolApprovalRequest request;
  final Completer<bool> completer;
  final String sessionId;
  final String sessionTitle;
  final String approvalId;
  bool notificationShown;

  PendingToolApproval({
    required this.request,
    required this.completer,
    this.sessionId = '',
    this.sessionTitle = '',
    String? approvalId,
    this.notificationShown = false,
  }) : approvalId = (approvalId != null && approvalId.isNotEmpty)
            ? approvalId
            : request.operationId;

  String get toolName => request.toolName;
  Map<String, dynamic> get arguments => request.arguments;
  ToolRisk get risk => request.risk;
  ToolApprovalPreview? get preview => request.preview;
}

/// Admission result returned by [ChatProvider.sendMessage].
enum SendMessageStatus {
  accepted,
  queued,
  rejected,
}

/// Terminal outcome for a session execution turn (used by scheduled tasks and
/// diagnostics to distinguish cancellation and errors from success).
enum SessionRunOutcome {
  ok,
  cancelled,
  error,
  quiet,
  interrupted,
}

/// Lightweight notice surfaced inside the app when a background session or
/// scheduled task finishes while the user is viewing a different session.
class BackgroundSessionNotice {
  const BackgroundSessionNotice({
    required this.sessionId,
    required this.sessionTitle,
    required this.preview,
    required this.isError,
    required this.completedAt,
  });

  final String sessionId;
  final String sessionTitle;
  final String preview;
  final bool isError;
  final DateTime completedAt;
}

class _SessionRunState {
  AgentStatus status = AgentStatus.idle;
  String? errorMessage;
  String streamingText = '';
  String streamingReasoning = '';
  String? activeToolName;
  bool activeToolBackgrounded = false;
  bool phoneAutomationOverlayActive = false;
  bool silentTaskMode = false;
  DateTime? activeToolStartedAt;
  Timer? longToolTimer;

  AgentService? activeAgent;
  LlmService? activeLlm;
  CodexCliRunner? activeCodexRunner;
  ToolCancellationSignal? activeDirectMediaSignal;
  final ListQueue<PendingToolApproval> pendingApprovals =
      ListQueue<PendingToolApproval>();
  PendingToolApproval? get pendingApproval =>
      pendingApprovals.isEmpty ? null : pendingApprovals.first;
  PhoneTakeoverPrompt? pendingPhoneTakeover;
  AgentMode? activeTurnAgentMode;
  String? activeRunAttemptId;
  SessionRunOutcome? lastRunOutcome;
  String? lastRunOutcomeSummary;
  final Set<String> sessionApprovedTools = {};
  final Map<String, DateTime> toolStartedAt = {};

  int runToken = 0;
  DateTime? lastNotificationProgressAt;
  String? lastNotificationStatusKey;
  final StreamFlushScheduler streamFlusher = StreamFlushScheduler(
    maxDelay: const Duration(milliseconds: 24),
  );

  bool get isRunning =>
      status == AgentStatus.thinking ||
      status == AgentStatus.streaming ||
      status == AgentStatus.tooling;

  void cancelLongToolTimer() {
    longToolTimer?.cancel();
    longToolTimer = null;
    activeToolBackgrounded = false;
    activeToolStartedAt = null;
  }

  void dispose() {
    cancelLongToolTimer();
    streamFlusher.cancel();
    activeAgent?.cancel();
    activeLlm?.dispose();
    activeCodexRunner?.cancel();
    activeDirectMediaSignal?.cancel();
    while (pendingApprovals.isNotEmpty) {
      final pending = pendingApprovals.removeFirst();
      if (!pending.completer.isCompleted) {
        pending.completer.complete(false);
      }
    }
    activeTurnAgentMode = null;
    activeRunAttemptId = null;
    final takeover = pendingPhoneTakeover;
    if (takeover != null) {
      unawaited(
        NativeBridge.accessibilityAction('takeover_resolve', {
          'requestId': takeover.requestId,
          'decision': 'cancelled',
        }).catchError((_) => const <String, dynamic>{}),
      );
    }
    pendingPhoneTakeover = null;
  }
}

/// Lean, single-responsibility state coordinator for ClawChat.
///
/// Owns local sessions, concurrent per-session agent streaming/cancellation,
/// tool approval, workspaces, drafts, skills, offline TTS playback, and the
/// shared live WebView [BrowserService].
