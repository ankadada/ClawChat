import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/chat_models.dart';
import '../providers/chat_provider.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../widgets/claw_brand_mark.dart';
import '../widgets/smooth_page_transitions.dart';
import '../widgets/smooth_popup_menu.dart';
import 'browser_screen.dart';
import 'schedules_screen.dart';
import 'settings_screen.dart';
import 'terminal_screen.dart';
import 'workspace_browser_screen.dart';

/// Clean unified sidebar / drawer for sessions and pocket-machine tools.
class ChatSessionsScreen extends StatefulWidget {
  const ChatSessionsScreen({
    super.key,
    this.embedded = false,
    this.onSessionSelected,
    this.onDismissDrawerSilently,
  });

  final bool embedded;
  final VoidCallback? onSessionSelected;
  final VoidCallback? onDismissDrawerSilently;

  @override
  State<ChatSessionsScreen> createState() => _ChatSessionsScreenState();
}

class _ChatSessionsScreenState extends State<ChatSessionsScreen> {
  String _query = '';

  void _attachDrawerDismissOnRouteCompleted(PageRoute<dynamic> route) {
    if (widget.embedded) return;
    final silentDismiss = widget.onDismissDrawerSilently;
    final scaffold = silentDismiss == null ? Scaffold.maybeOf(context) : null;
    if (silentDismiss == null && scaffold == null) return;

    runWhenRouteTransitionCompletes(route, () {
      if (silentDismiss != null) {
        silentDismiss();
      } else if (scaffold != null && scaffold.mounted && scaffold.isDrawerOpen) {
        scaffold.closeDrawer();
      }
    });
  }

  void _openRoute(Widget screen) {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final route = MaterialPageRoute<void>(builder: (_) => screen);
    Navigator.of(context).push<void>(route);
    _attachDrawerDismissOnRouteCompleted(route);
  }

  Future<void> _openWorkspaceBrowser(ChatProvider provider) async {
    if (ModalRoute.of(context)?.isCurrent != true) return;
    FocusManager.instance.primaryFocus?.unfocus();
    final navigator = Navigator.of(context);
    final route = MaterialPageRoute<String>(
      builder: (_) => WorkspaceBrowserScreen(
        workspace: provider.activeWorkspace,
      ),
    );
    final resultFuture = navigator.push<String>(route);
    _attachDrawerDismissOnRouteCompleted(route);
    final reference = await resultFuture;
    if (reference != null && reference.trim().isNotEmpty) {
      await provider.appendToCurrentDraft(reference);
    }
  }

  Future<void> _toggleFloatingAssist(ChatProvider provider) async {
    final next = !provider.isFloatingAssistEnabled;
    if (!next) {
      await provider.setFloatingAssistEnabled(false);
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('已关闭系统悬浮球'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    final started = await provider.setFloatingAssistEnabled(true);
    if (!mounted) return;
    if (started) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('已开启系统悬浮球：切去其他应用即可使用'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    if (provider.hasOverlayPermission) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('悬浮球服务启动失败，请确认通知与后台运行权限后重试'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }
    provider.markPendingEnableFloatingAfterOverlayGrant();
    await NativeBridge.openOverlayPermissionSettings();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('请先允许「显示在其他应用上层」权限，返回后将自动开启悬浮球'),
        duration: Duration(seconds: 3),
      ),
    );
  }

  Future<void> _renameDialog(ChatProvider provider, ChatSession session) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _RenameSessionDialog(initialTitle: session.title),
    );
    if (result != null && result.trim().isNotEmpty) {
      await provider.renameSession(session.id, result);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final filtered = _query.trim().isEmpty
            ? provider.sessions
            : provider.sessions
                .where((s) =>
                    s.title.toLowerCase().contains(_query.trim().toLowerCase()))
                .toList();

        final needsYou = <ChatSession>[];
        final running = <ChatSession>[];
        final recent = <ChatSession>[];
        for (final s in filtered) {
          if (provider.sessionNeedsAttention(s.id)) {
            needsYou.add(s);
          } else if (provider.isSessionRunning(s.id)) {
            running.add(s);
          } else {
            recent.add(s);
          }
        }
        final hasActiveGroups = needsYou.isNotEmpty || running.isNotEmpty;

        final isRtl = Directionality.of(context) == TextDirection.rtl;
        final body = SafeArea(
          left: !widget.embedded || !isRtl,
          right: !widget.embedded || isRtl,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
                child: Row(
                  children: [
                    const ClawBrandMark(size: 28, showShadow: false),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        'ClawChat',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: 2),
                    IconButton(
                      key: const ValueKey('sessions-floating-assist-button'),
                      tooltip: provider.isFloatingAssistEnabled
                          ? '关闭系统悬浮球'
                          : '开启系统悬浮球',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      icon: Icon(
                        provider.isFloatingAssistEnabled
                            ? Icons.bubble_chart_rounded
                            : Icons.bubble_chart_outlined,
                        size: 19,
                        color: provider.isFloatingAssistEnabled
                            ? cs.primary
                            : null,
                      ),
                      onPressed: () => _toggleFloatingAssist(provider),
                    ),
                    IconButton(
                      key: const ValueKey('sessions-schedules-button'),
                      tooltip: '定时任务',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 32, minHeight: 32),
                      icon: const Icon(Icons.schedule_rounded, size: 19),
                      onPressed: () => _openRoute(const SchedulesScreen()),
                    ),
                    const SizedBox(width: 2),
                    FilledButton.tonalIcon(
                      onPressed: () async {
                        await provider.createNewSession();
                        widget.onSessionSelected?.call();
                      },
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('新对话'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Quick pocket-machine tools strip
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Row(
                  children: [
                    _QuickToolTile(
                      icon: Icons.folder_outlined,
                      label: '工作区',
                      onTap: () => _openWorkspaceBrowser(provider),
                    ),
                    const SizedBox(width: 6),
                    _QuickToolTile(
                      icon: Icons.terminal_rounded,
                      label: '终端',
                      onTap: () => _openRoute(const TerminalScreen()),
                    ),
                    const SizedBox(width: 6),
                    _QuickToolTile(
                      icon: Icons.public_rounded,
                      label: '浏览器',
                      onTap: () => _openRoute(const BrowserScreen()),
                    ),
                    const SizedBox(width: 6),
                    _QuickToolTile(
                      icon: Icons.tune_rounded,
                      label: '设置',
                      onTap: () => _openRoute(const SettingsScreen()),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: TextField(
                  onChanged: (v) => setState(() => _query = v),
                  style: const TextStyle(fontSize: 13.5),
                  decoration: const InputDecoration(
                    hintText: '搜索历史对话...',
                    prefixIcon: Icon(Icons.search_rounded, size: 18),
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(vertical: 10),
                  ),
                ),
              ),
              const Divider(),
              Expanded(
                child: filtered.isEmpty
                    ? const Center(
                        child: Text(
                          '暂无匹配对话',
                          style: TextStyle(color: AppColors.mutedText),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        children: [
                          if (needsYou.isNotEmpty) ...[
                            _SessionGroupHeader(
                              key: const ValueKey('sessions-group-needs-you'),
                              title: '需要你',
                              count: needsYou.length,
                              color: AppColors.statusAmber,
                            ),
                            for (final session in needsYou)
                              _SessionRow(
                                session: session,
                                active: session.id == provider.currentSessionId,
                                provider: provider,
                                onSelect: () {
                                  provider.selectSession(session.id);
                                  widget.onSessionSelected?.call();
                                },
                                onRename: () => _renameDialog(provider, session),
                                onDelete: () =>
                                    provider.deleteSession(session.id),
                              ),
                            const SizedBox(height: 6),
                          ],
                          if (running.isNotEmpty) ...[
                            _SessionGroupHeader(
                              key: const ValueKey('sessions-group-running'),
                              title: '运行中',
                              count: running.length,
                              color: cs.primary,
                            ),
                            for (final session in running)
                              _SessionRow(
                                session: session,
                                active: session.id == provider.currentSessionId,
                                provider: provider,
                                onSelect: () {
                                  provider.selectSession(session.id);
                                  widget.onSessionSelected?.call();
                                },
                                onRename: () => _renameDialog(provider, session),
                                onDelete: () =>
                                    provider.deleteSession(session.id),
                              ),
                            const SizedBox(height: 6),
                          ],
                          if (recent.isNotEmpty) ...[
                            if (hasActiveGroups)
                              _SessionGroupHeader(
                                key: const ValueKey('sessions-group-recent'),
                                title: '最近',
                                count: recent.length,
                                color: AppColors.mutedText,
                              ),
                            for (final session in recent)
                              _SessionRow(
                                session: session,
                                active: session.id == provider.currentSessionId,
                                provider: provider,
                                onSelect: () {
                                  provider.selectSession(session.id);
                                  widget.onSessionSelected?.call();
                                },
                                onRename: () => _renameDialog(provider, session),
                                onDelete: () =>
                                    provider.deleteSession(session.id),
                              ),
                          ],
                        ],
                      ),
              ),
            ],
          ),
        );

        if (widget.embedded) {
          return Material(color: cs.surfaceContainerLowest, child: body);
        }
        return Drawer(child: RepaintBoundary(child: body));
      },
    );
  }
}

class _SessionGroupHeader extends StatelessWidget {
  const _SessionGroupHeader({
    super.key,
    required this.title,
    required this.count,
    required this.color,
  });

  final String title;
  final int count;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            title,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: color,
              letterSpacing: 0.2,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '$count',
            style: const TextStyle(
              fontSize: 11,
              color: AppColors.mutedText,
            ),
          ),
        ],
      ),
    );
  }
}

class _SessionRow extends StatelessWidget {
  const _SessionRow({
    required this.session,
    required this.active,
    required this.provider,
    required this.onSelect,
    required this.onRename,
    required this.onDelete,
  });

  final ChatSession session;
  final bool active;
  final ChatProvider provider;
  final VoidCallback onSelect;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final pending = provider.pendingApprovalForSession(session.id);
    final status = provider.statusForSession(session.id);
    final isRunning = provider.isSessionRunning(session.id);
    final activeTool = provider.activeToolForSession(session.id);
    final isBackgrounded = provider.isToolBackgroundedForSession(session.id);
    final errorMsg = provider.errorForSession(session.id);

    final Color? borderAccent = pending != null
        ? AppColors.statusAmber.withValues(alpha: 0.45)
        : status == AgentStatus.error
            ? AppColors.statusRed.withValues(alpha: 0.4)
            : isRunning
                ? cs.primary.withValues(alpha: 0.35)
                : null;

    String subtitleText;
    Color subtitleColor = AppColors.mutedText;
    if (pending != null) {
      subtitleText = '等待确认：${pending.toolName}';
      subtitleColor = AppColors.statusAmber;
    } else if (status == AgentStatus.error) {
      subtitleText = (errorMsg != null && errorMsg.trim().isNotEmpty)
          ? errorMsg.trim()
          : '运行出错，点击重试';
      subtitleColor = AppColors.statusRed;
    } else if (isRunning) {
      if (activeTool != null) {
        subtitleText = isBackgrounded
            ? '后台执行 $activeTool…'
            : '正在执行 $activeTool…';
      } else if (status == AgentStatus.streaming) {
        subtitleText = '正在生成回复…';
      } else {
        subtitleText = '正在思考…';
      }
      subtitleColor = cs.primary;
    } else {
      subtitleText = '${session.messages.length} 条消息';
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: active
            ? cs.primary.withValues(alpha: 0.12)
            : (borderAccent != null
                ? cs.surfaceContainerLow
                : Colors.transparent),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadii.s),
          side: borderAccent != null
              ? BorderSide(color: borderAccent)
              : BorderSide.none,
        ),
        child: InkWell(
          onTap: onSelect,
          borderRadius: BorderRadius.circular(AppRadii.s),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (isRunning && pending == null) ...[
                      SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: 7),
                    ] else if (pending != null) ...[
                      const Icon(
                        Icons.shield_outlined,
                        size: 14,
                        color: AppColors.statusAmber,
                      ),
                      const SizedBox(width: 6),
                    ] else if (status == AgentStatus.error) ...[
                      const Icon(
                        Icons.error_outline_rounded,
                        size: 14,
                        color: AppColors.statusRed,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Expanded(
                      child: Text(
                        session.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              active ? FontWeight.w600 : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (session.parentSessionId != null)
                      Container(
                        margin: const EdgeInsets.only(left: 4),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '分支',
                          style: TextStyle(
                            fontSize: 10,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    SmoothPopupMenuButton<String>(
                      iconSize: 18,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      onSelected: (action) {
                        if (action == 'rename') {
                          onRename();
                        } else if (action == 'delete') {
                          onDelete();
                        }
                      },
                      itemBuilder: (_) => const [
                        SmoothPopupMenuItem(
                          value: 'rename',
                          child: Text('重命名'),
                        ),
                        SmoothPopupMenuItem(
                          value: 'delete',
                          child: Text(
                            '删除',
                            style: TextStyle(color: AppColors.statusRed),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitleText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: subtitleColor),
                ),
                if (pending != null) ...[
                  const SizedBox(height: 6),
                  Builder(
                    builder: (_) {
                      final rememberForSession =
                          provider.toolApprovalPolicy !=
                                  PreferencesService.toolApprovalAlways &&
                              pending.toolName != 'phone_send';
                      return Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          _InlineActionPill(
                            key: ValueKey('sidebar-approve-${session.id}'),
                            label: rememberForSession ? '本会话允许' : '允许一次',
                            filled: true,
                            color: cs.primary,
                            onTap: () => provider.respondToToolApproval(
                              true,
                              allowForSession: rememberForSession,
                              sessionId: session.id,
                            ),
                          ),
                          _InlineActionPill(
                            key: ValueKey('sidebar-deny-${session.id}'),
                            label: '拒绝',
                            color: AppColors.statusRed,
                            onTap: () => provider.respondToToolApproval(
                              false,
                              sessionId: session.id,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ] else if (status == AgentStatus.error) ...[
                  const SizedBox(height: 6),
                  _InlineActionPill(
                    key: ValueKey('sidebar-retry-${session.id}'),
                    label: '重试',
                    color: cs.primary,
                    onTap: () => provider.retrySession(session.id),
                  ),
                ] else if (isRunning) ...[
                  const SizedBox(height: 6),
                  _InlineActionPill(
                    key: ValueKey('sidebar-stop-${session.id}'),
                    label: '停止',
                    color: AppColors.statusRed,
                    onTap: () => provider.cancelAgent(sessionId: session.id),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _InlineActionPill extends StatelessWidget {
  const _InlineActionPill({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: filled ? color : color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: filled ? color : color.withValues(alpha: 0.35),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: filled ? Colors.white : color,
          ),
        ),
      ),
    );
  }
}

class _RenameSessionDialog extends StatefulWidget {
  const _RenameSessionDialog({required this.initialTitle});

  final String initialTitle;

  @override
  State<_RenameSessionDialog> createState() => _RenameSessionDialogState();
}

class _RenameSessionDialogState extends State<_RenameSessionDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialTitle);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名对话'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '输入新标题'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _QuickToolTile extends StatelessWidget {
  const _QuickToolTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadii.s),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 10),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(AppRadii.s),
            border: Border.all(color: cs.outlineVariant),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 18, color: cs.primary),
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
