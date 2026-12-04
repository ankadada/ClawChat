import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app.dart';
import '../constants.dart';
import '../layout/foldable_layout.dart';
import '../providers/chat_provider.dart';
import '../services/app_update_service.dart';
import '../services/machine_health_probe.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../widgets/app_update_sheet.dart';
import '../widgets/claw_brand_mark.dart';
import '../widgets/smooth_page_transitions.dart';
import 'model_api_settings_screen.dart';
import 'schedules_screen.dart';
import 'settings_subpages.dart';
import 'workspaces_screen.dart';

export 'settings_subpages.dart';

/// Clean, compact Level-1 Settings hub organized into 3 scannable groups.
///
/// Every heavy domain (Model & API, Skills & Secrets, Permissions & Keep-Alive,
/// Linux Sandbox & Data, Appearance) navigates to a dedicated Level-2 screen so
/// the root Settings page stays short, calm, and fixed-height regardless of how
/// many skills, memories, or rules are installed.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    this.updateService,
    this.updateDownloadManager,
  });

  final AppUpdateService? updateService;
  final AppUpdateDownloadManager? updateDownloadManager;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  MachineDiskUsage? _diskUsage;
  bool? _batteryOptimized;
  bool _scheduledPostTransitionRefresh = false;
  AppUpdateCheckResult? _lastUpdateCheck;

  AppUpdateService get _updateService =>
      widget.updateService ?? AppUpdateService();

  AppUpdateDownloadManager get _downloadManager =>
      widget.updateDownloadManager ?? AppUpdateDownloadManager.instance;

  Future<void> _openUpdateSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => AppUpdateSheet(
        service: _updateService,
        downloadManager: _downloadManager,
        onChecked: (result) {
          if (!mounted) return;
          setState(() => _lastUpdateCheck = result);
        },
      ),
    );
  }

  void _onUpdateDownloadChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _downloadManager.addListener(_onUpdateDownloadChanged);
    _diskUsage = MachineHealthProbe.cachedDiskUsage;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionRefresh) return;
    _scheduledPostTransitionRefresh = true;
    runAfterRouteTransition(context, () {
      if (mounted) _runPostTransitionRefresh();
    });
  }

  void _runPostTransitionRefresh() {
    if (!mounted) return;
    final provider = context.read<ChatProvider>();
    provider.refreshAccessibilityStatus();
    provider.reloadSkills();
    _refreshBatteryOptimization();
    _loadDiskUsage();
  }

  @override
  void dispose() {
    _downloadManager.removeListener(_onUpdateDownloadChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      context.read<ChatProvider>().refreshAccessibilityStatus();
      _refreshBatteryOptimization();
    }
  }

  Future<void> _refreshBatteryOptimization() async {
    try {
      final optimized = await NativeBridge.isBatteryOptimized();
      if (!mounted || optimized == _batteryOptimized) return;
      setState(() => _batteryOptimized = optimized);
    } catch (_) {}
  }

  Future<void> _loadDiskUsage() async {
    try {
      final disk = await MachineHealthProbe().diskUsage();
      if (!mounted) return;
      setState(() => _diskUsage = disk);
    } catch (_) {}
  }

  void _pushSubpage(BuildContext context, Widget page, ChatProvider provider) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => page),
    ).then((_) {
      if (!mounted) return;
      provider.notifyProfilesChanged();
      _refreshBatteryOptimization();
      _loadDiskUsage();
      setState(() {});
    });
  }

  Widget _buildCoreGroup(BuildContext context, ChatProvider provider) {
    final profile = provider.activeProfile;
    final cs = Theme.of(context).colorScheme;
    final hasKey = profile.hasUsableCredentials;
    final formatLabel = switch (profile.apiFormat) {
      'codex_cli' => 'Codex CLI',
      'openai' => 'OpenAI',
      _ => 'Anthropic',
    };
    final modelSubtitle = hasKey
        ? (profile.selectableModels.length > 1
            ? '$formatLabel · ${profile.selectableModels.length} 个模型 · ${profile.model}'
            : '$formatLabel · ${profile.model}')
        : '尚未填写 API Key · ${profile.model}';

    final totalSkills = provider.skills.length;
    final enabledSkills = provider.skills.where((s) => s.enabled).length;
    final envCount = provider.prefs.envVars.length;
    final skillsSubtitle = totalSkills == 0 && envCount == 0
        ? '管理本地 SKILL.md 与加密环境变量'
        : [
            if (totalSkills > 0) '已启用 $enabledSkills / $totalSkills 个技能',
            if (envCount > 0) '$envCount 项密钥变量',
          ].join(' · ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('核心配置'),
        Card(
          child: Column(
            children: [
              ListTile(
                key: const ValueKey('settings-model-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: profile.apiFormat == 'codex_cli'
                      ? Icons.terminal_rounded
                      : Icons.hub_outlined,
                  color: hasKey ? cs.primary : AppColors.statusAmber,
                ),
                title: const Text(
                  '模型与 API',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  modelSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const ModelApiSettingsScreen(),
                  provider,
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-skills-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.extension_outlined,
                  color: cs.primary,
                ),
                title: const Text(
                  '本地 Skills 与密钥',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  skillsSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const SkillsSettingsScreen(),
                  provider,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildCapabilitiesGroup(BuildContext context, ChatProvider provider) {
    final cs = Theme.of(context).colorScheme;
    final prefs = provider.prefs;

    final approvalShort = switch (prefs.toolApprovalPolicy) {
      PreferencesService.toolApprovalAlways => '每次询问',
      PreferencesService.toolApprovalAuto => '仅高危',
      PreferencesService.toolApprovalSandboxAuto => '沙盒自动',
      _ => '会话首次',
    };
    final a11yShort =
        provider.isAccessibilityServiceEnabled ? '无障碍已开' : '无障碍未开';
    final batteryShort = _batteryOptimized == false
        ? '保活已开'
        : (_batteryOptimized == true ? '受省电限制' : null);
    final permSubtitle = [
      '审批：$approvalShort',
      provider.notifyOnComplete ? '通知已开' : '通知已关',
      a11yShort,
      if (batteryShort != null) batteryShort,
    ].join(' · ');

    final rootMb = _diskUsage?.rootfsBytes != null
        ? 'Rootfs ${(_diskUsage!.rootfsBytes! / (1024 * 1024)).toStringAsFixed(0)} MB'
        : 'Alpine 沙箱';
    final envSubtitle = [
      rootMb,
      prefs.memoryEnabled ? '记忆已开' : '记忆已关',
      if (provider.mountSharedStorage) '/sdcard 已挂载',
    ].join(' · ');

    final enabledSchedules =
        provider.scheduledTasks.where((t) => t.enabled).length;
    final scheduleSubtitle = provider.scheduledTasks.isEmpty
        ? '按计划自动执行任务，保留可回溯对话'
        : '已启用 $enabledSchedules / ${provider.scheduledTasks.length} 个定时任务';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('能力与安全'),
        Card(
          child: Column(
            children: [
              ListTile(
                key: const ValueKey('settings-permissions-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.shield_outlined,
                  color: _batteryOptimized == true
                      ? AppColors.statusAmber
                      : cs.primary,
                ),
                title: const Text(
                  '权限、审批与保活',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  permSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const PermissionsSettingsScreen(),
                  provider,
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-environment-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.memory_rounded,
                  color: cs.primary,
                ),
                title: const Text(
                  'Linux 沙箱与数据',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  envSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const EnvironmentSettingsScreen(),
                  provider,
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-workspaces-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.folder_outlined,
                  color: cs.primary,
                ),
                title: const Text(
                  '管理工作区',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  provider.activeWorkspace.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const WorkspacesScreen(),
                  provider,
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-schedules-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.schedule_rounded,
                  color: cs.primary,
                ),
                title: const Text(
                  '定时任务',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  scheduleSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const SchedulesScreen(),
                  provider,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildGeneralGroup(BuildContext context, ChatProvider provider) {
    final cs = Theme.of(context).colorScheme;
    final prefs = provider.prefs;
    final modeLabel = switch (prefs.themeMode) {
      'light' => '浅色',
      'dark' => '深色',
      _ => '自动',
    };
    final accentLabel =
        prefs.themeAccent == PreferencesService.themeAccentGraphite
            ? '石墨'
            : '雾蓝';
    final scalePct = (prefs.fontScale.clamp(0.85, 1.30) * 100).round();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('通用'),
        Card(
          child: Column(
            children: [
              ListTile(
                key: const ValueKey('settings-appearance-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.palette_outlined,
                  color: cs.primary,
                ),
                title: const Text(
                  '外观与显示',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '$modeLabel · $accentLabel · 字体 $scalePct%',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _pushSubpage(
                  context,
                  const AppearanceSettingsScreen(),
                  provider,
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-check-update-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: SettingsIconBadge(
                  icon: Icons.system_update_rounded,
                  color: (_lastUpdateCheck?.hasUpdate ?? false)
                      ? AppColors.statusGreen
                      : cs.primary,
                ),
                title: const Text(
                  '获取更新',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  _buildUpdateEntrySubtitle(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: (_downloadManager.isDownloading ||
                        _downloadManager.downloaded != null ||
                        (_lastUpdateCheck?.hasUpdate ?? false))
                    ? const Badge(
                        backgroundColor: AppColors.statusGreen,
                        child: Icon(Icons.chevron_right_rounded),
                      )
                    : const Icon(Icons.chevron_right_rounded),
                onTap: () => _openUpdateSheet(context),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-about-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                leading: const ClawBrandMark(size: 36, showShadow: false),
                title: const Text(
                  'ClawChat',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: const Text(
                  'v${AppConstants.version} · ${AppConstants.license}',
                ),
                trailing: const Icon(Icons.open_in_new_rounded, size: 18),
                onTap: () => launchUrl(
                  Uri.parse(AppConstants.githubUrl),
                  mode: LaunchMode.externalApplication,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _buildUpdateEntrySubtitle() {
    final dm = _downloadManager;
    if (dm.isDownloading) {
      final ver = dm.checkResult?.latestVersion;
      final label = ver != null ? 'v$ver' : '新版本';
      if (dm.totalBytes > 0) {
        final pct = ((dm.receivedBytes / dm.totalBytes).clamp(0.0, 1.0) * 100)
            .round();
        return '正在后台下载 $label ($pct%)';
      }
      return '正在后台下载 $label (${AppUpdateService.formatBytes(dm.receivedBytes)})';
    }
    if (dm.downloaded != null && dm.checkResult != null) {
      return 'v${dm.checkResult!.latestVersion} 已下载就绪，点击立即安装';
    }
    if (_lastUpdateCheck == null) {
      return '从 GitHub 检查并下载最新安装包';
    }
    return _lastUpdateCheck!.hasUpdate
        ? '发现新版本 v${_lastUpdateCheck!.latestVersion}，点击下载安装'
        : '已是最新版本 v${_lastUpdateCheck!.currentVersion}';
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        return Scaffold(
          appBar: AppBar(title: const Text('设置')),
          body: LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.biggest.isFinite
                  ? constraints.biggest
                  : mq.size;
              final foldable = FoldableLayout.resolve(
                size,
                mq.displayFeatures,
                bottomInset: mq.viewInsets.bottom,
              );
              final dualColumn = foldable.useDualPane(size);

              if (dualColumn) {
                final columnGap = math.max(16.0, foldable.hingeGapWidth);
                return SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1080),
                      child: Row(
                        key: const ValueKey('settings-dual-column'),
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _buildCoreGroup(context, provider),
                                const SizedBox(height: 18),
                                _buildGeneralGroup(context, provider),
                              ],
                            ),
                          ),
                          SizedBox(width: columnGap),
                          Expanded(
                            child: _buildCapabilitiesGroup(context, provider),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }

              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 32),
                children: [
                  _buildCoreGroup(context, provider),
                  const SizedBox(height: 18),
                  _buildCapabilitiesGroup(context, provider),
                  const SizedBox(height: 18),
                  _buildGeneralGroup(context, provider),
                ],
              );
            },
          ),
        );
      },
    );
  }
}
