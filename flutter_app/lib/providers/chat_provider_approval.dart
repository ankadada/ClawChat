part of 'chat_provider.dart';

String _redactNotificationText(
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
String? _formatApprovalNotificationDetail(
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

mixin _ChatProviderApprovalMixin on _ChatProviderBase {
  @override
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



  // ── Tool Approval ───────────────────────────────────────────────

  AgentMode get agentMode => _prefs.agentMode;

  void setAgentMode(AgentMode mode) {
    if (_prefs.agentMode == mode) return;
    _prefs.agentMode = mode;
    _safeNotify();
  }

  static const Set<String> _neverSessionApproveTools = {'phone_send'};
  static const Set<String> _sandboxAutoProtectedTools = {
    'phone_send',
    'android_ui',
  };

  @override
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

  @override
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
  @override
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

  @override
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

  @override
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
    final detail = _formatApprovalNotificationDetail(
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

  @override
  Map<String, String> _secretValuesForRedaction() {
    final secrets = <String, String>{..._prefs.envVars};
    final activeKey = _prefs.activeProfile.apiKey.trim();
    if (activeKey.isNotEmpty) {
      secrets['_active_api_key'] = activeKey;
    }
    return secrets;
  }

  @override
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

  @override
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

  @override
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

}
