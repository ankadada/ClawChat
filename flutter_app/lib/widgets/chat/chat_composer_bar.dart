part of '../../screens/chat_screen.dart';

extension _ChatComposerBar on _ChatScreenState {
  static const Duration _draftSaveDebounceDuration =
      Duration(milliseconds: 300);

  void _scheduleDebouncedDraftSave(
    ChatProvider provider,
    String sessionId,
    String text,
  ) {
    if (_pendingDraftSessionId != null && _pendingDraftSessionId != sessionId) {
      _flushPendingDraftSave();
    }
    _pendingDraftSessionId = sessionId;
    _pendingDraftText = text;
    _pendingDraftSaver = provider.saveDraft;
    _draftSaveDebounce?.cancel();
    _draftSaveDebounce = Timer(_draftSaveDebounceDuration, () {
      _flushPendingDraftSave();
    });
  }

  void _flushPendingDraftSave() {
    _draftSaveDebounce?.cancel();
    _draftSaveDebounce = null;
    final sid = _pendingDraftSessionId;
    final text = _pendingDraftText;
    final saver = _pendingDraftSaver;
    _pendingDraftSessionId = null;
    _pendingDraftText = null;
    _pendingDraftSaver = null;
    if (sid != null && text != null && saver != null) {
      saver(sid, text);
    }
  }

  Future<void> _openFullscreenComposer(
    BuildContext context,
    ChatProvider provider,
    double contextUsageRatio,
  ) async {
    unawaited(HapticsService.instance.tap());
    final shouldSend = await showFullscreenComposerSheet(
      context: context,
      controller: _inputController,
      contextUsageRatio: contextUsageRatio,
      isRunning: provider.isRunning,
      onChanged: (value) {
        final sid = provider.currentSessionId;
        if (sid != null) {
          _scheduleDebouncedDraftSave(provider, sid, value);
        }
      },
    );
    _flushPendingDraftSave();
    if (shouldSend && mounted) {
      unawaited(HapticsService.instance.tap());
      await _send(provider);
    }
  }

  Widget _buildComposer(
    BuildContext context,
    ChatProvider provider,
    ColorScheme cs,
  ) {
    final currentSid = provider.currentSessionId;
    if (_pendingDraftSessionId != null && _pendingDraftSessionId != currentSid) {
      _flushPendingDraftSave();
    }
    final attachments = provider.pendingAttachments;
    final queuedText = provider.currentQueuedMessage;
    final currentText = _inputController.text;
    final trimmedInput = currentText.trim();
    final hasMessages = provider.currentSession?.messages.isNotEmpty == true;
    final contextUsageRatio =
        provider.estimateContextBreakdown().budgetUsageRatio;
    final isWideScreen = MediaQuery.sizeOf(context).width >= 600;
    final suggestions = provider.currentFollowUpSuggestions;
    final showSuggestions = !provider.isRunning &&
        suggestions.isNotEmpty &&
        trimmedInput.isEmpty &&
        attachments.isEmpty &&
        (queuedText == null || queuedText.isEmpty) &&
        !_recordingVoice &&
        !_listeningSystemSpeech &&
        !_transcribingVoice;
    final showSlashHints = trimmedInput.startsWith('/') &&
        !trimmedInput.contains(' ') &&
        (provider.prefs.imageGenModel.isNotEmpty ||
            provider.prefs.videoGenModel.isNotEmpty);
    final hasStt = provider.prefs.sttModel.isNotEmpty;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isVoiceActive =
        _recordingVoice || _listeningSystemSpeech || _transcribingVoice;
    final canSendIdle = trimmedInput.isNotEmpty || attachments.isNotEmpty;
    final isMultiLine = currentText.contains('\n');

    final capsuleBg = isDark
        ? cs.surfaceContainerHigh
        : cs.surfaceContainerHigh.withValues(alpha: 0.72);
    final capsuleBorder = _inputFocus.hasFocus
        ? cs.primary.withValues(alpha: 0.7)
        : cs.outlineVariant.withValues(alpha: 0.85);
    final innerBtnBg =
        isDark ? cs.surfaceContainerHighest : cs.surface;

    return SafeArea(
      top: false,
      child: Container(
        padding: EdgeInsets.fromLTRB(
          isWideScreen ? 20 : 12,
          8,
          isWideScreen ? 20 : 12,
          10,
        ),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLowest,
          border: Border(
            top: BorderSide(
              color: cs.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
        ),
        child: Center(
          widthFactor: 1.0,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isWideScreen ? 840 : double.infinity,
            ),
            child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AnimatedSize(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.bottomCenter,
              child: showSuggestions
                  ? Padding(
                      key: const ValueKey('composer-followup-suggestions'),
                      padding: const EdgeInsets.only(bottom: 8),
                      child: suggestions.length == 1
                          ? _buildFollowUpPill(
                              context,
                              provider: provider,
                              cs: cs,
                              isDark: isDark,
                              text: suggestions.first,
                              index: 0,
                              fullWidth: true,
                            )
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (var i = 0; i < suggestions.length; i++)
                                    Padding(
                                      padding: EdgeInsets.only(
                                        right:
                                            i == suggestions.length - 1 ? 0 : 8,
                                      ),
                                      child: _buildFollowUpPill(
                                        context,
                                        provider: provider,
                                        cs: cs,
                                        isDark: isDark,
                                        text: suggestions[i],
                                        index: i,
                                        fullWidth: false,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                    )
                  : const SizedBox.shrink(),
            ),
            if (queuedText != null && queuedText.isNotEmpty)
              Container(
                key: const ValueKey('queued-message-banner'),
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                decoration: BoxDecoration(
                  color: cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppRadii.s),
                  border: Border.all(color: cs.outlineVariant),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.schedule_rounded,
                      size: 15,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '排队中：$queuedText',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('queued-steer-button'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 30),
                      ),
                      onPressed: () => provider.steerWithQueuedMessage(),
                      child: const Text('立即插话'),
                    ),
                    IconButton(
                      tooltip: '取消排队',
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 30, minHeight: 30),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () => provider.clearQueuedMessage(),
                    ),
                  ],
                ),
              ),
            if (showSlashHints)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (provider.prefs.imageGenModel.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(Icons.image_outlined, size: 15),
                        label: const Text('/image 直出图片'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          _inputController.text = '/image ';
                          _inputController.selection =
                              const TextSelection.collapsed(offset: 7);
                          _inputFocus.requestFocus();
                        },
                      ),
                    if (provider.prefs.videoGenModel.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(
                          Icons.movie_creation_outlined,
                          size: 15,
                        ),
                        label: const Text('/video 直出视频'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          _inputController.text = '/video ';
                          _inputController.selection =
                              const TextSelection.collapsed(offset: 7);
                          _inputFocus.requestFocus();
                        },
                      ),
                  ],
                ),
              ),
            if (attachments.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < attachments.length; i++)
                      InputChip(
                        avatar: Icon(
                          attachments[i].content is ImageContent
                              ? Icons.image_outlined
                              : Icons.insert_drive_file_outlined,
                          size: 16,
                        ),
                        label: Text(
                          attachments[i].inputText.isNotEmpty
                              ? attachments[i].inputText.split('\n').first
                              : '附件 ${i + 1}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onDeleted: () => provider.removeAttachmentAt(i),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Builder(
                    builder: (ctx) {
                      final isPlan = provider.agentMode == AgentMode.plan;
                      final pillBg = isPlan
                          ? AppColors.statusAmber.withValues(alpha: 0.16)
                          : cs.surfaceContainerHigh.withValues(alpha: 0.65);
                      final pillBorder = isPlan
                          ? AppColors.statusAmber.withValues(alpha: 0.65)
                          : cs.outlineVariant.withValues(alpha: 0.7);
                      final pillFg = isPlan
                          ? (isDark
                              ? const Color(0xFFFFD166)
                              : const Color(0xFFB45309))
                          : cs.onSurfaceVariant;
                      return Tooltip(
                        message: isPlan
                            ? '当前为 Plan 只读规划模式，已拦截写入与执行，点击切回 Action 模式'
                            : '当前为 Action 执行模式，点击切换至只读 Plan 规划模式',
                        child: InkWell(
                          key: const ValueKey('composer-agent-mode-toggle'),
                          borderRadius: BorderRadius.circular(999),
                          onTap: () {
                            unawaited(HapticsService.instance.tap());
                            provider.setAgentMode(
                              isPlan ? AgentMode.action : AgentMode.plan,
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: pillBg,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(color: pillBorder, width: 0.9),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isPlan
                                      ? Icons.architecture_rounded
                                      : Icons.bolt_rounded,
                                  size: 13,
                                  color: pillFg,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  isPlan ? 'Plan 只读' : 'Action',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: pillFg,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                  if (provider.agentMode == AgentMode.plan) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '只读规划模式 · 写入与执行已拦截',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.85),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            AnimatedContainer(
              key: const ValueKey('composer-capsule'),
              duration: const Duration(milliseconds: 140),
              constraints: const BoxConstraints(minHeight: 50),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              decoration: BoxDecoration(
                color: capsuleBg,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: capsuleBorder, width: 1),
              ),
              child: Row(
                crossAxisAlignment: isMultiLine
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.center,
                children: [
                  GestureDetector(
                    key: const ValueKey('composer-attach-longpress-target'),
                    behavior: HitTestBehavior.translucent,
                    onLongPress: () => _openFullscreenComposer(
                      context,
                      provider,
                      contextUsageRatio,
                    ),
                    child: ComposerContextRing(
                      key: const ValueKey('composer-context-ring'),
                      usageRatio: contextUsageRatio,
                      size: 38,
                      strokeWidth: 2.5,
                      child: SizedBox(
                        width: 38,
                        height: 38,
                        child: Material(
                          color: innerBtnBg,
                          shape: const CircleBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: IconButton(
                            key: const ValueKey('composer-attach-button'),
                            tooltip: '添加附件（长按全屏编辑）',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                              width: 38,
                              height: 38,
                            ),
                            icon: Icon(
                              Icons.add_rounded,
                              size: 20,
                              color: provider.isRunning
                                  ? cs.onSurface.withValues(alpha: 0.35)
                                  : cs.onSurfaceVariant,
                            ),
                            onPressed: provider.isRunning
                                ? null
                                : () => _pickAttachment(provider),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: ComposerFieldMarker(
                      child: TextField(
                        controller: _inputController,
                        focusNode: _inputFocus,
                        minLines: 1,
                        maxLines: isWideScreen ? 8 : 5,
                        textAlignVertical: TextAlignVertical.center,
                        textInputAction: TextInputAction.newline,
                        strutStyle: const StrutStyle(
                          fontSize: 15,
                          height: 1.3,
                          forceStrutHeight: true,
                        ),
                        style: TextStyle(
                          fontSize: 15,
                          height: 1.3,
                          color: cs.onSurface,
                        ),
                        onChanged: (value) {
                          final sid = provider.currentSessionId;
                          if (sid != null) {
                            _scheduleDebouncedDraftSave(provider, sid, value);
                          }
                        },
                        decoration: InputDecoration(
                          isCollapsed: true,
                          filled: false,
                          hintText: _recordingVoice
                              ? '正在录音，点击停止...'
                              : (_listeningSystemSpeech
                                  ? '请说话，正在识别...'
                                  : (provider.isRunning
                                      ? '可输入下一条排队...'
                                      : (hasMessages
                                          ? '继续聊一聊...'
                                          : '给 Agent 下达任务...'))),
                          hintMaxLines: 1,
                          hintStyle: TextStyle(
                            fontSize: 15,
                            height: 1.3,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.78),
                            overflow: TextOverflow.ellipsis,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 9,
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                        ),
                      ),
                    ),
                  ),
                  if (isMultiLine && isWideScreen) ...[
                    SizedBox(
                      width: 34,
                      height: 38,
                      child: IconButton(
                        key: const ValueKey('composer-expand-fullscreen-button'),
                        tooltip: '全屏编辑',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 34, height: 38),
                        icon: Icon(
                          Icons.open_in_full_rounded,
                          size: 16,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: () => _openFullscreenComposer(
                          context,
                          provider,
                          contextUsageRatio,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                  ],
                  if (provider.isRunning && trimmedInput.isNotEmpty) ...[
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filledTonal(
                        key: const ValueKey('composer-queue-send-button'),
                        tooltip: '排队发送',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        icon: const Icon(Icons.schedule_send_rounded, size: 18),
                        onPressed: () {
                          _flushPendingDraftSave();
                          unawaited(HapticsService.instance.tap());
                          _send(provider);
                        },
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  if (isVoiceActive)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: Material(
                        color: (_recordingVoice || _listeningSystemSpeech)
                            ? AppColors.statusRed.withValues(alpha: 0.14)
                            : innerBtnBg,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: IconButton(
                          key: const ValueKey('composer-voice-button'),
                          tooltip: _recordingVoice
                              ? '停止录音并转写'
                              : (_listeningSystemSpeech
                                  ? '结束系统语音识别'
                                  : '正在转写...'),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: _transcribingVoice
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: cs.primary,
                                  ),
                                )
                              : const Icon(
                                  Icons.stop_circle_rounded,
                                  size: 20,
                                  color: AppColors.statusRed,
                                ),
                          onPressed: _transcribingVoice
                              ? null
                              : () => _toggleVoiceInput(provider),
                        ),
                      ),
                    )
                  else if (provider.isRunning)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filled(
                        tooltip: '停止',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.statusRed,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.stop_rounded, size: 19),
                        onPressed: provider.cancelAgent,
                      ),
                    )
                  else if (canSendIdle)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filled(
                        key: const ValueKey('composer-send-button'),
                        tooltip: '发送',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                        onPressed: () {
                          _flushPendingDraftSave();
                          unawaited(HapticsService.instance.tap());
                          _send(provider);
                        },
                      ),
                    )
                  else
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: Material(
                        color: innerBtnBg,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: IconButton(
                          key: const ValueKey('composer-voice-button'),
                          tooltip: hasStt ? '语音输入（STT 模型转写）' : '语音输入',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: Icon(
                            Icons.mic_none_rounded,
                            size: 20,
                            color: cs.onSurfaceVariant,
                          ),
                          onPressed: () => _toggleVoiceInput(provider),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
      ),
    );
  }

  Widget _buildFollowUpPill(
    BuildContext context, {
    required ChatProvider provider,
    required ColorScheme cs,
    required bool isDark,
    required String text,
    required int index,
    required bool fullWidth,
  }) {
    final pillColor =
        isDark ? cs.surfaceContainerHigh : cs.surfaceContainerLowest;
    final content = InkWell(
      key: ValueKey('followup-suggestion-$index'),
      borderRadius: BorderRadius.circular(24),
      onTap: () => _applyFollowUpSuggestion(provider, text),
      child: Padding(
        padding: EdgeInsets.fromLTRB(14, 10, fullWidth ? 8 : 14, 10),
        child: Row(
          mainAxisSize: fullWidth ? MainAxisSize.max : MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            if (fullWidth)
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 240),
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
              ),
            if (fullWidth) ...[
              const SizedBox(width: 4),
              InkResponse(
                key: const ValueKey('followup-suggestion-dismiss'),
                radius: 16,
                onTap: () => provider.dismissFollowUpSuggestion(text),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    return Material(
      color: pillColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.75)),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }
}
