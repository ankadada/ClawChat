import 'package:flutter/material.dart';

import '../../app.dart';
import 'composer_context_ring.dart';

/// Opens a full-screen multiline composer editor synced directly with
/// [controller]. Returns `true` if the user tapped Send inside the sheet.
Future<bool> showFullscreenComposerSheet({
  required BuildContext context,
  required TextEditingController controller,
  required double contextUsageRatio,
  required bool isRunning,
  required ValueChanged<String> onChanged,
  String? hintText,
}) async {
  final result = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => FullscreenComposerSheet(
      controller: controller,
      contextUsageRatio: contextUsageRatio,
      isRunning: isRunning,
      onChanged: onChanged,
      hintText: hintText,
    ),
  );
  return result == true;
}

class FullscreenComposerSheet extends StatefulWidget {
  const FullscreenComposerSheet({
    super.key,
    required this.controller,
    required this.contextUsageRatio,
    required this.isRunning,
    required this.onChanged,
    this.hintText,
  });

  final TextEditingController controller;
  final double contextUsageRatio;
  final bool isRunning;
  final ValueChanged<String> onChanged;
  final String? hintText;

  @override
  State<FullscreenComposerSheet> createState() =>
      _FullscreenComposerSheetState();
}

class _FullscreenComposerSheetState extends State<FullscreenComposerSheet> {
  final FocusNode _editorFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onTextChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _editorFocus.requestFocus();
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onTextChanged);
    _editorFocus.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenHeight = MediaQuery.sizeOf(context).height;
    final text = widget.controller.text;
    final trimmed = text.trim();
    final lineCount = text.isEmpty ? 0 : text.split('\n').length;
    final pct = (widget.contextUsageRatio.clamp(0.0, 1.0) * 100).round();
    final ringColor =
        ComposerContextRing.colorForUsage(widget.contextUsageRatio, cs);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      padding: EdgeInsets.only(bottom: viewInsets.bottom),
      child: SizedBox(
        key: const ValueKey('fullscreen-composer-sheet'),
        height: (screenHeight * 0.86).clamp(320.0, 860.0),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  ComposerContextRing(
                    usageRatio: widget.contextUsageRatio,
                    size: 26,
                    strokeWidth: 2.5,
                    child: Icon(
                      Icons.edit_note_rounded,
                      size: 14,
                      color: ringColor,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '全屏草稿编辑',
                          style: Theme.of(context)
                              .textTheme
                              .titleSmall
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        Text(
                          '${text.length} 字 · $lineCount 行 · 上下文约 $pct%',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('fullscreen-composer-collapse-button'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('收起'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHigh.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(AppRadii.m),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.8),
                    ),
                  ),
                  child: TextField(
                    key: const ValueKey('fullscreen-composer-textfield'),
                    controller: widget.controller,
                    focusNode: _editorFocus,
                    expands: true,
                    maxLines: null,
                    minLines: null,
                    keyboardType: TextInputType.multiline,
                    textInputAction: TextInputAction.newline,
                    textAlignVertical: TextAlignVertical.top,
                    onChanged: widget.onChanged,
                    style: TextStyle(
                      fontSize: 15,
                      height: 1.45,
                      color: cs.onSurface,
                    ),
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: widget.hintText ?? '输入多行任务说明、代码片段或详细背景...',
                      hintStyle: TextStyle(
                        fontSize: 15,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.72),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  if (text.isNotEmpty)
                    TextButton.icon(
                      key: const ValueKey('fullscreen-composer-clear-button'),
                      onPressed: () {
                        widget.controller.clear();
                        widget.onChanged('');
                      },
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                      label: const Text('清空'),
                    ),
                  const Spacer(),
                  FilledButton.icon(
                    key: const ValueKey('fullscreen-composer-send-button'),
                    onPressed: trimmed.isEmpty
                        ? null
                        : () => Navigator.of(context).pop(true),
                    icon: Icon(
                      widget.isRunning
                          ? Icons.schedule_send_rounded
                          : Icons.arrow_upward_rounded,
                      size: 18,
                    ),
                    label: Text(widget.isRunning ? '排队发送' : '立即发送'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
