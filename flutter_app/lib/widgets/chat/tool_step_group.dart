part of '../../screens/chat_screen.dart';

class _ToolStepGroup extends StatefulWidget {
  const _ToolStepGroup({
    required this.toolBlocks,
    required this.toolOutputs,
    this.toolDurations = const {},
    required this.onOpenBrowser,
  });

  final List<ToolUseContent> toolBlocks;
  final Map<String, String> toolOutputs;
  final Map<String, int> toolDurations;
  final VoidCallback onOpenBrowser;

  @override
  State<_ToolStepGroup> createState() => _ToolStepGroupState();
}

class _ToolStepGroupState extends State<_ToolStepGroup> {
  bool _expanded = false;

  static String _shortToolName(String name) {
    return switch (name) {
      'codex_bash' => 'bash',
      'codex_file_change' => 'file_change',
      'codex_web_search' => 'web_search',
      _ => name,
    };
  }

  bool get _hasError {
    for (final tool in widget.toolBlocks) {
      final out = (widget.toolOutputs[tool.id] ?? '').trimLeft();
      if (out.startsWith('Error:') ||
          out.startsWith('error:') ||
          out.contains('"error":')) {
        return true;
      }
    }
    return false;
  }

  List<ToolResultImage> get _inlineGeneratedImages {
    final seen = <String>{};
    final result = <ToolResultImage>[];
    for (final tool in widget.toolBlocks) {
      if (tool.name != 'generate_image') continue;
      final out = widget.toolOutputs[tool.id];
      if (out == null || out.isEmpty) continue;
      for (final img in extractToolResultImages(out)) {
        if (seen.add(img.value)) {
          result.add(img);
        }
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final uniqueNames = <String>[];
    for (final tool in widget.toolBlocks) {
      final label = _shortToolName(tool.name);
      if (!uniqueNames.contains(label)) {
        uniqueNames.add(label);
      }
    }
    final summaryTools = uniqueNames.length <= 3
        ? uniqueNames.join(' · ')
        : '${uniqueNames.take(3).join(' · ')} 等';
    final hasError = _hasError;
    final inlineImages = _inlineGeneratedImages;
    var totalDurationMs = 0;
    var hasAnyDuration = false;
    for (final tool in widget.toolBlocks) {
      final ms = widget.toolDurations[tool.id];
      if (ms != null) {
        totalDurationMs += ms;
        hasAnyDuration = true;
      }
    }
    final durationSuffix =
        hasAnyDuration ? ' · ${formatToolDuration(totalDurationMs)}' : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Material(
          color: isDark
              ? theme.colorScheme.surfaceContainerHigh
              : theme.colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('collapsed-tool-steps'),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    hasError
                        ? Icons.error_outline_rounded
                        : Icons.check_circle_outline_rounded,
                    size: 16,
                    color: hasError
                        ? theme.colorScheme.error
                        : AppColors.statusGreen,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已完成 ${widget.toolBlocks.length} 步操作 · $summaryTools$durationSuffix',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (!_expanded && inlineImages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final image in inlineImages)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: WorkspaceImagePreview(image: image),
                  ),
              ],
            ),
          ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final toolUse in widget.toolBlocks)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ToolCallCard(
                          toolUse: toolUse,
                          toolOutput: widget.toolOutputs[toolUse.id],
                          durationMs: widget.toolDurations[toolUse.id],
                        ),
                        if (toolUse.name == 'browser')
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: widget.onOpenBrowser,
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 15,
                              ),
                              label: const Text('查看实时浏览器'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

