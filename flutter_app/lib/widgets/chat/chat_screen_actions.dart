part of '../../screens/chat_screen.dart';

extension _ChatScreenActions on _ChatScreenState {
  void _appendVoiceText(ChatProvider provider, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final existing = _inputController.text;
    final next = existing.trim().isEmpty ? trimmed : '$existing $trimmed';
    _inputController.text = next;
    _inputController.selection = TextSelection.collapsed(offset: next.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, next);
    }
    if (provider.voiceConversationMode && !provider.isRunning) {
      unawaited(_send(provider));
      return;
    }
    _inputFocus.requestFocus();
  }

  void _openPreviewTarget(ReplyPreviewTarget target) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => target.isLocalHtml
            ? BrowserScreen(initialWorkspaceHtmlPath: target.target)
            : BrowserScreen(initialUrl: target.target),
      ),
    );
  }

  void _openInAppUrl(String url) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => BrowserScreen(initialUrl: url)),
    );
  }

  GlobalKey _messageKeyFor(String? sessionId, int originalIndex) {
    if (_messageKeysSessionId != sessionId) {
      _messageKeys.clear();
      _messageKeysSessionId = sessionId;
    }
    return _messageKeys.putIfAbsent(originalIndex, GlobalKey.new);
  }

  void _jumpToMessageIndex(ChatSession session, int originalIndex) {
    final key = _messageKeys[originalIndex];
    final existingCtx = key?.currentContext;
    if (existingCtx != null) {
      Scrollable.ensureVisible(
        existingCtx,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        alignment: 0.1,
      );
      return;
    }
    if (!_scrollController.hasClients) return;
    final visibleIndices = <int>[];
    for (var i = 0; i < session.messages.length; i++) {
      final m = session.messages[i];
      if (m.role == 'user' &&
          m.content.isNotEmpty &&
          m.content.every((c) => c is ToolResultContent)) {
        continue;
      }
      visibleIndices.add(i);
    }
    final pos = visibleIndices.indexOf(originalIndex);
    if (pos < 0 || visibleIndices.isEmpty) return;
    final ratio = pos / math.max(1, visibleIndices.length - 1);
    final targetOffset =
        (_scrollController.position.maxScrollExtent * ratio).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController
        .animateTo(
          targetOffset,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        )
        .then((_) {
      if (!mounted) return;
      final ctx = _messageKeys[originalIndex]?.currentContext;
      if (ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          alignment: 0.1,
        );
      }
    });
  }

  Future<void> _openMessageOutlineSheet(
    ChatProvider provider,
    ChatSession session,
  ) async {
    final selectedIndex = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _MessageOutlineSheet(session: session),
    );
    if (selectedIndex == null || !mounted) return;
    _jumpToMessageIndex(session, selectedIndex);
  }

  Future<void> _exportSessionMarkdown(
    ChatProvider provider,
    ChatSession session,
  ) async {
    final workspace = provider.workspaceForSession(session);
    final markdown = ChatExportService.formatSessionMarkdown(
      session,
      workspaceName: workspace.name,
    );
    await Clipboard.setData(ClipboardData(text: markdown));
    String? savedPath;
    try {
      savedPath = await ChatExportService.saveSessionMarkdownToWorkspace(
        session,
        workspaceRootPath: workspace.rootPath,
        workspaceName: workspace.name,
      );
    } catch (_) {
      // Clipboard export still succeeded even if rootfs write is unavailable.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          savedPath != null
              ? '已导出 Markdown 并复制到剪贴板：$savedPath'
              : '已复制对话 Markdown 到剪贴板',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// Fills a contextual AI follow-up suggestion into the composer so the user
  /// can send immediately or tweak a word before sending.
  void _applyFollowUpSuggestion(ChatProvider provider, String suggestion) {
    final trimmed = suggestion.trim();
    if (trimmed.isEmpty) return;
    _inputController.text = trimmed;
    _inputController.selection = TextSelection.collapsed(offset: trimmed.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, trimmed);
    }
    provider.dismissFollowUpSuggestion();
    _inputFocus.requestFocus();
  }

  Future<void> _forkFromMessage(
    ChatProvider provider,
    String sessionId,
    int messageIndex,
  ) async {
    final forked = await provider.forkSessionFromMessage(
      sessionId,
      messageIndex,
    );
    if (!mounted || forked == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已创建分支「${forked.title}」，原会话保持不变'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _showSttSetupHint(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: '去配置',
          onPressed: () {
            if (!mounted) return;
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const ModelApiSettingsScreen(),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _toggleVoiceInput(ChatProvider provider) async {
    if (_transcribingVoice) return;
    if (_listeningSystemSpeech) {
      await NativeBridge.stopSpeechRecognition();
      return;
    }
    if (_recordingVoice) {
      final opId = _voiceOperationId;
      _voiceOperationId = null;
      _updateState(() {
        _recordingVoice = false;
        _transcribingVoice = true;
      });
      try {
        final path = opId == null ? null : await NativeBridge.stopRecording(opId);
        if (path == null || path.isEmpty) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('未获取到有效录音，请重试')),
            );
          }
          return;
        }
        final result = await provider.transcribeRecordedAudioFile(path);
        if (!mounted) return;
        final text = result.text.trim();
        if (text.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('未识别到语音内容')),
          );
          return;
        }
        _appendVoiceText(provider, text);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('语音转写失败：$e')),
        );
      } finally {
        if (mounted) _updateState(() => _transcribingVoice = false);
      }
      return;
    }

    // 1) Configured STT model -> high-accuracy recording + API transcription.
    if (provider.prefs.sttModel.isNotEmpty) {
      final granted = await NativeBridge.hasAudioPermission();
      if (!granted) {
        await NativeBridge.requestAudioPermission();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请允许麦克风权限后再次点击开始录音')),
        );
        return;
      }
      final opId = _ChatScreenState._uuid.v4();
      try {
        await NativeBridge.startRecording(opId);
        if (!mounted) return;
        _updateState(() {
          _recordingVoice = true;
          _voiceOperationId = opId;
        });
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('无法启动录音：$e')),
        );
      }
      return;
    }

    // 2) No STT model configured -> fall back to Android system speech recognition.
    _updateState(() => _listeningSystemSpeech = true);
    try {
      final recognized =
          (await NativeBridge.startSpeechRecognition(language: 'zh-CN') ?? '')
              .trim();
      if (!mounted) return;
      if (recognized.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未识别到语音内容')),
        );
        return;
      }
      _appendVoiceText(provider, recognized);
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (e.code == 'AUDIO_PERMISSION_REQUIRED') {
        await NativeBridge.requestAudioPermission();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请允许麦克风权限后再次点击语音输入')),
        );
      } else if (e.code == 'SPEECH_UNAVAILABLE') {
        _showSttSetupHint(
          '当前系统未提供语音识别服务，可在「模型与 API」配置语音转写模型（如 whisper-1）',
        );
      } else if (e.code != 'SPEECH_BUSY') {
        _showSttSetupHint(
          '系统语音识别失败（${e.message ?? e.code}），可改用语音转写模型',
        );
      }
    } catch (e) {
      if (!mounted) return;
      _showSttSetupHint('系统语音识别不可用，可在「模型与 API」配置语音转写模型');
    } finally {
      if (mounted) _updateState(() => _listeningSystemSpeech = false);
    }
  }

  void _syncDraftForSession(ChatProvider provider) {
    final sid = provider.currentSessionId;
    if (sid == null) return;
    final rev = provider.composerDraftRevision;
    final sessionChanged = sid != _loadedDraftSessionId;
    final revisionChanged = rev != _loadedDraftRevision;
    if (!sessionChanged && !revisionChanged) return;
    _loadedDraftSessionId = sid;
    _loadedDraftRevision = rev;
    if (sessionChanged) {
      _flushPendingDraftSave();
      _userScrolledUp = false;
      _showScrollToBottomButton = false;
    }
    final draft = provider.draftForSession(sid);
    if (_inputController.text != draft) {
      _syncingInputController = true;
      try {
        _inputController.value = TextEditingValue(
          text: draft,
          selection: TextSelection.collapsed(offset: draft.length),
        );
      } finally {
        _syncingInputController = false;
      }
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final distanceFromBottom =
        notification.metrics.maxScrollExtent - notification.metrics.pixels;
    if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      if (distanceFromBottom > 48) {
        _userScrolledUp = true;
      } else if (distanceFromBottom <= 24) {
        _userScrolledUp = false;
      }
    } else if (notification is ScrollEndNotification) {
      if (distanceFromBottom <= 24) {
        _userScrolledUp = false;
      }
    }
    final shouldShowBtn = _userScrolledUp && distanceFromBottom > 120;
    if (shouldShowBtn != _showScrollToBottomButton && mounted) {
      _updateState(() => _showScrollToBottomButton = shouldShowBtn);
    }
    return false;
  }

  void _followStreamingBottom() {
    if (_userScrolledUp || _streamingScrollScheduled || !mounted) return;
    _streamingScrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _streamingScrollScheduled = false;
      if (!mounted || _userScrolledUp || !_scrollController.hasClients) return;
      final pos = _scrollController.position;
      if (pos.maxScrollExtent > pos.pixels) {
        _scrollController.jumpTo(pos.maxScrollExtent);
      }
    });
  }

  void _scrollToBottom({bool resetUserScroll = true}) {
    if (resetUserScroll) {
      _userScrolledUp = false;
      if (_showScrollToBottomButton && mounted) {
        _updateState(() => _showScrollToBottomButton = false);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userScrolledUp || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  void _editUserMessage(ChatProvider provider, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _inputController.text = trimmed;
    _inputController.selection =
        TextSelection.collapsed(offset: trimmed.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, trimmed);
    }
    _inputFocus.requestFocus();
  }

  Future<void> _send(
    ChatProvider provider, [
    String? presetText,
    String? targetSessionId,
  ]) async {
    final isPreset = presetText != null;
    final text = presetText ?? _inputController.text;
    if (text.trim().isEmpty &&
        (isPreset || provider.pendingAttachments.isEmpty)) {
      return;
    }
    if (!isPreset) {
      _flushPendingDraftSave();
    }
    final sentText = text;
    var clearedOnAdmission = false;
    final status = await provider.sendMessage(
      text,
      attachments: isPreset ? const [] : null,
      sessionId: targetSessionId,
      preserveDraft: isPreset,
      onAdmission: (admitted) {
        if (admitted == SendMessageStatus.accepted ||
            admitted == SendMessageStatus.queued) {
          if (!isPreset &&
              mounted &&
              _inputController.text == sentText) {
            _inputController.clear();
            clearedOnAdmission = true;
          }
          _scrollToBottom(resetUserScroll: true);
        }
      },
    );
    if (!clearedOnAdmission &&
        !isPreset &&
        (status == SendMessageStatus.accepted ||
            status == SendMessageStatus.queued) &&
        mounted &&
        _inputController.text == sentText) {
      _inputController.clear();
    }
    if ((status == SendMessageStatus.accepted ||
            status == SendMessageStatus.queued) &&
        !_userScrolledUp) {
      _followStreamingBottom();
    }
  }

  /// Opens the structured cross-engine handoff sheet and, upon confirmation,
  /// switches the active profile to the selected opposite-engine profile and
  /// sends the bounded handoff context prompt to continue work seamlessly.
  Future<void> _openEngineHandoff(
    ChatProvider provider,
    ChatSession session,
  ) async {
    if (provider.isRunning) return;
    final originSessionId = session.id;
    final currentFormat =
        session.apiFormatOverride ?? provider.activeProfile.apiFormat;
    final sourceEngine = HandoffEngineKind.fromApiFormat(currentFormat);
    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: sourceEngine,
      activeTodos: SessionTodoStore.instance.getForSession(originSessionId),
    );
    final selection = await EngineHandoffSheet.show(
      context,
      packet: packet,
      availableProfiles: provider.profiles,
    );
    if (selection == null || !mounted) return;
    await provider.switchProfile(
      selection.targetProfile.id,
      sessionId: originSessionId,
    );
    if (!mounted) return;
    await _send(
      provider,
      selection.handoffPrompt,
      originSessionId,
    );
  }

  /// Sends captured sandboxed HTML preview runtime errors and the HTML snippet
  /// back to the active session so the AI can produce a fixed version.
  Future<void> _requestHtmlFix(
    ChatProvider provider,
    String htmlCode,
    String errorSummary,
  ) async {
    final originSessionId = provider.currentSessionId;
    final trimmedErrors = errorSummary.trim();
    final boundedHtml = htmlCode.length > 6000
        ? '${htmlCode.substring(0, 6000)}\n<!-- ...[truncated] -->'
        : htmlCode;
    final prompt = StringBuffer()
      ..writeln('上面的 HTML 预览运行时出现以下错误，请定位原因并直接给出修复后的完整 HTML 代码：')
      ..writeln()
      ..writeln('错误信息：')
      ..writeln('```text')
      ..writeln(trimmedErrors.isEmpty ? '渲染或脚本运行异常' : trimmedErrors)
      ..writeln('```')
      ..writeln()
      ..writeln('当前 HTML 片段：')
      ..writeln('```html')
      ..writeln(boundedHtml)
      ..write('```');
    await _send(provider, prompt.toString(), originSessionId);
  }

  Future<void> _pickAttachment(ChatProvider provider) async {
    try {
      final files = await FileAttachmentService.pickFiles(allowMultiple: true);
      if (files.isEmpty) return;
      final prepared = <PreparedAttachment>[];
      final failures = <String>[];
      var workspaceFallbackCount = 0;
      for (final file in files) {
        try {
          final result = await FileAttachmentService
              .prepareForMessageWithWorkspaceFallback(file);
          prepared.add(result.attachment);
          if (result.importedToWorkspaceFallback) {
            workspaceFallbackCount++;
          }
        } catch (e) {
          failures.add('${file.name}：$e');
        }
      }
      if (prepared.isNotEmpty) {
        provider.addAttachments(prepared);
      }
      if (!mounted) return;
      if (failures.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('部分附件读取失败：${failures.join('；')}')),
        );
      } else if (workspaceFallbackCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              workspaceFallbackCount == 1
                  ? '文本文件较大或非 UTF-8，已自动导入工作区供 Agent 读取分析'
                  : '$workspaceFallbackCount 个较大或非 UTF-8 文本文件已自动导入工作区供 Agent 读取分析',
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('附件读取失败：$e')),
      );
    }
  }

}
