part of 'chat_provider.dart';

mixin _ChatProviderSessionsMixin on _ChatProviderBase {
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

  @override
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

  @override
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
      if (task.isInQuietHours(current)) {
        await _scheduleService.deferTaskPastQuietHours(task.id, current);
        _syncScheduleTicker();
        continue;
      }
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
    final pendingSlotKey = 'sched:${task.id}';
    final slotToken = _concurrencyGuard.tryReserve(
      pendingSlotKey,
      maxConcurrent: _prefs.maxConcurrentAgents,
      runningSessionIds: _sessionRuns.entries
          .where((e) => e.value.isRunning)
          .map((e) => e.key),
    );
    if (slotToken == null) return null;

    _runningScheduledTaskIds.add(task.id);
    ScheduleRunRecord? record;
    String? sessionId;
    var activeSlotKey = pendingSlotKey;
    var shouldDispatchQueue = false;
    try {
      final session = await createNewSession(
        workspaceId: task.workspaceId ?? _prefs.activeWorkspace.id,
        reuseEmpty: false,
        select: selectOnStart,
      );
      sessionId = session.id;
      _concurrencyGuard.transfer(
        fromKey: pendingSlotKey,
        toSessionId: session.id,
        token: slotToken,
      );
      activeSlotKey = session.id;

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

      final effectivePrompt = task.silentWhenUnchanged
          ? '${task.prompt}\n\n[定时巡检提示：若本次检查无重要变化、无需通知打扰用户，请在回复最开头输出 [SILENT] 并简要说明现状。]'
          : task.prompt;
      final runState = _runStateFor(session.id);
      runState.silentTaskMode = task.silentWhenUnchanged;
      runState.lastRunOutcome = null;
      runState.lastRunOutcomeSummary = null;
      late final SendMessageStatus sendStatus;
      try {
        sendStatus = await _sendMessageInternal(
          effectivePrompt,
          sessionId: session.id,
          preReservedSlotToken: slotToken,
        );
      } finally {
        runState.silentTaskMode = false;
      }

      final run = _existingRunState(session.id);
      final outcome = sendStatus == SendMessageStatus.rejected
          ? SessionRunOutcome.error
          : (run?.lastRunOutcome ??
              (run?.status == AgentStatus.error
                  ? SessionRunOutcome.error
                  : SessionRunOutcome.ok));
      shouldDispatchQueue = outcome == SessionRunOutcome.ok && !_disposed;
      String status;
      String? summary;
      switch (outcome) {
        case SessionRunOutcome.cancelled:
          status = 'cancelled';
          summary = run?.lastRunOutcomeSummary ?? '任务已取消';
        case SessionRunOutcome.interrupted:
          status = 'interrupted';
          summary = run?.lastRunOutcomeSummary ?? '任务被中断';
        case SessionRunOutcome.error:
          status = 'error';
          summary = run?.lastRunOutcomeSummary ?? run?.errorMessage;
        case SessionRunOutcome.quiet:
          status = 'silent';
          summary = run?.lastRunOutcomeSummary ?? '无重要变化，已静默归档';
        case SessionRunOutcome.ok:
          var silentArchive = false;
          for (final msg in session.messages.reversed) {
            if (msg.role == 'assistant' && !msg.isSystemNotice) {
              final text = msg.textContent.trim();
              if (text.isNotEmpty) {
                if (task.silentWhenUnchanged &&
                    ScheduledTask.isSilentReply(text)) {
                  silentArchive = true;
                  summary = ScheduledTask.stripSilentMarker(text);
                  if (summary.isEmpty) summary = '无重要变化，已静默归档';
                } else {
                  summary = text;
                }
                break;
              }
            }
          }
          status = silentArchive ? 'silent' : 'ok';
      }
      await _scheduleService.recordRunFinish(
        record.id,
        status: status,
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
      _concurrencyGuard.release(activeSlotKey, slotToken);
      _runningScheduledTaskIds.remove(task.id);
      if (shouldDispatchQueue && sessionId != null) {
        _dispatchQueuedFollowUp(sessionId);
      }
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
  @override
  WorkspaceMetadata get activeWorkspace => _prefs.activeWorkspace;

  @override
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


  // ── Profile Switching ───────────────────────────────────────────

  void notifyProfilesChanged() {
    unawaited(syncFloatingAssistAppearance());
    _safeNotify();
  }

  Future<void> switchProfile(String profileId, {String? sessionId}) async {
    await _prefs.init();
    final previousId = _prefs.activeProfileId;
    await _prefs.setActiveProfileId(profileId);
    final session = sessionId != null
        ? _sessions.where((s) => s.id == sessionId).firstOrNull
        : currentSession;
    final hasSessionOverride = session != null &&
        (session.modelOverride != null ||
            session.baseUrlOverride != null ||
            session.apiFormatOverride != null);
    if (session != null && (previousId != profileId || hasSessionOverride)) {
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

  @override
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

  @override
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
        _concurrencyGuard.isReserved(sessionId) ||
        pendingApprovalForSession(sessionId) != null) {
      cancelAgent(sessionId: sessionId);
    }
    _sessionRuns.remove(sessionId)?.dispose();
    _queuedMessages.remove(sessionId);
    _queuedAttachments.remove(sessionId);
    _pendingAttachmentsBySession.remove(sessionId);
    _followUpSuggestions.remove(sessionId);
    SessionTodoStore.instance.clearSession(sessionId);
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
        _concurrencyGuard.isReserved(session.id) ||
        pendingApprovalForSession(session.id) != null) {
      cancelAgent(sessionId: session.id);
    }
    final run = _existingRunState(session.id);
    if (run != null) {
      run.runToken++;
      run.errorMessage = null;
      run.status = AgentStatus.idle;
      run.sessionApprovedTools.clear();
    }
    session.messages.clear();
    _queuedMessages.remove(session.id);
    _queuedAttachments.remove(session.id);
    _pendingAttachmentsBySession.remove(session.id);
    _followUpSuggestions.remove(session.id);
    SessionTodoStore.instance.clearSession(session.id);
    session.contextSummary = null;
    session.codexThreadId = null;
    session.inFlightAgentRun = null;
    session.title = '新对话';
    session.userRenamed = false;
    session.updatedAt = DateTime.now();
    await _storage.saveSession(session);
    _safeNotify();
  }

}
