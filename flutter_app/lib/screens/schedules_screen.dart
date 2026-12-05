import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../app.dart';
import '../models/scheduled_task.dart';
import '../providers/chat_provider.dart';

/// Lightweight local scheduled tasks & execution history screen.
class SchedulesScreen extends StatefulWidget {
  const SchedulesScreen({super.key});

  @override
  State<SchedulesScreen> createState() => _SchedulesScreenState();
}

class _SchedulesScreenState extends State<SchedulesScreen> {
  static const _uuid = Uuid();
  int _tabIndex = 0; // 0 = tasks, 1 = history

  Future<void> _openEditor({ScheduledTask? existing}) async {
    final chat = context.read<ChatProvider>();
    final result = await showDialog<ScheduledTask>(
      context: context,
      builder: (_) => _ScheduleEditorDialog(
        existing: existing,
        defaultWorkspaceId: chat.activeWorkspace.id,
        idGenerator: _uuid.v4,
      ),
    );
    if (result == null || !mounted) return;
    await chat.saveScheduledTask(result);
  }

  Future<void> _runNow(ScheduledTask task) async {
    final chat = context.read<ChatProvider>();
    if (chat.isScheduledTaskRunning(task.id)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('定时任务「${task.title}」正在运行中')),
      );
      return;
    }
    if (chat.runningSessionCount >= chat.prefs.maxConcurrentAgents) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            '当前已有 ${chat.runningSessionCount} 个会话正在运行（上限 ${chat.prefs.maxConcurrentAgents}），请先等待完成或停止一个会话',
          ),
        ),
      );
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('已启动定时任务「${task.title}」'),
        duration: const Duration(seconds: 2),
      ),
    );
    unawaited(
      chat.runScheduledTaskNow(
        task.id,
        selectOnStart: true,
        onSessionCreated: (sessionId) {
          if (!mounted) return;
          chat.selectSession(sessionId);
          Navigator.of(context).popUntil((route) => route.isFirst);
        },
      ),
    );
  }

  void _openHistorySession(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return;
    final chat = context.read<ChatProvider>();
    if (!chat.sessions.any((s) => s.id == sessionId)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('对应对话会话已被删除')),
      );
      return;
    }
    chat.selectSession(sessionId);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Consumer<ChatProvider>(
      builder: (context, chat, _) {
        final tasks = chat.scheduledTasks;
        final history = chat.scheduleHistory;

        return Scaffold(
          appBar: AppBar(
            title: const Text('定时任务'),
            actions: [
              IconButton(
                key: const ValueKey('schedules-add-button'),
                tooltip: '新建定时任务',
                icon: const Icon(Icons.add_rounded),
                onPressed: () => _openEditor(),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<int>(
                      segments: [
                        ButtonSegment<int>(
                          value: 0,
                          label: Text('任务 (${tasks.length})'),
                          icon: const Icon(Icons.schedule_rounded, size: 16),
                        ),
                        ButtonSegment<int>(
                          value: 1,
                          label: Text('运行记录 (${history.length})'),
                          icon: const Icon(Icons.history_rounded, size: 16),
                        ),
                      ],
                      selected: {_tabIndex},
                      onSelectionChanged: (values) {
                        setState(() => _tabIndex = values.first);
                      },
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(
                    '已接入 Android 系统闹钟唤醒：后台/锁屏到点自动执行并推送完成通知；若进程曾被系统清理，将弹到期提醒一键执行。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: _tabIndex == 0
                      ? _buildTasksList(theme, cs, chat, tasks)
                      : _buildHistoryList(theme, cs, history),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildTasksList(
    ThemeData theme,
    ColorScheme cs,
    ChatProvider chat,
    List<ScheduledTask> tasks,
  ) {
    if (tasks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.schedule_send_outlined,
                size: 44,
                color: cs.primary.withValues(alpha: 0.7),
              ),
              const SizedBox(height: 12),
              Text(
                '暂无定时任务',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '例如每天早间整理待办、工作日定时检查工作区 Git 状态或抓取资讯摘要。',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const ValueKey('schedules-empty-create-button'),
                onPressed: () => _openEditor(),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('新建定时任务'),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: tasks.length,
      separatorBuilder: (_, __) => const SizedBox(height: 10),
      itemBuilder: (context, index) {
        final task = tasks[index];
        return Card(
          key: ValueKey('schedule-task-${task.id}'),
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            task.title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            task.nextRunAt != null && task.enabled
                                ? '${task.scheduleSummary} · 下次 ${_formatShortDate(task.nextRunAt!)}'
                                : '${task.scheduleSummary} · 已暂停',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: task.enabled,
                      onChanged: (val) =>
                          chat.toggleScheduledTask(task.id, val),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  task.prompt,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
                if (task.silentWhenUnchanged || task.hasQuietHours) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (task.silentWhenUnchanged)
                        Text(
                          '静默回报',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.primary,
                          ),
                        ),
                      if (task.hasQuietHours)
                        Text(
                          '免打扰 ${task.quietHoursSummary}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    ActionChip(
                      key: ValueKey('schedule-run-now-${task.id}'),
                      avatar: const Icon(Icons.play_arrow_rounded, size: 16),
                      label: const Text('立即执行'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _runNow(task),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.edit_outlined, size: 15),
                      label: const Text('编辑'),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _openEditor(existing: task),
                    ),
                    ActionChip(
                      avatar: Icon(
                        Icons.delete_outline,
                        size: 15,
                        color: cs.error,
                      ),
                      label: Text('删除', style: TextStyle(color: cs.error)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => chat.deleteScheduledTask(task.id),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHistoryList(
    ThemeData theme,
    ColorScheme cs,
    List<ScheduleRunRecord> history,
  ) {
    if (history.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '还没有定时任务运行记录',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: history.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final rec = history[index];
        final statusColor = switch (rec.status) {
          'ok' => AppColors.statusGreen,
          'silent' => cs.onSurfaceVariant,
          'error' => AppColors.statusRed,
          _ => AppColors.statusAmber,
        };
        final statusLabel = switch (rec.status) {
          'ok' => '完成',
          'silent' => '静默归档',
          'error' => '失败',
          _ => '运行中',
        };
        return ListTile(
          key: ValueKey('schedule-history-${rec.id}'),
          leading: Icon(
            rec.status == 'ok'
                ? Icons.check_circle_outline_rounded
                : (rec.status == 'silent'
                    ? Icons.notifications_off_outlined
                    : (rec.status == 'error'
                        ? Icons.error_outline_rounded
                        : Icons.hourglass_top_rounded)),
            color: statusColor,
          ),
          title: Text(
            '${rec.taskTitle} · $statusLabel',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            rec.summary != null && rec.summary!.isNotEmpty
                ? '${_formatShortDate(rec.startedAt)} · ${rec.summary}'
                : _formatShortDate(rec.startedAt),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: rec.sessionId != null
              ? const Icon(Icons.chevron_right)
              : null,
          onTap: () => _openHistorySession(rec.sessionId),
        );
      },
    );
  }

  static String _formatShortDate(DateTime value) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(value.month)}-${two(value.day)} ${two(value.hour)}:${two(value.minute)}';
  }
}

class _ScheduleEditorDialog extends StatefulWidget {
  const _ScheduleEditorDialog({
    this.existing,
    required this.defaultWorkspaceId,
    required this.idGenerator,
  });

  final ScheduledTask? existing;
  final String defaultWorkspaceId;
  final String Function() idGenerator;

  @override
  State<_ScheduleEditorDialog> createState() => _ScheduleEditorDialogState();
}

class _ScheduleEditorDialogState extends State<_ScheduleEditorDialog> {
  late final TextEditingController _titleController;
  late final TextEditingController _promptController;
  late ScheduleCadence _cadence;
  late int _hour;
  late int _minute;
  late bool _silentWhenUnchanged;
  late bool _quietHoursEnabled;
  late int _quietStartHour;
  late int _quietEndHour;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleController = TextEditingController(text: e?.title ?? '');
    _promptController = TextEditingController(text: e?.prompt ?? '');
    _cadence = e?.cadence ?? ScheduleCadence.daily;
    _hour = e?.hour ?? 9;
    _minute = e?.minute ?? 0;
    _silentWhenUnchanged = e?.silentWhenUnchanged ?? false;
    _quietHoursEnabled = e?.hasQuietHours ?? false;
    _quietStartHour = e?.quietStartHour ?? 23;
    _quietEndHour = e?.quietEndHour ?? 8;
  }

  @override
  void dispose() {
    _titleController.dispose();
    _promptController.dispose();
    super.dispose();
  }

  Future<void> _pickTime() async {
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(hour: _hour, minute: _minute),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _hour = picked.hour;
      _minute = picked.minute;
    });
  }

  void _submit() {
    final title = _titleController.text.trim();
    final prompt = _promptController.text.trim();
    if (title.isEmpty || prompt.isEmpty) {
      setState(() => _error = '请填写任务名称和要执行的提示词');
      return;
    }
    if (_quietHoursEnabled && _quietStartHour == _quietEndHour) {
      setState(() => _error = '免打扰开始和结束时间不能相同');
      return;
    }
    final now = DateTime.now();
    final existing = widget.existing;
    final quietStart = _quietHoursEnabled ? _quietStartHour : null;
    final quietEnd = _quietHoursEnabled ? _quietEndHour : null;
    final task = ScheduledTask(
      id: existing?.id ?? widget.idGenerator(),
      title: title,
      prompt: prompt,
      cadence: _cadence,
      hour: _hour,
      minute: _minute,
      enabled: existing?.enabled ?? true,
      silentWhenUnchanged: _silentWhenUnchanged,
      quietStartHour: quietStart,
      quietEndHour: quietEnd,
      workspaceId: existing?.workspaceId ?? widget.defaultWorkspaceId,
      createdAt: existing?.createdAt ?? now,
      lastRunAt: existing?.lastRunAt,
      lastSessionId: existing?.lastSessionId,
      lastStatus: existing?.lastStatus,
      nextRunAt: ScheduledTask.computeNextRunOutsideQuietHours(
        _cadence,
        hour: _hour,
        minute: _minute,
        after: now,
        quietStartHour: quietStart,
        quietEndHour: quietEnd,
      ),
    );
    Navigator.of(context).pop(task);
  }

  @override
  Widget build(BuildContext context) {
    final timeStr =
        '${_hour.toString().padLeft(2, '0')}:${_minute.toString().padLeft(2, '0')}';

    return AlertDialog(
      title: Text(widget.existing == null ? '新建定时任务' : '编辑定时任务'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('schedule-title-input'),
              controller: _titleController,
              decoration: const InputDecoration(
                labelText: '任务名称',
                hintText: '例如：每日待办简报',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('schedule-prompt-input'),
              controller: _promptController,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: '执行指令（Prompt）',
                hintText: '到期后自动发送给 Agent 执行的内容',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in ScheduleCadence.values)
                  ChoiceChip(
                    label: Text(c.label),
                    selected: _cadence == c,
                    onSelected: (_) => setState(() => _cadence = c),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _pickTime,
              icon: const Icon(Icons.access_time_rounded, size: 18),
              label: Text(
                _cadence == ScheduleCadence.hourly
                    ? '每小时第 ${_minute.toString().padLeft(2, '0')} 分执行'
                    : '触发时间：$timeStr',
              ),
            ),
            const SizedBox(height: 6),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('无变化时静默归档'),
              subtitle: const Text('巡检无重要变化时不发完成通知'),
              value: _silentWhenUnchanged,
              onChanged: (v) => setState(() => _silentWhenUnchanged = v),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('免打扰时段'),
              subtitle: Text(
                _quietHoursEnabled
                    ? '${_quietStartHour.toString().padLeft(2, '0')}:00 至 ${_quietEndHour.toString().padLeft(2, '0')}:00 自动顺延'
                    : '关闭（到点即执行）',
              ),
              value: _quietHoursEnabled,
              onChanged: (v) => setState(() => _quietHoursEnabled = v),
            ),
            if (_quietHoursEnabled)
              Row(
                children: [
                  const Text('起止：', style: TextStyle(fontSize: 12.5)),
                  DropdownButton<int>(
                    value: _quietStartHour,
                    isDense: true,
                    items: [
                      for (var h = 0; h < 24; h++)
                        DropdownMenuItem(
                          value: h,
                          child: Text('${h.toString().padLeft(2, '0')}:00'),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _quietStartHour = v);
                    },
                  ),
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 6),
                    child: Text('–'),
                  ),
                  DropdownButton<int>(
                    value: _quietEndHour,
                    isDense: true,
                    items: [
                      for (var h = 0; h < 24; h++)
                        DropdownMenuItem(
                          value: h,
                          child: Text('${h.toString().padLeft(2, '0')}:00'),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _quietEndHour = v);
                    },
                  ),
                ],
              ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.error,
                  fontSize: 12,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('schedule-save-button'),
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}
