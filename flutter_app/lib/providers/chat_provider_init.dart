part of 'chat_provider.dart';

mixin _ChatProviderInitMixin on _ChatProviderBase {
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
        if (sessionId == AppUpdateService.updateKeepAliveSessionId) {
          AppUpdateDownloadManager.instance.cancelActive();
          return;
        }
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
        if (sessionId == AppUpdateService.updateKeepAliveSessionId) return;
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
          () => CodexCliRunner(
                mountStorage: _prefs.mountSharedStorage,
                agentMode: _prefs.agentMode,
              ),
      agentModeProvider: () => _prefs.agentMode,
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
      final images = req.effectiveScreenImages;
      final attachments = images.isNotEmpty
          ? <PreparedAttachment>[
              for (var i = 0; i < images.length; i++)
                PreparedAttachment(
                  content: ImageContent(
                    data: images[i],
                    mediaType: req.screenImageMime,
                    filename: images.length > 1
                        ? 'floating_screen_${i + 1}.jpg'
                        : 'floating_screen.jpg',
                  ),
                  inputText: '',
                  includeAsContentBlock: true,
                ),
            ]
          : null;
      await sendMessage(
        userText,
        sessionId: session.id,
        attachments: attachments,
      );
    }
  }

  /// Creates a clean ClawChat session seeded with a floating overlay Q&A
  /// conversation so the user can keep following up with full tools/history
  /// seamlessly.
  Future<ChatSession> handleFloatingAssistHandoff(
    FloatingAssistHandoff handoff,
  ) async {
    final session = await createNewSession(reuseEmpty: true, select: true);
    List<ImageContent> buildScreenImages() {
      final imgs = handoff.effectiveScreenImages;
      return [
        for (var i = 0; i < imgs.length; i++)
          ImageContent(
            data: imgs[i],
            mediaType: handoff.screenImageMime,
            filename: imgs.length > 1
                ? 'floating_screen_${i + 1}.jpg'
                : 'floating_screen.jpg',
          ),
      ];
    }

    if (handoff.history.length > 2) {
      final screenLimit = handoff.isLongContext
          ? FloatingAssistPromptBuilder.maxLongScreenContextChars
          : FloatingAssistPromptBuilder.maxScreenContextChars;
      final previewLimit = handoff.isLongContext ? 2400 : 1200;
      final screen = FloatingAssistPromptBuilder.clipScreenText(
        handoff.screenText,
        maxChars: screenLimit,
      );
      final preview = screen.length > previewLimit
          ? '${screen.substring(0, previewLimit)}\n…（已截断）'
          : screen;
      final pkgSuffix = handoff.packageName.isNotEmpty
          ? '（来源：${handoff.packageName}）'
          : '';
      var attachedPreview = false;
      var attachedImage = false;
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
          final imgs = !attachedImage ? buildScreenImages() : const <ImageContent>[];
          if (imgs.isNotEmpty) {
            attachedImage = true;
            session.messages.add(
              ChatMessage.userContent([TextContent(content), ...imgs]),
            );
          } else {
            session.messages.add(ChatMessage.user(content));
          }
        }
      }
    } else {
      final userText =
          FloatingAssistPromptBuilder.buildHandoffUserMessage(handoff);
      final imgs = buildScreenImages();
      session.messages.add(
        imgs.isNotEmpty
            ? ChatMessage.userContent([TextContent(userText), ...imgs])
            : ChatMessage.user(userText),
      );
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

  @override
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

}
