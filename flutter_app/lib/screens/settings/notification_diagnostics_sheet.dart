import 'package:flutter/material.dart';

import '../../app.dart';
import '../../services/native_bridge.dart';
import '../../services/native_feel_and_live_bridge.dart';

/// Compact summary row helper extracted from [PermissionsSettingsScreen] so
/// the permissions screen stays compact and links directly into live
/// notification diagnostics.
class NotificationStatusSummaryTile extends StatelessWidget {
  const NotificationStatusSummaryTile({
    super.key,
    required this.status,
    required this.onTap,
  });

  final NotificationReadinessStatus? status;
  final VoidCallback onTap;

  static String subtitleFor(NotificationReadinessStatus? status) {
    if (status == null) {
      return '检查系统通知权限、4 个分场景通道、实时更新与测试通知';
    }
    if (!status.granted || !status.notificationsEnabled) {
      return '系统通知未授权，后台完成将无法弹窗 · 点此诊断与开启';
    }
    if (!status.completionChannelEnabled) {
      return '「ClawChat Agent」完成通知通道已关闭 · 点此诊断与开启';
    }
    if (!status.completionChannelHigh) {
      return '完成通道未开启横幅/提醒（部分 ROM 默认折叠）· 点此诊断';
    }
    return '系统通知与高优横幅已就绪 · 点此查看 4 通道诊断与发测试通知';
  }

  @override
  Widget build(BuildContext context) {
    final ready = status?.hasBannerAlert == true;
    return ListTile(
      key: const ValueKey('settings-notification-status-entry'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Icon(
        status == null
            ? Icons.notifications_outlined
            : (ready
                ? Icons.mark_chat_read_outlined
                : Icons.notifications_off_outlined),
        size: 20,
        color: status == null
            ? null
            : (ready ? AppColors.statusGreen : AppColors.statusAmber),
      ),
      title: const Text('系统通知、实时更新与诊断'),
      subtitle: Text(
        subtitleFor(status),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Icon(
        ready ? Icons.check_circle_outline_rounded : Icons.chevron_right_rounded,
        color: ready ? AppColors.statusGreen : null,
      ),
      onTap: onTap,
    );
  }
}

Future<void> showNotificationDiagnosticsSheet(
  BuildContext context, {
  Future<NotificationDiagnosticsReport?> Function()? diagnosticsLoader,
  Future<TestNotificationResult> Function({String channelKey})? testSender,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => NotificationDiagnosticsSheet(
      diagnosticsLoader: diagnosticsLoader,
      testSender: testSender,
    ),
  );
}

class NotificationDiagnosticsSheet extends StatefulWidget {
  const NotificationDiagnosticsSheet({
    super.key,
    this.diagnosticsLoader,
    this.testSender,
  });

  final Future<NotificationDiagnosticsReport?> Function()? diagnosticsLoader;
  final Future<TestNotificationResult> Function({String channelKey})?
      testSender;

  @override
  State<NotificationDiagnosticsSheet> createState() =>
      _NotificationDiagnosticsSheetState();
}

class _NotificationDiagnosticsSheetState
    extends State<NotificationDiagnosticsSheet> {
  NotificationDiagnosticsReport? _report;
  bool _loading = true;
  bool _sendingTest = false;
  String? _testFeedback;
  bool _testSucceeded = false;

  @override
  void initState() {
    super.initState();
    _loadDiagnostics();
  }

  Future<void> _loadDiagnostics() async {
    if (!mounted) return;
    setState(() => _loading = true);
    final loader = widget.diagnosticsLoader ??
        NativeFeelAndLiveBridge.getNotificationDiagnostics;
    NotificationDiagnosticsReport? report;
    try {
      report = await loader();
    } catch (_) {
      report = null;
    }
    if (!mounted) return;
    setState(() {
      _report = report;
      _loading = false;
    });
  }

  Future<void> _sendTest({String channelKey = 'completion'}) async {
    if (!mounted || _sendingTest) return;
    setState(() {
      _sendingTest = true;
      _testFeedback = null;
    });
    final sender =
        widget.testSender ?? NativeFeelAndLiveBridge.sendTestNotification;
    TestNotificationResult result;
    try {
      result = await sender(channelKey: channelKey);
    } catch (e) {
      result = TestNotificationResult(
        sent: false,
        channelId: '',
        reason: '发送异常：$e',
      );
    }
    if (!mounted) return;
    setState(() {
      _sendingTest = false;
      _testSucceeded = result.sent;
      _testFeedback = result.sent
          ? '测试通知已发送（通道：${result.channelId}），请检查状态栏/横幅提醒'
          : '测试通知未送达：${result.reason}';
    });
  }

  String _channelRoleLabel(String key) => switch (key) {
        'status' => '静默进度 / 实时胶囊',
        'approval' => '工具审批（高优提醒）',
        'completion' => '任务完成（高优横幅）',
        'failure' => '任务异常（独立失败提醒）',
        _ => '通知通道',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final report = _report;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;

    return ConstrainedBox(
      key: const ValueKey('notification-diagnostics-sheet'),
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.notifications_active_outlined,
                    size: 20, color: cs.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '通知与实时更新诊断',
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  tooltip: '刷新诊断',
                  onPressed: _loading ? null : _loadDiagnostics,
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Flexible(
              child: _loading
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 28),
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : report == null
                      ? const Padding(
                          padding: EdgeInsets.symmetric(vertical: 24),
                          child: Text(
                            '当前平台暂不支持原生通知诊断，请在 Android 设备上查看。',
                            style: TextStyle(color: AppColors.mutedText),
                          ),
                        )
                      : ListView(
                          shrinkWrap: true,
                          children: [
                            _buildPermissionCard(context, report, cs),
                            const SizedBox(height: 10),
                            _buildChannelsCard(context, report, cs),
                            const SizedBox(height: 10),
                            _buildOemLiveUpdateCard(context, report, cs),
                            if (_testFeedback != null) ...[
                              const SizedBox(height: 10),
                              Container(
                                key: const ValueKey(
                                    'notification-test-feedback-banner'),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: (_testSucceeded
                                          ? AppColors.statusGreen
                                          : AppColors.statusAmber)
                                      .withValues(alpha: 0.12),
                                  borderRadius:
                                      BorderRadius.circular(AppRadii.s),
                                ),
                                child: Text(
                                  _testFeedback!,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: _testSucceeded
                                        ? AppColors.statusGreen
                                        : AppColors.statusAmber,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('notification-open-system-settings'),
                    onPressed: () async {
                      await NativeBridge.openNotificationSettings(
                        openCompletionChannel: false,
                      );
                      if (!mounted) return;
                      await _loadDiagnostics();
                    },
                    icon: const Icon(Icons.tune_rounded, size: 17),
                    label: const Text('系统通知设置'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey('notification-send-test-button'),
                    onPressed: _sendingTest ? null : () => _sendTest(),
                    icon: _sendingTest
                        ? const SizedBox(
                            width: 15,
                            height: 15,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.send_rounded, size: 17),
                    label: const Text('发送测试通知'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionCard(
    BuildContext context,
    NotificationDiagnosticsReport report,
    ColorScheme cs,
  ) {
    final ok = report.granted && report.notificationsEnabled;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Row(
        children: [
          Icon(
            ok ? Icons.verified_user_outlined : Icons.warning_amber_rounded,
            size: 20,
            color: ok ? AppColors.statusGreen : AppColors.statusAmber,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'POST_NOTIFICATIONS 权限与系统总开关',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  ok
                      ? '已授权并开启系统通知（锁屏隐私脱敏默认启用）'
                      : (!report.granted
                          ? '未授予通知运行时权限，无法弹出任何提醒'
                          : '应用通知总开关在系统设置中被关闭'),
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
    );
  }

  Widget _buildChannelsCard(
    BuildContext context,
    NotificationDiagnosticsReport report,
    ColorScheme cs,
  ) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '4 个独立通知通道',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          for (final ch in report.channels)
            Padding(
              key: ValueKey('notification-channel-row-${ch.key}'),
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: [
                  Icon(
                    ch.enabled
                        ? Icons.check_circle_outline_rounded
                        : Icons.cancel_outlined,
                    size: 17,
                    color: ch.enabled
                        ? AppColors.statusGreen
                        : AppColors.statusRed,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          ch.name.isNotEmpty ? ch.name : ch.id,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          '${_channelRoleLabel(ch.key)} · ${ch.enabled ? (ch.isHighImportance ? '高优提醒' : '已开启') : '已关闭'}',
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppColors.mutedText,
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: () async {
                      await NativeFeelAndLiveBridge
                          .openNotificationChannelSettings(ch.id);
                      if (!mounted) return;
                      await _loadDiagnostics();
                    },
                    child: const Text('管理'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildOemLiveUpdateCard(
    BuildContext context,
    NotificationDiagnosticsReport report,
    ColorScheme cs,
  ) {
    final badgeText = report.android16Supported
        ? (report.promotedLiveUpdatesAllowed
            ? 'Android 16 实时更新已允许'
            : 'Android 16 实时更新待开启')
        : (report.isHyperOs
            ? 'HyperOS 焦点通知引导'
            : 'OEM 胶囊与锁屏隐私说明');
    final badgeColor = report.promotedLiveUpdatesAllowed
        ? AppColors.statusGreen
        : cs.primary;
    return Container(
      key: const ValueKey('notification-oem-live-guide-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.bolt_rounded, size: 18, color: badgeColor),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  badgeText,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            report.oemGuideSummary.isNotEmpty
                ? report.oemGuideSummary
                : 'Android 16 支持实时更新胶囊，小米 HyperOS 支持焦点通知；锁屏时自动隐藏会话标题与内容正文。',
            style: const TextStyle(fontSize: 12, color: AppColors.mutedText),
          ),
        ],
      ),
    );
  }
}
