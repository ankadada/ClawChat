import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../providers/chat_provider.dart';
import '../../services/native_bridge.dart';
import '../../services/preferences_service.dart';
import '../../services/tools/tool_policy.dart';
import '../../widgets/smooth_page_transitions.dart';
import 'settings_shared_widgets.dart';

// ── Level 2: Permissions, Tool Approval & Background Keep-Alive ──────────────

class PermissionsSettingsScreen extends StatefulWidget {
  const PermissionsSettingsScreen({super.key});

  @override
  State<PermissionsSettingsScreen> createState() =>
      _PermissionsSettingsScreenState();
}

class _PermissionsSettingsScreenState extends State<PermissionsSettingsScreen>
    with WidgetsBindingObserver {
  bool? _batteryOptimized;
  NotificationReadinessStatus? _notificationStatus;
  bool _scheduledPostTransitionLoad = false;
  bool _pendingEnableFloatingOnResume = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionLoad) return;
    _scheduledPostTransitionLoad = true;
    runAfterRouteTransition(context, () {
      if (!mounted) return;
      final provider = context.read<ChatProvider>();
      provider.refreshAccessibilityStatus();
      provider.refreshFloatingAssistStatus();
      _refreshBatteryOptimization();
      _refreshNotificationStatus();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      final provider = context.read<ChatProvider>();
      provider.refreshAccessibilityStatus();
      _handleFloatingResume(provider);
      _refreshBatteryOptimization();
      _refreshNotificationStatus();
    }
  }

  Future<void> _handleFloatingResume(ChatProvider provider) async {
    await provider.refreshFloatingAssistStatus(fromResume: true);
    if (!mounted) return;
    if (_pendingEnableFloatingOnResume) {
      _pendingEnableFloatingOnResume = false;
      if (provider.isFloatingAssistEnabled) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('已开启系统悬浮球：切去其他应用即可使用，拖到底部 ✕ 可关闭'),
            duration: Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _handleToggleFloatingAssist(
    ChatProvider provider,
    bool enabled,
  ) async {
    if (!enabled) {
      _pendingEnableFloatingOnResume = false;
      await provider.setFloatingAssistEnabled(false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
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
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已开启系统悬浮球：切去其他应用即可使用，拖到底部 ✕ 可关闭'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    if (provider.hasOverlayPermission) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('悬浮球服务启动失败，请确认通知与后台运行权限已开启后重试'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }

    // Permission not granted yet: open Android's "Display over other apps" page
    // and auto-start as soon as the user returns.
    _pendingEnableFloatingOnResume = true;
    provider.markPendingEnableFloatingAfterOverlayGrant();
    await NativeBridge.openOverlayPermissionSettings();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('请开启「显示在其他应用上层」权限，返回后将自动启动悬浮球'),
        duration: Duration(seconds: 3),
      ),
    );
  }

  Future<void> _refreshNotificationStatus() async {
    try {
      final status = await NativeBridge.getNotificationStatus();
      if (!mounted) return;
      setState(() => _notificationStatus = status);
    } catch (_) {
      // Safe on host tests or non-Android platforms.
    }
  }

  Future<void> _handleNotificationSettingsTap() async {
    final openChannel = _notificationStatus?.canNotify == true;
    try {
      await NativeBridge.openNotificationSettings(
        openCompletionChannel: openChannel,
      );
    } catch (_) {}
    await _refreshNotificationStatus();
  }

  Future<void> _handleExactAlarmTap() async {
    if (_notificationStatus?.canScheduleExactAlarms == true) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已开启精确闹钟权限，定时任务在省电/锁屏下可准时唤醒'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    try {
      await NativeBridge.openExactAlarmSettings();
    } catch (_) {}
    await _refreshNotificationStatus();
  }

  Future<void> _refreshBatteryOptimization() async {
    try {
      final optimized = await NativeBridge.isBatteryOptimized();
      if (!mounted || optimized == _batteryOptimized) return;
      setState(() => _batteryOptimized = optimized);
    } catch (_) {
      // Host tests or platforms without Android battery optimization API.
    }
  }

  Future<void> _handleBatteryOptimizationTap() async {
    if (_batteryOptimized == false) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('已允许后台无限制运行，切后台或锁屏任务不中断'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    try {
      await NativeBridge.requestBatteryOptimization();
    } catch (_) {
      // Safe on host tests or ROMs rejecting the direct intent.
    }
    await _refreshBatteryOptimization();
  }

  Future<void> _showBashAllowPrefixesSheet(
    BuildContext context,
    ChatProvider provider,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _BashAllowPrefixesSheet(provider: provider),
    );
  }

  String _approvalLabel(String mode) => switch (mode) {
        PreferencesService.toolApprovalAlways =>
          '除只读安全工具外，每次执行前都征求同意',
        PreferencesService.toolApprovalAuto =>
          '仅高危工具（bash / 无障碍）首次询问，本会话允许后不再重复（外发始终确认）',
        PreferencesService.toolApprovalSandboxAuto =>
          '沙盒内读写与 bash 全自动执行，仅短信/电话外发与跨 App 无障碍需确认（仍受黑名单与防注入保护）',
        _ => '写入、bash、手机等工具在当前会话首次调用时询问（外发始终确认）',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final prefs = provider.prefs;
        final a11yServiceOn = provider.isAccessibilityServiceEnabled;

        return Scaffold(
          appBar: AppBar(title: const Text('权限、审批与保活')),
          body: centeredSubpageBody(
            children: [
              const SettingsSectionHeader('工具执行与审批'),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.shield_outlined,
                                size: 20,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '工具执行审批策略',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyLarge
                                          ?.copyWith(
                                              fontWeight: FontWeight.w500),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      _approvalLabel(prefs.toolApprovalPolicy),
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                              color: AppColors.mutedText),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final (value, label) in const [
                                (
                                  PreferencesService.toolApprovalAlways,
                                  '每次询问',
                                ),
                                (
                                  PreferencesService.toolApprovalSessionFirst,
                                  '会话首次',
                                ),
                                (
                                  PreferencesService.toolApprovalAuto,
                                  '仅高危',
                                ),
                                (
                                  PreferencesService.toolApprovalSandboxAuto,
                                  '沙盒自动',
                                ),
                              ])
                                ChoiceChip(
                                  key: ValueKey('settings-approval-$value'),
                                  label: Text(label),
                                  selected: prefs.toolApprovalPolicy == value,
                                  onSelected: (selected) {
                                    if (!selected) return;
                                    provider.setToolApprovalPolicy(value);
                                  },
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const Divider(),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Agent 运行模式',
                            style: Theme.of(context)
                                .textTheme
                                .bodyLarge
                                ?.copyWith(fontWeight: FontWeight.w500),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            provider.agentMode == AgentMode.plan
                                ? 'Plan 只读规划：禁用并硬拦截所有写入、命令与设备执行工具'
                                : 'Action 正常执行：按上方审批策略执行读写与自动化工具',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: AppColors.mutedText),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            children: [
                              ChoiceChip(
                                key: const ValueKey('settings-agent-mode-action'),
                                label: const Text('Action 执行'),
                                selected: provider.agentMode == AgentMode.action,
                                onSelected: (s) => s
                                    ? provider.setAgentMode(AgentMode.action)
                                    : null,
                              ),
                              ChoiceChip(
                                key: const ValueKey('settings-agent-mode-plan'),
                                label: const Text('Plan 只读'),
                                selected: provider.agentMode == AgentMode.plan,
                                onSelected: (s) => s
                                    ? provider.setAgentMode(AgentMode.plan)
                                    : null,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const Divider(),
                    ListTile(
                      key: const ValueKey('settings-bash-allow-prefixes-entry'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.bolt_rounded, size: 20),
                      title: const Text('已放行的 Shell 命令前缀'),
                      subtitle: Text(
                        provider.bashCommandAllowPrefixes.isEmpty
                            ? '暂无 · 审批 bash 时可一键放行安全单命令前缀'
                            : '已放行 ${provider.bashCommandAllowPrefixes.length} 项：${provider.bashCommandAllowPrefixes.join(', ')}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () =>
                          _showBashAllowPrefixesSheet(context, provider),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('无障碍自动化与后台保活'),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      secondary:
                          const Icon(Icons.accessibility_new_rounded, size: 20),
                      title: const Text('启用 Android 无障碍 UI 自动化'),
                      subtitle: Text(
                        a11yServiceOn
                            ? '系统无障碍服务已开启，Agent 可使用 android_ui 跨 App 操作'
                            : '系统无障碍服务未开启，需在下方前往系统设置手动授权',
                      ),
                      value: prefs.allowAccessibilityUi,
                      onChanged: (v) => provider.setAllowAccessibilityUi(v),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(AppRadii.s),
                        onTap: () async {
                          await NativeBridge.openAccessibilitySettings();
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: (a11yServiceOn
                                    ? AppColors.statusGreen
                                    : AppColors.statusAmber)
                                .withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(AppRadii.s),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                a11yServiceOn
                                    ? Icons.check_circle_outline_rounded
                                    : Icons.open_in_new_rounded,
                                size: 18,
                                color: a11yServiceOn
                                    ? AppColors.statusGreen
                                    : AppColors.statusAmber,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  a11yServiceOn
                                      ? '查看系统无障碍服务设置'
                                      : '前往 Android 系统设置开启 ClawChat 无障碍服务',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                    color: a11yServiceOn
                                        ? AppColors.statusGreen
                                        : AppColors.statusAmber,
                                  ),
                                ),
                              ),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 18,
                                color: a11yServiceOn
                                    ? AppColors.statusGreen
                                    : AppColors.statusAmber,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const Divider(),
                    SwitchListTile(
                      key: const ValueKey('settings-floating-assist-switch'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      secondary: Icon(
                        provider.isFloatingAssistEnabled
                            ? Icons.bubble_chart_rounded
                            : Icons.bubble_chart_outlined,
                        size: 20,
                        color: provider.isFloatingAssistEnabled
                            ? cs.primary
                            : null,
                      ),
                      title: const Text('系统悬浮球（任意应用随叫随到）'),
                      subtitle: Text(
                        provider.isFloatingAssistEnabled
                            ? (a11yServiceOn
                                ? '运行中 · 切出 ClawChat 后显示，支持识屏总结、屏幕翻译与随时问 AI'
                                : '运行中 · 可随时问 AI（开启上方无障碍后解锁识屏总结与翻译）')
                            : (provider.hasOverlayPermission
                                ? '在微信、浏览器等任意应用上悬浮小球，就地流式识屏、翻译与问 AI'
                                : '需开启「显示在其他应用上层」权限，开启后可在任意应用就地呼出'),
                      ),
                      value: provider.isFloatingAssistEnabled,
                      onChanged: (v) =>
                          _handleToggleFloatingAssist(provider, v),
                    ),
                    const Divider(),
                    ListTile(
                      key: const ValueKey(
                          'settings-battery-optimization-entry'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      leading: Icon(
                        _batteryOptimized == false
                            ? Icons.battery_charging_full_rounded
                            : (_batteryOptimized == true
                                ? Icons.battery_alert_rounded
                                : Icons.battery_std_rounded),
                        size: 20,
                        color: _batteryOptimized == false
                            ? AppColors.statusGreen
                            : (_batteryOptimized == true
                                ? AppColors.statusAmber
                                : null),
                      ),
                      title: const Text('后台运行保活（忽略电池优化）'),
                      subtitle: Text(
                        _batteryOptimized == false
                            ? '已设为无限制 · 切后台或锁屏任务持续运行，完成后通知提醒'
                            : (_batteryOptimized == true
                                ? '受系统省电限制，长任务切后台可能断连 · 点此一键设为无限制'
                                : '允许切后台或锁屏时保持长任务与网络连接不断开'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Icon(
                        _batteryOptimized == false
                            ? Icons.check_circle_outline_rounded
                            : Icons.chevron_right_rounded,
                        color: _batteryOptimized == false
                            ? AppColors.statusGreen
                            : null,
                      ),
                      onTap: _handleBatteryOptimizationTap,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('完成提醒与定时唤醒'),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SwitchListTile(
                      key: const ValueKey('settings-notify-on-complete-switch'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      secondary: Icon(
                        Icons.notifications_active_outlined,
                        size: 20,
                        color: provider.notifyOnComplete ? cs.primary : null,
                      ),
                      title: const Text('任务完成通知提醒'),
                      subtitle: const Text(
                        '后台回复完成、定时任务结束，或在 App 内切去其他会话时提醒',
                      ),
                      value: provider.notifyOnComplete,
                      onChanged: provider.setNotifyOnComplete,
                    ),
                    const Divider(),
                    ListTile(
                      key: const ValueKey('settings-notification-status-entry'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      leading: Icon(
                        _notificationStatus == null
                            ? Icons.notifications_outlined
                            : (_notificationStatus!.hasBannerAlert
                                ? Icons.mark_chat_read_outlined
                                : Icons.notifications_off_outlined),
                        size: 20,
                        color: _notificationStatus == null
                            ? null
                            : (_notificationStatus!.hasBannerAlert
                                ? AppColors.statusGreen
                                : AppColors.statusAmber),
                      ),
                      title: const Text('系统通知与横幅通道'),
                      subtitle: Text(
                        _notificationStatus == null
                            ? '检查系统通知权限与「ClawChat Agent」横幅提醒通道'
                            : (!_notificationStatus!.granted ||
                                    !_notificationStatus!.notificationsEnabled
                                ? '系统通知未授权，后台完成将无法弹窗 · 点此一键开启'
                                : (!_notificationStatus!.completionChannelEnabled
                                    ? '「ClawChat Agent」完成通知通道已关闭 · 点此开启'
                                    : (!_notificationStatus!.completionChannelHigh
                                        ? '完成通道未开启横幅/提醒（部分 ROM 默认折叠）· 点此调整'
                                        : '系统通知与高优横幅已就绪 · 点此管理通道'))),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Icon(
                        _notificationStatus?.hasBannerAlert == true
                            ? Icons.check_circle_outline_rounded
                            : Icons.chevron_right_rounded,
                        color: _notificationStatus?.hasBannerAlert == true
                            ? AppColors.statusGreen
                            : null,
                      ),
                      onTap: _handleNotificationSettingsTap,
                    ),
                    const Divider(),
                    ListTile(
                      key: const ValueKey('settings-exact-alarm-entry'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      leading: Icon(
                        Icons.alarm_on_rounded,
                        size: 20,
                        color: _notificationStatus?.canScheduleExactAlarms == true
                            ? AppColors.statusGreen
                            : (_notificationStatus?.canScheduleExactAlarms == false
                                ? AppColors.statusAmber
                                : null),
                      ),
                      title: const Text('定时任务精确闹钟唤醒'),
                      subtitle: Text(
                        _notificationStatus?.canScheduleExactAlarms == true
                            ? '已允许精确唤醒 · 锁屏省电也能准时触发到期任务'
                            : (_notificationStatus?.canScheduleExactAlarms == false
                                ? '当前使用省电近似唤醒，可能延迟几分钟 · 点此开启精确闹钟'
                                : '通过 Android AlarmManager 在后台/锁屏按计划唤醒任务'),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Icon(
                        _notificationStatus?.canScheduleExactAlarms == true
                            ? Icons.check_circle_outline_rounded
                            : Icons.chevron_right_rounded,
                        color: _notificationStatus?.canScheduleExactAlarms == true
                            ? AppColors.statusGreen
                            : null,
                      ),
                      onTap: _handleExactAlarmTap,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('高危外发能力'),
              Card(
                child: Column(
                  children: [
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      secondary: const Icon(Icons.phone_outlined, size: 20),
                      title: const Text('允许 Agent 直接拨打电话'),
                      subtitle: const Text('默认关闭，开启后仍会每次询问确认'),
                      value: prefs.allowPhoneCall,
                      onChanged: (v) =>
                          setState(() => prefs.allowPhoneCall = v),
                    ),
                    const Divider(),
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      secondary: const Icon(Icons.sms_outlined, size: 20),
                      title: const Text('允许 Agent 发送短信'),
                      subtitle: const Text('默认关闭，开启后每次外发仍需二次确认'),
                      value: prefs.allowSms,
                      onChanged: (v) => setState(() => prefs.allowSms = v),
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
}


class _BashAllowPrefixesSheet extends StatefulWidget {
  const _BashAllowPrefixesSheet({required this.provider});

  final ChatProvider provider;

  @override
  State<_BashAllowPrefixesSheet> createState() =>
      _BashAllowPrefixesSheetState();
}

class _BashAllowPrefixesSheetState extends State<_BashAllowPrefixesSheet> {
  static const _suggestions = [
    'git',
    'ls',
    'cat',
    'grep',
    'rg',
    'find',
    'pytest',
    'python3',
    'npm',
  ];

  final _inputController = TextEditingController();
  String? _errorText;

  @override
  void dispose() {
    _inputController.dispose();
    super.dispose();
  }

  void _addPrefix(String raw) {
    final safe = ToolPolicy.extractSafeBashPrefix(raw);
    if (safe == null) {
      setState(() {
        _errorText = '仅支持安全的单条命令名（不可含管道/链式符号或高危命令如 rm/curl/sh）';
      });
      return;
    }
    widget.provider.addAllowedBashPrefix(safe);
    _inputController.clear();
    setState(() => _errorText = null);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final prefixes = widget.provider.bashCommandAllowPrefixes;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(18, 4, 18, 18 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '已放行的 Shell 命令前缀',
                style: Theme.of(context)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              const Text(
                '支持单条命令以及安全的 cd ... &&、2>&1 与只读过滤管道（| head / tail / grep / wc 等）；任何文件重定向（> / <）、命令替换（\$() / `）或命中拒绝规则的命令仍会拦截或询问。',
                style: TextStyle(fontSize: 12, color: AppColors.mutedText),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('bash-prefix-input'),
                      controller: _inputController,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        hintText: '输入命令名（如 git、pytest）',
                        isDense: true,
                      ),
                      onSubmitted: _addPrefix,
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('bash-prefix-add-button'),
                    onPressed: () => _addPrefix(_inputController.text),
                    child: const Text('添加'),
                  ),
                ],
              ),
              if (_errorText != null) ...[
                const SizedBox(height: 6),
                Text(
                  _errorText!,
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ],
              const SizedBox(height: 12),
              if (prefixes.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    '暂未放行任何命令前缀',
                    style: TextStyle(fontSize: 12.5, color: AppColors.mutedText),
                  ),
                )
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final prefix in prefixes)
                      InputChip(
                        key: ValueKey('allowed-bash-prefix-$prefix'),
                        label: Text(prefix),
                        onDeleted: () {
                          widget.provider.removeAllowedBashPrefix(prefix);
                          setState(() {});
                        },
                      ),
                  ],
                ),
              const SizedBox(height: 12),
              const Text(
                '常用安全前缀快速添加',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AppColors.mutedText,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final s in _suggestions)
                    if (!prefixes.contains(s))
                      ActionChip(
                        visualDensity: VisualDensity.compact,
                        label:
                            Text('+ $s', style: const TextStyle(fontSize: 12)),
                        onPressed: () => _addPrefix(s),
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

