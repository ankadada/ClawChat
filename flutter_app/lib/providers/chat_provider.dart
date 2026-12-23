import 'dart:async';
import 'dart:collection';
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
import '../services/codex_run_guard.dart';
import '../services/codex_tool_bridge.dart';
import '../services/context_manager.dart';
import '../services/draft_store.dart';
import '../services/file_attachment_service.dart';
import '../services/floating_assist_service.dart';
import '../services/haptics_service.dart';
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
import '../services/tool_attempt_journal.dart';
import '../services/tools/android_ui_tool.dart';
import '../services/tools/media_tools.dart';
import '../services/tools/todo_write_tool.dart';
import '../services/tools/tool_policy.dart';
import '../services/tools/tool_registry.dart';
import '../services/tools/untrusted_data_policy.dart';
import 'chat_provider_run_guard.dart';

export '../models/agent_state.dart' show AgentStatus, QueuedMessage;
export '../services/tools/android_ui_tool.dart' show PhoneTakeoverPrompt;
export '../services/tools/tool_policy.dart' show AgentMode;

/// Estimated context window composition plus actual last-turn token & prompt
/// cache telemetry for a session.
part 'chat_provider_models.dart';
part 'chat_provider_init.dart';
part 'chat_provider_sessions.dart';
part 'chat_provider_approval.dart';
part 'chat_provider_aux.dart';
part 'chat_provider_execution.dart';
part 'chat_provider_runner.dart';

const Uuid _uuid = Uuid();
const TokenEstimator _tokenEstimator = TokenEstimator();

abstract class _ChatProviderBase extends ChangeNotifier {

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
  final Timer Function(Duration, void Function()) _longCommandTimerFactory;
  final bool _enableScheduleTicker;

  List<ChatSession> _sessions = [];
  String? _currentSessionId;
  bool _initialized = false;
  bool _disposed = false;

  final Map<String, _SessionRunState> _sessionRuns = {};
  final SessionConcurrencyGuard _concurrencyGuard = SessionConcurrencyGuard();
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

  _ChatProviderBase({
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
    Timer Function(Duration, void Function())? longCommandTimerFactory,
    bool enableScheduleTicker = true,
  })  : _prefs = prefs ?? PreferencesService(),
        _storage = storage ?? SessionStorage(),
        _skillService = skillService ?? SkillService(prefs: prefs),
        _browserService = browserService ?? BrowserService.instance,
        _draftStore = draftStore ?? DraftStore(),
        _contextManager = contextManager ?? ContextManager(),
        _scheduleService = scheduleService ?? ScheduleService(),
        _codexRunnerFactory = codexRunnerFactory,
        _llmFactory = llmFactory ??
            ((config) => LlmService(
                  config,
                  lifecycleBridge: LlmLifecycleBridge.instance,
                )),
        _suggestionLlmFactory = suggestionLlmFactory ??
            (llmFactory == null
                ? ((config) => LlmService(
                      config,
                      lifecycleBridge: LlmLifecycleBridge.instance,
                    ))
                : null),
        _longCommandThreshold = longCommandThreshold,
        _longCommandTimerFactory = longCommandTimerFactory ?? Timer.new,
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
  PhoneTakeoverPrompt? get pendingPhoneTakeover =>
      _existingRunState(_currentSessionId)?.pendingPhoneTakeover;

  AgentStatus statusForSession(String sessionId) =>
      _sessionRuns[sessionId]?.status ?? AgentStatus.idle;

  bool isSessionRunning(String sessionId) =>
      _sessionRuns[sessionId]?.isRunning ?? false;

  PendingToolApproval? pendingApprovalForSession(String sessionId) =>
      _sessionRuns[sessionId]?.pendingApproval;

  List<PendingToolApproval> pendingApprovalsForSession(String sessionId) =>
      List.unmodifiable(_sessionRuns[sessionId]?.pendingApprovals ?? const []);

  /// Returns the [AgentMode] locked in for the currently running turn in
  /// [sessionId] (or current session), or `null` when idle. Changing global
  /// [agentMode] mid-run affects the next turn without altering this value.
  AgentMode? runningTurnAgentMode([String? sessionId]) {
    final run = _existingRunState(sessionId ?? _currentSessionId);
    if (run == null || !run.isRunning) return null;
    return run.activeTurnAgentMode;
  }

  /// Effective mode for [sessionId]: the active turn's locked mode while
  /// running, or the global preference [agentMode] when idle.
  AgentMode effectiveAgentModeForSession([String? sessionId]) =>
      runningTurnAgentMode(sessionId) ?? _prefs.agentMode;

  PhoneTakeoverPrompt? pendingPhoneTakeoverForSession(String sessionId) =>
      _sessionRuns[sessionId]?.pendingPhoneTakeover;

  String? errorForSession(String sessionId) =>
      _sessionRuns[sessionId]?.errorMessage;

  String? activeToolForSession(String sessionId) =>
      _sessionRuns[sessionId]?.activeToolName;

  bool isToolBackgroundedForSession(String sessionId) =>
      _sessionRuns[sessionId]?.activeToolBackgrounded ?? false;

  bool sessionNeedsAttention(String sessionId) {
    final run = _sessionRuns[sessionId];
    if (run == null) return false;
    return run.pendingApproval != null ||
        run.pendingPhoneTakeover != null ||
        run.status == AgentStatus.error;
  }

  int get runningSessionCount => _concurrencyGuard.activeCount(
        _sessionRuns.entries
            .where((e) => e.value.isRunning)
            .map((e) => e.key),
      );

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

    var autoApprovedAny = false;
    for (final entry in _sessionRuns.entries.toList(growable: false)) {
      if (_drainAutoApprovedQueuedApprovals(entry.key, entry.value)) {
        autoApprovedAny = true;
      }
    }
    if (changed || autoApprovedAny) {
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
    LlmLifecycleBridge.instance.setBackground(inBackground);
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

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _notifyStreamingTick() {
    if (!_disposed) {
      _streamingRevision.value++;
    }
  }


  // Cross-mixin contracts implemented by the ChatProvider part mixins.
  WorkspaceMetadata get activeWorkspace;
  WorkspaceMetadata workspaceForSession(ChatSession session);
  Future<ChatSession> createNewSession({
    String? workspaceId,
    bool reuseEmpty = false,
    bool select = true,
  });
  void selectSession(String sessionId);
  Future<void> saveDraft(String sessionId, String text);
  Future<void> appendToCurrentDraft(String text, {String? sessionId});
  void addAttachments(List<PreparedAttachment> items, {String? sessionId});
  Future<void> checkDueScheduledTasks({DateTime? now});
  void _syncScheduleTicker();
  Future<void> syncFloatingAssistAppearance();
  bool _drainAutoApprovedQueuedApprovals(
    String sessionId,
    _SessionRunState run,
  );
  Future<void> _showPendingApprovalNotification(PendingToolApproval pending);
  Future<bool> _requestToolApproval(
    ToolApprovalRequest request, {
    String? sessionId,
    String? sessionTitle,
  });
  void respondToToolApproval(
    bool approved, {
    bool allowForSession = false,
    bool allowBashPrefix = false,
    String? sessionId,
    bool fromNative = false,
  });
  bool handleNativeToolApprovalDecision({
    required String sessionId,
    required String approvalId,
    required bool approved,
  });
  void _setPhoneTakeoverPrompt(String? sessionId, PhoneTakeoverPrompt? prompt);
  void resolvePhoneTakeover(String decision, {String? sessionId});
  Map<String, String> _secretValuesForRedaction();
  String _formatToolProgressPreview(
    String toolName,
    Map<String, dynamic> input,
  );
  String? _formatPhoneControlOverlayStep(
    String toolName,
    Map<String, dynamic> input,
  );
  void _updatePhoneAutomationOverlay(
    String sessionId, {
    required bool visible,
    String text = '',
  });
  void _pushAgentNotificationProgress(
    ChatSession session, {
    required _SessionRunState run,
    required int runToken,
    required String status,
    String previewText = '',
    String? toolName,
    bool throttle = false,
  });
  String _latestAssistantCompletionPreview(ChatSession session);
  Future<void> _notifyBackgroundTaskFinished(
    ChatSession session, {
    required String preview,
    bool isError = false,
  });
  Future<void> _maybeGenerateAuxTitle(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
  });
  Future<void> _maybeGenerateFollowUpSuggestions(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
    required String activeModel,
    required int runToken,
  });
  Future<SendMessageStatus> sendMessage(
    String text, {
    List<PreparedAttachment>? attachments,
    String? sessionId,
    bool preserveDraft = false,
    void Function(SendMessageStatus status)? onAdmission,
  });
  Future<SendMessageStatus> _sendMessageInternal(
    String text, {
    String? sessionId,
    int? preReservedSlotToken,
  });
  void _dispatchQueuedFollowUp(String sessionId);
  void cancelAgent({String? sessionId});
  Future<SessionRunOutcome> _runAgentForSession(ChatSession session);
  Future<bool> speakAssistantText(String markdown);
  Future<void> stopSpeaking();
}

class ChatProvider extends _ChatProviderBase
    with
        _ChatProviderInitMixin,
        _ChatProviderSessionsMixin,
        _ChatProviderApprovalMixin,
        _ChatProviderAuxMixin,
        _ChatProviderExecutionMixin,
        _ChatProviderRunnerMixin {
  ChatProvider({
    super.prefs,
    super.storage,
    super.skillService,
    super.browserService,
    super.draftStore,
    super.contextManager,
    super.scheduleService,
    super.codexRunnerFactory,
    super.llmFactory,
    super.suggestionLlmFactory,
    super.longCommandThreshold,
    super.longCommandTimerFactory,
    super.enableScheduleTicker,
  });

  @visibleForTesting
  static String stripMarkdownForSpeech(String raw) =>
      _stripMarkdownForSpeech(raw);

  @visibleForTesting
  static String? formatApprovalNotificationDetail(
    ToolApprovalRequest request,
    Map<String, String> secretValues,
  ) =>
      _formatApprovalNotificationDetail(request, secretValues);

  @visibleForTesting
  static ({String kind, String prompt})? parseDirectMediaSlashCommand(
    String raw,
  ) =>
      _parseDirectMediaSlashCommand(raw);

  @visibleForTesting
  static bool isFallbackEligibleError(ProviderErrorKind kind) =>
      _isFallbackEligibleError(kind);

  @visibleForTesting
  static List<String> resolveModelCandidates(
    String primaryModel,
    List<String> fallbackModels,
  ) =>
      _resolveModelCandidates(primaryModel, fallbackModels);

  @visibleForTesting
  static List<String> parseFollowUpSuggestions(String raw) =>
      _parseFollowUpSuggestions(raw);

  @visibleForTesting
  static List<String> extractHeuristicFollowUpSuggestions({
    required String lastUserText,
    required String lastAssistantText,
  }) =>
      _extractHeuristicFollowUpSuggestions(
        lastUserText: lastUserText,
        lastAssistantText: lastAssistantText,
      );

  @visibleForTesting
  static List<Map<String, dynamic>> buildCrossEngineApiMessages(
    List<ChatMessage> messages,
  ) =>
      _buildCrossEngineApiMessages(messages);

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
    _concurrencyGuard.clear();
    _streamingRevision.dispose();
    _draftStore.dispose();
    super.dispose();
  }
}
