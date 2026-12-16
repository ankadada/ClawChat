part of 'chat_provider.dart';

({String kind, String prompt})? _parseDirectMediaSlashCommand(String raw) =>
    parseDirectMediaSlashCommandHelper(raw);

/// Transcribes a recorded host audio file via the user's configured STT
/// models and removes the temporary cache file afterwards.

bool _isFallbackEligibleError(ProviderErrorKind kind) {
  return kind == ProviderErrorKind.rateLimited ||
      kind == ProviderErrorKind.serverError ||
      kind == ProviderErrorKind.timeout ||
      kind == ProviderErrorKind.networkUnreachable ||
      kind == ProviderErrorKind.offline;
}

/// Resolves deduplicated ordered model candidates: primary followed by any
/// configured fallback models.
List<String> _resolveModelCandidates(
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


mixin _ChatProviderExecutionMixin on _ChatProviderBase {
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

  @override
  Future<SendMessageStatus> sendMessage(
    String text, {
    List<PreparedAttachment>? attachments,
    String? sessionId,
    bool preserveDraft = false,
    void Function(SendMessageStatus status)? onAdmission,
  }) =>
      _sendMessageInternal(
        text,
        attachments: attachments,
        sessionId: sessionId,
        preserveDraft: preserveDraft,
        onAdmission: onAdmission,
      );

  @override
  Future<SendMessageStatus> _sendMessageInternal(
    String text, {
    List<PreparedAttachment>? attachments,
    String? sessionId,
    bool preserveDraft = false,
    void Function(SendMessageStatus status)? onAdmission,
    int? preReservedSlotToken,
  }) async {
    final trimmed = text.trim();
    final peekSessionId = sessionId ?? _currentSessionId;
    final hasSessionPending = peekSessionId != null &&
        (_pendingAttachmentsBySession[peekSessionId]?.isNotEmpty ?? false);
    if (trimmed.isEmpty &&
        (attachments == null || attachments.isEmpty) &&
        !hasSessionPending) {
      onAdmission?.call(SendMessageStatus.rejected);
      return SendMessageStatus.rejected;
    }

    final targetSession = sessionId != null
        ? _sessions.where((s) => s.id == sessionId).firstOrNull
        : (currentSession ?? await createNewSession());
    if (targetSession == null) {
      onAdmission?.call(SendMessageStatus.rejected);
      return SendMessageStatus.rejected;
    }

    final files = attachments ??
        List<PreparedAttachment>.from(
          _pendingAttachmentsBySession[targetSession.id] ?? const [],
        );
    if (trimmed.isEmpty && files.isEmpty) {
      onAdmission?.call(SendMessageStatus.rejected);
      return SendMessageStatus.rejected;
    }
    if (_isSpeaking) {
      unawaited(stopSpeaking());
    }

    _followUpSuggestions.remove(targetSession.id);

    final ownsPreReserved = preReservedSlotToken != null &&
        _concurrencyGuard.owns(targetSession.id, preReservedSlotToken);
    if (isSessionRunning(targetSession.id) ||
        (!ownsPreReserved && _concurrencyGuard.isReserved(targetSession.id))) {
      if (trimmed.isNotEmpty || files.isNotEmpty) {
        queueMessage(
          trimmed,
          attachments: files,
          sessionId: targetSession.id,
        );
        if (attachments == null && files.isNotEmpty) {
          _pendingAttachmentsBySession.remove(targetSession.id);
        }
        onAdmission?.call(SendMessageStatus.queued);
        if (!preserveDraft) {
          await saveDraft(targetSession.id, '');
        }
        _safeNotify();
        return SendMessageStatus.queued;
      }
      onAdmission?.call(SendMessageStatus.rejected);
      return SendMessageStatus.rejected;
    }

    final directMedia = files.isEmpty
        ? _parseDirectMediaSlashCommand(trimmed)
        : null;
    if (directMedia != null) {
      final toolName = directMedia.kind == 'video'
          ? 'generate_video'
          : 'generate_image';
      final modeDeny = ToolPolicy(agentMode: _prefs.agentMode).denyFor(
        ToolApprovalRequest(
          toolName: toolName,
          arguments: {'prompt': directMedia.prompt},
          risk: ToolRisk.safe,
          operationId: 'direct_media_preflight',
        ),
        isMutating: true,
      );
      if (modeDeny != null) {
        final run = _runStateFor(targetSession.id);
        run.errorMessage = null;
        run.lastRunOutcome = SessionRunOutcome.error;
        run.lastRunOutcomeSummary = modeDeny.message;
        targetSession.messages.add(ChatMessage(
          role: 'user',
          content: [TextContent(trimmed)],
        ));
        if (!targetSession.userRenamed &&
            targetSession.messages.where((m) => m.role == 'user').length == 1) {
          targetSession.autoTitle();
        }
        targetSession.messages.add(ChatMessage(
          role: 'assistant',
          content: [TextContent('🔒 ${modeDeny.message}')],
          isSystemNotice: true,
        ));
        targetSession.updatedAt = DateTime.now();
        onAdmission?.call(SendMessageStatus.accepted);
        if (!preserveDraft) {
          await saveDraft(targetSession.id, '');
        }
        await _storage.saveSession(targetSession);
        _safeNotify();
        return SendMessageStatus.accepted;
      }

      int? ownedSlotToken;
      if (!ownsPreReserved) {
        ownedSlotToken = _concurrencyGuard.tryReserve(
          targetSession.id,
          maxConcurrent: _prefs.maxConcurrentAgents,
          runningSessionIds: _runningSessionIds(),
        );
        if (ownedSlotToken == null) {
          final run = _runStateFor(targetSession.id);
          run.status = AgentStatus.error;
          run.errorMessage =
              '当前已有 $runningSessionCount 个会话正在运行（上限 ${_prefs.maxConcurrentAgents}），请等待完成或先停止其中一个会话。';
          run.lastRunOutcome = SessionRunOutcome.error;
          run.lastRunOutcomeSummary = run.errorMessage;
          onAdmission?.call(SendMessageStatus.rejected);
          _safeNotify();
          return SendMessageStatus.rejected;
        }
      }

      onAdmission?.call(SendMessageStatus.accepted);
      final preRunState = _runStateFor(targetSession.id);
      final preRunToken = preRunState.runToken;
      var shouldDispatchQueue = false;
      try {
        targetSession.messages.add(ChatMessage(
          role: 'user',
          content: [TextContent(trimmed)],
        ));
        if (!targetSession.userRenamed &&
            targetSession.messages.where((m) => m.role == 'user').length == 1) {
          targetSession.autoTitle();
        }
        targetSession.updatedAt = DateTime.now();
        if (!preserveDraft) {
          await saveDraft(targetSession.id, '');
        }
        await _storage.saveSession(targetSession);
        _safeNotify();
        if (!_isCurrentDispatch(targetSession.id, preRunState, preRunToken)) {
          return SendMessageStatus.accepted;
        }
        shouldDispatchQueue = await _runDirectMediaCommand(
          targetSession,
          kind: directMedia.kind,
          prompt: directMedia.prompt,
        );
      } finally {
        if (ownedSlotToken != null) {
          _concurrencyGuard.release(targetSession.id, ownedSlotToken);
          if (shouldDispatchQueue) {
            _dispatchQueuedFollowUp(targetSession.id);
          }
        }
      }
      return SendMessageStatus.accepted;
    }

    final profile = _prefs.activeProfile;
    final needsApiKey = profile.apiFormat != ProviderProfile.codexCliFormat ||
        profile.baseUrl.trim().isNotEmpty;
    if (needsApiKey && profile.apiKey.trim().isEmpty) {
      final run = _runStateFor(targetSession.id);
      run.status = AgentStatus.error;
      run.errorMessage = '请先在「设置 → 模型与 API」配置 API Key。';
      run.lastRunOutcome = SessionRunOutcome.error;
      run.lastRunOutcomeSummary = run.errorMessage;
      onAdmission?.call(SendMessageStatus.rejected);
      _safeNotify();
      return SendMessageStatus.rejected;
    }

    int? ownedSlotToken;
    if (!ownsPreReserved) {
      ownedSlotToken = _concurrencyGuard.tryReserve(
        targetSession.id,
        maxConcurrent: _prefs.maxConcurrentAgents,
        runningSessionIds: _runningSessionIds(),
      );
      if (ownedSlotToken == null) {
        final run = _runStateFor(targetSession.id);
        run.status = AgentStatus.error;
        run.errorMessage =
            '当前已有 $runningSessionCount 个会话正在运行（上限 ${_prefs.maxConcurrentAgents}），请等待完成或先停止其中一个会话。';
        run.lastRunOutcome = SessionRunOutcome.error;
        run.lastRunOutcomeSummary = run.errorMessage;
        onAdmission?.call(SendMessageStatus.rejected);
        _safeNotify();
        return SendMessageStatus.rejected;
      }
    }

    onAdmission?.call(SendMessageStatus.accepted);
    final preRunState = _runStateFor(targetSession.id);
    final preRunToken = preRunState.runToken;
    var shouldDispatchQueue = false;
    try {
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
      if (!preserveDraft) {
        await saveDraft(targetSession.id, '');
      }
      await _storage.saveSession(targetSession);
      _safeNotify();

      if (!_isCurrentDispatch(targetSession.id, preRunState, preRunToken)) {
        return SendMessageStatus.accepted;
      }
      final outcome = await _runAgentForSession(targetSession);
      shouldDispatchQueue = outcome == SessionRunOutcome.ok && !_disposed;
    } finally {
      if (ownedSlotToken != null) {
        _concurrencyGuard.release(targetSession.id, ownedSlotToken);
        if (shouldDispatchQueue) {
          _dispatchQueuedFollowUp(targetSession.id);
        }
      }
    }
    return SendMessageStatus.accepted;
  }

  bool _isCurrentDispatch(String sid, _SessionRunState expected, int token) {
    if (_disposed || !_sessions.any((s) => s.id == sid)) return false;
    final cur = _existingRunState(sid);
    return identical(cur, expected) && cur!.runToken == token;
  }

  void _restoreQueuedFollowUpIfEmpty(
    String sessionId,
    String? queuedText,
    List<PreparedAttachment>? queuedAttachments,
  ) {
    if (_disposed || !_sessions.any((s) => s.id == sessionId)) return;
    final hasNewerText = _queuedMessages[sessionId]?.trim().isNotEmpty ?? false;
    final hasNewerFiles = _queuedAttachments[sessionId]?.isNotEmpty ?? false;
    if (hasNewerText || hasNewerFiles) return;
    if (queuedText != null && queuedText.trim().isNotEmpty) {
      _queuedMessages[sessionId] = queuedText;
    }
    if (queuedAttachments != null && queuedAttachments.isNotEmpty) {
      _queuedAttachments[sessionId] = List<PreparedAttachment>.from(
        queuedAttachments,
      );
    }
    _safeNotify();
  }

  @override
  void _dispatchQueuedFollowUp(String sessionId) {
    if (_disposed) return;
    final run = _existingRunState(sessionId);
    if (run == null ||
        run.lastRunOutcome != SessionRunOutcome.ok ||
        isSessionRunning(sessionId) ||
        _concurrencyGuard.isReserved(sessionId)) {
      return;
    }
    final dispatchRunToken = run.runToken;
    final hasQueuedText = _queuedMessages[sessionId]?.trim().isNotEmpty ?? false;
    final hasQueuedFiles = _queuedAttachments[sessionId]?.isNotEmpty ?? false;
    if (!hasQueuedText && !hasQueuedFiles) return;
    final nextQueued = _queuedMessages.remove(sessionId);
    final nextAttachments = _queuedAttachments.remove(sessionId);
    var admitted = false;
    unawaited(_sendMessageInternal(
      nextQueued ?? '',
      attachments: nextAttachments ?? const [],
      sessionId: sessionId,
      preserveDraft: true,
      onAdmission: (status) {
        if (status == SendMessageStatus.accepted ||
            status == SendMessageStatus.queued) {
          admitted = true;
        }
      },
    ).then((status) {
      if (!admitted && status == SendMessageStatus.rejected) {
        _restoreQueuedFollowUpIfEmpty(sessionId, nextQueued, nextAttachments);
      }
    }).catchError((Object e) {
      if (_disposed) return;
      if (!admitted) {
        _restoreQueuedFollowUpIfEmpty(sessionId, nextQueued, nextAttachments);
        return;
      }
      if (_isCurrentDispatch(sessionId, run, dispatchRunToken) &&
          !run.isRunning) {
        run.status = AgentStatus.error;
        run.errorMessage = '自动发送排队消息失败：$e';
        run.lastRunOutcome = SessionRunOutcome.error;
        run.lastRunOutcomeSummary = '$e';
        _safeNotify();
      }
    }));
  }

  Iterable<String> _runningSessionIds() => _sessionRuns.entries
      .where((e) => e.value.isRunning)
      .map((e) => e.key);

  Future<bool> _runDirectMediaCommand(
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
    run.activeTurnAgentMode = _prefs.agentMode;
    run.activeRunAttemptId = toolUseId;
    run.status = AgentStatus.tooling;
    run.activeToolName = toolName;
    run.errorMessage = null;
    run.lastRunOutcome = null;
    run.lastRunOutcomeSummary = null;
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
      if (_disposed || runToken != run.runToken) return false;
      final output = resultPayload.forUser;
      final isErr = output.startsWith('Error:') ||
          resultPayload.metadata['status'] == 'error' ||
          resultPayload.metadata['isError'] == true;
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
      try {
        await _storage.saveSession(session);
      } catch (_) {}
      if (_disposed || runToken != run.runToken) return false;
      if (isErr) {
        run.status = AgentStatus.error;
        run.errorMessage = output;
        run.lastRunOutcome = SessionRunOutcome.error;
        run.lastRunOutcomeSummary = output;
      } else {
        completedNormally = true;
        run.lastRunOutcome = SessionRunOutcome.ok;
        run.lastRunOutcomeSummary = output;
      }
      completionPreview = isErr
          ? '生成失败：$output'
          : (kind == 'video' ? '视频已生成，点击查看' : '图片已生成，点击查看');
    } on ToolExecutionCancelledException {
      if (runToken == run.runToken) {
        run.lastRunOutcome = SessionRunOutcome.cancelled;
        run.lastRunOutcomeSummary = '任务已取消';
      }
    } catch (e) {
      if (!_disposed && runToken == run.runToken) {
        run.errorMessage = '$e';
        run.status = AgentStatus.error;
        run.lastRunOutcome = SessionRunOutcome.error;
        run.lastRunOutcomeSummary = '$e';
        completionPreview = '任务出错：$e';
        session.messages.add(ChatMessage(
          role: 'assistant',
          content: [TextContent('⚠️ $e')],
          isSystemNotice: true,
        ));
        try {
          await _storage.saveSession(session);
        } catch (_) {}
      }
    } finally {
      if (identical(run.activeDirectMediaSignal, signal)) {
        run.activeDirectMediaSignal = null;
      }
      final isCurrentRun = runToken == run.runToken;
      final willRunQueuedFollowUp = completedNormally &&
          !_disposed &&
          isCurrentRun &&
          ((_queuedMessages[session.id]?.trim().isNotEmpty ?? false) ||
              (_queuedAttachments[session.id]?.isNotEmpty ?? false));
      if (isCurrentRun) {
        run.activeToolName = null;
        run.activeTurnAgentMode = null;
        run.activeRunAttemptId = null;
        run.cancelLongToolTimer();
        run.lastNotificationStatusKey = null;
        run.lastNotificationProgressAt = null;
        if (run.status != AgentStatus.error) {
          run.status = AgentStatus.idle;
        }
        _safeNotify();
        if (!willRunQueuedFollowUp &&
            !_disposed &&
            runToken == run.runToken &&
            completionPreview != null) {
          await _notifyBackgroundTaskFinished(
            session,
            preview: completionPreview,
            isError: run.status == AgentStatus.error ||
                completionPreview.startsWith('生成失败') ||
                completionPreview.startsWith('任务出错'),
          );
        }
        try {
          if (runToken == run.runToken) {
            await NativeBridge.stopAgentServiceForSession(session.id);
          }
        } catch (_) {}
      }
    }
    return completedNormally && !_disposed && runToken == run.runToken;
  }

  Future<void> regenerateLastResponse({String? sessionId}) async {
    final session = sessionId != null
        ? _sessions.where((s) => s.id == sessionId).firstOrNull
        : currentSession;
    if (session == null ||
        isSessionRunning(session.id) ||
        _concurrencyGuard.isReserved(session.id)) {
      return;
    }
    if (session.messages.isEmpty) return;
    final slotToken = _concurrencyGuard.tryReserve(
      session.id,
      maxConcurrent: _prefs.maxConcurrentAgents,
      runningSessionIds: _runningSessionIds(),
    );
    if (slotToken == null) {
      final run = _runStateFor(session.id);
      run.status = AgentStatus.error;
      run.errorMessage =
          '当前已有 $runningSessionCount 个会话正在运行（上限 ${_prefs.maxConcurrentAgents}），请等待完成或先停止其中一个会话。';
      _safeNotify();
      return;
    }
    var shouldDispatchQueue = false;
    try {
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
      final outcome = await _runAgentForSession(session);
      shouldDispatchQueue = outcome == SessionRunOutcome.ok && !_disposed;
    } finally {
      _concurrencyGuard.release(session.id, slotToken);
      if (shouldDispatchQueue) {
        _dispatchQueuedFollowUp(session.id);
      }
    }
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

  @override
  void cancelAgent({String? sessionId}) {
    final targetId = sessionId ?? _currentSessionId;
    if (targetId == null) return;
    final run = _existingRunState(targetId);
    if (run == null) return;

    final partialText = run.streamingText;
    final partialReasoning = run.streamingReasoning;
    final cancelledRunAttemptId = run.activeRunAttemptId;
    final wasActive = run.isRunning ||
        _concurrencyGuard.isReserved(targetId) ||
        run.pendingApprovals.isNotEmpty;

    run.runToken++;
    _concurrencyGuard.releaseSession(targetId);
    if (wasActive) {
      run.lastRunOutcome = SessionRunOutcome.cancelled;
      run.lastRunOutcomeSummary = '任务已取消';
    }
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
    run.activeTurnAgentMode = null;
    run.activeRunAttemptId = null;
    _browserService.cancelHumanHandoff(
      sessionId: targetId,
      runId: cancelledRunAttemptId,
    );

    while (run.pendingApprovals.isNotEmpty) {
      final pending = run.pendingApprovals.removeFirst();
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
    final pendingTakeover = run.pendingPhoneTakeover;
    if (pendingTakeover != null) {
      unawaited(
        NativeBridge.accessibilityAction('takeover_resolve', {
          'requestId': pendingTakeover.requestId,
          'decision': 'cancelled',
        }).catchError((_) => const <String, dynamic>{}),
      );
    }
    run.pendingPhoneTakeover = null;
    run.status = AgentStatus.idle;
    run.activeToolName = null;
    if (run.phoneAutomationOverlayActive) {
      run.phoneAutomationOverlayActive = false;
      _updatePhoneAutomationOverlay(targetId, visible: false);
    }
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
}
