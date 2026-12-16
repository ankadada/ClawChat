import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/provider_profile.dart';
import '../../services/engine_handoff_service.dart';

/// Selection returned when the user confirms a cross-engine handoff.
class EngineHandoffSelection {
  final ProviderProfile targetProfile;
  final EngineHandoffPacket packet;
  final String handoffPrompt;

  const EngineHandoffSelection({
    required this.targetProfile,
    required this.packet,
    required this.handoffPrompt,
  });
}

/// Bottom sheet displaying a structured summary of an [EngineHandoffPacket]
/// (todos, changed files, last verification outcome) and a one-tap button to
/// hand off work between Direct LLM and Codex CLI engines.
class EngineHandoffSheet extends StatefulWidget {
  final EngineHandoffPacket packet;
  final List<ProviderProfile> availableProfiles;
  final ProviderProfile? initialTargetProfile;
  final int maxPromptChars;

  const EngineHandoffSheet({
    super.key,
    required this.packet,
    required this.availableProfiles,
    this.initialTargetProfile,
    this.maxPromptChars = 6000,
  });

  static Future<EngineHandoffSelection?> show(
    BuildContext context, {
    required EngineHandoffPacket packet,
    required List<ProviderProfile> availableProfiles,
    ProviderProfile? initialTargetProfile,
    int maxPromptChars = 6000,
  }) {
    return showModalBottomSheet<EngineHandoffSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => EngineHandoffSheet(
        packet: packet,
        availableProfiles: availableProfiles,
        initialTargetProfile: initialTargetProfile,
        maxPromptChars: maxPromptChars,
      ),
    );
  }

  @override
  State<EngineHandoffSheet> createState() => _EngineHandoffSheetState();
}

class _EngineHandoffSheetState extends State<EngineHandoffSheet> {
  late final List<ProviderProfile> _matchingProfiles;
  ProviderProfile? _selectedProfile;
  bool _showPromptPreview = false;

  @override
  void initState() {
    super.initState();
    _matchingProfiles = widget.availableProfiles
        .where(widget.packet.targetEngine.matchesProfile)
        .toList(growable: false);
    if (widget.initialTargetProfile != null &&
        _matchingProfiles.any((p) => p.id == widget.initialTargetProfile!.id)) {
      _selectedProfile = widget.initialTargetProfile;
    } else if (_matchingProfiles.isNotEmpty) {
      _selectedProfile = _matchingProfiles.first;
    }
  }

  String get _ctaLabel =>
      widget.packet.targetEngine == HandoffEngineKind.codexCli
          ? '切换到 Codex CLI 接着做'
          : '切回直连引擎接着做';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final packet = widget.packet;
    final lastVerif = packet.lastVerification;
    final handoffPrompt = packet.toHandoffPrompt(
      maxChars: widget.maxPromptChars,
    );
    final maxSheetHeight = MediaQuery.sizeOf(context).height * 0.84;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxSheetHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.swap_horiz_rounded, color: cs.primary, size: 22),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '结构化跨引擎交接',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  _directionPill(theme, packet),
                ],
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    _summaryCard(
                      theme,
                      icon: Icons.checklist_rounded,
                      title:
                          '任务进度（已完成 ${packet.completedTodos.length} / 待办 ${packet.pendingTodos.length}）',
                      child: packet.totalTodoCount == 0
                          ? Text(
                              '当前会话无 todo_write 清单，将自动携带目标与最近指令。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final todo in packet.pendingTodos.take(6))
                                  _todoLine(theme, todo),
                                for (final todo
                                    in packet.completedTodos.take(4))
                                  _todoLine(theme, todo),
                              ],
                            ),
                    ),
                    const SizedBox(height: 8),
                    _summaryCard(
                      theme,
                      icon: Icons.difference_outlined,
                      title:
                          '变更文件（修改 ${packet.filesChanged.length} · 已读 ${packet.filesRead.length}）',
                      child: packet.filesChanged.isEmpty
                          ? Text(
                              '尚未检测到文件修改记录。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                for (final file in packet.filesChanged.take(8))
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            file.path,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodySmall
                                                ?.copyWith(
                                              fontFamily: 'monospace',
                                            ),
                                          ),
                                        ),
                                        if (file.diffSummary != null) ...[
                                          const SizedBox(width: 6),
                                          Text(
                                            file.diffSummary!,
                                            style: theme.textTheme.labelSmall
                                                ?.copyWith(
                                              color: cs.primary,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                    ),
                    const SizedBox(height: 8),
                    _summaryCard(
                      theme,
                      icon: Icons.verified_outlined,
                      title: '最近验证结果',
                      child: lastVerif == null
                          ? Text(
                              '尚未记录终端验证命令。',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            )
                          : _verificationTile(theme, lastVerif),
                    ),
                    const SizedBox(height: 10),
                    if (_matchingProfiles.isEmpty)
                      Container(
                        key: const ValueKey('engine-handoff-no-profile'),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.errorContainer.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '尚未配置可用的 ${packet.targetEngine.displayName} 代理档案，请先前往「模型与 API 设置」添加或从共享通道同步。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                          ),
                        ),
                      )
                    else ...[
                      Text(
                        '目标引擎档案',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          for (final profile in _matchingProfiles)
                            ChoiceChip(
                              key: ValueKey(
                                'handoff-target-profile-${profile.id}',
                              ),
                              selected: _selectedProfile?.id == profile.id,
                              label: Text(
                                '${profile.displayName} · ${profile.effectiveModel}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onSelected: (_) =>
                                  setState(() => _selectedProfile = profile),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        TextButton.icon(
                          key: const ValueKey('handoff-toggle-prompt-preview'),
                          onPressed: () => setState(
                            () => _showPromptPreview = !_showPromptPreview,
                          ),
                          icon: Icon(
                            _showPromptPreview
                                ? Icons.expand_less
                                : Icons.expand_more,
                            size: 18,
                          ),
                          label: Text(
                            _showPromptPreview ? '收起交接上下文' : '预览交接上下文',
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: handoffPrompt),
                            );
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('已复制交接上下文'),
                                duration: Duration(seconds: 1),
                              ),
                            );
                          },
                          icon: const Icon(Icons.copy_rounded, size: 16),
                          label: const Text('复制'),
                        ),
                      ],
                    ),
                    if (_showPromptPreview)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(
                            alpha: 0.6,
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          handoffPrompt,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('engine-handoff-confirm-button'),
                  onPressed: _selectedProfile == null
                      ? null
                      : () => Navigator.of(context).pop(
                            EngineHandoffSelection(
                              targetProfile: _selectedProfile!,
                              packet: packet,
                              handoffPrompt: handoffPrompt,
                            ),
                          ),
                  icon: Icon(
                    packet.targetEngine == HandoffEngineKind.codexCli
                        ? Icons.terminal_rounded
                        : Icons.auto_awesome,
                    size: 18,
                  ),
                  label: Text(_ctaLabel),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _directionPill(ThemeData theme, EngineHandoffPacket packet) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '${packet.sourceEngine.displayName} → ${packet.targetEngine.displayName}',
        style: theme.textTheme.labelSmall?.copyWith(
          color: cs.onPrimaryContainer,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _summaryCard(
    ThemeData theme, {
    required IconData icon,
    required String title,
    required Widget child,
  }) {
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          child,
        ],
      ),
    );
  }

  Widget _todoLine(ThemeData theme, HandoffTodoItem item) {
    final cs = theme.colorScheme;
    final icon = item.isCompleted
        ? Icons.check_circle_rounded
        : item.isInProgress
            ? Icons.timelapse_rounded
            : Icons.radio_button_unchecked_rounded;
    final color = item.isCompleted
        ? const Color(0xFF16A34A)
        : item.isInProgress
            ? cs.primary
            : cs.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              item.content,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                decoration:
                    item.isCompleted ? TextDecoration.lineThrough : null,
                color: item.isCompleted ? cs.onSurfaceVariant : cs.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _verificationTile(ThemeData theme, HandoffVerification v) {
    final color = v.passed ? const Color(0xFF16A34A) : theme.colorScheme.error;
    final statusLabel = v.passed ? '通过' : '失败';
    final codeSuffix = v.exitCode != null ? ' (exit ${v.exitCode})' : '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '$statusLabel$codeSuffix',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                v.command,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        if (v.summary.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            v.summary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }
}
