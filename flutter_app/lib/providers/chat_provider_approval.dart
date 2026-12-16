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
  if (request.forcePromptOnce &&
      request.preview != null &&
      request.preview!.detail.trim().isNotEmpty) {
    final text = '${request.preview!.title}：${request.preview!.detail}';
    return _redactNotificationText(text, secretValues, maxLength: 180);
  }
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

  @override
  String? _formatPhoneControlOverlayStep(
    String toolName,
    Map<String, dynamic> input,
  ) {
    if (toolName == 'phone_act') {
      final action = (input['action'] as String? ?? '').trim();
      final params = input['params'] is Map
          ? Map<String, dynamic>.from(input['params'] as Map)
          : const <String, dynamic>{};
      switch (action) {
        case 'playMusic':
          final q = (params['query'] as String? ?? '').trim();
          return q.isNotEmpty ? '正在播放「${_clipOverlayLabel(q)}」…' : '正在播放音乐…';
        case 'launchApp':
          final app = (params['appName'] as String? ??
                  params['packageName'] as String? ??
                  '')
              .trim();
          return app.isNotEmpty ? '正在打开 ${_clipOverlayLabel(app)}…' : '正在打开应用…';
        case 'mediaControl':
          return '正在控制媒体播放…';
        case 'openDeepLink':
          return '正在跳转目标应用…';
        case 'mapsNavigate':
          return '正在打开地图导航…';
        default:
          return null;
      }
    }
    if (toolName != 'android_ui') return null;
    final action = (input['action'] as String? ?? '').trim().toLowerCase();
    switch (action) {
      case 'dump':
        return '正在读取屏幕元素…';
      case 'screenshot':
        return '正在截屏识别界面…';
      case 'click':
      case 'long_click':
        final label = (input['text'] as String? ?? '').trim();
        return label.isNotEmpty
            ? '正在点击「${_clipOverlayLabel(label)}」…'
            : '正在点击目标元素…';
      case 'type':
        return '正在输入文本…';
      case 'wait':
        return '正在等待页面加载…';
      case 'scroll':
      case 'swipe':
        return '正在滑动屏幕…';
      case 'global':
        return '正在执行系统导航…';
      case 'request_takeover':
        return '等待你手动处理…';
      default:
        return null;
    }
  }

  static String _clipOverlayLabel(String raw) {
    final clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    return clean.length > 16 ? '${clean.substring(0, 16)}…' : clean;
  }

  int _phoneOverlaySeq = 0;

  @override
  void _updatePhoneAutomationOverlay(
    String sessionId, {
    required bool visible,
    String text = '',
  }) {
    if (!_prefs.allowAccessibilityUi) return;
    final seq = ++_phoneOverlaySeq;
    unawaited(
      NativeBridge.accessibilityAction('overlay_status', {
        'visible': visible,
        'sessionId': sessionId,
        'seq': seq,
        if (text.isNotEmpty) 'text': text,
      }).catchError((_) => const <String, dynamic>{}),
    );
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

  bool _shouldAutoApproveRequest(
    ToolApprovalRequest request,
    _SessionRunState run,
  ) {
    if (request.forcePromptOnce) return false;
    if (request.toolName == 'android_ui' &&
        (request.arguments['action']?.toString().trim().toLowerCase() ==
            'request_takeover')) {
      return true;
    }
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
  bool _drainAutoApprovedQueuedApprovals(
    String sessionId,
    _SessionRunState run,
  ) {
    if (run.pendingApprovals.isEmpty) return false;
    var drained = false;
    final remaining = <PendingToolApproval>[];
    while (run.pendingApprovals.isNotEmpty) {
      final item = run.pendingApprovals.removeFirst();
      if (_shouldAutoApproveRequest(item.request, run)) {
        drained = true;
        _clearApprovalNotification(item);
        if (!item.completer.isCompleted) {
          item.completer.complete(true);
        }
      } else {
        remaining.add(item);
      }
    }
    for (final item in remaining) {
      run.pendingApprovals.addLast(item);
    }
    final nextHead = run.pendingApproval;
    if (drained && nextHead != null && _isAppInBackground) {
      unawaited(_showPendingApprovalNotification(nextHead));
    }
    return drained;
  }

  void _clearApprovalNotification(PendingToolApproval pending) {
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
    if (run == null || run.pendingApprovals.isEmpty) return;
    final pending = run.pendingApprovals.removeFirst();
    if (approved &&
        allowForSession &&
        !pending.request.forcePromptOnce &&
        !_neverSessionApproveTools.contains(pending.toolName)) {
      run.sessionApprovedTools.add(pending.toolName);
    }
    if (approved && allowBashPrefix && pending.toolName == 'bash') {
      final cmd = pending.arguments['command']?.toString() ?? '';
      addAllowedBashPrefix(cmd);
    }
    if (!fromNative) {
      _clearApprovalNotification(pending);
    }
    if (!pending.completer.isCompleted) {
      pending.completer.complete(approved);
    }
    unawaited(HapticsService.instance.tap());
    if (targetId != null) {
      _drainAutoApprovedQueuedApprovals(targetId, run);
    }
    final nextHead = run.pendingApproval;
    if (nextHead != null && _isAppInBackground) {
      unawaited(_showPendingApprovalNotification(nextHead));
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
    final run = _existingRunState(sessionId);
    if (run == null || run.pendingApprovals.isEmpty) return false;
    final head = run.pendingApproval!;
    if (head.sessionId == sessionId && head.approvalId == approvalId) {
      final rememberForSession = approved &&
          !head.request.forcePromptOnce &&
          _prefs.toolApprovalPolicy != PreferencesService.toolApprovalAlways &&
          !_neverSessionApproveTools.contains(head.toolName);
      respondToToolApproval(
        approved,
        allowForSession: rememberForSession,
        sessionId: sessionId,
        fromNative: true,
      );
      return true;
    }

    PendingToolApproval? matched;
    for (final item in run.pendingApprovals) {
      if (item.sessionId == sessionId && item.approvalId == approvalId) {
        matched = item;
        break;
      }
    }
    if (matched == null) return false;
    run.pendingApprovals.remove(matched);
    if (approved &&
        !matched.request.forcePromptOnce &&
        _prefs.toolApprovalPolicy != PreferencesService.toolApprovalAlways &&
        !_neverSessionApproveTools.contains(matched.toolName)) {
      run.sessionApprovedTools.add(matched.toolName);
    }
    if (!matched.completer.isCompleted) {
      matched.completer.complete(approved);
    }
    _drainAutoApprovedQueuedApprovals(sessionId, run);
    _safeNotify();
    return true;
  }

  @override
  void _setPhoneTakeoverPrompt(String? sessionId, PhoneTakeoverPrompt? prompt) {
    final targetId = (sessionId != null && sessionId.isNotEmpty)
        ? sessionId
        : _currentSessionId;
    if (targetId == null) return;
    final run = prompt != null
        ? _runStateFor(targetId)
        : _existingRunState(targetId);
    if (run == null) return;
    if (run.pendingPhoneTakeover?.requestId == prompt?.requestId) return;
    run.pendingPhoneTakeover = prompt;
    if (prompt != null) {
      unawaited(HapticsService.instance.threshold());
      final title = _sessions
              .where((s) => s.id == targetId)
              .firstOrNull
              ?.title ??
          'ClawChat';
      unawaited(
        NativeBridge.updateAgentNotification(
          sessionId: targetId,
          sessionTitle: title,
          status: 'approval',
          previewText: '等待手动接管：${prompt.reason}',
        ).catchError((_) => false),
      );
    }
    _safeNotify();
  }

  @override
  void resolvePhoneTakeover(String decision, {String? sessionId}) {
    final targetId = sessionId ?? _currentSessionId;
    final run = _existingRunState(targetId);
    final pending = run?.pendingPhoneTakeover;
    if (run == null || pending == null) return;
    run.pendingPhoneTakeover = null;
    unawaited(
      NativeBridge.accessibilityAction('takeover_resolve', {
        'requestId': pending.requestId,
        'decision': decision,
      }).catchError((_) => const <String, dynamic>{}),
    );
    _safeNotify();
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
    run.pendingApprovals.addLast(pending);
    unawaited(HapticsService.instance.threshold());
    if (identical(run.pendingApproval, pending)) {
      unawaited(
        NativeBridge.updateAgentNotification(
          sessionId: resolvedSessionId,
          sessionTitle: resolvedSessionTitle,
          status: 'approval',
          toolName: request.toolName,
          previewText: '等待确认执行：${request.toolName}',
        ).catchError((_) => false),
      );
    }
    _safeNotify();
    if (_isAppInBackground && identical(run.pendingApproval, pending)) {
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
    if (!isError &&
        (_existingRunState(session.id)?.silentTaskMode ?? false) &&
        ScheduledTask.isSilentReply(preview)) {
      return;
    }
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
