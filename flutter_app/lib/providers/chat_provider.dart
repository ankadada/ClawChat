import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../constants.dart';
import '../models/agent_state.dart';
import '../models/chat_models.dart';
import '../models/provider_profile.dart';
import '../models/workspace.dart';
import '../services/agent_service.dart';
import '../services/browser_service.dart';
import '../services/codex_cli_service.dart';
import '../services/codex_tool_bridge.dart';
import '../services/context_manager.dart';
import '../services/draft_store.dart';
import '../services/file_attachment_service.dart';
import '../services/llm_service.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/privacy_filter.dart';
import '../services/provider_error_classifier.dart';
import '../services/session_storage.dart';
import '../services/shared_content.dart';
import '../services/skill_service.dart';
import '../services/stream_flush_scheduler.dart';
import '../services/tools/media_tools.dart';
import '../services/tools/tool_policy.dart';
import '../services/tools/tool_registry.dart';
import '../services/tools/untrusted_data_policy.dart';

export '../models/agent_state.dart' show AgentStatus, QueuedMessage;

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

/// Lean, single-responsibility state coordinator for ClawChat.
///
/// Owns local sessions, active agent run streaming/cancellation, tool approval,
/// workspaces, drafts, skills, and the shared live WebView [BrowserService].
class ChatProvider extends ChangeNotifier {
  static const Uuid _uuid = Uuid();

  final PreferencesService _prefs;
  final SessionStorage _storage;
  final SkillService _skillService;
  final BrowserService _browserService;
  final DraftStore _draftStore;
  final ContextManager _contextManager;
  final CodexCliRunner Function() _codexRunnerFactory;

  List<ChatSession> _sessions = [];
  String? _currentSessionId;
  bool _initialized = false;
  bool _disposed = false;

  AgentStatus _agentStatus = AgentStatus.idle;
  String? _errorMessage;
  String _streamingText = '';
  String _streamingReasoning = '';
  String? _activeToolName;

  AgentService? _activeAgent;
  LlmService? _activeLlm;
  CodexCliRunner? _activeCodexRunner;
  ToolCancellationSignal? _activeDirectMediaSignal;
  int _activeRunToken = 0;
  String? _activeRunSessionId;

  PendingToolApproval? _pendingApproval;
  final Set<String> _sessionApprovedTools = {};
  Map<String, String> _drafts = {};
  final Map<String, String> _queuedMessages = {};
  List<PreparedAttachment> _pendingAttachments = [];
  bool _accessibilityServiceEnabled = false;
  bool _isAppInBackground = false;
  DateTime? _lastNotificationProgressAt;
  String? _lastNotificationStatusKey;

  final StreamFlushScheduler _streamFlusher = StreamFlushScheduler();

  ChatProvider({
    PreferencesService? prefs,
    SessionStorage? storage,
    SkillService? skillService,
    BrowserService? browserService,
    DraftStore? draftStore,
    ContextManager? contextManager,
    CodexCliRunner Function()? codexRunnerFactory,
  })  : _prefs = prefs ?? PreferencesService(),
        _storage = storage ?? SessionStorage(),
        _skillService = skillService ?? SkillService(prefs: prefs),
        _browserService = browserService ?? BrowserService.instance,
        _draftStore = draftStore ?? DraftStore(),
        _contextManager = contextManager ?? ContextManager(),
        _codexRunnerFactory = codexRunnerFactory ?? CodexCliRunner.new;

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

  AgentStatus get agentStatus => _agentStatus;
  bool get isRunning =>
      _agentStatus == AgentStatus.thinking ||
      _agentStatus == AgentStatus.streaming ||
      _agentStatus == AgentStatus.tooling;
  String? get errorMessage => _errorMessage;
  String get streamingText => _streamingText;
  String get streamingReasoning => _streamingReasoning;
  String? get activeToolName => _activeToolName;
  PendingToolApproval? get pendingApproval => _pendingApproval;

  AgentRunRecoveryMarker? get currentInterruptedAgentRun =>
      currentSession?.inFlightAgentRun;

  List<PreparedAttachment> get pendingAttachments =>
      List.unmodifiable(_pendingAttachments);

  bool get isAccessibilityServiceEnabled => _accessibilityServiceEnabled;
  bool get isAppInBackground => _isAppInBackground;

  /// Updates whether the Flutter app is currently backgrounded/hidden.
  ///
  /// Used to surface Android notifications for pending tool approvals and
  /// completed background agent/media tasks without spamming the user while
  /// they are actively viewing the chat.
  void setAppInBackground(bool inBackground) {
    if (_isAppInBackground == inBackground) return;
    _isAppInBackground = inBackground;
    final pending = _pendingApproval;
    if (inBackground && pending != null && !pending.completer.isCompleted) {
      unawaited(_showPendingApprovalNotification(pending));
    }
  }

  // ── Providers & Models ──────────────────────────────────────────

  List<ProviderProfile> get profiles => _prefs.profiles;
  ProviderProfile get activeProfile => _prefs.activeProfile;
  bool get hasConfiguredApiKey => _prefs.activeProfile.apiKey.trim().isNotEmpty;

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

    await refreshAccessibilityStatus();
    _bindNativeCallbacks();

    _initialized = true;
    _safeNotify();
  }

  void _bindNativeCallbacks() {
    try {
      NativeBridge.setAgentStopRequestedHandler(({String? sessionId}) {
        if (_disposed) return;
        if (sessionId == null || sessionId == _activeRunSessionId) {
          cancelAgent();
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
      NativeBridge.setShareIntentHandler(_handleIncomingShare);
    } catch (_) {
      // Safe on host tests where platform channels are absent.
    }
  }

  Future<void> _handleIncomingShare(SharedContent content) async {
    final text = content.text.trim();
    if (text.isNotEmpty) {
      final sid = currentSession?.id;
      if (sid != null) {
        final existing = draftForSession(sid);
        final combined = existing.isEmpty ? text : '$existing\n$text';
        await saveDraft(sid, combined);
      }
    }
    for (final image in content.images) {
      try {
        final prepared = await FileAttachmentService.prepareForMessage(
          PlatformFile(name: image.name, size: image.size, path: image.path),
        );
        _pendingAttachments = [..._pendingAttachments, prepared];
      } catch (_) {}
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
    if (session.id == _activeRunSessionId) return false;
    if (session.codexThreadId != null || session.inFlightAgentRun != null) {
      return false;
    }
    if (session.modelOverride != null ||
        session.baseUrlOverride != null ||
        session.apiFormatOverride != null ||
        session.systemPrompt != null) {
      return false;
    }
    if (!allowDraft && (_drafts[session.id] ?? '').trim().isNotEmpty) {
      return false;
    }
    return true;
  }

  Future<ChatSession> createNewSession({
    String? workspaceId,
    bool reuseEmpty = true,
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
        _errorMessage = null;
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
        _sessionApprovedTools.clear();
        _errorMessage = null;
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
    _currentSessionId = session.id;
    _sessionApprovedTools.clear();
    _errorMessage = null;
    await _storage.saveSession(session);
    _safeNotify();
    return session;
  }

  void selectSession(String sessionId) {
    if (_sessions.any((s) => s.id == sessionId)) {
      _currentSessionId = sessionId;
      _sessionApprovedTools.clear();
      _errorMessage = null;
      _safeNotify();
    }
  }

  Future<void> renameSession(String sessionId, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    final idx = _sessions.indexWhere((s) => s.id == sessionId);
    if (idx < 0) return;
    _sessions[idx].title = trimmed;
    _sessions[idx].updatedAt = DateTime.now();
    await _storage.saveSession(_sessions[idx]);
    _safeNotify();
  }

  Future<void> deleteSession(String sessionId) async {
    if (_activeRunSessionId == sessionId) {
      cancelAgent();
    }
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
    if (_activeRunSessionId == session.id) cancelAgent();
    session.messages.clear();
    session.contextSummary = null;
    session.codexThreadId = null;
    session.inFlightAgentRun = null;
    session.title = '新对话';
    session.updatedAt = DateTime.now();
    _errorMessage = null;
    await _storage.saveSession(session);
    _safeNotify();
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

  Future<void> clearAllDrafts() async {
    _drafts.clear();
    await _draftStore.clear();
    _safeNotify();
  }

  void addAttachments(List<PreparedAttachment> attachments) {
    if (attachments.isEmpty) return;
    _pendingAttachments = [..._pendingAttachments, ...attachments];
    _safeNotify();
  }

  void removeAttachmentAt(int index) {
    if (index < 0 || index >= _pendingAttachments.length) return;
    final next = List<PreparedAttachment>.from(_pendingAttachments)
      ..removeAt(index);
    _pendingAttachments = next;
    _safeNotify();
  }

  void clearAttachments() {
    if (_pendingAttachments.isEmpty) return;
    _pendingAttachments = [];
    _safeNotify();
  }

  // ── Tool Approval ───────────────────────────────────────────────

  void respondToToolApproval(
    bool approved, {
    bool allowForSession = false,
    bool fromNative = false,
  }) {
    final pending = _pendingApproval;
    if (pending == null) return;
    _pendingApproval = null;
    if (approved && allowForSession) {
      _sessionApprovedTools.add(pending.toolName);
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
    final pending = _pendingApproval;
    if (pending == null) return false;
    if (pending.sessionId != sessionId || pending.approvalId != approvalId) {
      return false;
    }
    respondToToolApproval(approved, fromNative: true);
    return true;
  }

  Future<bool> _requestToolApproval(
    ToolApprovalRequest request, {
    String? sessionId,
    String? sessionTitle,
  }) async {
    final policyMode = _prefs.toolApprovalPolicy;
    if (policyMode == PreferencesService.toolApprovalAuto &&
        request.risk != ToolRisk.dangerous) {
      return true;
    }
    if (policyMode == PreferencesService.toolApprovalSessionFirst &&
        _sessionApprovedTools.contains(request.toolName) &&
        request.toolName != 'phone_send') {
      return true;
    }

    final resolvedSessionId =
        sessionId ?? _activeRunSessionId ?? _currentSessionId ?? 'default';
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
    _pendingApproval = pending;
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
    required int runToken,
    required String status,
    String previewText = '',
    String? toolName,
    bool throttle = false,
  }) {
    if (_disposed ||
        runToken != _activeRunToken ||
        _activeRunSessionId != session.id) {
      return;
    }
    final now = DateTime.now();
    final statusKey = '$status:${toolName ?? ''}';
    if (throttle &&
        _lastNotificationStatusKey == statusKey &&
        _lastNotificationProgressAt != null &&
        now.difference(_lastNotificationProgressAt!) <
            const Duration(milliseconds: 1200)) {
      return;
    }
    _lastNotificationStatusKey = statusKey;
    _lastNotificationProgressAt = now;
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
  }) async {
    if (_disposed || !_isAppInBackground) return;
    final safePreview = _redactNotificationText(
      preview,
      _secretValuesForRedaction(),
      maxLength: 140,
    );
    try {
      await NativeBridge.showAgentCompleteNotification(
        sessionId: session.id,
        sessionTitle: session.title,
        preview: safePreview.isEmpty ? '任务已完成，点击查看' : safePreview,
      );
    } catch (_) {}
  }

  // ── Send & Agent Execution ──────────────────────────────────────

  /// Currently queued follow-up text waiting for the active run in this session.
  String? get currentQueuedMessage =>
      _currentSessionId == null ? null : _queuedMessages[_currentSessionId!];

  /// Queues a follow-up message to be sent automatically once the active run
  /// finishes (or immediately if the user taps "立即插话").
  void queueMessage(String text) {
    final trimmed = text.trim();
    final sid = _currentSessionId;
    if (trimmed.isEmpty || sid == null) return;
    _queuedMessages[sid] = trimmed;
    _safeNotify();
  }

  void clearQueuedMessage([String? sessionId]) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    if (_queuedMessages.remove(sid) != null) {
      _safeNotify();
    }
  }

  /// Interrupts the current in-flight run and immediately sends the queued
  /// message for the active session.
  Future<void> steerWithQueuedMessage() async {
    final sid = _currentSessionId;
    if (sid == null) return;
    final queued = _queuedMessages.remove(sid);
    if (queued == null || queued.trim().isEmpty) return;
    if (isRunning) {
      cancelAgent();
      await Future<void>.delayed(Duration.zero);
    }
    if (_disposed) return;
    await sendMessage(queued);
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
  }) async {
    final trimmed = text.trim();
    final files = attachments ?? _pendingAttachments;
    if (trimmed.isEmpty && files.isEmpty) return;
    if (isRunning) {
      if (trimmed.isNotEmpty) {
        queueMessage(trimmed);
        final sid = _currentSessionId;
        if (sid != null) {
          await saveDraft(sid, '');
        }
      }
      return;
    }

    final session = currentSession ?? await createNewSession();
    final directMedia = files.isEmpty
        ? parseDirectMediaSlashCommand(trimmed)
        : null;
    if (directMedia != null) {
      session.messages.add(ChatMessage(
        role: 'user',
        content: [TextContent(trimmed)],
      ));
      if (session.messages.where((m) => m.role == 'user').length == 1) {
        session.autoTitle();
      }
      session.updatedAt = DateTime.now();
      await saveDraft(session.id, '');
      await _storage.saveSession(session);
      _safeNotify();
      await _runDirectMediaCommand(
        session,
        kind: directMedia.kind,
        prompt: directMedia.prompt,
      );
      return;
    }

    final profile = _prefs.activeProfile;
    final needsApiKey = profile.apiFormat != ProviderProfile.codexCliFormat ||
        profile.baseUrl.trim().isNotEmpty;
    if (needsApiKey && profile.apiKey.trim().isEmpty) {
      _agentStatus = AgentStatus.error;
      _errorMessage = '请先在「设置 → 模型与 API」配置 API Key。';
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
    session.messages.add(userMessage);
    if (session.messages.where((m) => m.role == 'user').length == 1) {
      session.autoTitle();
    }
    session.updatedAt = DateTime.now();

    _pendingAttachments = [];
    await saveDraft(session.id, '');
    await _storage.saveSession(session);
    _safeNotify();

    await _runAgentForSession(session);
  }

  Future<void> _runDirectMediaCommand(
    ChatSession session, {
    required String kind,
    required String prompt,
  }) async {
    final runToken = ++_activeRunToken;
    final toolName = kind == 'video' ? 'generate_video' : 'generate_image';
    final toolUseId = _uuid.v4();
    final signal = ToolCancellationSignal();
    _activeDirectMediaSignal = signal;
    _activeRunSessionId = session.id;
    _agentStatus = AgentStatus.tooling;
    _activeToolName = toolName;
    _errorMessage = null;
    _streamingText = '';
    _streamingReasoning = '';
    _safeNotify();

    final toolInput = <String, dynamic>{'prompt': prompt};
    final tool = kind == 'video'
        ? VideoGenTool(_prefs)
        : ImageGenTool(_prefs);
    final mediaStatusText = kind == 'video' ? '正在生成视频...' : '正在生成图片...';
    _lastNotificationStatusKey = null;
    _lastNotificationProgressAt = null;

    // Protect long-running /image and /video generation with Android
    // ForegroundService + WakeLock so backgrounding won't freeze network I/O.
    try {
      await NativeBridge.startAgentService(
        sessionId: session.id,
        sessionTitle: session.title,
        text: mediaStatusText,
      );
      if (!_disposed && runToken == _activeRunToken) {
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
    try {
      final resultPayload = await tool.executeResultWithOperationAndCancellation(
        toolInput,
        sessionId: session.id,
        operationId: toolUseId,
        cancellationSignal: signal,
      );
      if (_disposed || runToken != _activeRunToken) return;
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
      if (!_disposed && runToken == _activeRunToken) {
        _errorMessage = '$e';
        _agentStatus = AgentStatus.error;
        completionPreview = '任务出错：$e';
        session.messages.add(ChatMessage(
          role: 'assistant',
          content: [TextContent('⚠️ $e')],
          isSystemNotice: true,
        ));
        await _storage.saveSession(session);
      }
    } finally {
      if (identical(_activeDirectMediaSignal, signal)) {
        _activeDirectMediaSignal = null;
      }
      final isCurrentRun = runToken == _activeRunToken;
      if (isCurrentRun) {
        _activeRunSessionId = null;
        _activeToolName = null;
        _lastNotificationStatusKey = null;
        _lastNotificationProgressAt = null;
        if (_agentStatus != AgentStatus.error) {
          _agentStatus = AgentStatus.idle;
        }
        _safeNotify();
      }
      try {
        await NativeBridge.stopAgentServiceForSession(session.id);
      } catch (_) {}
      final willRunQueuedFollowUp = completedNormally &&
          !_disposed &&
          isCurrentRun &&
          (_queuedMessages[session.id]?.trim().isNotEmpty ?? false);
      if (!willRunQueuedFollowUp &&
          !_disposed &&
          isCurrentRun &&
          completionPreview != null) {
        await _notifyBackgroundTaskFinished(
          session,
          preview: completionPreview,
        );
      }
      if (willRunQueuedFollowUp) {
        final nextQueued = _queuedMessages.remove(session.id);
        if (nextQueued != null && nextQueued.trim().isNotEmpty) {
          unawaited(sendMessage(nextQueued));
        }
      }
    }
  }

  Future<void> regenerateLastResponse() async {
    final session = currentSession;
    if (session == null || isRunning) return;
    if (session.messages.isEmpty) return;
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

  void cancelAgent() {
    _activeRunToken++;
    _activeAgent?.cancel();
    _activeLlm?.dispose();
    _activeCodexRunner?.cancel();
    _activeCodexRunner = null;
    _activeDirectMediaSignal?.cancel();
    _activeDirectMediaSignal = null;
    final pending = _pendingApproval;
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
    _pendingApproval = null;
    _agentStatus = AgentStatus.idle;
    _activeToolName = null;
    _streamingText = '';
    _streamingReasoning = '';
    _lastNotificationStatusKey = null;
    _lastNotificationProgressAt = null;
    final sid = _activeRunSessionId;
    _activeRunSessionId = null;
    if (sid != null) {
      unawaited(NativeBridge.stopAgentServiceForSession(sid).catchError((_) => false));
      final session = _sessions.where((s) => s.id == sid).firstOrNull;
      if (session != null && session.inFlightAgentRun != null) {
        session.inFlightAgentRun = null;
        unawaited(_storage.saveSession(session).catchError((_) {}));
      }
    }
    _safeNotify();
  }

  Future<void> _runAgentForSession(ChatSession session) async {
    final runToken = ++_activeRunToken;
    final runAttemptId = _uuid.v4();
    _activeRunSessionId = session.id;
    _agentStatus = AgentStatus.thinking;
    _errorMessage = null;
    _streamingText = '';
    _streamingReasoning = '';
    _activeToolName = null;
    _lastNotificationStatusKey = null;
    _lastNotificationProgressAt = null;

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
    final model = (session.modelOverride?.isNotEmpty == true)
        ? session.modelOverride!
        : profile.model;

    final tools = ToolRegistry.withDefaults(
      prefs: _prefs,
      skillService: _skillService,
      browserService: _browserService,
    );

    final policy = ToolPolicy(
      approvalRequiredFor: switch (_prefs.toolApprovalPolicy) {
        PreferencesService.toolApprovalAlways => const {
            ToolRisk.moderate,
            ToolRisk.dangerous,
          },
        PreferencesService.toolApprovalAuto => const {ToolRisk.dangerous},
        _ => const {ToolRisk.moderate, ToolRisk.dangerous},
      },
      onApprovalRequired: (request) => _requestToolApproval(
        request,
        sessionId: session.id,
        sessionTitle: session.title,
      ),
      deniedToolNames: _prefs.deniedToolNames,
      bashCommandDenyPatterns: _prefs.bashCommandDenyPatterns,
    );

    CodexToolBridge? codexBridge;
    Stream<AgentEvent> eventStream;

    if (isCodexCli) {
      final runner = _codexRunnerFactory();
      _activeCodexRunner = runner;
      final prompt = _buildCodexPrompt(session);
      final workspaceRoot = workspaceForSession(session).rootPath;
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
        model: model,
        apiKey: profile.apiKey,
        baseUrl: baseUrl,
        thinkingBudget: profile.thinkingBudget,
        cwd: workspaceRoot,
        threadId: session.codexThreadId,
        envVars: _prefs.envVars,
        toolBridge: codexBridge,
        onThreadId: (tid) {
          if (_disposed || runToken != _activeRunToken) return;
          session.codexThreadId = tid;
          unawaited(_storage.saveSession(session).catchError((_) {}));
        },
      );
    } else {
      final llmConfig = LlmConfig(
        apiKey: profile.apiKey,
        baseUrl: baseUrl,
        model: model,
        format: apiFormat,
        maxTokens: profile.maxTokens,
        thinkingBudget: profile.thinkingBudget,
        temperature: profile.temperature,
      );

      final llm = LlmService(llmConfig);

      final agent = AgentService(
        llm: llm,
        tools: tools,
        policy: policy,
        skillService: _skillService,
      );
      _activeLlm = llm;
      _activeAgent = agent;

      final systemPrompt = (session.systemPrompt?.trim().isNotEmpty == true)
          ? session.systemPrompt!
          : (_prefs.systemPrompt?.trim().isNotEmpty == true
              ? _prefs.systemPrompt!
              : AppConstants.defaultSystemPrompt);

      final apiMessages = buildCrossEngineApiMessages(session.messages);
      eventStream = agent.run(
        messages: apiMessages,
        systemPrompt: systemPrompt,
        maxIterations: _prefs.agentMaxIterations,
        sessionId: session.id,
        runAttemptId: runAttemptId,
        envVars: _prefs.envVars,
        memoryEnabled: _prefs.memoryEnabled,
        historyMessages: session.messages,
      );
    }

    // Track per-iteration assistant/tool messages cleanly.
    final currentTurnText = StringBuffer();
    final currentTurnReasoning = StringBuffer();
    final currentTurnToolUses = <ToolUseContent>[];
    final currentTurnToolResults = <ToolResultContent>[];

    Future<void> flushAssistantAndTools() async {
      if (currentTurnText.isNotEmpty || currentTurnToolUses.isNotEmpty) {
        final blocks = <MessageContent>[
          if (currentTurnText.isNotEmpty)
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

    var completedNormally = false;
    var hadError = false;
    try {
      await for (final event in eventStream) {
        if (_disposed || runToken != _activeRunToken) break;

        if (event is AgentThinking) {
          _agentStatus = AgentStatus.thinking;
          _activeToolName = null;
          _pushAgentNotificationProgress(
            session,
            runToken: runToken,
            status: 'thinking',
            previewText: '正在思考…',
          );
          _safeNotify();
        } else if (event is AgentStreamReset) {
          currentTurnText.clear();
          currentTurnReasoning.clear();
          _streamingText = '';
          _streamingReasoning = '';
          _safeNotify();
        } else if (event is AgentReasoningDelta) {
          currentTurnReasoning.write(event.text);
          _streamingReasoning = currentTurnReasoning.toString();
          _agentStatus = AgentStatus.streaming;
          _streamFlusher.schedule(delta: event.text, flush: _safeNotify);
        } else if (event is AgentTextDelta) {
          currentTurnText.write(event.text);
          _streamingText = currentTurnText.toString();
          _agentStatus = AgentStatus.streaming;
          _pushAgentNotificationProgress(
            session,
            runToken: runToken,
            status: 'streaming',
            previewText: _streamingText,
            throttle: true,
          );
          _streamFlusher.schedule(delta: event.text, flush: _safeNotify);
        } else if (event is AgentToolStart) {
          _agentStatus = AgentStatus.tooling;
          _activeToolName = event.toolName;
          currentTurnToolUses.add(ToolUseContent(
            id: event.toolUseId,
            name: event.toolName,
            input: event.input,
          ));
          final startTime = session.inFlightAgentRun?.startedAt ?? DateTime.now();
          session.inFlightAgentRun = AgentRunRecoveryMarker(
            runAttemptId: runAttemptId,
            startedAt: startTime,
            updatedAt: DateTime.now(),
            phase: AgentRunRecoveryPhase.toolInFlight,
          );
          _pushAgentNotificationProgress(
            session,
            runToken: runToken,
            status: 'tooling',
            toolName: event.toolName,
            previewText: _formatToolProgressPreview(event.toolName, event.input),
          );
          _safeNotify();
        } else if (event is AgentToolDone) {
          currentTurnToolResults.add(ToolResultContent(
            toolUseId: event.toolUseId,
            output: event.output,
            isError: event.isError,
            trust: event.metadata['trust']?.toString() ?? ToolResultTrust.trusted,
          ));
          _activeToolName = null;
          _safeNotify();
        } else if (event is AgentIterationDone) {
          await flushAssistantAndTools();
          _streamingText = '';
          _streamingReasoning = '';
          _safeNotify();
        } else if (event is AgentComplete) {
          await flushAssistantAndTools();
          if (session.messages.isNotEmpty &&
              session.messages.last.role == 'assistant') {
            final last = session.messages.last;
            session.messages[session.messages.length - 1] = ChatMessage(
              role: last.role,
              content: last.content,
              timestamp: last.timestamp,
              inputTokens: event.inputTokens,
              outputTokens: event.outputTokens,
              cacheReadInputTokens: event.usage?.cacheReadInputTokens,
              cacheCreationInputTokens: event.usage?.cacheCreationInputTokens,
            );
          }
          _agentStatus = AgentStatus.idle;
          _streamingText = '';
          _streamingReasoning = '';
          _activeToolName = null;
          completedNormally = true;
          _safeNotify();
        } else if (event is AgentError) {
          await flushAssistantAndTools();
          if (isCodexCli && session.codexThreadId != null) {
            final lower = event.message.toLowerCase();
            if (lower.contains('not found') ||
                lower.contains('no rollout') ||
                lower.contains('invalid thread')) {
              session.codexThreadId = null;
            }
          }
          final classified =
              ProviderErrorClassifier.classify(event.cause ?? event.message);
          final hint = classified.retryHint;
          final friendly = classified.kind == ProviderErrorKind.unknown
              ? event.message
              : (hint != null && hint.isNotEmpty
                  ? '${classified.message}（$hint）'
                  : classified.message);
          _errorMessage = friendly;
          _agentStatus = AgentStatus.error;
          hadError = true;
          session.messages.add(ChatMessage(
            role: 'assistant',
            content: [TextContent('⚠️ $friendly')],
            isSystemNotice: true,
          ));
          _streamingText = '';
          _streamingReasoning = '';
          _activeToolName = null;
          _safeNotify();
        }
      }
    } catch (e) {
      if (!_disposed && runToken == _activeRunToken) {
        final classified = ProviderErrorClassifier.classify(e);
        final hint = classified.retryHint;
        _errorMessage = hint != null && hint.isNotEmpty
            ? '${classified.message}（$hint）'
            : classified.message;
        _agentStatus = AgentStatus.error;
        hadError = true;
        _safeNotify();
      }
    } finally {
      _streamFlusher.cancel();
      final isCurrentRun = runToken == _activeRunToken;
      if (isCurrentRun) {
        session.inFlightAgentRun = null;
        await _storage.saveSession(session);
        _activeAgent = null;
        _activeLlm = null;
        _activeCodexRunner = null;
        _activeRunSessionId = null;
        _lastNotificationStatusKey = null;
        _lastNotificationProgressAt = null;
        if (_agentStatus != AgentStatus.error) {
          _agentStatus = AgentStatus.idle;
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
          _currentSessionId == session.id &&
          (_queuedMessages[session.id]?.trim().isNotEmpty ?? false);
      if (!willRunQueuedFollowUp &&
          !_disposed &&
          isCurrentRun &&
          (completedNormally || hadError)) {
        final preview = hadError
            ? '任务出错：${_errorMessage ?? '请打开应用查看详情'}'
            : _latestAssistantCompletionPreview(session);
        await _notifyBackgroundTaskFinished(session, preview: preview);
      }
      if (willRunQueuedFollowUp) {
        final nextQueued = _queuedMessages.remove(session.id);
        if (nextQueued != null && nextQueued.trim().isNotEmpty) {
          unawaited(sendMessage(nextQueued));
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

  @override
  void dispose() {
    _disposed = true;
    _streamFlusher.cancel();
    _activeAgent?.cancel();
    _activeLlm?.dispose();
    _activeCodexRunner?.cancel();
    if (_pendingApproval != null && !_pendingApproval!.completer.isCompleted) {
      _pendingApproval!.completer.complete(false);
    }
    _draftStore.dispose();
    super.dispose();
  }
}
