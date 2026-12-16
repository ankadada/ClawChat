part of '../../screens/chat_screen.dart';

extension _ChatBodySections on _ChatScreenState {
  Widget _buildBackgroundCompleteBanner(
    BuildContext context,
    ChatProvider provider,
    BackgroundSessionNotice notice,
    ColorScheme cs,
  ) {
    final accent = notice.isError ? cs.error : cs.primary;
    final bg = notice.isError
        ? cs.errorContainer.withValues(alpha: 0.55)
        : cs.primaryContainer.withValues(alpha: 0.45);
    return Container(
      key: const ValueKey('chat-background-complete-banner'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accent.withValues(alpha: 0.28),
          width: 0.8,
        ),
      ),
      child: Row(
        children: [
          Icon(
            notice.isError
                ? Icons.error_outline_rounded
                : Icons.check_circle_outline_rounded,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '「${notice.sessionTitle}」${notice.isError ? '任务出错' : '回复已完成'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                if (notice.preview.isNotEmpty)
                  Text(
                    notice.preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          TextButton(
            key: const ValueKey('chat-background-complete-open'),
            onPressed: () => provider.selectSession(notice.sessionId),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 32),
            ),
            child: const Text('查看'),
          ),
          IconButton(
            key: const ValueKey('chat-background-complete-dismiss'),
            tooltip: '关闭提醒',
            onPressed: provider.dismissInAppCompletionNotice,
            icon: Icon(
              Icons.close_rounded,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    ChatProvider provider,
    ColorScheme cs,
  ) {
    final starters = [
      (
        Icons.public_rounded,
        '浏览器自动化',
        '用内置浏览器打开 Hacker News 首页，总结今天最热的 5 条技术话题',
      ),
      (
        Icons.terminal_rounded,
        'Linux 沙箱',
        '检查一下当前 Alpine Linux 环境和 /root/workspace 里的文件',
      ),
      (
        Icons.calendar_today_rounded,
        '手机原生能力',
        '查一下我今天和明天的手机日历日程，以及当前设备电量信息',
      ),
      (
        Icons.touch_app_rounded,
        '无障碍自动化',
        '检查当前 Android 无障碍 UI 自动化是否已开启，如果未开启告诉我如何启用',
      ),
    ];

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => _inputFocus.unfocus(),
      child: Center(
        child: SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: Column(
              children: [
                const ClawBrandMark(size: 50),
                const SizedBox(height: 10),
                Text(
                  '口袋本地 Agent',
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  'Alpine Linux · 内置浏览器 · Android 原生自动化',
                  textAlign: TextAlign.center,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: AppColors.mutedText),
                ),
                if (!provider.hasConfiguredApiKey) ...[
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const ModelApiSettingsScreen(),
                        ),
                      );
                    },
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('先配置模型 API Key'),
                  ),
                ],
                const SizedBox(height: 14),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final twoCols = constraints.maxWidth >= 380;
                    final cardWidth = twoCols
                        ? (constraints.maxWidth - 8) / 2
                        : constraints.maxWidth;
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final item in starters)
                          SizedBox(
                            width: cardWidth,
                            child: InkWell(
                              onTap: () => _send(provider, item.$3),
                              borderRadius: BorderRadius.circular(AppRadii.m),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.surfaceContainerLow,
                                  borderRadius:
                                      BorderRadius.circular(AppRadii.m),
                                  border: Border.all(color: cs.outlineVariant),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(top: 1),
                                      child: Icon(
                                        item.$1,
                                        size: 17,
                                        color: cs.primary,
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.$2,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 13,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            item.$3,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              color: AppColors.mutedText,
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
                      ],
                    );
                  },
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const BrowserScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.public_rounded, size: 15),
                      label: const Text('内置浏览器'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () async {
                        final reference = await Navigator.push<String>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => WorkspaceBrowserScreen(
                              workspace: provider.activeWorkspace,
                            ),
                          ),
                        );
                        if (reference != null && reference.trim().isNotEmpty) {
                          await provider.appendToCurrentDraft(reference);
                          if (mounted) {
                            _inputFocus.requestFocus();
                          }
                        }
                      },
                      icon: const Icon(Icons.folder_outlined, size: 15),
                      label: const Text('工作区'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const TerminalScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.terminal_rounded, size: 15),
                      label: const Text('Linux 终端'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageList(
    BuildContext context,
    ChatProvider provider,
    List<ChatMessage> messages,
  ) {
    // Map tool_use_id -> output & duration for pairing inline ToolCallCards.
    final toolOutputs = <String, String>{};
    final toolDurations = <String, int>{};
    for (final msg in messages) {
      for (final block in msg.content) {
        if (block is ToolResultContent) {
          toolOutputs[block.toolUseId] = block.output;
          if (block.durationMs != null) {
            toolDurations[block.toolUseId] = block.durationMs!;
          }
        }
      }
    }

    // Filter out pure tool_result user carrier messages (already shown on
    // ToolCallCard) and coalesce consecutive completed tool-only assistant
    // steps into the following assistant reply so multi-iteration tool runs
    // fold cleanly into one quiet summary row.
    final visible = <({
      ChatMessage message,
      int originalIndex,
      List<ToolUseContent> leadingTools,
      List<String> leadingReasonings,
    })>[];
    final pendingCompletedTools = <ToolUseContent>[];
    final pendingLeadingReasonings = <String>[];
    int? pendingToolsFirstIndex;
    ChatMessage? pendingToolsAnchor;

    void flushPendingToolsStandalone() {
      if (pendingCompletedTools.isEmpty || pendingToolsAnchor == null) return;
      visible.add((
        message: ChatMessage(
          role: 'assistant',
          content: List<MessageContent>.from(pendingCompletedTools),
          timestamp: pendingToolsAnchor!.timestamp,
        ),
        originalIndex: pendingToolsFirstIndex ?? 0,
        leadingTools: const [],
        leadingReasonings: List<String>.from(pendingLeadingReasonings),
      ));
      pendingCompletedTools.clear();
      pendingLeadingReasonings.clear();
      pendingToolsFirstIndex = null;
      pendingToolsAnchor = null;
    }

    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      if (m.role == 'user' &&
          m.content.isNotEmpty &&
          m.content.every((c) => c is ToolResultContent)) {
        continue;
      }

      if (m.role == 'assistant' && !m.isSystemNotice) {
        final hasVisibleText = m.content
            .whereType<TextContent>()
            .any((t) => t.text.trim().isNotEmpty);
        final tools = m.content.whereType<ToolUseContent>().toList();
        final allToolsDone = tools.isNotEmpty &&
            tools.every((t) => toolOutputs.containsKey(t.id));

        if (!hasVisibleText && allToolsDone) {
          pendingToolsFirstIndex ??= i;
          pendingToolsAnchor ??= m;
          pendingCompletedTools.addAll(tools);
          for (final block in m.content.whereType<TextContent>()) {
            final r = (block.reasoningContent ?? '').trim();
            if (r.isNotEmpty) pendingLeadingReasonings.add(r);
          }
          continue;
        }

        visible.add((
          message: m,
          originalIndex: i,
          leadingTools: List<ToolUseContent>.from(pendingCompletedTools),
          leadingReasonings: List<String>.from(pendingLeadingReasonings),
        ));
        pendingCompletedTools.clear();
        pendingLeadingReasonings.clear();
        pendingToolsFirstIndex = null;
        pendingToolsAnchor = null;
        continue;
      }

      flushPendingToolsStandalone();
      visible.add((
        message: m,
        originalIndex: i,
        leadingTools: const [],
        leadingReasonings: const [],
      ));
    }
    flushPendingToolsStandalone();

    // AgentStatusBar already displays active tool execution cleanly, so only
    // render the live streaming bubble when text or reasoning is streaming.
    final showStreamingBubble = provider.isRunning &&
        (provider.streamingText.isNotEmpty ||
            provider.streamingReasoning.isNotEmpty);
    final sessionId = provider.currentSessionId;
    final cs = Theme.of(context).colorScheme;

    return Stack(
      children: [
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => _inputFocus.unfocus(),
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: ListView.builder(
              controller: _scrollController,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 18),
              itemCount: visible.length + (showStreamingBubble ? 1 : 0),
              itemBuilder: (context, index) {
                if (index == visible.length) {
                  return _LiveStreamingBubble(
                    provider: provider,
                    onOpenInAppUrl: _openInAppUrl,
                    onContentUpdated: _followStreamingBottom,
                  );
                }
                final entry = visible[index];
                final msg = entry.message;
                final isLastAssistant =
                    msg.role == 'assistant' && index == visible.length - 1;
                return RepaintBoundary(
                  child: KeyedSubtree(
                    key: _messageKeyFor(sessionId, entry.originalIndex),
                    child: _MessageBubble(
                      message: msg,
                      originalIndex: entry.originalIndex,
                      leadingTools: entry.leadingTools,
                      leadingReasonings: entry.leadingReasonings,
                      toolOutputs: toolOutputs,
                      toolDurations: toolDurations,
                      showRegenerate: isLastAssistant && !provider.isRunning,
                      onRegenerate: provider.regenerateLastResponse,
                      onEditUser: (msg.role == 'user' && !provider.isRunning)
                          ? (text) => _editUserMessage(provider, text)
                          : null,
                      onFork: (sessionId != null &&
                              !msg.isSystemNotice &&
                              !provider.isRunning)
                          ? () => _forkFromMessage(
                                provider,
                                sessionId,
                                entry.originalIndex,
                              )
                          : null,
                      onSpeak: (msg.role == 'assistant' && !msg.isSystemNotice)
                          ? (text) => provider.speakAssistantText(text)
                          : null,
                      onOpenPreviewTarget: _openPreviewTarget,
                      onOpenInAppUrl: _openInAppUrl,
                      onRequestHtmlFix: (htmlCode, errorSummary) =>
                          _requestHtmlFix(provider, htmlCode, errorSummary),
                      onOpenBrowser: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const BrowserScreen(),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        Positioned(
          right: 14,
          bottom: 12,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            transitionBuilder: (child, anim) => ScaleTransition(
              scale: anim,
              child: FadeTransition(opacity: anim, child: child),
            ),
            child: _showScrollToBottomButton
                ? Material(
                    key: const ValueKey('chat-scroll-to-bottom-button'),
                    elevation: 2,
                    color: cs.surfaceContainerHigh,
                    shape: CircleBorder(
                      side: BorderSide(
                        color: cs.outlineVariant.withValues(alpha: 0.8),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: IconButton(
                      tooltip: '回到底部',
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints.tightFor(width: 38, height: 38),
                      icon: Icon(
                        Icons.arrow_downward_rounded,
                        size: 19,
                        color: cs.onSurface,
                      ),
                      onPressed: () => _scrollToBottom(resetUserScroll: true),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }

}
