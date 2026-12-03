import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../constants.dart';
import '../models/agent_state.dart';
import '../models/chat_models.dart';
import '../models/provider_profile.dart';
import '../models/scheduled_task.dart';
import '../models/workspace.dart';
import '../services/agent_service.dart';
import '../services/app_update_service.dart';
import '../services/browser_service.dart';
import '../services/chat_context_utils.dart';
import '../services/codex_cli_service.dart';
import '../services/codex_tool_bridge.dart';
import '../services/context_manager.dart';
import '../services/draft_store.dart';
import '../services/file_attachment_service.dart';
import '../services/floating_assist_service.dart';
import '../services/llm_service.dart';
import '../services/model_capability_registry.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/privacy_filter.dart';
import '../services/provider_error_classifier.dart';
import '../services/schedule_service.dart';
import '../services/session_storage.dart';
import '../services/shared_content.dart';
import '../services/skill_service.dart';
import '../services/stream_flush_scheduler.dart';
import '../services/tools/media_tools.dart';
import '../services/tools/tool_policy.dart';
import '../services/tools/tool_registry.dart';
import '../services/tools/untrusted_data_policy.dart';

export '../models/agent_state.dart' show AgentStatus, QueuedMessage;

/// Estimated context window composition plus actual last-turn token & prompt
/// cache telemetry for a session.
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
  DateTime? activeToolStartedAt;
  Timer? longToolTimer;

  AgentService? activeAgent;
  LlmService? activeLlm;
  CodexCliRunner? activeCodexRunner;
  ToolCancellationSignal? activeDirectMediaSignal;
  PendingToolApproval? pendingApproval;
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
    final pending = pendingApproval;
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(false);
    }
    pendingApproval = null;
  }
}

/// Lean, single-responsibility state coordinator for ClawChat.
///
/// Owns local sessions, concurrent per-session agent streaming/cancellation,
/// tool approval, workspaces, drafts, skills, offline TTS playback, and the
/// shared live WebView [BrowserService].
class ChatProvider extends ChangeNotifier {
  static const Uuid _uuid = Uuid();
  static const TokenEstimator _tokenEstimator = TokenEstimator();

  final PreferencesService _prefs;
  final SessionStorage _storage;
  final SkillService _skillService;
  final BrowserService _browserService;
  final DraftStore _draftStore;
  final ContextManager _contextManager;
  final ScheduleService _scheduleService;
  final CodexCliRunner Function()? _codexRunnerFactory;
  final LlmService Function(LlmConfig config) _llmFactory;
  final LlmService Function(LlmConfig config)? _suggestionLlmFactory;
  final Duration _longCommandThreshold;
  final bool _enableScheduleTicker;

  List<ChatSession> _sessions = [];
  String? _currentSessionId;
  bool _initialized = false;
  bool _disposed = false;

  final Map<String, _SessionRunState> _sessionRuns = {};
  Map<String, String> _drafts = {};
  int _composerDraftRevision = 0;
  final Map<String, String> _queuedMessages = {};
  final Map<String, List<PreparedAttachment>> _queuedAttachments = {};
  final Map<String, List<String>> _followUpSuggestions = {};
  final Map<String, List<PreparedAttachment>> _pendingAttachmentsBySession = {};
  bool _accessibilityServiceEnabled = false;
  bool _hasOverlayPermission = false;
  bool _floatingAssistRunning = false;
  bool _pendingEnableFloatingAfterOverlayGrant = false;
  DateTime? _floatingStartRequestedAt;
  VoidCallback? _navigateToChatRootHandler;
  FloatingAssistCoordinator? _floatingCoordinator;
  bool _isAppInBackground = false;
  bool _isSpeaking = false;
  Timer? _speakingTimer;
  Timer? _scheduleTicker;
  final Set<String> _runningScheduledTaskIds = {};
  BackgroundSessionNotice? _inAppCompletionNotice;
  Timer? _inAppNoticeTimer;
  final ValueNotifier<int> _streamingRevision = ValueNotifier<int>(0);

  ChatProvider({
    PreferencesService? prefs,
    SessionStorage? storage,
    SkillService? skillService,
    BrowserService? browserService,
    DraftStore? draftStore,
    ContextManager? contextManager,
    ScheduleService? scheduleService,
    CodexCliRunner Function()? codexRunnerFactory,
    LlmService Function(LlmConfig config)? llmFactory,
    LlmService Function(LlmConfig config)? suggestionLlmFactory,
    Duration longCommandThreshold = const Duration(seconds: 10),
    bool enableScheduleTicker = true,
  })  : _prefs = prefs ?? PreferencesService(),
        _storage = storage ?? SessionStorage(),
        _skillService = skillService ?? SkillService(prefs: prefs),
        _browserService = browserService ?? BrowserService.instance,
        _draftStore = draftStore ?? DraftStore(),
        _contextManager = contextManager ?? ContextManager(),
        _scheduleService = scheduleService ?? ScheduleService(),
        _codexRunnerFactory = codexRunnerFactory,
        _llmFactory = llmFactory ?? LlmService.new,
        _suggestionLlmFactory =
            suggestionLlmFactory ?? (llmFactory == null ? LlmService.new : null),
        _longCommandThreshold = longCommandThreshold,
        _enableScheduleTicker = enableScheduleTicker;

  _SessionRunState _runStateFor(String sessionId) =>
      _sessionRuns.putIfAbsent(sessionId, _SessionRunState.new);

  _SessionRunState? _existingRunState(String? sessionId) =>
      sessionId == null ? null : _sessionRuns[sessionId];

  // ── Public getters ──────────────────────────────────────────────

  PreferencesService get prefs => _prefs;
  SkillService get skillService => _skillService;
  BrowserService get browserService => _browserService;

  bool get isInitialized => _initialized;
  List<ChatSession> get sessions => List.unmodifiable(_sessions);
  String? get currentSessionId => _currentSessionId;

  ChatSession? get currentSession {
    final id = _currentSessionId;
    if (id == null) return _sessions.isEmpty ? null : _sessions.first;
    for (final s in _sessions) {
      if (s.id == id) return s;
    }
    return _sessions.isEmpty ? null : _sessions.first;
  }

  AgentStatus get agentStatus =>
      _existingRunState(_currentSessionId)?.status ?? AgentStatus.idle;
  bool get isRunning =>
      _existingRunState(_currentSessionId)?.isRunning ?? false;
  String? get errorMessage =>
      _existingRunState(_currentSessionId)?.errorMessage;
  String get streamingText =>
      _existingRunState(_currentSessionId)?.streamingText ?? '';
  String get streamingReasoning =>
      _existingRunState(_currentSessionId)?.streamingReasoning ?? '';
  /// Lightweight tick fired on each streaming text/reasoning flush so the
  /// live streaming bubble can repaint without rebuilding the entire ChatScreen.
  ValueListenable<int> get streamingRevision => _streamingRevision;
  String? get activeToolName =>
      _existingRunState(_currentSessionId)?.activeToolName;
  bool get activeToolBackgrounded =>
      _existingRunState(_currentSessionId)?.activeToolBackgrounded ?? false;
  PendingToolApproval? get pendingApproval =>
      _existingRunState(_currentSessionId)?.pendingApproval;

  AgentStatus statusForSession(String sessionId) =>
      _sessionRuns[sessionId]?.status ?? AgentStatus.idle;

  bool isSessionRunning(String sessionId) =>
      _sessionRuns[sessionId]?.isRunning ?? false;

  PendingToolApproval? pendingApprovalForSession(String sessionId) =>
      _sessionRuns[sessionId]?.pendingApproval;

  String? errorForSession(String sessionId) =>
      _sessionRuns[sessionId]?.errorMessage;

  String? activeToolForSession(String sessionId) =>
      _sessionRuns[sessionId]?.activeToolName;

  bool isToolBackgroundedForSession(String sessionId) =>
      _sessionRuns[sessionId]?.activeToolBackgrounded ?? false;

  bool sessionNeedsAttention(String sessionId) {
    final run = _sessionRuns[sessionId];
    if (run == null) return false;
    return run.pendingApproval != null || run.status == AgentStatus.error;
  }

  int get runningSessionCount =>
      _sessionRuns.values.where((r) => r.isRunning).length;

  int get sessionsNeedingAttentionCount =>
      _sessions.where((s) => sessionNeedsAttention(s.id)).length;

  int get otherSessionsNeedingAttentionCount => _sessions
      .where((s) => s.id != _currentSessionId && sessionNeedsAttention(s.id))
      .length;

  int get otherRunningSessionCount => _sessions
      .where((s) => s.id != _currentSessionId && isSessionRunning(s.id))
      .length;

  bool get voiceConversationMode => _prefs.voiceConversationMode;
  bool get isSpeaking => _isSpeaking;

  void setVoiceConversationMode(bool enabled) {
    _prefs.voiceConversationMode = enabled;
    if (!enabled && _isSpeaking) {
      unawaited(stopSpeaking());
    }
    _safeNotify();
  }

  String get toolApprovalPolicy => _prefs.toolApprovalPolicy;

  void setToolApprovalPolicy(String policy) {
    final normalized = PreferencesService.normalizeToolApprovalPolicy(policy);
    final changed = _prefs.toolApprovalPolicy != normalized;
    _prefs.toolApprovalPolicy = normalized;

    final autoApproveSessions = <String>[];
    for (final entry in _sessionRuns.entries) {
      final pending = entry.value.pendingApproval;
      if (pending != null &&
          _shouldAutoApproveRequest(pending.request, entry.value)) {
        autoApproveSessions.add(entry.key);
      }
    }
    for (final sid in autoApproveSessions) {
      respondToToolApproval(true, sessionId: sid);
    }
    if (changed || autoApproveSessions.isNotEmpty) {
      _safeNotify();
    }
  }

  List<String> get bashCommandAllowPrefixes => _prefs.bashCommandAllowPrefixes;

  void addAllowedBashPrefix(String commandOrPrefix) {
    final safe = ToolPolicy.extractAllowableBashPrefix(commandOrPrefix);
    if (safe == null) return;
    final current = _prefs.bashCommandAllowPrefixes;
    if (current.contains(safe)) return;
    _prefs.bashCommandAllowPrefixes = [...current, safe];
    _safeNotify();
  }

  void removeAllowedBashPrefix(String prefix) {
    final current = _prefs.bashCommandAllowPrefixes;
    final next = current.where((p) => p != prefix).toList();
    if (next.length == current.length) return;
    _prefs.bashCommandAllowPrefixes = next;
    _safeNotify();
  }

  /// Returns and clears any corrupt local data filenames isolated during init.
  List<String> consumeQuarantinedFiles() =>
      _storage.consumeQuarantinedFileNames();

  AgentRunRecoveryMarker? get currentInterruptedAgentRun =>
      currentSession?.inFlightAgentRun;

  int get composerDraftRevision => _composerDraftRevision;

  List<PreparedAttachment> get pendingAttachments =>
      pendingAttachmentsForSession(_currentSessionId);

  List<PreparedAttachment> pendingAttachmentsForSession(String? sessionId) {
    if (sessionId == null) return const [];
    return List.unmodifiable(_pendingAttachmentsBySession[sessionId] ?? const []);
  }

  bool isScheduledTaskRunning(String taskId) =>
      _runningScheduledTaskIds.contains(taskId);

  bool get isAccessibilityServiceEnabled => _accessibilityServiceEnabled;
  bool get hasOverlayPermission => _hasOverlayPermission;
  bool get isFloatingAssistRunning => _floatingAssistRunning;
  bool get isFloatingAssistEnabled =>
      _prefs.floatingAssistEnabled && _floatingAssistRunning;
  bool get isAppInBackground => _isAppInBackground;
  bool get notifyOnComplete => _prefs.notifyOnComplete;
  BackgroundSessionNotice? get inAppCompletionNotice => _inAppCompletionNotice;

  void setNotifyOnComplete(bool enabled) {
    if (_prefs.notifyOnComplete == enabled) return;
    _prefs.notifyOnComplete = enabled;
    if (!enabled) {
      dismissInAppCompletionNotice();
    } else {
      _safeNotify();
    }
  }

  void dismissInAppCompletionNotice() {
    _inAppNoticeTimer?.cancel();
    _inAppNoticeTimer = null;
    if (_inAppCompletionNotice != null) {
      _inAppCompletionNotice = null;
      _safeNotify();
    }
  }

  /// Updates whether the Flutter app is currently backgrounded/hidden.
  ///
  /// Used to surface Android notifications for pending tool approvals and
  /// completed background agent/media tasks without spamming the user while
  /// they are actively viewing the chat.
  void setAppInBackground(bool inBackground) {
    if (_isAppInBackground == inBackground) return;
    _isAppInBackground = inBackground;
    if (inBackground) {
      for (final run in _sessionRuns.values) {
        final pending = run.pendingApproval;
        if (pending != null && !pending.completer.isCompleted) {
          unawaited(_showPendingApprovalNotification(pending));
        }
      }
    } else if (_initialized) {
      unawaited(checkDueScheduledTasks());
    }
  }

  // ── Shared Storage & Quick Prompt Templates ─────────────────────

  bool get mountSharedStorage => _prefs.mountSharedStorage;

  Future<void> setMountSharedStorage(bool enabled) async {
    await _prefs.init();
    _prefs.mountSharedStorage = enabled;
    _safeNotify();
  }

  List<String> get quickPromptTemplates => _prefs.quickPromptTemplates;

  /// Context-aware next-turn input suggestions generated after the latest reply
  /// in the current session (e.g. "确认，继续执行", "处理下一个待办").
  List<String> get currentFollowUpSuggestions =>
      List.unmodifiable(_followUpSuggestions[_currentSessionId] ?? const []);

  void dismissFollowUpSuggestion([String? suggestion]) {
    final sid = _currentSessionId;
    if (sid == null) return;
    if (suggestion == null) {
      if (_followUpSuggestions.remove(sid) != null) {
        _safeNotify();
      }
      return;
    }
    final list = _followUpSuggestions[sid];
    if (list == null) return;
    list.remove(suggestion);
    if (list.isEmpty) {
      _followUpSuggestions.remove(sid);
    }
    _safeNotify();
  }

  @visibleForTesting
  void setFollowUpSuggestionsForTesting(
    String sessionId,
    List<String> suggestions,
  ) {
    if (suggestions.isEmpty) {
      _followUpSuggestions.remove(sessionId);
    } else {
      _followUpSuggestions[sessionId] = List<String>.from(suggestions);
    }
    _safeNotify();
  }

  Future<void> addQuickPromptTemplate(String template) async {
    final trimmed = template.trim();
    if (trimmed.isEmpty) return;
    await _prefs.init();
    final updated = List<String>.from(_prefs.quickPromptTemplates);
    updated.remove(trimmed);
    updated.insert(0, trimmed);
    _prefs.quickPromptTemplates = updated;
    _safeNotify();
  }

  Future<void> removeQuickPromptTemplate(String template) async {
    await _prefs.init();
    final updated = List<String>.from(_prefs.quickPromptTemplates)
      ..remove(template);
    _prefs.quickPromptTemplates = updated;
    _safeNotify();
  }

  // ── Scheduled Tasks ─────────────────────────────────────────────

  List<ScheduledTask> get scheduledTasks => _scheduleService.tasks;
  List<ScheduleRunRecord> get scheduleHistory => _scheduleService.history;

  Future<ScheduledTask> saveScheduledTask(ScheduledTask task) async {
    final saved = await _scheduleService.upsertTask(task);
    _syncScheduleTicker();
    _safeNotify();
    return saved;
  }

  Future<void> deleteScheduledTask(String taskId) async {
    await _scheduleService.deleteTask(taskId);
    _syncScheduleTicker();
    _safeNotify();
  }

  Future<void> toggleScheduledTask(String taskId, bool enabled) async {
    await _scheduleService.toggleTask(taskId, enabled);
    _syncScheduleTicker();
    _safeNotify();
  }

  void _syncScheduleTicker() {
    unawaited(_syncNativeScheduleWakeup());
    if (!_enableScheduleTicker || _disposed) {
      _scheduleTicker?.cancel();
      _scheduleTicker = null;
      return;
    }
    final hasEnabled = _scheduleService.tasks.any((t) => t.enabled);
    if (!hasEnabled) {
      _scheduleTicker?.cancel();
      _scheduleTicker = null;
      return;
    }
    _scheduleTicker ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(checkDueScheduledTasks()),
    );
  }

  Future<void> _syncNativeScheduleWakeup() async {
    if (_disposed) return;
    ScheduledTask? earliest;
    for (final task in _scheduleService.tasks) {
      if (!task.enabled || task.nextRunAt == null) continue;
      if (earliest == null || task.nextRunAt!.isBefore(earliest.nextRunAt!)) {
        earliest = task;
      }
    }
    try {
      await NativeBridge.syncScheduledTaskWakeup(
        nextRunAtMs: earliest?.nextRunAt?.millisecondsSinceEpoch,
        taskTitle: earliest?.title,
        taskId: earliest?.id,
      );
    } catch (_) {
      // Safe no-op on host unit tests or platforms without Android AlarmManager.
    }
  }

  Future<void> checkDueScheduledTasks({DateTime? now}) async {
    if (_disposed || !_initialized) return;
    final current = now ?? DateTime.now();
    final due = _scheduleService.dueTasks(current);
    if (due.isEmpty) return;

    final profile = _prefs.activeProfile;
    final needsApiKey = profile.apiFormat != ProviderProfile.codexCliFormat ||
        profile.baseUrl.trim().isNotEmpty;
    if (needsApiKey && profile.apiKey.trim().isEmpty) return;

    for (final task in due) {
      if (_disposed) break;
      if (_runningScheduledTaskIds.contains(task.id)) continue;
      if (runningSessionCount >= _prefs.maxConcurrentAgents) break;
      unawaited(_executeScheduledTask(
        task,
        now: current,
        advanceSchedule: true,
      ));
    }
  }

  Future<String?> runScheduledTaskNow(
    String taskId, {
    bool selectOnStart = false,
    void Function(String sessionId)? onSessionCreated,
  }) async {
    await _scheduleService.load();
    final task = _scheduleService.tasks
        .where((t) => t.id == taskId)
        .firstOrNull;
    if (task == null) return null;
    return _executeScheduledTask(
      task,
      advanceSchedule: false,
      selectOnStart: selectOnStart,
      onSessionCreated: onSessionCreated,
    );
  }

  Future<String?> _executeScheduledTask(
    ScheduledTask task, {
    DateTime? now,
    required bool advanceSchedule,
    bool selectOnStart = false,
    void Function(String sessionId)? onSessionCreated,
  }) async {
    if (_runningScheduledTaskIds.contains(task.id)) return null;
    if (runningSessionCount >= _prefs.maxConcurrentAgents) return null;
    _runningScheduledTaskIds.add(task.id);
    ScheduleRunRecord? record;
    String? sessionId;
    try {
      final session = await createNewSession(
        workspaceId: task.workspaceId ?? _prefs.activeWorkspace.id,
        reuseEmpty: false,
        select: selectOnStart,
      );
      sessionId = session.id;
      session.title = '定时 · ${task.title}';
      session.userRenamed = true;
      await _storage.saveSession(session);

      record = await _scheduleService.recordRunStart(
        task,
        sessionId: session.id,
        now: now,
        advanceSchedule: advanceSchedule,
      );
      _syncScheduleTicker();
      _safeNotify();
      onSessionCreated?.call(session.id);

      await sendMessage(task.prompt, sessionId: session.id);

      final run = _existingRunState(session.id);
      final failed = run?.status == AgentStatus.error;
      String? summary;
      if (failed) {
        summary = run?.errorMessage;
      } else {
        for (final msg in session.messages.reversed) {
          if (msg.role == 'assistant' && !msg.isSystemNotice) {
            final text = msg.textContent.trim();
            if (text.isNotEmpty) {
              summary = text;
              break;
            }
          }
        }
      }
      await _scheduleService.recordRunFinish(
        record.id,
        status: failed ? 'error' : 'ok',
        summary: summary,
      );
      _safeNotify();
      return session.id;
    } catch (e) {
      if (record != null) {
        await _scheduleService.recordRunFinish(
          record.id,
          status: 'error',
          summary: '$e',
        );
        _safeNotify();
      }
      return sessionId;
    } finally {
      _runningScheduledTaskIds.remove(task.id);
    }
  }

  // ── Providers & Models ──────────────────────────────────────────

  List<ProviderProfile> get profiles => _prefs.profiles;
  ProviderProfile get activeProfile => _prefs.activeProfile;
  bool get hasConfiguredApiKey => _prefs.activeProfile.hasUsableCredentials;
  int get activeThinkingBudget => _prefs.activeProfile.thinkingBudget;

  Future<void> setActiveThinkingBudget(int budget) async {
    final normalized = PreferencesService.validThinkingBudgets.contains(budget)
        ? budget
        : 0;
    if (_prefs.activeProfile.thinkingBudget == normalized) return;
    await _prefs.updateActiveProfile(
      _prefs.activeProfile.copyWith(thinkingBudget: normalized),
    );
    _safeNotify();
  }

  String get currentModelLabel {
    final session = currentSession;
    final override = session?.modelOverride?.trim();
    if (override != null && override.isNotEmpty) return override;
    return _prefs.activeProfile.model;
  }

  // ── Workspaces ──────────────────────────────────────────────────

  List<WorkspaceMetadata> get workspaces => _prefs.workspaces;
  WorkspaceMetadata get activeWorkspace => _prefs.activeWorkspace;

  WorkspaceMetadata workspaceForSession(ChatSession? session) =>
      _prefs.workspaceForSession(session?.workspaceId);

  Future<void> setActiveWorkspace(String id) async {
    await _prefs.init();
    await _prefs.setActiveWorkspace(id);
    _safeNotify();
  }

  Future<WorkspaceMetadata> createWorkspace({
    required String name,
    String rootPath = kDefaultWorkspaceRoot,
  }) async {
    await _prefs.init();
    final created = await _prefs.saveWorkspace(
      id: _uuid.v4(),
      name: name,
      rootPath: rootPath,
    );
    await _prefs.setActiveWorkspace(created.id);
    _safeNotify();
    return created;
  }

  Future<WorkspaceMetadata?> renameWorkspace(String id, String name) async {
    await _prefs.init();
    final existing = _prefs.workspaceById(id);
    if (existing == null) return null;
    final updated = await _prefs.saveWorkspace(
      id: id,
      name: name,
      rootPath: existing.rootPath,
    );
    _safeNotify();
    return updated;
  }

  Future<bool> deleteWorkspace(String id) async {
    await _prefs.init();
    final ok = await _prefs.deleteWorkspace(id);
    if (ok) _safeNotify();
    return ok;
  }

  // ── Skills ──────────────────────────────────────────────────────

  List<SkillInfo> get skills => _skillService.skills;

  Future<void> reloadSkills() async {
    final before = _skillService.skills
        .map((s) => '${s.id}|${s.enabled}|${s.name}|${s.guestPath}')
        .join('\n');
    await _skillService.loadSkills(forceReload: true);
    final after = _skillService.skills
        .map((s) => '${s.id}|${s.enabled}|${s.name}|${s.guestPath}')
        .join('\n');
    if (before != after) {
      _safeNotify();
    }
  }

  Future<void> setSkillEnabled(String id, bool enabled) async {
    await _skillService.setSkillEnabled(id, enabled);
    _safeNotify();
  }

  Future<SkillInfo> importSkill({
    required String id,
    required String markdownContent,
  }) async {
    final info = await _skillService.importSkill(
      id: id,
      markdownContent: markdownContent,
    );
    _safeNotify();
    return info;
  }

  Future<bool> deleteUserSkill(String id) async {
    final ok = await _skillService.deleteUserSkill(id);
    if (ok) _safeNotify();
    return ok;
  }

  // ── Initialization ──────────────────────────────────────────────

  Future<void> init() async {
    if (_initialized) return;
    await _prefs.init();
    await _storage.init();
    await _contextManager.init();

    _sessions = await _storage.getAllSessions();
    _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    // Mark any interrupted in-flight run clearly instead of silently retrying.
    for (final s in _sessions) {
      final marker = s.inFlightAgentRun;
      if (marker != null) {
        s.inFlightAgentRun = AgentRunRecoveryMarker(
          runAttemptId: marker.runAttemptId,
          startedAt: marker.startedAt,
          updatedAt: DateTime.now(),
          phase: marker.phase,
          toolAttempts: marker.toolAttempts,
        );
      }
    }

    if (_sessions.isEmpty) {
      final initial = ChatSession(
        id: _uuid.v4(),
        workspaceId: _prefs.activeWorkspace.id,
      );
      _sessions.add(initial);
      await _storage.saveSession(initial);
    }
    _currentSessionId = _sessions.first.id;

    try {
      _drafts = await _draftStore.load();
    } catch (_) {
      _drafts = {};
    }

    try {
      await _skillService.loadSkills();
    } catch (_) {}

    try {
      await _scheduleService.load();
    } catch (_) {}

    await refreshAccessibilityStatus();
    _bindNativeCallbacks();

    _initialized = true;
    _syncScheduleTicker();
    _safeNotify();
  }

  void _bindNativeCallbacks() {
    try {
      NativeBridge.setAgentStopRequestedHandler(({String? sessionId}) {
        if (_disposed) return;
        if (sessionId != null && sessionId.isNotEmpty) {
          if (isSessionRunning(sessionId) ||
              pendingApprovalForSession(sessionId) != null) {
            cancelAgent(sessionId: sessionId);
          }
        } else {
          for (final sid in _sessionRuns.keys.toList()) {
            if (isSessionRunning(sid) || pendingApprovalForSession(sid) != null) {
              cancelAgent(sessionId: sid);
            }
          }
        }
      });
      NativeBridge.setToolApprovalDecisionHandler(({
        required String sessionId,
        required String approvalId,
        required bool approved,
      }) async {
        if (_disposed) return false;
        return handleNativeToolApprovalDecision(
          sessionId: sessionId,
          approvalId: approvalId,
          approved: approved,
        );
      });
      NativeBridge.setNavigateToSessionHandler((sessionId) {
        if (_disposed) return;
        selectSession(sessionId);
      });
      NativeBridge.setScheduledTasksDueHandler(() {
        if (_disposed) return;
        unawaited(checkDueScheduledTasks());
      });
      NativeBridge.setShareIntentHandler(_handleIncomingShare);
      _initFloatingAssist();
      unawaited(AppUpdateService().pruneStaleCachedApks());
    } catch (_) {
      // Safe on host tests where platform channels are absent.
    }
  }

  void setNavigateToChatRootHandler(VoidCallback? handler) {
    _navigateToChatRootHandler = handler;
  }

  void markPendingEnableFloatingAfterOverlayGrant() {
    _pendingEnableFloatingAfterOverlayGrant = true;
  }

  String get floatingAssistModelLabel => _prefs.activeProfile.effectiveModel;

  void _initFloatingAssist() {
    _floatingCoordinator ??= FloatingAssistCoordinator(
      profileProvider: () => _prefs.activeProfile,
      baseUrlResolver: (profile) =>
          FloatingAssistCoordinator.resolveEffectiveBaseUrl(profile),
      modelResolver: (profile) => profile.effectiveModel,
      apiFormatResolver: (profile) =>
          profile.apiFormat == ProviderProfile.openaiFormat
              ? ApiFormat.openai
              : ApiFormat.anthropic,
      envVarsProvider: () => _prefs.envVars,
      workspaceRootProvider: () => activeWorkspace.rootPath,
      llmFactory: _llmFactory,
      codexFactory: _codexRunnerFactory ??
          () => CodexCliRunner(mountStorage: _prefs.mountSharedStorage),
      pushEvent: ({
        required String requestId,
        required String type,
        required String text,
        String? modelLabel,
      }) =>
          NativeBridge.pushFloatingAssistEvent(
        requestId: requestId,
        type: type,
        text: text,
        modelLabel: modelLabel,
      ),
    );
    NativeBridge.setFloatingAssistHandlers(
      onRequest: (request) async {
        if (_disposed) return;
        await _floatingCoordinator?.handleRequest(request);
      },
      onCancel: (requestId) async {
        await _floatingCoordinator?.cancelRequest(requestId);
      },
      onHandoff: (handoff) async {
        if (_disposed) return;
        await handleFloatingAssistHandoff(handoff);
      },
      onStoppedByUser: () {
        if (_disposed) return;
        _pendingEnableFloatingAfterOverlayGrant = false;
        _floatingStartRequestedAt = null;
        _prefs.floatingAssistEnabled = false;
        _floatingAssistRunning = false;
        _safeNotify();
      },
      onPendingPayload: (payload) async {
        if (_disposed) return;
        await _handleFloatingPendingPayload(payload);
      },
    );
    unawaited(refreshFloatingAssistStatus(restoreIfEnabled: true));
  }

  Future<void> _handleFloatingPendingPayload(
    Map<String, dynamic> payload,
  ) async {
    final kind = payload['kind']?.toString() ?? '';
    if (kind == 'handoff') {
      await handleFloatingAssistHandoff(
        FloatingAssistHandoff.fromNative(payload),
      );
      return;
    }
    if (kind == 'request') {
      final req = FloatingAssistRequest.fromNative(payload);
      final userText = FloatingAssistPromptBuilder.buildUserMessage(req).trim();
      if (userText.isEmpty) return;
      final session = await createNewSession(reuseEmpty: true, select: true);
      _navigateToChatRootHandler?.call();
      await sendMessage(userText, sessionId: session.id);
    }
  }

  /// Creates a clean ClawChat session seeded with a floating overlay Q&A
  /// conversation so the user can keep following up with full tools/history
  /// seamlessly.
  Future<ChatSession> handleFloatingAssistHandoff(
    FloatingAssistHandoff handoff,
  ) async {
    final session = await createNewSession(reuseEmpty: true, select: true);
    if (handoff.history.length > 2) {
      final screen =
          FloatingAssistPromptBuilder.clipScreenText(handoff.screenText);
      final preview = screen.length > 1200
          ? '${screen.substring(0, 1200)}\n…（已截断）'
          : screen;
      final pkgSuffix = handoff.packageName.isNotEmpty
          ? '（来源：${handoff.packageName}）'
          : '';
      var attachedPreview = false;
      for (final turn in handoff.history) {
        final text = turn.text.trim();
        if (text.isEmpty) continue;
        if (turn.role == 'assistant') {
          session.messages.add(
            ChatMessage.assistant([
              {'type': 'text', 'text': text},
            ]),
          );
        } else {
          final content = !attachedPreview && preview.isNotEmpty
              ? '$text\n\n> 屏幕摘录$pkgSuffix：\n$preview'
              : text;
          attachedPreview = true;
          session.messages.add(ChatMessage.user(content));
        }
      }
    } else {
      final userText =
          FloatingAssistPromptBuilder.buildHandoffUserMessage(handoff);
      session.messages.add(ChatMessage.user(userText));
      if (handoff.responseText.trim().isNotEmpty) {
        session.messages.add(
          ChatMessage.assistant([
            {'type': 'text', 'text': handoff.responseText.trim()},
          ]),
        );
      }
    }
    session.title = FloatingAssistPromptBuilder.buildHandoffTitle(handoff);
    session.updatedAt = DateTime.now();
    await _storage.saveSession(session);
    _safeNotify();
    _navigateToChatRootHandler?.call();
    return session;
  }

  Future<void> refreshFloatingAssistStatus({
    bool restoreIfEnabled = false,
    bool fromResume = false,
  }) async {
    final hasPerm = await NativeBridge.hasOverlayPermission();
    var running = await NativeBridge.isFloatingAssistRunning();

    if (fromResume && _pendingEnableFloatingAfterOverlayGrant) {
      _pendingEnableFloatingAfterOverlayGrant = false;
      if (hasPerm && !running) {
        await setFloatingAssistEnabled(true);
        return;
      }
    }

    if (restoreIfEnabled && _prefs.floatingAssistEnabled) {
      if (hasPerm && !running) {
        running = await NativeBridge.startFloatingAssist(
          themeMode: _prefs.themeMode,
          themeAccent: _prefs.themeAccent,
          modelLabel: floatingAssistModelLabel,
        );
        if (running) {
          _floatingStartRequestedAt = DateTime.now();
        }
      } else if (!hasPerm) {
        _prefs.floatingAssistEnabled = false;
        _floatingStartRequestedAt = null;
        running = false;
      }
    } else if (!hasPerm) {
      if (_prefs.floatingAssistEnabled) {
        _prefs.floatingAssistEnabled = false;
      }
      _floatingStartRequestedAt = null;
      running = false;
    } else if (!running &&
        _prefs.floatingAssistEnabled &&
        _floatingStartRequestedAt != null &&
        DateTime.now().difference(_floatingStartRequestedAt!) <
            const Duration(milliseconds: 1500)) {
      // Android startForegroundService dispatches Service.onCreate asynchronously;
      // avoid flipping the toggle back off during the startup grace window.
      running = true;
    }

    final changed =
        hasPerm != _hasOverlayPermission || running != _floatingAssistRunning;
    _hasOverlayPermission = hasPerm;
    _floatingAssistRunning = running;
    if (running) {
      unawaited(syncFloatingAssistAppearance());
    }
    if (changed) _safeNotify();
  }

  Future<bool> setFloatingAssistEnabled(bool enabled) async {
    if (!enabled) {
      _pendingEnableFloatingAfterOverlayGrant = false;
      _floatingStartRequestedAt = null;
      _prefs.floatingAssistEnabled = false;
      await _floatingCoordinator?.cancelActive();
      await NativeBridge.stopFloatingAssist();
      _floatingAssistRunning = false;
      _safeNotify();
      return true;
    }
    final hasPerm = await NativeBridge.hasOverlayPermission();
    _hasOverlayPermission = hasPerm;
    if (!hasPerm) {
      _safeNotify();
      return false;
    }
    final started = await NativeBridge.startFloatingAssist(
      themeMode: _prefs.themeMode,
      themeAccent: _prefs.themeAccent,
      modelLabel: floatingAssistModelLabel,
    );
    _floatingStartRequestedAt = started ? DateTime.now() : null;
    _floatingAssistRunning = started;
    _prefs.floatingAssistEnabled = started;
    _safeNotify();
    return started;
  }

  Future<void> syncFloatingAssistAppearance() async {
    if (!_floatingAssistRunning) return;
    await NativeBridge.updateFloatingAssistAppearance(
      themeMode: _prefs.themeMode,
      themeAccent: _prefs.themeAccent,
      modelLabel: floatingAssistModelLabel,
    );
  }

  Future<void> _handleIncomingShare(SharedContent content) async {
    final sid = currentSession?.id;
    final text = content.text.trim();
    if (text.isNotEmpty && sid != null) {
      await appendToCurrentDraft(text, sessionId: sid);
    }
    if (sid != null) {
      final added = <PreparedAttachment>[];
      for (final image in content.images) {
        try {
          final prepared = await FileAttachmentService.prepareForMessage(
            PlatformFile(name: image.name, size: image.size, path: image.path),
          );
          added.add(prepared);
        } catch (_) {}
      }
      if (added.isNotEmpty) {
        addAttachments(added, sessionId: sid);
      }
    }
    _safeNotify();
  }

  Future<void> refreshAccessibilityStatus() async {
    final enabled = await NativeBridge.isAccessibilityServiceEnabled();
    if (enabled == _accessibilityServiceEnabled) return;
    _accessibilityServiceEnabled = enabled;
    _safeNotify();
  }

  void setAllowAccessibilityUi(bool enabled) {
    _prefs.allowAccessibilityUi = enabled;
    _safeNotify();
  }

  // ── Profile Switching ───────────────────────────────────────────

  void notifyProfilesChanged() {
    unawaited(syncFloatingAssistAppearance());
    _safeNotify();
  }

  Future<void> switchProfile(String profileId) async {
    await _prefs.init();
    final previousId = _prefs.activeProfileId;
    await _prefs.setActiveProfileId(profileId);
    final session = currentSession;
    if (session != null && previousId != profileId) {
      session.modelOverride = null;
      session.baseUrlOverride = null;
      session.apiFormatOverride = null;
      session.codexThreadId = null;
      await _storage.saveSession(session);
    }
    unawaited(syncFloatingAssistAppearance());
    _safeNotify();
  }

  /// Switches both the active provider profile and its active model in one
  /// step, allowing a single proxy/provider to host multiple models seamlessly.
  Future<void> selectProfileAndModel(String profileId, String modelId) async {
    await _prefs.init();
    final trimmedModel = modelId.trim();
    if (trimmedModel.isEmpty) {
      await switchProfile(profileId);
      return;
    }

    final previousProfileId = _prefs.activeProfileId;
    final previousModel = _prefs.activeProfile.effectiveModel;

    final profiles = List<ProviderProfile>.from(_prefs.profiles);
    final idx = profiles.indexWhere((p) => p.id == profileId);
    if (idx >= 0) {
      final target = profiles[idx];
      final updatedSaved = ProviderProfile.normalizeSavedModels(
        target.selectableModels,
        ensureModel: trimmedModel,
      );
      profiles[idx] = target.copyWith(
        model: trimmedModel,
        savedModels: updatedSaved,
      );
      await _prefs.setProfiles(profiles);
    }
    await _prefs.setActiveProfileId(profileId);

    final session = currentSession;
    if (session != null &&
        (previousProfileId != profileId || previousModel != trimmedModel)) {
      session.modelOverride = null;
      session.baseUrlOverride = null;
      session.apiFormatOverride = null;
      session.codexThreadId = null;
      await _storage.saveSession(session);
    }
    unawaited(syncFloatingAssistAppearance());
    _safeNotify();
  }

  Future<void> updateSessionModel({
    String? model,
    String? baseUrl,
    String? apiFormat,
  }) async {
    final session = currentSession;
    if (session == null) return;
    session.modelOverride = model;
    session.baseUrlOverride = baseUrl;
    session.apiFormatOverride = apiFormat;
    session.updatedAt = DateTime.now();
    await _storage.saveSession(session);
    _safeNotify();
  }

  // ── Sessions ────────────────────────────────────────────────────

  bool _isReusableEmptySession(
    ChatSession session,
    String targetWorkspaceId, {
    required bool allowDraft,
  }) {
    if (session.messages.isNotEmpty) return false;
    if (session.workspaceId != targetWorkspaceId) return false;
    if (session.title != '新对话') return false;
    if (isSessionRunning(session.id) ||
        pendingApprovalForSession(session.id) != null) {
      return false;
    }
    if (session.codexThreadId != null || session.inFlightAgentRun != null) {
      return false;
    }
    if (session.modelOverride != null ||
        session.baseUrlOverride != null ||
        session.apiFormatOverride != null ||
        session.systemPrompt != null) {
      return false;
    }
    if (!allowDraft &&
        ((_drafts[session.id] ?? '').trim().isNotEmpty ||
            (_pendingAttachmentsBySession[session.id]?.isNotEmpty ?? false))) {
      return false;
    }
    return true;
  }

  Future<ChatSession> createNewSession({
    String? workspaceId,
    bool reuseEmpty = true,
    bool select = true,
  }) async {
    final targetWorkspaceId = workspaceId ?? _prefs.activeWorkspace.id;

    if (reuseEmpty) {
      final current = currentSession;
      if (current != null &&
          _isReusableEmptySession(
            current,
            targetWorkspaceId,
            allowDraft: true,
          )) {
        final run = _existingRunState(current.id);
        if (run != null && !run.isRunning) {
          run.errorMessage = null;
          if (run.status == AgentStatus.error) run.status = AgentStatus.idle;
        }
        _safeNotify();
        return current;
      }

      final existingIdx = _sessions.indexWhere(
        (s) => _isReusableEmptySession(
          s,
          targetWorkspaceId,
          allowDraft: false,
        ),
      );
      if (existingIdx >= 0) {
        final existing = _sessions.removeAt(existingIdx);
        existing.updatedAt = DateTime.now();
        _sessions.insert(0, existing);
        _currentSessionId = existing.id;
        final run = _existingRunState(existing.id);
        if (run != null && !run.isRunning) {
          run.errorMessage = null;
          if (run.status == AgentStatus.error) run.status = AgentStatus.idle;
        }
        await _storage.saveSession(existing);
        _safeNotify();
        return existing;
      }
    }

    final session = ChatSession(
      id: _uuid.v4(),
      workspaceId: targetWorkspaceId,
    );
    _sessions.insert(0, session);
    if (select || _currentSessionId == null) {
      _currentSessionId = session.id;
    }
    await _storage.saveSession(session);
    _safeNotify();
    return session;
  }

  void selectSession(String sessionId) {
    if (_sessions.any((s) => s.id == sessionId)) {
      _currentSessionId = sessionId;
      if (_inAppCompletionNotice?.sessionId == sessionId) {
        _inAppNoticeTimer?.cancel();
        _inAppNoticeTimer = null;
        _inAppCompletionNotice = null;
      }
      _safeNotify();
    }
  }

  Future<void> renameSession(String sessionId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    final idx = _sessions.indexWhere((s) => s.id == sessionId);
    if (idx < 0) return;
    _sessions[idx].title = trimmed;
    _sessions[idx].userRenamed = true;
    _sessions[idx].updatedAt = DateTime.now();
    await _storage.saveSession(_sessions[idx]);
    _safeNotify();
  }

  /// Creates an independent branched session cloned up to [messageIndex]
  /// (inclusive) without modifying the source session or its Codex thread.
  Future<ChatSession?> forkSessionFromMessage(
    String sessionId,
    int messageIndex,
  ) async {
    final source = _sessions.where((s) => s.id == sessionId).firstOrNull;
    if (source == null) return null;
    if (messageIndex < 0 || messageIndex >= source.messages.length) {
      return null;
    }
    final clonedMessages = source.messages
        .sublist(0, messageIndex + 1)
        .map((m) => ChatMessage.fromJson(m.toJson()))
        .toList();
    final baseTitle = source.title
        .replaceFirst(RegExp(r'\s*\(分支(?:\s*\d+)?\)$'), '')
        .trim();
    final forked = ChatSession(
      id: _uuid.v4(),
      title: '${baseTitle.isEmpty ? '新对话' : baseTitle} (分支)',
      messages: clonedMessages,
      systemPrompt: source.systemPrompt,
      modelOverride: source.modelOverride,
      baseUrlOverride: source.baseUrlOverride,
      apiFormatOverride: source.apiFormatOverride,
      contextSummary: source.contextSummary,
      workspaceId: source.workspaceId,
      codexThreadId: null,
      parentSessionId: source.id,
      parentSessionTitle: source.title,
      forkedFromMessageIndex: messageIndex,
      userRenamed: true,
    );
    _sessions.insert(0, forked);
    _currentSessionId = forked.id;
    await _storage.saveSession(forked);
    _safeNotify();
    return forked;
  }

  Future<void> deleteSession(String sessionId) async {
    if (isSessionRunning(sessionId) ||
        pendingApprovalForSession(sessionId) != null) {
      cancelAgent(sessionId: sessionId);
    }
    _sessionRuns.remove(sessionId)?.dispose();
    _queuedMessages.remove(sessionId);
    _queuedAttachments.remove(sessionId);
    _pendingAttachmentsBySession.remove(sessionId);
    _followUpSuggestions.remove(sessionId);
    _sessions.removeWhere((s) => s.id == sessionId);
    await _storage.deleteSession(sessionId);
    await _draftStore.remove(sessionId);
    _drafts.remove(sessionId);

    if (_sessions.isEmpty) {
      await createNewSession();
    } else if (_currentSessionId == sessionId) {
      _currentSessionId = _sessions.first.id;
      _safeNotify();
    } else {
      _safeNotify();
    }
  }

  Future<void> clearCurrentSession() async {
    final session = currentSession;
    if (session == null) return;
    if (isSessionRunning(session.id) ||
        pendingApprovalForSession(session.id) != null) {
      cancelAgent(sessionId: session.id);
    }
    final run = _existingRunState(session.id);
    if (run != null) {
      run.errorMessage = null;
      run.status = AgentStatus.idle;
      run.sessionApprovedTools.clear();
    }
    session.messages.clear();
    _queuedMessages.remove(session.id);
    _queuedAttachments.remove(session.id);
    _pendingAttachmentsBySession.remove(session.id);
    _followUpSuggestions.remove(session.id);
    session.contextSummary = null;
    session.codexThreadId = null;
    session.inFlightAgentRun = null;
    session.title = '新对话';
    session.userRenamed = false;
    session.updatedAt = DateTime.now();
    await _storage.saveSession(session);
    _safeNotify();
  }

  // ── Context Breakdown & Native Offline TTS ──────────────────────

  /// Computes an estimated context composition breakdown plus actual last-turn
  /// token & Prompt Cache usage for [session] (or [currentSession]).
  ContextBreakdown estimateContextBreakdown([ChatSession? session]) {
    final target = session ?? currentSession;
    final systemPrompt = (target?.systemPrompt?.trim().isNotEmpty == true)
        ? target!.systemPrompt!
        : (_prefs.systemPrompt?.trim().isNotEmpty == true
            ? _prefs.systemPrompt!
            : AppConstants.defaultSystemPrompt);
    final systemPromptTokens = _tokenEstimator.estimateText(systemPrompt);

    final skillsCatalog = _skillService.buildSkillCatalogPrompt();
    final skillsCatalogTokens = skillsCatalog.isEmpty
        ? 0
        : _tokenEstimator.estimateText(skillsCatalog);

    final tools = ToolRegistry.withDefaults(
      prefs: _prefs,
      skillService: _skillService,
      browserService: _browserService,
    );
    final toolDefsJson = jsonEncode(
      tools
          .getToolDefinitions()
          .map((t) => {
                'name': t.name,
                'description': t.description,
                'input_schema': t.inputSchema,
              })
          .toList(),
    );
    final toolDefinitionsTokens = _tokenEstimator.estimateText(toolDefsJson);

    var conversationTokens = 0;
    var toolResultsTokens = 0;
    int? lastInputTokens;
    int? lastOutputTokens;
    int? lastCacheReadTokens;
    int? lastCacheCreationTokens;

    if (target != null) {
      final summaryText = target.contextSummary?.text ?? '';
      if (summaryText.trim().isNotEmpty) {
        conversationTokens += _tokenEstimator.estimateText(summaryText);
      }
      for (final msg in target.messages) {
        if (msg.isSystemNotice || msg.hasAssistantError) continue;
        if (msg.role == 'assistant' &&
            (msg.inputTokens != null ||
                msg.outputTokens != null ||
                msg.cacheReadInputTokens != null)) {
          lastInputTokens = msg.inputTokens;
          lastOutputTokens = msg.outputTokens;
          lastCacheReadTokens = msg.cacheReadInputTokens;
          lastCacheCreationTokens = msg.cacheCreationInputTokens;
        }
        for (final block in msg.content) {
          if (block is TextContent) {
            conversationTokens += _tokenEstimator.estimateText(block.text);
            if (block.reasoningContent != null &&
                block.reasoningContent!.isNotEmpty) {
              conversationTokens +=
                  _tokenEstimator.estimateText(block.reasoningContent!);
            }
          } else if (block is ToolUseContent) {
            conversationTokens += _tokenEstimator.estimateText(
              '${block.name} ${jsonEncode(block.input)}',
            );
          } else if (block is ToolResultContent) {
            toolResultsTokens += _tokenEstimator.estimateText(block.output);
          } else if (block is ImageContent) {
            conversationTokens += 256;
          }
        }
      }
    }

    return ContextBreakdown(
      systemPromptTokens: systemPromptTokens,
      skillsCatalogTokens: skillsCatalogTokens,
      toolDefinitionsTokens: toolDefinitionsTokens,
      conversationTokens: conversationTokens,
      toolResultsTokens: toolResultsTokens,
      budgetTokens: _prefs.contextTokenBudget,
      lastInputTokens: lastInputTokens,
      lastOutputTokens: lastOutputTokens,
      lastCacheReadTokens: lastCacheReadTokens,
      lastCacheCreationTokens: lastCacheCreationTokens,
    );
  }

  /// Strips Markdown formatting and fenced code blocks so offline Android TTS
  /// reads natural prose cleanly without spelling out syntax tokens.
  @visibleForTesting
  static String stripMarkdownForSpeech(String raw) {
    var text = raw.replaceAll(RegExp(r'```[\s\S]*?```'), '（代码略）');
    text = text.replaceAllMapped(
      RegExp(r'\[([^\]]+)\]\([^)]+\)'),
      (m) => m.group(1) ?? '',
    );
    text = text.replaceAll(RegExp(r'https?://\S+'), '');
    text = text.replaceAll(RegExp(r'`([^`]+)`'), r'$1');
    text = text.replaceAll(RegExp(r'^[#>\-\*\+\s]+', multiLine: true), '');
    text = text.replaceAll(RegExp(r'[\*_~]+'), '');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.length > 1800) {
      return '${text.substring(0, 1800)}。后续内容略。';
    }
    return text;
  }

  /// Speaks assistant reply prose aloud via Android's built-in offline TTS.
  Future<bool> speakAssistantText(String markdown) async {
    final cleaned = stripMarkdownForSpeech(markdown);
    if (cleaned.isEmpty || _disposed) return false;
    _speakingTimer?.cancel();
    _speakingTimer = null;
    _isSpeaking = true;
    _safeNotify();

    var started = false;
    try {
      started = await NativeBridge.speakText(cleaned);
    } catch (_) {
      started = false;
    }
    if (_disposed) return false;
    if (!started) {
      _isSpeaking = false;
      _safeNotify();
      return false;
    }
    final estimatedMs = (cleaned.length * 165 + 2200).clamp(3000, 90000);
    _speakingTimer = Timer(Duration(milliseconds: estimatedMs), () {
      if (_disposed) return;
      _isSpeaking = false;
      _speakingTimer = null;
      _safeNotify();
    });
    return true;
  }

  /// Stops active offline TTS playback immediately.
  Future<void> stopSpeaking() async {
    _speakingTimer?.cancel();
    _speakingTimer = null;
    final wasSpeaking = _isSpeaking;
    _isSpeaking = false;
    if (wasSpeaking) _safeNotify();
    try {
      await NativeBridge.stopSpeaking();
    } catch (_) {}
  }

  // ── Drafts & Attachments ────────────────────────────────────────

  String draftForSession(String? sessionId) =>
      sessionId == null ? '' : (_drafts[sessionId] ?? '');

  Future<void> saveDraft(String sessionId, String text) async {
    if (text.trim().isEmpty) {
      _drafts.remove(sessionId);
      await _draftStore.remove(sessionId);
    } else {
      _drafts[sessionId] = text;
      await _draftStore.save(sessionId, text);
    }
  }

  /// Appends external text (such as a workspace file reference or Android share
  /// intent payload) to the session's draft and bumps [composerDraftRevision]
  /// so an active [ChatScreen] immediately reflects the change in its input.
  Future<void> appendToCurrentDraft(
    String text, {
    String? sessionId,
  }) async {
    final trimmed = text.trim();
    final sid = sessionId ?? currentSession?.id;
    if (trimmed.isEmpty || sid == null) return;
    final existing = draftForSession(sid);
    final combined = existing.trim().isEmpty ? trimmed : '$existing\n$trimmed';
    await saveDraft(sid, combined);
    _composerDraftRevision++;
    _safeNotify();
  }

  Future<void> clearAllDrafts() async {
    _drafts.clear();
    await _draftStore.clear();
    _composerDraftRevision++;
    _safeNotify();
  }

  void addAttachments(
    List<PreparedAttachment> attachments, {
    String? sessionId,
  }) {
    if (attachments.isEmpty) return;
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    final existing = _pendingAttachmentsBySession[sid] ?? const [];
    _pendingAttachmentsBySession[sid] = [...existing, ...attachments];
    _safeNotify();
  }

  void removeAttachmentAt(int index, {String? sessionId}) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    final existing = _pendingAttachmentsBySession[sid];
    if (existing == null || index < 0 || index >= existing.length) return;
    final next = List<PreparedAttachment>.from(existing)..removeAt(index);
    if (next.isEmpty) {
      _pendingAttachmentsBySession.remove(sid);
    } else {
      _pendingAttachmentsBySession[sid] = next;
    }
    _safeNotify();
  }

  void clearAttachments({String? sessionId}) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    if (_pendingAttachmentsBySession.remove(sid) != null) {
      _safeNotify();
    }
  }

  // ── Tool Approval ───────────────────────────────────────────────

  static const Set<String> _neverSessionApproveTools = {'phone_send'};
  static const Set<String> _sandboxAutoProtectedTools = {
    'phone_send',
    'android_ui',
  };

  bool _shouldAutoApproveRequest(
    ToolApprovalRequest request,
    _SessionRunState run,
  ) {
    final policyMode = _prefs.toolApprovalPolicy;
    if (policyMode == PreferencesService.toolApprovalSandboxAuto &&
        !_sandboxAutoProtectedTools.contains(request.toolName)) {
      return true;
    }
    if (policyMode == PreferencesService.toolApprovalAuto &&
        request.risk != ToolRisk.dangerous) {
      return true;
    }
    if (run.sessionApprovedTools.contains(request.toolName) &&
        !_neverSessionApproveTools.contains(request.toolName)) {
      return true;
    }
    if (request.toolName == 'bash') {
      final cmd = request.arguments['command']?.toString() ?? '';
      if (cmd.isNotEmpty &&
          ToolPolicy.isCommandAllowedByPrefix(
            cmd,
            _prefs.bashCommandAllowPrefixes,
          )) {
        return true;
      }
    }
    return false;
  }

  void respondToToolApproval(
    bool approved, {
    bool allowForSession = false,
    bool allowBashPrefix = false,
    String? sessionId,
    bool fromNative = false,
  }) {
    final targetId = sessionId ?? _currentSessionId;
    final run = _existingRunState(targetId);
    final pending = run?.pendingApproval;
    if (run == null || pending == null) return;
    run.pendingApproval = null;
    if (approved &&
        allowForSession &&
        !_neverSessionApproveTools.contains(pending.toolName)) {
      run.sessionApprovedTools.add(pending.toolName);
    }
    if (approved && allowBashPrefix && pending.toolName == 'bash') {
      final cmd = pending.arguments['command']?.toString() ?? '';
      addAllowedBashPrefix(cmd);
    }
    if (!fromNative &&
        pending.notificationShown &&
        pending.sessionId.isNotEmpty &&
        pending.approvalId.isNotEmpty) {
      unawaited(
        NativeBridge.clearToolApprovalNotification(
          sessionId: pending.sessionId,
          approvalId: pending.approvalId,
        ).catchError((_) => false),
      );
    }
    if (!pending.completer.isCompleted) {
      pending.completer.complete(approved);
    }
    _safeNotify();
  }

  /// Resolves a pending tool approval triggered from an Android notification
  /// action button. Verifies both [sessionId] and [approvalId] before
  /// acknowledging back to native so stale notification actions cannot approve
  /// an unrelated request.
  bool handleNativeToolApprovalDecision({
    required String sessionId,
    required String approvalId,
    required bool approved,
  }) {
    final pending = _existingRunState(sessionId)?.pendingApproval;
    if (pending == null) return false;
    if (pending.sessionId != sessionId || pending.approvalId != approvalId) {
      return false;
    }
    final rememberForSession = approved &&
        _prefs.toolApprovalPolicy != PreferencesService.toolApprovalAlways &&
        !_neverSessionApproveTools.contains(pending.toolName);
    respondToToolApproval(
      approved,
      allowForSession: rememberForSession,
      sessionId: sessionId,
      fromNative: true,
    );
    return true;
  }

  Future<bool> _requestToolApproval(
    ToolApprovalRequest request, {
    String? sessionId,
    String? sessionTitle,
  }) async {
    final resolvedSessionId = sessionId ?? _currentSessionId ?? 'default';
    final run = _runStateFor(resolvedSessionId);
    if (_shouldAutoApproveRequest(request, run)) {
      return true;
    }

    final resolvedSessionTitle = sessionTitle ??
        _sessions
            .where((s) => s.id == resolvedSessionId)
            .firstOrNull
            ?.title ??
        'ClawChat';
    final approvalId =
        request.operationId.isNotEmpty ? request.operationId : _uuid.v4();

    final completer = Completer<bool>();
    final pending = PendingToolApproval(
      request: request,
      completer: completer,
      sessionId: resolvedSessionId,
      sessionTitle: resolvedSessionTitle,
      approvalId: approvalId,
    );
    run.pendingApproval = pending;
    _safeNotify();
    if (_isAppInBackground) {
      unawaited(_showPendingApprovalNotification(pending));
    }
    return completer.future;
  }

  @visibleForTesting
  Future<bool> requestToolApprovalForTesting(
    ToolApprovalRequest request, {
    String? sessionId,
    String? sessionTitle,
  }) =>
      _requestToolApproval(
        request,
        sessionId: sessionId,
        sessionTitle: sessionTitle,
      );

  Future<void> _showPendingApprovalNotification(
    PendingToolApproval pending,
  ) async {
    if (_disposed ||
        pending.completer.isCompleted ||
        pending.notificationShown) {
      return;
    }
    if (pending.sessionId.isEmpty || pending.approvalId.isEmpty) return;
    pending.notificationShown = true;
    final detail = formatApprovalNotificationDetail(
      pending.request,
      _secretValuesForRedaction(),
    );
    try {
      final shown = await NativeBridge.showToolApprovalNotification(
        sessionId: pending.sessionId,
        sessionTitle: pending.sessionTitle,
        approvalId: pending.approvalId,
        toolName: pending.toolName,
        risk: pending.risk.name,
        detail: detail,
      );
      if (!shown) {
        pending.notificationShown = false;
      }
    } catch (_) {
      pending.notificationShown = false;
    }
  }

  Map<String, String> _secretValuesForRedaction() {
    final secrets = <String, String>{..._prefs.envVars};
    final activeKey = _prefs.activeProfile.apiKey.trim();
    if (activeKey.isNotEmpty) {
      secrets['_active_api_key'] = activeKey;
    }
    return secrets;
  }

  static String _redactNotificationText(
    String raw,
    Map<String, String> secretValues, {
    int maxLength = 140,
  }) {
    final masked = PrivacyFilter.maskEnvVarValues(raw, secretValues);
    final compact = masked.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.length <= maxLength) return compact;
    return '${compact.substring(0, maxLength - 1)}…';
  }

  /// Formats a redacted, single-line summary for Android tool approval
  /// notifications. Preserves exact web URLs/queries via
  /// [UntrustedDataPolicy.approvalDetailFor] while masking configured secrets.
  @visibleForTesting
  static String? formatApprovalNotificationDetail(
    ToolApprovalRequest request,
    Map<String, String> secretValues,
  ) {
    final webDetail = UntrustedDataPolicy.approvalDetailFor(request);
    if (webDetail != null && webDetail.isNotEmpty) {
      return _redactNotificationText(webDetail, secretValues, maxLength: 180);
    }
    final args = request.arguments;
    for (final key in const ['command', 'path', 'file_path', 'url']) {
      final value = args[key];
      if (value is String && value.trim().isNotEmpty) {
        return _redactNotificationText(value, secretValues, maxLength: 140);
      }
    }
    final action = args['action'];
    if (action is String && action.trim().isNotEmpty) {
      final target = args['package'] ?? args['app'] ?? args['label'];
      final summary = target is String && target.trim().isNotEmpty
          ? '$action ($target)'
          : action;
      return _redactNotificationText(summary, secretValues, maxLength: 140);
    }
    return null;
  }

  String _formatToolProgressPreview(
    String toolName,
    Map<String, dynamic> input,
  ) {
    final secrets = _secretValuesForRedaction();
    for (final key in const ['command', 'path', 'file_path', 'url', 'query']) {
      final value = input[key];
      if (value is String && value.trim().isNotEmpty) {
        return _redactNotificationText(
          '$toolName: $value',
          secrets,
          maxLength: 100,
        );
      }
    }
    return '正在执行工具：$toolName';
  }

  void _pushAgentNotificationProgress(
    ChatSession session, {
    required _SessionRunState run,
    required int runToken,
    required String status,
    String previewText = '',
    String? toolName,
    bool throttle = false,
  }) {
    if (_disposed || run.runToken != runToken) {
      return;
    }
    final now = DateTime.now();
    final statusKey = '$status:${toolName ?? ''}';
    if (throttle &&
        run.lastNotificationStatusKey == statusKey &&
        run.lastNotificationProgressAt != null &&
        now.difference(run.lastNotificationProgressAt!) <
            const Duration(milliseconds: 1200)) {
      return;
    }
    run.lastNotificationStatusKey = statusKey;
    run.lastNotificationProgressAt = now;
    final safePreview = previewText.trim().isEmpty
        ? ''
        : _redactNotificationText(
            previewText,
            _secretValuesForRedaction(),
            maxLength: 120,
          );
    unawaited(
      NativeBridge.updateAgentNotification(
        sessionId: session.id,
        sessionTitle: session.title,
        status: status,
        previewText: safePreview,
        toolName: toolName,
      ).catchError((_) => false),
    );
  }

  String _latestAssistantCompletionPreview(ChatSession session) {
    final secrets = _secretValuesForRedaction();
    for (var i = session.messages.length - 1; i >= 0; i--) {
      final msg = session.messages[i];
      if (msg.role != 'assistant') continue;
      final text = msg.textContent.trim();
      if (text.isNotEmpty) {
        return _redactNotificationText(text, secrets, maxLength: 140);
      }
    }
    return '回复已生成，点击查看';
  }

  Future<void> _notifyBackgroundTaskFinished(
    ChatSession session, {
    required String preview,
    bool isError = false,
  }) async {
    if (_disposed || !_prefs.notifyOnComplete) return;
    final safePreview = _redactNotificationText(
      preview,
      _secretValuesForRedaction(),
      maxLength: 140,
    );
    final resolvedPreview = safePreview.isEmpty
        ? (isError ? '任务执行出错，点击查看详情' : '回复已生成，点击查看')
        : safePreview;

    if (_isAppInBackground) {
      try {
        await NativeBridge.showAgentCompleteNotification(
          sessionId: session.id,
          sessionTitle: session.title,
          preview: resolvedPreview,
        );
      } catch (_) {}
      return;
    }

    // App is in foreground, but user switched to another session while this one ran.
    if (session.id != _currentSessionId) {
      _inAppNoticeTimer?.cancel();
      _inAppCompletionNotice = BackgroundSessionNotice(
        sessionId: session.id,
        sessionTitle: session.title.trim().isEmpty ? '新对话' : session.title,
        preview: resolvedPreview,
        isError: isError,
        completedAt: DateTime.now(),
      );
      _inAppNoticeTimer = Timer(const Duration(seconds: 12), () {
        if (!_disposed &&
            _inAppCompletionNotice?.sessionId == session.id) {
          _inAppCompletionNotice = null;
          _inAppNoticeTimer = null;
          _safeNotify();
        }
      });
      _safeNotify();
    }
  }

  // ── Send & Agent Execution ──────────────────────────────────────

  /// Currently queued follow-up text waiting for the active run in this session.
  String? get currentQueuedMessage {
    final sid = _currentSessionId;
    if (sid == null) return null;
    final text = _queuedMessages[sid];
    final files = _queuedAttachments[sid];
    if (text != null && text.trim().isNotEmpty) {
      if (files != null && files.isNotEmpty) {
        return '$text（+${files.length} 个附件）';
      }
      return text;
    }
    if (files != null && files.isNotEmpty) {
      return '${files.length} 个附件';
    }
    return null;
  }

  /// Queues a follow-up message to be sent automatically once the active run
  /// finishes (or immediately if the user taps "立即插话"). Multiple queued
  /// messages append cleanly instead of overwriting earlier instructions.
  void queueMessage(
    String text, {
    List<PreparedAttachment>? attachments,
    String? sessionId,
  }) {
    final trimmed = text.trim();
    final files = attachments ?? const <PreparedAttachment>[];
    final sid = sessionId ?? _currentSessionId;
    if ((trimmed.isEmpty && files.isEmpty) || sid == null) return;
    if (trimmed.isNotEmpty) {
      final existing = _queuedMessages[sid]?.trim() ?? '';
      _queuedMessages[sid] =
          existing.isEmpty ? trimmed : '$existing\n$trimmed';
    }
    if (files.isNotEmpty) {
      final current = _queuedAttachments[sid] ?? <PreparedAttachment>[];
      _queuedAttachments[sid] = [...current, ...files];
    }
    _safeNotify();
  }

  void clearQueuedMessage([String? sessionId]) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    final removedText = _queuedMessages.remove(sid) != null;
    final removedFiles = _queuedAttachments.remove(sid) != null;
    if (removedText || removedFiles) {
      _safeNotify();
    }
  }

  /// Interrupts the current in-flight run and immediately sends the queued
  /// message for the active session.
  Future<void> steerWithQueuedMessage() async {
    final sid = _currentSessionId;
    if (sid == null) return;
    final queued = _queuedMessages.remove(sid);
    final queuedFiles = _queuedAttachments.remove(sid);
    if ((queued == null || queued.trim().isEmpty) &&
        (queuedFiles == null || queuedFiles.isEmpty)) {
      return;
    }
    if (isRunning) {
      cancelAgent();
      await Future<void>.delayed(Duration.zero);
    }
    if (_disposed) return;
    await sendMessage(
      queued ?? '',
      attachments: queuedFiles,
      sessionId: sid,
    );
  }

  /// Parses direct slash commands `/image <prompt>` or `/video <prompt>` that
  /// invoke multimodal generation directly without spending chat-model tokens.
  @visibleForTesting
  static ({String kind, String prompt})? parseDirectMediaSlashCommand(
    String raw,
  ) {
    final trimmed = raw.trim();
    final imgMatch = RegExp(
      r'^/(?:image|img|画图)\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(trimmed);
    if (imgMatch != null) {
      final prompt = imgMatch.group(1)!.trim();
      if (prompt.isNotEmpty) return (kind: 'image', prompt: prompt);
    }
    final vidMatch = RegExp(
      r'^/(?:video|vid|视频)\s+(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(trimmed);
    if (vidMatch != null) {
      final prompt = vidMatch.group(1)!.trim();
      if (prompt.isNotEmpty) return (kind: 'video', prompt: prompt);
    }
    return null;
  }

  /// Transcribes a recorded host audio file via the user's configured STT
  /// models and removes the temporary cache file afterwards.
  Future<({String text, String usedModel})> transcribeRecordedAudioFile(
    String hostPath,
  ) async {
    final file = File(hostPath);
    try {
      return await TranscribeAudioTool.transcribeHostAudioFile(
        prefs: _prefs,
        hostFile: file,
      );
    } finally {
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
  }

  Future<void> sendMessage(
    String text, {
    List<PreparedAttachment>? attachments,
    String? sessionId,
  }) async {
    final trimmed = text.trim();
    final peekSessionId = sessionId ?? _currentSessionId;
    final hasSessionPending = peekSessionId != null &&
        (_pendingAttachmentsBySession[peekSessionId]?.isNotEmpty ?? false);
    if (trimmed.isEmpty &&
        (attachments == null || attachments.isEmpty) &&
        !hasSessionPending) {
      return;
    }

    final targetSession = sessionId != null
        ? _sessions.where((s) => s.id == sessionId).firstOrNull
        : (currentSession ?? await createNewSession());
    if (targetSession == null) return;

    final files = attachments ??
        List<PreparedAttachment>.from(
          _pendingAttachmentsBySession[targetSession.id] ?? const [],
        );
    if (trimmed.isEmpty && files.isEmpty) return;
    if (_isSpeaking) {
      unawaited(stopSpeaking());
    }

    _followUpSuggestions.remove(targetSession.id);

    if (isSessionRunning(targetSession.id)) {
      if (trimmed.isNotEmpty || files.isNotEmpty) {
        queueMessage(
          trimmed,
          attachments: files,
          sessionId: targetSession.id,
        );
        if (attachments == null && files.isNotEmpty) {
          _pendingAttachmentsBySession.remove(targetSession.id);
        }
        await saveDraft(targetSession.id, '');
        _safeNotify();
      }
      return;
    }

    if (runningSessionCount >= _prefs.maxConcurrentAgents) {
      final run = _runStateFor(targetSession.id);
      run.status = AgentStatus.error;
      run.errorMessage =
          '当前已有 $runningSessionCount 个会话正在运行（上限 ${_prefs.maxConcurrentAgents}），请等待完成或先停止其中一个会话。';
      _safeNotify();
      return;
    }

    final directMedia = files.isEmpty
        ? parseDirectMediaSlashCommand(trimmed)
        : null;
    if (directMedia != null) {
      targetSession.messages.add(ChatMessage(
        role: 'user',
        content: [TextContent(trimmed)],
      ));
      if (!targetSession.userRenamed &&
          targetSession.messages.where((m) => m.role == 'user').length == 1) {
        targetSession.autoTitle();
      }
      targetSession.updatedAt = DateTime.now();
      await saveDraft(targetSession.id, '');
      await _storage.saveSession(targetSession);
      _safeNotify();
      await _runDirectMediaCommand(
        targetSession,
        kind: directMedia.kind,
        prompt: directMedia.prompt,
      );
      return;
    }

    final profile = _prefs.activeProfile;
    final needsApiKey = profile.apiFormat != ProviderProfile.codexCliFormat ||
        profile.baseUrl.trim().isNotEmpty;
    if (needsApiKey && profile.apiKey.trim().isEmpty) {
      final run = _runStateFor(targetSession.id);
      run.status = AgentStatus.error;
      run.errorMessage = '请先在「设置 → 模型与 API」配置 API Key。';
      _safeNotify();
      return;
    }

    // Build user content blocks (text + images/file references).
    final userBlocks = <MessageContent>[];
    final textBuf = StringBuffer(trimmed);
    for (final file in files) {
      if (file.includeAsContentBlock) {
        userBlocks.add(file.content);
      } else if (file.inputText.trim().isNotEmpty) {
        if (textBuf.isNotEmpty) textBuf.write('\n\n');
        textBuf.write(file.inputText.trim());
      }
    }
    if (textBuf.isNotEmpty) {
      userBlocks.insert(0, TextContent(textBuf.toString()));
    }

    final userMessage = ChatMessage(
      role: 'user',
      content: userBlocks,
    );
    targetSession.messages.add(userMessage);
    if (!targetSession.userRenamed &&
        targetSession.messages.where((m) => m.role == 'user').length == 1) {
      targetSession.autoTitle();
    }
    targetSession.updatedAt = DateTime.now();

    if (attachments == null) {
      _pendingAttachmentsBySession.remove(targetSession.id);
    }
    await saveDraft(targetSession.id, '');
    await _storage.saveSession(targetSession);
    _safeNotify();

    await _runAgentForSession(targetSession);
  }

  Future<void> _runDirectMediaCommand(
    ChatSession session, {
    required String kind,
    required String prompt,
  }) async {
    final run = _runStateFor(session.id);
    final runToken = ++run.runToken;
    final toolName = kind == 'video' ? 'generate_video' : 'generate_image';
    final toolUseId = _uuid.v4();
    final signal = ToolCancellationSignal();
    run.activeDirectMediaSignal = signal;
    run.status = AgentStatus.tooling;
    run.activeToolName = toolName;
    run.errorMessage = null;
    run.streamingText = '';
    run.streamingReasoning = '';
    run.lastNotificationStatusKey = null;
    run.lastNotificationProgressAt = null;
    _safeNotify();

    final toolInput = <String, dynamic>{'prompt': prompt};
    final tool = kind == 'video'
        ? VideoGenTool(_prefs)
        : ImageGenTool(_prefs);
    final mediaStatusText = kind == 'video' ? '正在生成视频...' : '正在生成图片...';

    // Protect long-running /image and /video generation with Android
    // ForegroundService + WakeLock so backgrounding won't freeze network I/O.
    try {
      await NativeBridge.startAgentService(
        sessionId: session.id,
        sessionTitle: session.title,
        text: mediaStatusText,
      );
      if (!_disposed && runToken == run.runToken) {
        await NativeBridge.updateAgentNotification(
          sessionId: session.id,
          sessionTitle: session.title,
          status: 'tooling',
          toolName: toolName,
          previewText: mediaStatusText,
        );
      }
    } catch (_) {}

    var completedNormally = false;
    String? completionPreview;
    final stopwatch = Stopwatch()..start();
    try {
      final resultPayload = await tool.executeResultWithOperationAndCancellation(
        toolInput,
        sessionId: session.id,
        operationId: toolUseId,
        cancellationSignal: signal,
      );
      stopwatch.stop();
      if (_disposed || runToken != run.runToken) return;
      final output = resultPayload.forUser;
      final isErr = output.startsWith('Error:') ||
          resultPayload.metadata['status'] == 'error';
      session.messages.add(ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(id: toolUseId, name: toolName, input: toolInput),
        ],
      ));
      session.messages.add(ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(
            toolUseId: toolUseId,
            output: output,
            isError: isErr,
            durationMs: stopwatch.elapsedMilliseconds,
          ),
        ],
      ));
      session.messages.add(ChatMessage(
        role: 'assistant',
        content: [
          TextContent(
            isErr
                ? '⚠️ $output'
                : (kind == 'video'
                    ? '直出视频已完成：\n$output'
                    : '直出图像已完成（未消耗对话模型 Token）：\n$output'),
          ),
        ],
      ));
      session.updatedAt = DateTime.now();
      await _storage.saveSession(session);
      completedNormally = true;
      completionPreview = isErr
          ? '生成失败：$output'
          : (kind == 'video' ? '视频已生成，点击查看' : '图片已生成，点击查看');
    } on ToolExecutionCancelledException {
      // User cancelled directly.
    } catch (e) {
      if (!_disposed && runToken == run.runToken) {
        run.errorMessage = '$e';
        run.status = AgentStatus.error;
        completionPreview = '任务出错：$e';
        session.messages.add(ChatMessage(
          role: 'assistant',
          content: [TextContent('⚠️ $e')],
          isSystemNotice: true,
        ));
        await _storage.saveSession(session);
      }
    } finally {
      if (identical(run.activeDirectMediaSignal, signal)) {
        run.activeDirectMediaSignal = null;
      }
      final isCurrentRun = runToken == run.runToken;
      if (isCurrentRun) {
        run.activeToolName = null;
        run.cancelLongToolTimer();
        run.lastNotificationStatusKey = null;
        run.lastNotificationProgressAt = null;
        if (run.status != AgentStatus.error) {
          run.status = AgentStatus.idle;
        }
        _safeNotify();
      }
      try {
        await NativeBridge.stopAgentServiceForSession(session.id);
      } catch (_) {}
      final willRunQueuedFollowUp = completedNormally &&
          !_disposed &&
          isCurrentRun &&
          ((_queuedMessages[session.id]?.trim().isNotEmpty ?? false) ||
              (_queuedAttachments[session.id]?.isNotEmpty ?? false));
      if (!willRunQueuedFollowUp &&
          !_disposed &&
          isCurrentRun &&
          completionPreview != null) {
        await _notifyBackgroundTaskFinished(
          session,
          preview: completionPreview,
          isError: run.status == AgentStatus.error ||
              completionPreview.startsWith('生成失败') ||
              completionPreview.startsWith('任务出错'),
        );
      }
      if (willRunQueuedFollowUp) {
        final nextQueued = _queuedMessages.remove(session.id);
        final nextAttachments = _queuedAttachments.remove(session.id);
        if ((nextQueued != null && nextQueued.trim().isNotEmpty) ||
            (nextAttachments != null && nextAttachments.isNotEmpty)) {
          unawaited(sendMessage(
            nextQueued ?? '',
            attachments: nextAttachments,
            sessionId: session.id,
          ));
        }
      }
    }
  }

  Future<void> regenerateLastResponse({String? sessionId}) async {
    final session = sessionId != null
        ? _sessions.where((s) => s.id == sessionId).firstOrNull
        : currentSession;
    if (session == null || isSessionRunning(session.id)) return;
    if (session.messages.isEmpty) return;
    if (runningSessionCount >= _prefs.maxConcurrentAgents) {
      final run = _runStateFor(session.id);
      run.status = AgentStatus.error;
      run.errorMessage =
          '当前已有 $runningSessionCount 个会话正在运行（上限 ${_prefs.maxConcurrentAgents}），请等待完成或先停止其中一个会话。';
      _safeNotify();
      return;
    }
    // Drop trailing assistant/tool messages back to the last user text turn.
    while (session.messages.isNotEmpty) {
      final last = session.messages.last;
      final isUserText = last.role == 'user' &&
          !last.content.any((c) => c is ToolResultContent);
      if (isUserText) break;
      session.messages.removeLast();
    }
    if (session.messages.isEmpty) return;
    if (session.messages.where((m) => m.role == 'user').length <= 1) {
      session.codexThreadId = null;
    }
    session.updatedAt = DateTime.now();
    await _storage.saveSession(session);
    _safeNotify();
    await _runAgentForSession(session);
  }

  /// Retries an errored or interrupted session from the sessions sidebar.
  Future<void> retrySession(String sessionId) =>
      regenerateLastResponse(sessionId: sessionId);

  /// Dismisses the error status bar for the active (or specified) session.
  void clearError({String? sessionId}) {
    final targetId = sessionId ?? _currentSessionId;
    final run = _existingRunState(targetId);
    if (run == null) return;
    if (run.errorMessage == null && run.status != AgentStatus.error) return;
    run.errorMessage = null;
    if (run.status == AgentStatus.error) {
      run.status = AgentStatus.idle;
    }
    _safeNotify();
  }

  void cancelAgent({String? sessionId}) {
    final targetId = sessionId ?? _currentSessionId;
    if (targetId == null) return;
    final run = _existingRunState(targetId);
    if (run == null) return;

    final partialText = run.streamingText;
    final partialReasoning = run.streamingReasoning;

    run.runToken++;
    run.cancelLongToolTimer();
    run.streamFlusher.cancel();
    run.activeAgent?.cancel();
    run.activeAgent = null;
    run.activeLlm?.dispose();
    run.activeLlm = null;
    run.activeCodexRunner?.cancel();
    run.activeCodexRunner = null;
    run.activeDirectMediaSignal?.cancel();
    run.activeDirectMediaSignal = null;
    if (_browserService.isAwaitingHumanHandoff) {
      _browserService.completeHumanHandoff(handedBack: false);
    }

    final pending = run.pendingApproval;
    if (pending != null) {
      if (pending.notificationShown &&
          pending.sessionId.isNotEmpty &&
          pending.approvalId.isNotEmpty) {
        unawaited(
          NativeBridge.clearToolApprovalNotification(
            sessionId: pending.sessionId,
            approvalId: pending.approvalId,
          ).catchError((_) => false),
        );
      }
      if (!pending.completer.isCompleted) {
        pending.completer.complete(false);
      }
    }
    run.pendingApproval = null;
    run.status = AgentStatus.idle;
    run.activeToolName = null;
    run.streamingText = '';
    run.streamingReasoning = '';
    run.lastNotificationStatusKey = null;
    run.lastNotificationProgressAt = null;

    unawaited(
      NativeBridge.stopAgentServiceForSession(targetId).catchError((_) => false),
    );
    final session = _sessions.where((s) => s.id == targetId).firstOrNull;
    if (session != null) {
      var dirty = false;
      if (partialText.trim().isNotEmpty) {
        session.messages.add(ChatMessage(
          role: 'assistant',
          content: [
            TextContent(
              partialText,
              reasoningContent:
                  partialReasoning.trim().isEmpty ? null : partialReasoning,
            ),
          ],
        ));
        session.updatedAt = DateTime.now();
        dirty = true;
      }
      if (session.inFlightAgentRun != null) {
        session.inFlightAgentRun = null;
        dirty = true;
      }
      if (dirty) {
        unawaited(_storage.saveSession(session).catchError((_) {}));
      }
    }
    _safeNotify();
  }

  /// Returns true when a model failure kind should automatically roll over to
  /// the next configured fallback model (before any partial output or tool
  /// side-effects have happened).
  @visibleForTesting
  static bool isFallbackEligibleError(ProviderErrorKind kind) {
    return kind == ProviderErrorKind.rateLimited ||
        kind == ProviderErrorKind.serverError ||
        kind == ProviderErrorKind.timeout ||
        kind == ProviderErrorKind.networkUnreachable ||
        kind == ProviderErrorKind.offline;
  }

  /// Resolves deduplicated ordered model candidates: primary followed by any
  /// configured fallback models.
  @visibleForTesting
  static List<String> resolveModelCandidates(
    String primaryModel,
    List<String> fallbackModels,
  ) {
    final ordered = <String>[];
    final seen = <String>{};
    void add(String raw) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || !seen.add(trimmed)) return;
      ordered.add(trimmed);
    }

    add(primaryModel);
    for (final fb in fallbackModels) {
      add(fb);
    }
    return ordered;
  }

  Future<void> _maybeGenerateAuxTitle(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
  }) async {
    if (_disposed || session.userRenamed) return;
    final auxModel = _prefs.auxModel?.trim();
    if (auxModel == null || auxModel.isEmpty) return;
    final isCodex = profile.apiFormat == ProviderProfile.codexCliFormat;
    if (isCodex && baseUrl.trim().isEmpty) return;
    if (profile.apiKey.trim().isEmpty) return;

    final userMessages = session.messages
        .where((m) =>
            m.role == 'user' && !m.content.any((c) => c is ToolResultContent))
        .toList();
    if (userMessages.length != 1) return;
    final firstUser = userMessages.first.textContent.trim();
    if (firstUser.isEmpty) return;

    String firstAssistant = '';
    for (final m in session.messages.reversed) {
      if (m.role == 'assistant' && !m.isSystemNotice) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) {
          firstAssistant = t;
          break;
        }
      }
    }
    if (firstAssistant.isEmpty) return;

    final clippedUser =
        firstUser.length > 260 ? firstUser.substring(0, 260) : firstUser;
    final clippedReply = firstAssistant.length > 260
        ? firstAssistant.substring(0, 260)
        : firstAssistant;

    final effectiveFormat = isCodex ? ApiFormat.openai : apiFormat;
    final auxMaxTokens =
        CapabilityRegistry.isReasoningModelId(auxModel) ? 1024 : 256;
    final auxLlm = _llmFactory(LlmConfig(
      apiKey: profile.apiKey,
      baseUrl: baseUrl,
      model: auxModel,
      format: effectiveFormat,
      maxTokens: auxMaxTokens,
      thinkingBudget: 0,
    ));
    try {
      final response = await auxLlm.chat(
        system:
            '请根据下面的问答生成一个简短准确的会话标题：不超过14个字，只返回标题本身，不要加引号、书名号、标点或前缀。',
        messages: [
          {
            'role': 'user',
            'content': '用户：$clippedUser\n助手：$clippedReply',
          },
        ],
        tools: const [],
      );
      if (_disposed || session.userRenamed) return;
      final rawTitle = response.content
          .where((b) => b.type == 'text' && b.text != null)
          .map((b) => b.text!)
          .join(' ')
          .trim();
      final cleaned = rawTitle
          .replaceAll(RegExp(r'[\r\n]+'), ' ')
          .replaceAll(RegExp(r'^["「『《\s]+|["」』》\s。！？.!?:：]+$'), '')
          .trim();
      if (cleaned.isEmpty) return;
      session.title =
          cleaned.length > 24 ? '${cleaned.substring(0, 23)}…' : cleaned;
      session.updatedAt = DateTime.now();
      await _storage.saveSession(session);
      _safeNotify();
    } catch (_) {
      // Auxiliary titling is strictly best-effort and must never interrupt chat.
    } finally {
      auxLlm.dispose();
    }
  }

  /// Cleans LLM output into at most 2 concise, concrete next-turn suggestions.
  @visibleForTesting
  static List<String> parseFollowUpSuggestions(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    // Unwrap accidental Markdown code fences (e.g. ```json ["..."] ```).
    final fenceMatch =
        RegExp(r'^```[a-zA-Z0-9_-]*\s*\n?([\s\S]*?)\n?```$').firstMatch(trimmed);
    if (fenceMatch != null) {
      trimmed = (fenceMatch.group(1) ?? '').trim();
    }
    if (trimmed.isEmpty) return const [];

    final seen = <String>{};
    final out = <String>[];

    // Also tolerate JSON string arrays like ["继续处理下一条"].
    Iterable<String> candidates;
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) {
          candidates = decoded.map((e) => e.toString());
        } else {
          candidates = trimmed.split('\n');
        }
      } catch (_) {
        candidates = trimmed.split('\n');
      }
    } else {
      candidates = trimmed.split('\n');
    }

    for (final line in candidates) {
      var cleaned = line
          .replaceAll(RegExp(r'^[\s\-*•·✦✨\d.)、]+'), '')
          .replaceFirst(
            RegExp(r'^(?:建议回复|回复建议|建议|追问|下一步)\s*[:：]\s*'),
            '',
          )
          .replaceAll(RegExp(r'^["「『《`]+|["」』》`]+$'), '')
          .replaceAll(RegExp(r'[。！？.!?;；]+$'), '')
          .trim();
      if (cleaned.length < 2 || cleaned.length > 36) continue;
      if (cleaned.toLowerCase() == 'none' ||
          cleaned.toLowerCase() == 'null' ||
          cleaned == '无' ||
          cleaned == '暂无') {
        continue;
      }
      if (seen.add(cleaned)) {
        out.add(cleaned);
        if (out.length >= 2) break;
      }
    }
    return out;
  }

  /// Zero-cost contextual fallback when an auxiliary HTTP suggestion call is
  /// unavailable or returns empty (e.g. offline/OAuth-only Codex CLI or
  /// non-chat proxy). Stays quietly empty on trivial greetings rather than
  /// emitting generic canned filler.
  @visibleForTesting
  static List<String> extractHeuristicFollowUpSuggestions({
    required String lastUserText,
    required String lastAssistantText,
  }) {
    final reply = lastAssistantText.trim();
    if (reply.isEmpty) return const [];

    // 1) Explicit confirmation/approval request or proactive offer from assistant.
    if (RegExp(
      r'(?:请确认|是否继续|是否执行|需要我.*吗|要我.*吗|确认后|可以开始吗|是否要|确认一下|如果你想|需要的话我可以|如需要我可以)',
    ).hasMatch(reply)) {
      return const ['确认，继续执行'];
    }

    final tail = reply.length > 480 ? reply.substring(reply.length - 480) : reply;

    // 2) Assistant asks user to pick among listed items.
    if (RegExp(r'(?:哪一个|哪些|哪项|想先看哪|告诉我.*查哪)').hasMatch(tail)) {
      return const ['先看第一个的详情'];
    }

    // 3) Extract a concrete short numbered/bulleted next step if listed near the end.
    if (RegExp(r'(?:接下来|下一步|你可以|建议|还可以|可选)').hasMatch(tail)) {
      final optionMatches = RegExp(
        r'^(?:[-*•]|\d+[.)、])\s*\*{0,2}([^\n：:（(]{3,18})',
        multiLine: true,
      ).allMatches(tail);
      for (final m in optionMatches) {
        final item = (m.group(1) ?? '')
            .replaceAll(RegExp(r'[*`]+'), '')
            .replaceAll(RegExp(r'[。！？.!?;；]+$'), '')
            .trim();
        if (item.length >= 3 && item.length <= 18) {
          return [item];
        }
      }
    }

    // 4) Failure / error diagnosis follow-up.
    if (RegExp(r'(?:失败|报错|出错|Exception|Error:|failed)').hasMatch(tail)) {
      return const ['帮我定位并修复这个问题'];
    }

    // 5) Substantial code or multi-item list reply -> concise contextual next action.
    if (reply.length >= 80 && reply.contains('```')) {
      return const ['解释关键改动并帮我验证'];
    }
    final listItemCount = RegExp(
      r'^\s*(?:[-*•]|\d+[.)、])\s+\S',
      multiLine: true,
    ).allMatches(reply).length;
    if (reply.length >= 90 && listItemCount >= 3) {
      return const ['帮我按重点整理成精简摘要'];
    }

    return const [];
  }

  Future<void> _maybeGenerateFollowUpSuggestions(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
    required String activeModel,
    required int runToken,
  }) async {
    if (_disposed) return;

    // Extract latest user + assistant turn for concise contextual prediction.
    String lastUser = '';
    String lastAssistant = '';
    for (final m in session.messages.reversed) {
      if (lastAssistant.isEmpty && m.role == 'assistant' && !m.isSystemNotice) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) lastAssistant = t;
      } else if (lastUser.isEmpty &&
          m.role == 'user' &&
          !m.content.any((c) => c is ToolResultContent)) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) lastUser = t;
      }
      if (lastUser.isNotEmpty && lastAssistant.isNotEmpty) break;
    }
    if (lastAssistant.isEmpty) return;

    List<String> suggestions = const [];
    final factory = _suggestionLlmFactory;
    final auxModel = _prefs.auxModel?.trim();
    final targetModel =
        (auxModel != null && auxModel.isNotEmpty) ? auxModel : activeModel;
    final isCodex = profile.apiFormat == ProviderProfile.codexCliFormat;
    final canCallHttp = factory != null &&
        profile.apiKey.trim().isNotEmpty &&
        targetModel.trim().isNotEmpty &&
        (!isCodex || baseUrl.trim().isNotEmpty);

    if (canCallHttp) {
      final clippedUser = lastUser.length > 260
          ? lastUser.substring(0, 260)
          : lastUser;
      final clippedReply = lastAssistant.length > 600
          ? lastAssistant.substring(lastAssistant.length - 600)
          : lastAssistant;
      final effectiveFormat = isCodex ? ApiFormat.openai : apiFormat;
      // Omit `temperature` and give generous `maxTokens` so reasoning models
      // (gpt-5 / o3 / o4-mini / proxy-prefixed gateways) neither HTTP-400 on
      // temperature nor starve visible output under internal reasoning tokens.
      final suggestionLlm = factory(LlmConfig(
        apiKey: profile.apiKey,
        baseUrl: baseUrl,
        model: targetModel,
        format: effectiveFormat,
        maxTokens: 512,
        thinkingBudget: 0,
      ));
      try {
        final response = await suggestionLlm
            .chat(
              system:
                  '你是用户的快捷输入建议助手。根据最近一轮对话，预测用户下一步最可能直接发给助手的 1 条最贴合场景的简短指令（最多 2 条）。要求：1) 必须紧扣上下文具体内容（如待确认动作、继续下一项任务、筛选/追问某项或验证结果），禁止空泛套话；2) 每条 4~20 个字，与用户语言一致；3) 每行一条，不要编号、引号、前缀、代码块或解释；4) 仅在纯寒暄无后续时留空。',
              messages: [
                {
                  'role': 'user',
                  'content': '用户：$clippedUser\n助手：$clippedReply',
                },
              ],
              tools: const [],
            )
            .timeout(const Duration(seconds: 18));
        final rawText = response.content
            .where((b) => b.type == 'text' && b.text != null)
            .map((b) => b.text!)
            .join('\n');
        suggestions = parseFollowUpSuggestions(rawText);
        if (suggestions.isEmpty) {
          NativeBridge.logDiagnostic(
            'followup_suggest_empty model=$targetModel rawLen=${rawText.length}',
          );
        }
      } catch (e) {
        final safeErr = _redactNotificationText(
          e.toString(),
          _secretValuesForRedaction(),
          maxLength: 180,
        );
        NativeBridge.logDiagnostic(
          'followup_suggest_err model=$targetModel err=$safeErr',
        );
      } finally {
        suggestionLlm.dispose();
      }
    }

    if (suggestions.isEmpty) {
      suggestions = extractHeuristicFollowUpSuggestions(
        lastUserText: lastUser,
        lastAssistantText: lastAssistant,
      );
    }

    if (_disposed) return;
    final run = _existingRunState(session.id);
    if (run == null || run.runToken != runToken || run.isRunning) return;
    if (suggestions.isEmpty) return;

    _followUpSuggestions[session.id] = suggestions;
    _safeNotify();
  }

  Future<void> _runAgentForSession(ChatSession session) async {
    _followUpSuggestions.remove(session.id);
    final run = _runStateFor(session.id);
    final runToken = ++run.runToken;
    final runAttemptId = _uuid.v4();
    run.status = AgentStatus.thinking;
    run.errorMessage = null;
    run.streamingText = '';
    run.streamingReasoning = '';
    run.activeToolName = null;
    run.cancelLongToolTimer();
    run.lastNotificationStatusKey = null;
    run.lastNotificationProgressAt = null;

    final now = DateTime.now();
    session.inFlightAgentRun = AgentRunRecoveryMarker(
      runAttemptId: runAttemptId,
      startedAt: now,
      updatedAt: now,
      phase: AgentRunRecoveryPhase.modelPending,
    );
    await _storage.saveSession(session);
    _safeNotify();

    // Start Android ForegroundService to keep streaming & tools alive in background.
    try {
      await NativeBridge.startAgentService(
        sessionId: session.id,
        sessionTitle: session.title,
      );
    } catch (_) {}

    final profile = _prefs.activeProfile;
    final formatStr = session.apiFormatOverride ?? profile.apiFormat;
    final isCodexCli = formatStr == ProviderProfile.codexCliFormat;
    final apiFormat = formatStr == 'openai'
        ? ApiFormat.openai
        : ApiFormat.anthropic;
    final baseUrl = (session.baseUrlOverride?.isNotEmpty == true)
        ? session.baseUrlOverride!
        : profile.baseUrl;
    final primaryModel = (session.modelOverride?.isNotEmpty == true)
        ? session.modelOverride!
        : profile.model;

    final workspaceRoot = workspaceForSession(session).rootPath;
    final tools = ToolRegistry.withDefaults(
      prefs: _prefs,
      skillService: _skillService,
      browserService: _browserService,
      workspaceRoot: workspaceRoot,
    );

    final policy = ToolPolicy(
      approvalRequiredFor: switch (_prefs.toolApprovalPolicy) {
        PreferencesService.toolApprovalAlways => const {
            ToolRisk.moderate,
            ToolRisk.dangerous,
          },
        PreferencesService.toolApprovalAuto => const {ToolRisk.dangerous},
        PreferencesService.toolApprovalSandboxAuto => const {
            ToolRisk.dangerous,
          },
        _ => const {ToolRisk.moderate, ToolRisk.dangerous},
      },
      onApprovalRequired: (request) => _requestToolApproval(
        request,
        sessionId: session.id,
        sessionTitle: session.title,
      ),
      deniedToolNames: _prefs.deniedToolNames,
      bashCommandDenyPatterns: _prefs.bashCommandDenyPatterns,
      bashCommandAllowPrefixes: _prefs.bashCommandAllowPrefixes,
    );

    final modelCandidates = isCodexCli
        ? <String>[primaryModel]
        : resolveModelCandidates(primaryModel, _prefs.fallbackModels);

    CodexToolBridge? codexBridge;
    var completedNormally = false;
    var hadError = false;
    String? completedAssistantText;

    try {
      for (var candidateIdx = 0;
          candidateIdx < modelCandidates.length;
          candidateIdx++) {
        if (_disposed || runToken != run.runToken) break;
        final activeModel = modelCandidates[candidateIdx];
        final hasNextFallback =
            !isCodexCli && candidateIdx + 1 < modelCandidates.length;

        Stream<AgentEvent> eventStream;
        String? activeAssemblyId;
        if (isCodexCli) {
          final runner = _codexRunnerFactory != null
              ? _codexRunnerFactory()
              : CodexCliRunner(mountStorage: _prefs.mountSharedStorage);
          run.activeCodexRunner = runner;
          final prompt = _buildCodexPrompt(session);
          try {
            codexBridge = await CodexToolBridge.start(
              tools: tools,
              policy: policy,
              sessionId: session.id,
              runAttemptId: runAttemptId,
              userPromptText: prompt,
              secretValues: {
                ..._prefs.envVars,
                if (profile.apiKey.trim().isNotEmpty)
                  '_codex_api_key': profile.apiKey.trim(),
              },
            );
            NativeBridge.logDiagnostic(
              'bridge_start ok port=${codexBridge.port} '
              'tools=[${codexBridge.exposedToolNames.join(',')}]',
              reset: true,
            );
          } catch (e) {
            NativeBridge.logDiagnostic('bridge_start FAILED: $e', reset: true);
            debugPrint('Failed to start CodexToolBridge: $e');
          }
          eventStream = runner.run(
            prompt: prompt,
            model: activeModel,
            apiKey: profile.apiKey,
            baseUrl: baseUrl,
            thinkingBudget: profile.thinkingBudget,
            cwd: workspaceRoot,
            threadId: session.codexThreadId,
            envVars: _prefs.envVars,
            toolBridge: codexBridge,
            onThreadId: (tid) {
              if (_disposed || runToken != run.runToken) return;
              session.codexThreadId = tid;
              unawaited(_storage.saveSession(session).catchError((_) {}));
            },
          );
        } else {
          final llmConfig = LlmConfig(
            apiKey: profile.apiKey,
            baseUrl: baseUrl,
            model: activeModel,
            format: apiFormat,
            maxTokens: profile.maxTokens,
            thinkingBudget: profile.thinkingBudget,
            temperature: profile.temperature,
          );

          final llm = _llmFactory(llmConfig);
          final agent = AgentService(
            llm: llm,
            tools: tools,
            policy: policy,
            skillService: _skillService,
          );
          run.activeLlm = llm;
          run.activeAgent = agent;

          final baseSystemPrompt = (session.systemPrompt?.trim().isNotEmpty ==
                  true)
              ? session.systemPrompt!
              : (_prefs.systemPrompt?.trim().isNotEmpty == true
                  ? _prefs.systemPrompt!
                  : AppConstants.defaultSystemPrompt);

          final fullApiMessages = buildCrossEngineApiMessages(session.messages);
          final toolDefs = tools.getToolDefinitions(sessionId: session.id);
          final toolDefMaps = toolDefs
              .map((t) => apiFormat == ApiFormat.anthropic
                  ? t.toAnthropicJson()
                  : t.toOpenAIJson())
              .toList(growable: false);

          final assembly = await _contextManager.assembleForSend(
            ContextSendRequest(
              sessionId: session.id,
              fullApiMessages: fullApiMessages,
              existingSummary: session.contextSummary,
              llmConfig: llmConfig,
              systemPrompt: baseSystemPrompt,
              capabilities: llm.resolvedModelProfile.capabilities,
              toolDefinitions: toolDefMaps,
              contextTokenBudget: _prefs.contextTokenBudget,
              autoCompact: _prefs.autoCompact,
              activeProfileId: profile.id,
            ),
          );
          activeAssemblyId = assembly.assemblyId;

          if (assembly.patch.hasSummaryUpdate) {
            session.contextSummary = assembly.patch.nextSummary;
          }
          var addedContextNotice = false;
          var emittedSummaryNotice = false;
          for (final notice in assembly.patch.notices) {
            final noticeText = switch (notice.type) {
              ContextNoticeType.summaryCompacted =>
                '已自动压缩早期上下文（覆盖 ${notice.coveredMessageCount} 条历史消息）',
              ContextNoticeType.truncated =>
                '已自动裁剪 ${notice.droppedMessageCount} 条早期消息以适配上下文预算',
              ContextNoticeType.summaryFailed => null,
            };
            if (noticeText != null) {
              if (notice.type == ContextNoticeType.summaryCompacted) {
                emittedSummaryNotice = true;
              }
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [TextContent(noticeText)],
                isSystemNotice: true,
              ));
              addedContextNotice = true;
            }
          }
          if (!emittedSummaryNotice &&
              assembly.patch.hasSummaryUpdate &&
              assembly.patch.nextSummary != null) {
            session.messages.add(ChatMessage(
              role: 'assistant',
              content: [
                TextContent(
                  '已自动压缩早期上下文（覆盖 ${assembly.patch.nextSummary!.coveredMessageCount} 条历史消息）',
                ),
              ],
              isSystemNotice: true,
            ));
            addedContextNotice = true;
          }
          if (assembly.patch.hasSummaryUpdate || addedContextNotice) {
            session.updatedAt = DateTime.now();
            await _storage.saveSession(session);
            _safeNotify();
          }

          eventStream = agent.run(
            messages: assembly.messages,
            systemPrompt: assembly.systemPrompt,
            maxIterations: _prefs.agentMaxIterations,
            sessionId: session.id,
            runAttemptId: runAttemptId,
            envVars: _prefs.envVars,
            memoryEnabled: _prefs.memoryEnabled,
            historyMessages: session.messages,
            workspaceRoot: workspaceRoot,
            contextTokenBudget: _prefs.contextTokenBudget,
            autoCompact: _prefs.autoCompact,
          );
        }

        // Track per-iteration assistant/tool messages cleanly.
        final currentTurnText = StringBuffer();
        final currentTurnReasoning = StringBuffer();
        final currentTurnToolUses = <ToolUseContent>[];
        final currentTurnToolResults = <ToolResultContent>[];
        var producedOutputInAttempt = false;
        var shouldFallbackNext = false;

        Future<void> flushAssistantAndTools() async {
          if (currentTurnText.isNotEmpty ||
              currentTurnReasoning.isNotEmpty ||
              currentTurnToolUses.isNotEmpty) {
            final blocks = <MessageContent>[
              if (currentTurnText.isNotEmpty || currentTurnReasoning.isNotEmpty)
                TextContent(
                  currentTurnText.toString(),
                  reasoningContent: currentTurnReasoning.isEmpty
                      ? null
                      : currentTurnReasoning.toString(),
                ),
              ...currentTurnToolUses,
            ];
            session.messages.add(ChatMessage(role: 'assistant', content: blocks));
            currentTurnText.clear();
            currentTurnReasoning.clear();
            currentTurnToolUses.clear();
          }
          if (currentTurnToolResults.isNotEmpty) {
            session.messages.add(ChatMessage(
              role: 'user',
              content: List<MessageContent>.from(currentTurnToolResults),
            ));
            currentTurnToolResults.clear();
          }
          session.updatedAt = DateTime.now();
          await _storage.saveSession(session);
        }

        void syncStreamingBuffers({bool notifyFull = false}) {
          if (_disposed || runToken != run.runToken) return;
          run.streamingText = currentTurnText.toString();
          run.streamingReasoning = currentTurnReasoning.toString();
          if (notifyFull) {
            _safeNotify();
            _notifyStreamingTick();
          } else if (session.id == _currentSessionId) {
            _notifyStreamingTick();
          }
        }

        try {
          await for (final event in eventStream) {
            if (_disposed || runToken != run.runToken) break;

            if (event is AgentThinking) {
              run.streamFlusher.cancel();
              run.status = AgentStatus.thinking;
              run.activeToolName = null;
              run.cancelLongToolTimer();
              _pushAgentNotificationProgress(
                session,
                run: run,
                runToken: runToken,
                status: 'thinking',
                previewText: '正在思考…',
              );
              _safeNotify();
            } else if (event is AgentStreamReset) {
              run.streamFlusher.cancel();
              currentTurnText.clear();
              currentTurnReasoning.clear();
              run.streamingText = '';
              run.streamingReasoning = '';
              _safeNotify();
              _notifyStreamingTick();
            } else if (event is AgentReasoningDelta) {
              final wasHidden = run.status != AgentStatus.streaming ||
                  (run.streamingText.isEmpty && run.streamingReasoning.isEmpty);
              currentTurnReasoning.write(event.text);
              run.status = AgentStatus.streaming;
              if (wasHidden) {
                run.streamFlusher.flushNow(
                  () => syncStreamingBuffers(notifyFull: true),
                );
              } else {
                run.streamFlusher.schedule(
                  delta: event.text,
                  flushOnBoundary: false,
                  flush: syncStreamingBuffers,
                );
              }
            } else if (event is AgentTextDelta) {
              producedOutputInAttempt = true;
              final wasHidden = run.status != AgentStatus.streaming ||
                  (run.streamingText.isEmpty && run.streamingReasoning.isEmpty);
              currentTurnText.write(event.text);
              run.status = AgentStatus.streaming;
              if (wasHidden) {
                run.streamFlusher.flushNow(
                  () => syncStreamingBuffers(notifyFull: true),
                );
                _pushAgentNotificationProgress(
                  session,
                  run: run,
                  runToken: runToken,
                  status: 'streaming',
                  previewText: run.streamingText,
                  throttle: true,
                );
              } else {
                run.streamFlusher.schedule(
                  delta: event.text,
                  flush: () {
                    syncStreamingBuffers();
                    _pushAgentNotificationProgress(
                      session,
                      run: run,
                      runToken: runToken,
                      status: 'streaming',
                      previewText: run.streamingText,
                      throttle: true,
                    );
                  },
                );
              }
            } else if (event is AgentToolStart) {
              run.streamFlusher.cancel();
              if (currentTurnText.isNotEmpty || currentTurnReasoning.isNotEmpty) {
                run.streamingText = currentTurnText.toString();
                run.streamingReasoning = currentTurnReasoning.toString();
              }
              producedOutputInAttempt = true;
              run.status = AgentStatus.tooling;
              run.activeToolName = event.toolName;
              run.cancelLongToolTimer();
              final nowToolStart = DateTime.now();
              run.activeToolStartedAt = nowToolStart;
              run.toolStartedAt[event.toolUseId] = nowToolStart;
              run.longToolTimer = Timer(_longCommandThreshold, () {
                if (_disposed || run.runToken != runToken) return;
                run.activeToolBackgrounded = true;
                _pushAgentNotificationProgress(
                  session,
                  run: run,
                  runToken: runToken,
                  status: 'tooling',
                  toolName: event.toolName,
                  previewText: '长任务后台持续运行：${event.toolName}',
                );
                _safeNotify();
              });
              currentTurnToolUses.add(ToolUseContent(
                id: event.toolUseId,
                name: event.toolName,
                input: event.input,
              ));
              final startTime =
                  session.inFlightAgentRun?.startedAt ?? DateTime.now();
              session.inFlightAgentRun = AgentRunRecoveryMarker(
                runAttemptId: runAttemptId,
                startedAt: startTime,
                updatedAt: DateTime.now(),
                phase: AgentRunRecoveryPhase.toolInFlight,
              );
              _pushAgentNotificationProgress(
                session,
                run: run,
                runToken: runToken,
                status: 'tooling',
                toolName: event.toolName,
                previewText:
                    _formatToolProgressPreview(event.toolName, event.input),
              );
              _safeNotify();
            } else if (event is AgentToolDone) {
              run.cancelLongToolTimer();
              final startedAt = run.toolStartedAt.remove(event.toolUseId);
              final durationMs = event.durationMs ??
                  (startedAt != null
                      ? DateTime.now().difference(startedAt).inMilliseconds
                      : null);
              currentTurnToolResults.add(ToolResultContent(
                toolUseId: event.toolUseId,
                output: event.output,
                isError: event.isError,
                trust: event.metadata['trust']?.toString() ??
                    ToolResultTrust.trusted,
                durationMs: durationMs,
              ));
              run.activeToolName = null;
              _safeNotify();
            } else if (event is AgentIterationDone) {
              run.streamFlusher.cancel();
              await flushAssistantAndTools();
              run.streamingText = '';
              run.streamingReasoning = '';
              _safeNotify();
            } else if (event is AgentComplete) {
              run.streamFlusher.cancel();
              producedOutputInAttempt = true;
              run.cancelLongToolTimer();
              if (activeAssemblyId != null) {
                _contextManager.recordCompletion(
                  assemblyId: activeAssemblyId,
                  usage: event.usage,
                  hadToolCalls: event.hadToolCalls,
                );
                activeAssemblyId = null;
              }
              await flushAssistantAndTools();
              if (session.messages.isNotEmpty &&
                  session.messages.last.role == 'assistant') {
                final last = session.messages.last;
                completedAssistantText = last.textContent;
                session.messages[session.messages.length - 1] = ChatMessage(
                  role: last.role,
                  content: last.content,
                  timestamp: last.timestamp,
                  inputTokens: event.inputTokens,
                  outputTokens: event.outputTokens,
                  cacheReadInputTokens: event.usage?.cacheReadInputTokens,
                  cacheCreationInputTokens:
                      event.usage?.cacheCreationInputTokens,
                );
              }
              if (event.reachedMaxIterations) {
                session.messages.add(ChatMessage(
                  role: 'assistant',
                  content: [
                    TextContent(
                      '已达到单次最大工具执行轮数上限（${_prefs.agentMaxIterations} 轮），回复「继续」可接着执行，或在「设置 → 模型与 API」调高上限。',
                    ),
                  ],
                  isSystemNotice: true,
                ));
                session.updatedAt = DateTime.now();
                await _storage.saveSession(session);
              }
              run.status = AgentStatus.idle;
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              completedNormally = true;
              _safeNotify();
            } else if (event is AgentError) {
              run.streamFlusher.cancel();
              run.cancelLongToolTimer();
              var classified = ProviderErrorClassifier.classify(
                event.cause ?? event.message,
              );
              if (classified.kind == ProviderErrorKind.unknown &&
                  event.cause != null) {
                classified = ProviderErrorClassifier.classify(event.message);
              }
              if (hasNextFallback &&
                  !producedOutputInAttempt &&
                  isFallbackEligibleError(classified.kind)) {
                final nextModel = modelCandidates[candidateIdx + 1];
                session.messages.add(ChatMessage(
                  role: 'assistant',
                  content: [
                    TextContent(
                      '主模型 $activeModel 暂不可用（${classified.message}），已自动切换备用模型 $nextModel 继续',
                    ),
                  ],
                  isSystemNotice: true,
                ));
                session.updatedAt = DateTime.now();
                await _storage.saveSession(session);
                run.streamingText = '';
                run.streamingReasoning = '';
                run.activeToolName = null;
                run.status = AgentStatus.thinking;
                _safeNotify();
                shouldFallbackNext = true;
                break;
              }

              await flushAssistantAndTools();
              if (isCodexCli && session.codexThreadId != null) {
                final lower = event.message.toLowerCase();
                if (lower.contains('not found') ||
                    lower.contains('no rollout') ||
                    lower.contains('invalid thread')) {
                  session.codexThreadId = null;
                }
              }
              final hint = classified.retryHint;
              final friendly = classified.kind == ProviderErrorKind.unknown
                  ? event.message
                  : (hint != null && hint.isNotEmpty
                      ? '${classified.message}（$hint）'
                      : classified.message);
              run.errorMessage = friendly;
              run.status = AgentStatus.error;
              hadError = true;
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [TextContent('⚠️ $friendly')],
                isSystemNotice: true,
              ));
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              _safeNotify();
            }
          }
        } catch (e) {
          if (!_disposed && runToken == run.runToken) {
            final classified = ProviderErrorClassifier.classify(e);
            if (hasNextFallback &&
                !producedOutputInAttempt &&
                isFallbackEligibleError(classified.kind)) {
              final nextModel = modelCandidates[candidateIdx + 1];
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [
                  TextContent(
                    '主模型 $activeModel 暂不可用（${classified.message}），已自动切换备用模型 $nextModel 继续',
                  ),
                ],
                isSystemNotice: true,
              ));
              session.updatedAt = DateTime.now();
              await _storage.saveSession(session);
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              run.status = AgentStatus.thinking;
              _safeNotify();
              shouldFallbackNext = true;
            } else {
              final hint = classified.retryHint;
              run.errorMessage = hint != null && hint.isNotEmpty
                  ? '${classified.message}（$hint）'
                  : classified.message;
              run.status = AgentStatus.error;
              hadError = true;
              _safeNotify();
            }
          }
        } finally {
          if (activeAssemblyId != null) {
            _contextManager.discardCompletion(activeAssemblyId);
            activeAssemblyId = null;
          }
          run.activeLlm?.dispose();
          run.activeLlm = null;
          run.activeAgent = null;
        }

        if (!shouldFallbackNext) {
          break;
        }
      }
    } finally {
      run.streamFlusher.cancel();
      run.cancelLongToolTimer();
      final isCurrentRun = runToken == run.runToken;
      if (isCurrentRun) {
        session.inFlightAgentRun = null;
        await _storage.saveSession(session);
        run.activeAgent = null;
        run.activeLlm = null;
        run.activeCodexRunner = null;
        run.lastNotificationStatusKey = null;
        run.lastNotificationProgressAt = null;
        if (run.status != AgentStatus.error) {
          run.status = AgentStatus.idle;
        }
        _safeNotify();
      }
      try {
        await NativeBridge.stopAgentServiceForSession(session.id);
      } catch (_) {}
      await codexBridge?.close();
      await tools.dispose();

      final willRunQueuedFollowUp = completedNormally &&
          !_disposed &&
          isCurrentRun &&
          ((_queuedMessages[session.id]?.trim().isNotEmpty ?? false) ||
              (_queuedAttachments[session.id]?.isNotEmpty ?? false));

      if (completedNormally && !_disposed && isCurrentRun) {
        unawaited(_maybeGenerateAuxTitle(
          session,
          profile: profile,
          baseUrl: baseUrl,
          apiFormat: apiFormat,
        ));
        if (!willRunQueuedFollowUp) {
          unawaited(_maybeGenerateFollowUpSuggestions(
            session,
            profile: profile,
            baseUrl: baseUrl,
            apiFormat: apiFormat,
            activeModel: primaryModel,
            runToken: runToken,
          ));
        }
        final spokenText = completedAssistantText;
        if (voiceConversationMode &&
            !_isAppInBackground &&
            _currentSessionId == session.id &&
            spokenText != null &&
            spokenText.trim().isNotEmpty) {
          unawaited(speakAssistantText(spokenText));
        }
      }

      if (!willRunQueuedFollowUp &&
          !_disposed &&
          isCurrentRun &&
          (completedNormally || hadError)) {
        final preview = hadError
            ? '任务出错：${run.errorMessage ?? '请打开应用查看详情'}'
            : _latestAssistantCompletionPreview(session);
        await _notifyBackgroundTaskFinished(
          session,
          preview: preview,
          isError: hadError,
        );
      }
      if (willRunQueuedFollowUp) {
        final nextQueued = _queuedMessages.remove(session.id);
        final nextAttachments = _queuedAttachments.remove(session.id);
        if ((nextQueued != null && nextQueued.trim().isNotEmpty) ||
            (nextAttachments != null && nextAttachments.isNotEmpty)) {
          unawaited(sendMessage(
            nextQueued ?? '',
            attachments: nextAttachments,
            sessionId: session.id,
          ));
        }
      }
    }
  }

  /// Builds API messages safe for switching mid-session between Codex CLI and
  /// direct HTTP providers (DeepSeek / OpenAI / Anthropic).
  ///
  /// Codex-only synthetic tool calls (`codex_*`) are not declared in standard
  /// provider tool schemas and can trigger HTTP 400 errors on strict gateways;
  /// here they are folded into compact assistant text notes while preserving
  /// the original UI tool cards intact in [ChatSession.messages].
  @visibleForTesting
  static List<Map<String, dynamic>> buildCrossEngineApiMessages(
    List<ChatMessage> messages,
  ) {
    final codexToolIds = <String>{};
    final toolOutputs = <String, String>{};
    for (final m in messages) {
      if (m.isSystemNotice || m.hasAssistantError) continue;
      for (final block in m.content) {
        if (block is ToolUseContent && block.name.startsWith('codex_')) {
          codexToolIds.add(block.id);
        } else if (block is ToolResultContent) {
          toolOutputs[block.toolUseId] = block.output;
        }
      }
    }

    if (codexToolIds.isEmpty) {
      return messages
          .where((m) => !m.isSystemNotice && !m.hasAssistantError)
          .map((m) => m.toApiJson())
          .where((m) =>
              m['content'] != null &&
              !(m['content'] is List && (m['content'] as List).isEmpty))
          .toList();
    }

    final raw = <Map<String, dynamic>>[];
    for (final m in messages) {
      if (m.isSystemNotice || m.hasAssistantError) continue;
      final convertedBlocks = <Map<String, dynamic>>[];
      for (final block in m.content) {
        if (block is ToolUseContent && codexToolIds.contains(block.id)) {
          final out = (toolOutputs[block.id] ?? '').trim();
          final clippedOut =
              out.length > 600 ? '${out.substring(0, 600)}...' : out;
          final summary = clippedOut.isEmpty
              ? '[Codex ${block.name}: ${block.input}]'
              : '[Codex ${block.name}: ${block.input} -> $clippedOut]';
          convertedBlocks.add({'type': 'text', 'text': summary});
        } else if (block is ToolResultContent &&
            codexToolIds.contains(block.toolUseId)) {
          // Already folded into the preceding assistant note.
          continue;
        } else {
          convertedBlocks.add(block.toApiJson());
        }
      }
      if (convertedBlocks.isEmpty) continue;
      raw.add({'role': m.role, 'content': convertedBlocks});
    }

    // Merge consecutive messages of the same role so strict providers
    // (Anthropic / DeepSeek) always receive valid alternating turns.
    final merged = <Map<String, dynamic>>[];
    for (final msg in raw) {
      final role = msg['role'] as String;
      final blocks = List<Map<String, dynamic>>.from(msg['content'] as List);
      if (merged.isNotEmpty && merged.last['role'] == role) {
        final prevBlocks =
            List<Map<String, dynamic>>.from(merged.last['content'] as List);
        prevBlocks.addAll(blocks);
        merged[merged.length - 1] = {'role': role, 'content': prevBlocks};
      } else {
        merged.add({'role': role, 'content': blocks});
      }
    }
    return merged;
  }

  String _buildCodexPrompt(ChatSession session) {
    final textMessages = session.messages
        .where((m) =>
            !m.isSystemNotice &&
            !m.hasAssistantError &&
            m.textContent.trim().isNotEmpty)
        .toList();
    if (textMessages.isEmpty) return '';
    final latest = textMessages.last.textContent.trim();
    // When resuming an existing Codex thread, or on the very first turn, pass
    // the latest user prompt directly without duplicating history.
    if (session.codexThreadId != null || textMessages.length <= 1) {
      return latest;
    }
    // Switching from another model into Codex CLI mid-session: include recent
    // turns as compact context so the new Codex thread has continuity.
    final prior = textMessages.sublist(0, textMessages.length - 1);
    final recent =
        prior.length > 8 ? prior.sublist(prior.length - 8) : prior;
    final buf = StringBuffer('[Previous conversation context]\n');
    for (final m in recent) {
      final role = m.role == 'user' ? 'User' : 'Assistant';
      buf.writeln('$role: ${m.textContent.trim()}');
    }
    buf
      ..writeln()
      ..writeln('[Current user request]')
      ..write(latest);
    return buf.toString();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _notifyStreamingTick() {
    if (!_disposed) {
      _streamingRevision.value++;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_floatingCoordinator?.dispose() ?? Future<void>.value());
    _floatingCoordinator = null;
    _speakingTimer?.cancel();
    _speakingTimer = null;
    _scheduleTicker?.cancel();
    _scheduleTicker = null;
    _inAppNoticeTimer?.cancel();
    _inAppNoticeTimer = null;
    for (final run in _sessionRuns.values) {
      run.dispose();
    }
    _sessionRuns.clear();
    _streamingRevision.dispose();
    _draftStore.dispose();
    super.dispose();
  }
}
