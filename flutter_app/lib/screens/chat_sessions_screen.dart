import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/chat_models.dart';
import '../providers/chat_provider.dart';
import '../widgets/claw_brand_mark.dart';
import 'browser_screen.dart';
import 'settings_screen.dart';
import 'terminal_screen.dart';
import 'workspace_browser_screen.dart';

/// Clean unified sidebar / drawer for sessions and pocket-machine tools.
class ChatSessionsScreen extends StatefulWidget {
  const ChatSessionsScreen({
    super.key,
    this.embedded = false,
    this.onSessionSelected,
  });

  final bool embedded;
  final VoidCallback? onSessionSelected;

  @override
  State<ChatSessionsScreen> createState() => _ChatSessionsScreenState();
}

class _ChatSessionsScreenState extends State<ChatSessionsScreen> {
  String _query = '';

  void _openRoute(Widget screen) {
    if (!widget.embedded) {
      Navigator.of(context).pop();
    }
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));
  }

  Future<void> _renameDialog(ChatProvider provider, ChatSession session) async {
    final controller = TextEditingController(text: session.title);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名对话'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入新标题'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    controller.dispose();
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

        final body = SafeArea(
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
                    const SizedBox(width: 6),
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
                      onTap: () => _openRoute(
                        WorkspaceBrowserScreen(
                          workspace: provider.activeWorkspace,
                        ),
                      ),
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
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final session = filtered[index];
                          final active =
                              session.id == provider.currentSessionId;
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2),
                            child: ListTile(
                              dense: true,
                              selected: active,
                              selectedTileColor:
                                  cs.primary.withValues(alpha: 0.12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(AppRadii.s),
                              ),
                              title: Text(
                                session.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontWeight: active
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                              ),
                              subtitle: Text(
                                '${session.messages.length} 条消息',
                                style: const TextStyle(fontSize: 11.5),
                              ),
                              onTap: () {
                                provider.selectSession(session.id);
                                widget.onSessionSelected?.call();
                              },
                              trailing: PopupMenuButton<String>(
                                iconSize: 18,
                                onSelected: (action) {
                                  if (action == 'rename') {
                                    _renameDialog(provider, session);
                                  } else if (action == 'delete') {
                                    provider.deleteSession(session.id);
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'rename',
                                    child: Text('重命名'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text(
                                      '删除',
                                      style: TextStyle(color: AppColors.statusRed),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );

        if (widget.embedded) {
          return Material(color: cs.surfaceContainerLowest, child: body);
        }
        return Drawer(child: body);
      },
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
