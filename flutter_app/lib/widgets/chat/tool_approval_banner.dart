import 'dart:convert';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../providers/chat_provider.dart';
import '../../services/preferences_service.dart';
import '../../services/tools/tool_policy.dart';

class ToolApprovalBanner extends StatefulWidget {
  const ToolApprovalBanner({
    super.key,
    required this.approval,
    required this.policyMode,
    required this.onChangePolicy,
    required this.onRespond,
  });

  final PendingToolApproval approval;
  final String policyMode;
  final ValueChanged<String> onChangePolicy;
  final void Function(
    bool approved, {
    bool allowForSession,
    bool allowBashPrefix,
  }) onRespond;

  @override
  State<ToolApprovalBanner> createState() => _ToolApprovalBannerState();
}

class _ToolApprovalBannerState extends State<ToolApprovalBanner> {
  bool _showRawArgs = false;

  @override
  void didUpdateWidget(covariant ToolApprovalBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.approval.approvalId != widget.approval.approvalId) {
      _showRawArgs = false;
    }
  }

  static String _policyShortLabel(String mode) => switch (mode) {
        PreferencesService.toolApprovalAlways => '每次询问',
        PreferencesService.toolApprovalAuto => '仅高危',
        PreferencesService.toolApprovalSandboxAuto => '沙盒自动',
        _ => '会话首次',
      };

  Future<void> _showPolicyPicker(BuildContext context) async {
    const options = [
      (
        PreferencesService.toolApprovalSandboxAuto,
        '沙盒自动',
        '沙盒内读写与 bash 自动执行，仅外发与无障碍操作询问',
      ),
      (
        PreferencesService.toolApprovalAuto,
        '仅高危',
        '仅 bash / 无障碍首次询问，本会话允许后不再重复',
      ),
      (
        PreferencesService.toolApprovalSessionFirst,
        '会话首次',
        '写入、bash、手机工具在当前会话首次调用时询问',
      ),
      (
        PreferencesService.toolApprovalAlways,
        '每次询问',
        '除只读安全工具外，每次执行前都征求同意',
      ),
    ];
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '切换工具审批策略',
                style: Theme.of(ctx)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              for (final (value, label, subtitle) in options)
                ListTile(
                  key: ValueKey('approval-policy-option-$value'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  dense: true,
                  leading: Icon(
                    widget.policyMode == value
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    size: 20,
                    color: widget.policyMode == value ? cs.primary : cs.outline,
                  ),
                  title: Text(
                    label,
                    style: TextStyle(
                      fontWeight: widget.policyMode == value
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                  subtitle: Text(
                    subtitle,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    widget.onChangePolicy(value);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDiffPreview(BuildContext context, String diffText) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final lines = diffText.split('\n');
    final addBg =
        (isDark ? const Color(0xFF1B4332) : const Color(0xFFE6F4EA));
    final addFg =
        (isDark ? const Color(0xFF81E6A5) : const Color(0xFF137333));
    final delBg =
        (isDark ? const Color(0xFF4A1C20) : const Color(0xFFFCE8E6));
    final delFg =
        (isDark ? const Color(0xFFF28B82) : const Color(0xFFC5221F));

    return Container(
      key: const ValueKey('approval-diff-preview'),
      width: double.infinity,
      constraints: const BoxConstraints(maxHeight: 180),
      padding: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: SingleChildScrollView(
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: IntrinsicWidth(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final line in lines)
                  _buildDiffLine(
                    line,
                    cs: cs,
                    addBg: addBg,
                    addFg: addFg,
                    delBg: delBg,
                    delFg: delFg,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildDiffLine(
    String line, {
    required ColorScheme cs,
    required Color addBg,
    required Color addFg,
    required Color delBg,
    required Color delFg,
  }) {
    Color? bg;
    Color fg = cs.onSurface.withValues(alpha: 0.85);
    FontWeight weight = FontWeight.normal;

    if (line.startsWith('+')) {
      bg = addBg;
      fg = addFg;
    } else if (line.startsWith('-')) {
      bg = delBg;
      fg = delFg;
    } else if (line.startsWith('@@')) {
      fg = cs.primary;
      weight = FontWeight.w600;
    }

    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1),
      child: Text(
        line,
        style: TextStyle(
          fontFamily: 'DejaVuSansMono',
          fontSize: 11.5,
          height: 1.35,
          color: fg,
          fontWeight: weight,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final approval = widget.approval;
    final policyMode = widget.policyMode;
    final onRespond = widget.onRespond;
    final cs = Theme.of(context).colorScheme;
    final forcePromptOnce = approval.request.forcePromptOnce;
    final isDanger = forcePromptOnce || approval.risk == ToolRisk.dangerous;
    final badgeColor = isDanger ? AppColors.statusRed : AppColors.statusAmber;
    final preview = approval.preview;
    final hasDiff = preview?.diff != null && preview!.diff!.trim().isNotEmpty;
    final prettyArgs = const JsonEncoder.withIndent('  ')
        .convert(approval.arguments);
    final allowSessionOption =
        !forcePromptOnce && approval.toolName != 'phone_send';
    final preferSessionPrimary = allowSessionOption &&
        policyMode != PreferencesService.toolApprovalAlways;
    final safeBashPrefix = (!forcePromptOnce && approval.toolName == 'bash')
        ? ToolPolicy.extractAllowableBashPrefix(
            approval.arguments['command']?.toString() ?? '',
          )
        : null;

    final headerTitle = preview != null
        ? '${preview.title} · ${approval.toolName}'
        : '请求执行工具：${approval.toolName}';

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: badgeColor.withValues(alpha: 0.6), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                forcePromptOnce
                    ? Icons.gpp_maybe_outlined
                    : Icons.shield_outlined,
                size: 18,
                color: badgeColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  headerTitle,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                  ),
                ),
              ),
              if (forcePromptOnce)
                Container(
                  key: const ValueKey('approval-irreversible-badge'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppColors.statusRed.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: const Text(
                    '高危不可逆 · 仅单次',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: AppColors.statusRed,
                    ),
                  ),
                )
              else
                InkWell(
                  key: const ValueKey('approval-policy-pill'),
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => _showPolicyPicker(context),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _policyShortLabel(policyMode),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 14,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          if (preview != null && preview.detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Expanded(
                  child: Text(
                    preview.detail,
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurfaceVariant,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (hasDiff) ...[
                  const SizedBox(width: 8),
                  InkWell(
                    key: const ValueKey('approval-toggle-raw-args'),
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => setState(() => _showRawArgs = !_showRawArgs),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Text(
                        _showRawArgs ? '查看变更差异' : '查看原始参数',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
          const SizedBox(height: 8),
          if (hasDiff && !_showRawArgs)
            _buildDiffPreview(context, preview.diff!)
          else
            Container(
              key: const ValueKey('approval-raw-args-preview'),
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 110),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: cs.surfaceContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SingleChildScrollView(
                child: Text(
                  prettyArgs,
                  style: const TextStyle(
                    fontFamily: 'DejaVuSansMono',
                    fontSize: 11.5,
                  ),
                ),
              ),
            ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (preferSessionPrimary) ...[
                FilledButton(
                  key: const ValueKey('approval-allow-session-button'),
                  onPressed: () => onRespond(true, allowForSession: true),
                  child: const Text('本会话允许'),
                ),
                FilledButton.tonal(
                  key: const ValueKey('approval-allow-once-button'),
                  onPressed: () => onRespond(true),
                  child: const Text('仅本次'),
                ),
              ] else ...[
                FilledButton(
                  key: const ValueKey('approval-allow-once-button'),
                  onPressed: () => onRespond(true),
                  child: const Text('仅本次允许'),
                ),
                if (allowSessionOption)
                  FilledButton.tonal(
                    key: const ValueKey('approval-allow-session-button'),
                    onPressed: () => onRespond(true, allowForSession: true),
                    child: const Text('本会话允许'),
                  ),
              ],
              if (safeBashPrefix != null)
                OutlinedButton.icon(
                  key: const ValueKey('approval-allow-prefix-button'),
                  onPressed: () => onRespond(true, allowBashPrefix: true),
                  icon: const Icon(Icons.bolt_rounded, size: 16),
                  label: Text('始终允许 $safeBashPrefix'),
                ),
              OutlinedButton(
                onPressed: () => onRespond(false),
                child: const Text('拒绝'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
