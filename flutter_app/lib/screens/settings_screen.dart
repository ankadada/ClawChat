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
import '../widgets/claw_brand_mark.dart';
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
  });

  final AppUpdateService? updateService;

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

  Future<void> _openUpdateSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => _AppUpdateSheet(
        service: _updateService,
        onChecked: (result) {
          if (!mounted) return;
          setState(() => _lastUpdateCheck = result);
        },
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _diskUsage = MachineHealthProbe.cachedDiskUsage;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionRefresh) return;
    _scheduledPostTransitionRefresh = true;
    final routeAnim = ModalRoute.of(context)?.animation;
    if (routeAnim == null || routeAnim.status == AnimationStatus.completed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _runPostTransitionRefresh();
      });
    } else {
      void listener(AnimationStatus status) {
        if (status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed) {
          routeAnim.removeStatusListener(listener);
          if (status == AnimationStatus.completed && mounted) {
            _runPostTransitionRefresh();
          }
        }
      }
      routeAnim.addStatusListener(listener);
    }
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
                  _lastUpdateCheck == null
                      ? '从 GitHub 检查并下载最新安装包'
                      : _lastUpdateCheck!.hasUpdate
                          ? '发现新版本 v${_lastUpdateCheck!.latestVersion}，点击下载安装'
                          : '已是最新版本 v${_lastUpdateCheck!.currentVersion}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: (_lastUpdateCheck?.hasUpdate ?? false)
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

enum _UpdateSheetPhase {
  checking,
  error,
  upToDate,
  updateAvailable,
  downloading,
  needsPermission,
  readyToInstall,
}

class _AppUpdateSheet extends StatefulWidget {
  const _AppUpdateSheet({
    required this.service,
    required this.onChecked,
  });

  final AppUpdateService service;
  final ValueChanged<AppUpdateCheckResult> onChecked;

  @override
  State<_AppUpdateSheet> createState() => _AppUpdateSheetState();
}

class _AppUpdateSheetState extends State<_AppUpdateSheet>
    with WidgetsBindingObserver {
  _UpdateSheetPhase _phase = _UpdateSheetPhase.checking;
  AppUpdateCheckResult? _result;
  DownloadedUpdateApk? _downloaded;
  AppUpdateCancellationToken? _cancelToken;
  String? _errorMessage;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  bool _installing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelToken?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _phase == _UpdateSheetPhase.needsPermission &&
        _downloaded != null) {
      _recheckInstallPermission();
    }
  }

  Future<void> _recheckInstallPermission() async {
    final allowed = await widget.service.canRequestPackageInstalls();
    if (!mounted) return;
    if (allowed && _downloaded != null) {
      setState(() => _phase = _UpdateSheetPhase.readyToInstall);
    }
  }

  Future<void> _check() async {
    setState(() {
      _phase = _UpdateSheetPhase.checking;
      _errorMessage = null;
    });
    try {
      final result = await widget.service.checkForUpdate();
      if (!mounted) return;
      widget.onChecked(result);
      setState(() {
        _result = result;
        _phase = result.hasUpdate
            ? _UpdateSheetPhase.updateAvailable
            : _UpdateSheetPhase.upToDate;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = e.toString();
        _phase = _UpdateSheetPhase.error;
      });
    }
  }

  Future<void> _startDownload() async {
    final result = _result;
    if (result == null) return;
    final token = AppUpdateCancellationToken();
    _cancelToken = token;
    setState(() {
      _phase = _UpdateSheetPhase.downloading;
      _errorMessage = null;
      _receivedBytes = 0;
      _totalBytes = result.asset?.size ?? 0;
    });
    var lastProgressUiAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      final apk = await widget.service.downloadUpdate(
        result,
        cancellationToken: token,
        onProgress: (received, total) {
          if (!mounted) return;
          final now = DateTime.now();
          if (received == total ||
              now.difference(lastProgressUiAt).inMilliseconds >= 80) {
            lastProgressUiAt = now;
            setState(() {
              _receivedBytes = received;
              _totalBytes = total;
            });
          }
        },
      );
      if (!mounted) return;
      _downloaded = apk;
      final allowed = await widget.service.canRequestPackageInstalls();
      if (!mounted) return;
      if (!allowed) {
        setState(() => _phase = _UpdateSheetPhase.needsPermission);
        return;
      }
      setState(() => _phase = _UpdateSheetPhase.readyToInstall);
      await _triggerInstall();
    } catch (e) {
      if (!mounted) return;
      if (token.isCancelled) {
        setState(() {
          _phase = _UpdateSheetPhase.updateAvailable;
          _errorMessage = null;
        });
        return;
      }
      setState(() {
        _errorMessage = e.toString();
        _phase = _UpdateSheetPhase.error;
      });
    } finally {
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
    }
  }

  Future<void> _triggerInstall() async {
    final apk = _downloaded;
    if (apk == null || _installing) return;
    setState(() {
      _installing = true;
      _errorMessage = null;
    });
    try {
      final allowed = await widget.service.canRequestPackageInstalls();
      if (!mounted) return;
      if (!allowed) {
        setState(() {
          _installing = false;
          _phase = _UpdateSheetPhase.needsPermission;
        });
        return;
      }
      await widget.service.installDownloadedApk(apk);
      if (!mounted) return;
      setState(() {
        _installing = false;
        _phase = _UpdateSheetPhase.readyToInstall;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _installing = false;
        _errorMessage = '调起安装器失败：$e';
        _phase = _UpdateSheetPhase.error;
      });
    }
  }

  Future<void> _openBrowserUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final result = _result;
    final asset = result?.asset;
    final releaseUrl = result?.releaseUrl ?? AppUpdateService.releasesPageUrl;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        4,
        20,
        MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.system_update_rounded, color: cs.primary, size: 22),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '应用更新',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_phase == _UpdateSheetPhase.checking) ...[
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    ),
                    SizedBox(width: 12),
                    Expanded(
                      child: Text('正在连接 GitHub 检查最新版本...'),
                    ),
                  ],
                ),
              ),
            ] else if (_phase == _UpdateSheetPhase.error) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline_rounded, color: cs.error, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _errorMessage ?? '检查更新失败',
                        style: TextStyle(color: cs.onSurface, fontSize: 13.5),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-retry-button'),
                    onPressed: _downloaded != null
                        ? _triggerInstall
                        : (_result?.hasUpdate ?? false)
                            ? _startDownload
                            : _check,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重试'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _openBrowserUrl(releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('浏览器打开发布页'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.upToDate && result != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusGreen.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.check_circle_rounded,
                      color: AppColors.statusGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '当前已是最新版本',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '已安装 v${result.currentVersion} · GitHub 最新 v${result.latestVersion}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _check,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重新检查'),
                  ),
                  TextButton.icon(
                    onPressed: () => _openBrowserUrl(result.releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('查看 GitHub Release'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.updateAvailable &&
                result != null) ...[
              Text(
                '发现新版本 v${result.latestVersion}',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: cs.primary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                asset != null
                    ? '当前 v${result.currentVersion} → v${result.latestVersion} · ${asset.abiLabel} · ${AppUpdateService.formatBytes(asset.size)}'
                    : '当前 v${result.currentVersion} → v${result.latestVersion}',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.mutedText,
                ),
              ),
              if (result.releaseNotes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  constraints: const BoxConstraints(maxHeight: 190),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(AppRadii.s),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      result.releaseNotes,
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (asset != null)
                    FilledButton.icon(
                      key: const ValueKey('update-download-button'),
                      onPressed: _startDownload,
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('下载并安装'),
                    )
                  else
                    FilledButton.icon(
                      onPressed: () => _openBrowserUrl(result.releaseUrl),
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      label: const Text('前往 GitHub 下载'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () => _openBrowserUrl(result.releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('浏览器下载'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.downloading) ...[
              Text(
                '正在下载 ${asset?.name ?? '安装包'}...',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              LinearProgressIndicator(
                value: _totalBytes > 0
                    ? (_receivedBytes / _totalBytes).clamp(0.0, 1.0)
                    : null,
              ),
              const SizedBox(height: 8),
              Text(
                _totalBytes > 0
                    ? '${AppUpdateService.formatBytes(_receivedBytes)} / ${AppUpdateService.formatBytes(_totalBytes)} (${((_receivedBytes / _totalBytes).clamp(0.0, 1.0) * 100).round()}%)'
                    : '已下载 ${AppUpdateService.formatBytes(_receivedBytes)}',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.mutedText,
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('update-cancel-download-button'),
                    onPressed: () => _cancelToken?.cancel(),
                    icon: const Icon(Icons.close_rounded, size: 18),
                    label: const Text('取消下载'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.needsPermission) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusAmber.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: const Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.security_rounded,
                      color: AppColors.statusAmber,
                      size: 20,
                    ),
                    SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '安装包已下载并校验完成。首次应用内更新需要在系统设置中允许 ClawChat「安装未知应用」，开启后返回点「立即安装」即可直接覆盖安装（保留所有数据，无需重新下载）。',
                        style: TextStyle(fontSize: 13, height: 1.45),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-open-install-permission-button'),
                    onPressed: () =>
                        widget.service.openUnknownAppSourcesSettings(),
                    icon: const Icon(Icons.settings_rounded, size: 18),
                    label: const Text('前往开启安装权限'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('update-install-now-button'),
                    onPressed: _installing ? null : _triggerInstall,
                    icon: const Icon(Icons.install_mobile_rounded, size: 18),
                    label: const Text('我已开启，立即安装'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.readyToInstall) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusGreen.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.verified_rounded,
                      color: AppColors.statusGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            (_downloaded?.checksumVerified ?? false)
                                ? '安装包已就绪（SHA-256 校验通过）'
                                : '安装包已下载就绪',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_downloaded?.fileName ?? ''} · ${AppUpdateService.formatBytes(_downloaded?.size ?? 0)}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-install-now-button'),
                    onPressed: _installing ? null : _triggerInstall,
                    icon: const Icon(Icons.install_mobile_rounded, size: 18),
                    label: Text(_installing ? '正在调起安装器...' : '立即安装'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
