import 'package:flutter/material.dart';

import '../l10n/app_strings.dart';
import 'streaming_text.dart';

class ReasoningTextPanel extends StatefulWidget {
  static const int autoCollapseThreshold = 4000;
  static const int collapsedPreviewCharacters = 1600;
  static const int expandedRenderCharacters = 14000;

  final String text;
  final int? totalLength;
  final bool isStreaming;

  /// When true and not streaming, collapses to a single compact tappable row
  /// so finished reasoning never pushes the main answer off-screen.
  final bool compactCollapsed;

  const ReasoningTextPanel({
    super.key,
    required this.text,
    this.totalLength,
    this.isStreaming = false,
    this.compactCollapsed = false,
  });

  @override
  State<ReasoningTextPanel> createState() => _ReasoningTextPanelState();
}

class _ReasoningTextPanelState extends State<ReasoningTextPanel> {
  late bool _expanded = false;
  bool _userToggled = false;

  int get _totalLength => widget.totalLength ?? widget.text.length;

  @override
  void didUpdateWidget(ReasoningTextPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_userToggled) return;
    if (oldWidget.isStreaming && !widget.isStreaming && _expanded) {
      _expanded = false;
    }
  }

  void _toggleExpanded() {
    setState(() {
      _userToggled = true;
      _expanded = !_expanded;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (widget.text.isEmpty && _totalLength <= 0) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final displayText = _expanded ? _expandedText : _collapsedText;
    final showingRecentOnly = widget.text.length < _totalLength ||
        (!_expanded &&
            widget.text.length >
                ReasoningTextPanel.collapsedPreviewCharacters) ||
        (_expanded &&
            widget.text.length > ReasoningTextPanel.expandedRenderCharacters);

    // Sleek 1-row collapsed pill for finished messages in ChatScreen.
    if (widget.compactCollapsed && !widget.isStreaming && !_expanded) {
      return Material(
        color: colorScheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('reasoning-panel-compact-toggle'),
          onTap: _toggleExpanded,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.psychology_alt_outlined,
                  size: 16,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${AppStrings.reasoningPanelTitle} · ${AppStrings.reasoningPanelCharacters(_totalLength)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  AppStrings.reasoningPanelExpand,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 2),
                Icon(
                  Icons.expand_more_rounded,
                  size: 18,
                  color: colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withAlpha(135),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outline.withAlpha(45)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.psychology_alt_outlined,
                  size: 17,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.isStreaming
                        ? AppStrings.reasoningPanelStreaming
                        : AppStrings.reasoningPanelTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: colorScheme.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Text(
                  AppStrings.reasoningPanelCharacters(_totalLength),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 4),
                TextButton(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: _toggleExpanded,
                  child: Text(_expanded
                      ? AppStrings.reasoningPanelCollapse
                      : AppStrings.reasoningPanelExpand),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (_expanded)
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: SingleChildScrollView(
                  child: StreamingText(text: displayText),
                ),
              )
            else
              Text(
                displayText,
                maxLines: widget.isStreaming ? 5 : 8,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            if (showingRecentOnly) ...[
              const SizedBox(height: 6),
              Text(
                AppStrings.reasoningPanelShowingRecent,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String get _collapsedText {
    final text = widget.text;
    if (text.length <= ReasoningTextPanel.collapsedPreviewCharacters) {
      return text;
    }
    return text
        .substring(text.length - ReasoningTextPanel.collapsedPreviewCharacters);
  }

  String get _expandedText {
    final text = widget.text;
    if (text.length <= ReasoningTextPanel.expandedRenderCharacters) {
      return text;
    }
    return text
        .substring(text.length - ReasoningTextPanel.expandedRenderCharacters);
  }
}
