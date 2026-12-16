part of '../../screens/chat_screen.dart';

class _LiveStreamingBubble extends StatelessWidget {
  const _LiveStreamingBubble({
    required this.provider,
    required this.onOpenInAppUrl,
    required this.onContentUpdated,
  });

  final ChatProvider provider;
  final ValueChanged<String> onOpenInAppUrl;
  final VoidCallback onContentUpdated;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ValueListenableBuilder<int>(
        valueListenable: provider.streamingRevision,
        builder: (context, _, __) {
          onContentUpdated();
          final reasoning = provider.streamingReasoning;
          final text = provider.streamingText;
          if (reasoning.isEmpty && text.isEmpty) {
            return const SizedBox.shrink();
          }
          return Padding(
            key: const ValueKey('live-streaming-bubble'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (reasoning.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: ReasoningTextPanel(
                      text: reasoning,
                      isStreaming: true,
                    ),
                  ),
                if (text.isNotEmpty)
                  StreamingText(
                    text: text,
                    isStreaming: true,
                    onOpenInAppUrl: onOpenInAppUrl,
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.originalIndex,
    this.leadingTools = const [],
    this.leadingReasonings = const [],
    required this.toolOutputs,
    this.toolDurations = const {},
    required this.showRegenerate,
    required this.onRegenerate,
    required this.onOpenBrowser,
    this.onEditUser,
    this.onFork,
    this.onSpeak,
    this.onOpenPreviewTarget,
    this.onOpenInAppUrl,
    this.onRequestHtmlFix,
  });

  final ChatMessage message;
  final int originalIndex;
  final List<ToolUseContent> leadingTools;
  final List<String> leadingReasonings;
  final Map<String, String> toolOutputs;
  final Map<String, int> toolDurations;
  final bool showRegenerate;
  final VoidCallback onRegenerate;
  final VoidCallback onOpenBrowser;
  final ValueChanged<String>? onEditUser;
  final VoidCallback? onFork;
  final ValueChanged<String>? onSpeak;
  final ValueChanged<ReplyPreviewTarget>? onOpenPreviewTarget;
  final ValueChanged<String>? onOpenInAppUrl;
  final void Function(String htmlCode, String errorSummary)? onRequestHtmlFix;

  static String _formatCompactTokens(int count) {
    if (count >= 1000000) {
      return '${(count / 1000000).toStringAsFixed(1)}M';
    }
    if (count >= 1000) {
      return '${(count / 1000).toStringAsFixed(1)}k';
    }
    return '$count';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isUser = message.role == 'user';

    if (isUser) {
      final bubblePalette = AppBubblePalette.of(context);
      final imageBlocks = message.content.whereType<ImageContent>().toList();
      final userText = message.textContent.trim();

      return LayoutBuilder(
        builder: (context, constraints) {
          final maxBubble = constraints.maxWidth.isFinite
              ? constraints.maxWidth * 0.82
              : MediaQuery.of(context).size.width * 0.82;
          return Align(
            alignment: Alignment.centerRight,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  key: const ValueKey('user-message-bubble'),
                  constraints: BoxConstraints(maxWidth: maxBubble),
                  margin: const EdgeInsets.only(top: 6, bottom: 2),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: bubblePalette.userBubble,
                    border: Border.all(color: bubblePalette.userBubbleBorder),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(18),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(4),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (imageBlocks.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(
                            bottom: userText.isNotEmpty ? 8 : 0,
                          ),
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (var i = 0; i < imageBlocks.length; i++)
                                _UserImageAttachmentThumb(
                                  key: ValueKey(
                                    'user-image-attachment-$originalIndex-$i',
                                  ),
                                  image: imageBlocks[i],
                                ),
                            ],
                          ),
                        ),
                      if (userText.isNotEmpty)
                        Theme(
                          data: theme.copyWith(
                            textSelectionTheme: TextSelectionThemeData(
                              cursorColor: bubblePalette.selectionHandleColor,
                              selectionColor: bubblePalette.selectionColor,
                              selectionHandleColor:
                                  bubblePalette.selectionHandleColor,
                            ),
                          ),
                          child: SelectableText(
                            userText,
                            style: TextStyle(
                              color: bubblePalette.userBubbleText,
                              height: 1.45,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (userText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          key: ValueKey('user-copy-$originalIndex'),
                          tooltip: '复制',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 28,
                            height: 28,
                          ),
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 14,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.65),
                          ),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: userText));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('已复制'),
                                duration: Duration(seconds: 1),
                              ),
                            );
                          },
                        ),
                        if (onEditUser != null)
                          IconButton(
                            key: ValueKey('user-edit-$originalIndex'),
                            tooltip: '编辑重发',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                              width: 28,
                              height: 28,
                            ),
                            icon: Icon(
                              Icons.edit_outlined,
                              size: 14,
                              color:
                                  cs.onSurfaceVariant.withValues(alpha: 0.65),
                            ),
                            onPressed: () => onEditUser!(userText),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    final textBlocks = message.content.whereType<TextContent>().toList();
    final bodyText = textBlocks.map((t) => t.text).join('\n\n').trim();

    if (message.isSystemNotice && bodyText.isNotEmpty) {
      final isErrorNotice =
          message.hasAssistantError || bodyText.startsWith('⚠️');
      if (isErrorNotice) {
        final displayText =
            bodyText.replaceFirst(RegExp(r'^⚠️\s*'), '').trim();
        return Container(
          key: const ValueKey('system-error-notice'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          decoration: BoxDecoration(
            color: AppColors.statusRed.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(AppRadii.m),
            border: Border.all(
              color: AppColors.statusRed.withValues(alpha: 0.28),
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.error_outline_rounded,
                  size: 17,
                  color: AppColors.statusRed,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SelectableText(
                  displayText.isEmpty ? bodyText : displayText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurface,
                    height: 1.45,
                  ),
                ),
              ),
              if (showRegenerate) ...[
                const SizedBox(width: 6),
                TextButton(
                  key: const ValueKey('system-error-retry-button'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: onRegenerate,
                  child: const Text('重试'),
                ),
              ],
            ],
          ),
        );
      }
      return Center(
        child: Container(
          key: const ValueKey('system-info-notice'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 14,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  bodyText,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final toolBlocks = <ToolUseContent>[
      ...leadingTools,
      ...message.content.whereType<ToolUseContent>(),
    ];
    final reasoning = <String>[
      ...leadingReasonings.where((s) => s.trim().isNotEmpty),
      ...textBlocks
          .map((t) => (t.reasoningContent ?? '').trim())
          .where((s) => s.isNotEmpty),
    ].join('\n\n');
    final collapseTools =
        (toolBlocks.length >= 2 || (leadingTools.isNotEmpty && toolBlocks.isNotEmpty)) &&
            toolBlocks.every((t) => toolOutputs.containsKey(t.id));

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (reasoning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ReasoningTextPanel(
                text: reasoning,
                compactCollapsed: true,
              ),
            ),
          if (collapseTools)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _ToolStepGroup(
                toolBlocks: toolBlocks,
                toolOutputs: toolOutputs,
                toolDurations: toolDurations,
                onOpenBrowser: onOpenBrowser,
              ),
            )
          else
            for (final toolUse in toolBlocks)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ToolCallCard(
                      toolUse: toolUse,
                      toolOutput: toolOutputs[toolUse.id],
                      durationMs: toolDurations[toolUse.id],
                    ),
                    if (toolUse.name == 'browser')
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: onOpenBrowser,
                          icon: const Icon(Icons.open_in_new_rounded, size: 15),
                          label: const Text('查看实时浏览器'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          if (bodyText.isNotEmpty)
            SelectionArea(
              child: StreamingText(
                text: bodyText,
                onOpenInAppUrl: onOpenInAppUrl,
                onRequestHtmlFix: onRequestHtmlFix,
                onOpenFullResponse: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FullResponseScreen(text: bodyText),
                    ),
                  );
                },
              ),
            ),
          if (bodyText.isNotEmpty && onOpenPreviewTarget != null)
            Builder(builder: (_) {
              final targets = extractReplyPreviewTargets(bodyText);
              if (targets.isEmpty) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final target in targets)
                      ActionChip(
                        key: ValueKey('reply-preview-chip-${target.label}'),
                        visualDensity: VisualDensity.compact,
                        avatar: Icon(
                          target.isLocalHtml
                              ? Icons.preview_rounded
                              : Icons.open_in_browser_rounded,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                        label: Text(
                          target.isLocalHtml
                              ? '预览 ${target.label}'
                              : '打开 ${target.label}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        onPressed: () => onOpenPreviewTarget!(target),
                      ),
                  ],
                ),
              );
            }),
          if (bodyText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 2,
                runSpacing: 2,
                children: [
                  IconButton(
                    tooltip: '复制',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    icon: Icon(
                      Icons.copy_rounded,
                      size: 16,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: bodyText));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已复制'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                  if (onSpeak != null)
                    IconButton(
                      key: ValueKey('speak-message-$originalIndex'),
                      tooltip: '离线朗读',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.volume_up_outlined,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () => onSpeak!(bodyText),
                    ),
                  if (onFork != null)
                    IconButton(
                      key: ValueKey('fork-message-$originalIndex'),
                      tooltip: '从此处分支',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.call_split_rounded,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: onFork,
                    ),
                  if (showRegenerate)
                    IconButton(
                      tooltip: '重新生成',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.refresh_rounded,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: onRegenerate,
                    ),
                  if (message.outputTokens != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text(
                        '${_formatCompactTokens(message.inputTokens ?? 0)}↑ ${_formatCompactTokens(message.outputTokens!)}↓ tok',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.mutedText,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Auto-collapsed summary for completed multi-tool turns (>= 2 finished tools).
/// Keeps any generated images immediately visible even while collapsed.

class _UserImageAttachmentThumb extends StatefulWidget {
  const _UserImageAttachmentThumb({
    super.key,
    required this.image,
  });

  final ImageContent image;

  @override
  State<_UserImageAttachmentThumb> createState() =>
      _UserImageAttachmentThumbState();
}

class _UserImageAttachmentThumbState extends State<_UserImageAttachmentThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(_UserImageAttachmentThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.data != widget.image.data) {
      _decode();
    }
  }

  void _decode() {
    try {
      final raw = widget.image.data.trim();
      final payload = raw.contains(',') ? raw.split(',').last : raw;
      _bytes = base64Decode(payload);
    } catch (_) {
      _bytes = null;
    }
  }

  void _openFullPreview(BuildContext context, Uint8List bytes) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          children: [
            Center(
              child: InteractiveViewer(
                minScale: 0.6,
                maxScale: 4.0,
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
            Positioned(
              top: 12,
              right: 12,
              child: SafeArea(
                child: IconButton.filled(
                  tooltip: '关闭',
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black54,
                    foregroundColor: Colors.white,
                  ),
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    final cs = Theme.of(context).colorScheme;
    if (bytes == null || bytes.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.image_outlined, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                widget.image.filename?.isNotEmpty == true
                    ? widget.image.filename!
                    : '图片附件',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }

    return GestureDetector(
      onTap: () => _openFullPreview(context, bytes),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: 200,
            maxHeight: 160,
          ),
          child: Image.memory(
            bytes,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              color: cs.surfaceContainerHighest,
              child: const Icon(Icons.broken_image_outlined, size: 22),
            ),
          ),
        ),
      ),
    );
  }
}

