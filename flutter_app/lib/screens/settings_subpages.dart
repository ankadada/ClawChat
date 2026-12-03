import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../constants.dart';
import '../providers/chat_provider.dart';
import '../services/machine_health_probe.dart';
import '../services/memory_service.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/skill_service.dart';
import '../services/tools/tool_policy.dart';
import '../widgets/smooth_page_transitions.dart';
import 'browser_screen.dart';
import 'terminal_screen.dart';

/// Shared section header for Level-1 Settings hub and Level-2 Settings subpages.
class SettingsSectionHeader extends StatelessWidget {
  const SettingsSectionHeader(this.title, {super.key});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: AppColors.mutedText,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }
}

/// Shared tinted icon badge for Settings entries.
class SettingsIconBadge extends StatelessWidget {
  const SettingsIconBadge({
    super.key,
    required this.icon,
    required this.color,
  });

  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(icon, size: 19, color: color),
    );
  }
}

Widget _centeredSubpageBody({required List<Widget> children}) {
  return SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    ),
  );
}

// ── Level 2: Skills & Encrypted Environment Variables ────────────────────────

class SkillsSettingsScreen extends StatefulWidget {
  const SkillsSettingsScreen({super.key});

  @override
  State<SkillsSettingsScreen> createState() => _SkillsSettingsScreenState();
}

class _SkillsSettingsScreenState extends State<SkillsSettingsScreen> {
  static final RegExp _envVarNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
  static const int _maxEnvVarCount = 100;
  static const Set<String> _protectedEnvVarNames = {
    'HOME',
    'USER',
    'PATH',
    'SHELL',
    'TERM',
    'TMPDIR',
    'LANG',
    'COLUMNS',
    'LINES',
    'LD_LIBRARY_PATH',
    'PROOT_TMP_DIR',
    'PROOT_LOADER',
    'PROOT_LOADER_32',
    'OPENAI_API_KEY',
    'CODEX_API_KEY',
    'LARKSUITE_CLI_APP_ID',
    'LARKSUITE_CLI_APP_SECRET',
  };

  final TextEditingController _searchController = TextEditingController();
  String _query = '';
  bool _scheduledPostTransitionLoad = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionLoad) return;
    _scheduledPostTransitionLoad = true;
    runAfterRouteTransition(context, () {
      if (mounted) context.read<ChatProvider>().reloadSkills();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _showImportSkillDialog(ChatProvider provider) async {
    final savedId = await showDialog<String>(
      context: context,
      builder: (_) => _ImportSkillDialog(provider: provider),
    );
    if (savedId != null && savedId.isNotEmpty && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已导入技能：$savedId')),
      );
    }
  }

  void _previewSkill(SkillInfo skill, ChatProvider provider) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.9,
        builder: (_, scrollController) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      skill.name,
                      style: Theme.of(ctx)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (skill.source == SkillSource.user)
                    IconButton(
                      tooltip: '删除自定义技能',
                      icon: const Icon(
                        Icons.delete_outline,
                        color: AppColors.statusRed,
                      ),
                      onPressed: () async {
                        Navigator.pop(ctx);
                        await provider.deleteUserSkill(skill.id);
                      },
                    ),
                ],
              ),
              Text(
                skill.guestPath != null
                    ? '${skill.id} · ${skill.guestPath}'
                    : '${skill.id} · ${skill.source.name}',
                style:
                    const TextStyle(fontSize: 12, color: AppColors.mutedText),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: SingleChildScrollView(
                  controller: scrollController,
                  child: SelectableText(
                    skill.content,
                    style: const TextStyle(
                      fontFamily: 'DejaVuSansMono',
                      fontSize: 12.5,
                      height: 1.5,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showEnvVarsSheet(
    BuildContext context,
    ChatProvider provider,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) {
          final envMap = provider.prefs.envVars;
          final keys = envMap.keys.toList()..sort();
          final cs = Theme.of(sheetCtx).colorScheme;

          Future<void> openEditor({String? existingKey}) async {
            final saved = await showDialog<bool>(
              context: sheetCtx,
              builder: (_) => _EnvVarEditorDialog(
                provider: provider,
                existingKey: existingKey,
                namePattern: _envVarNamePattern,
                protectedNames: _protectedEnvVarNames,
                maxCount: _maxEnvVarCount,
              ),
            );
            if (saved == true) {
              setSheetState(() {});
              if (mounted) setState(() {});
            }
          }

          Future<void> confirmDelete(String key) async {
            final confirmed = await showDialog<bool>(
              context: sheetCtx,
              builder: (dlgCtx) => AlertDialog(
                title: const Text('删除环境变量'),
                content:
                    Text('确定删除环境变量 $key？删除后依赖该变量的 Skill 将无法读取它。'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dlgCtx, false),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(dlgCtx, true),
                    child: const Text('删除'),
                  ),
                ],
              ),
            );
            if (confirmed != true) return;
            final updated = Map<String, String>.from(provider.prefs.envVars)
              ..remove(key);
            provider.prefs.envVars = updated;
            setSheetState(() {});
            if (mounted) setState(() {});
          }

          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.65,
            maxChildSize: 0.92,
            builder: (_, scrollController) => Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '环境变量与密钥',
                          style: Theme.of(sheetCtx)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        key: const ValueKey('env-vars-add-button'),
                        onPressed: () => openEditor(),
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: const Text('添加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainer,
                      borderRadius: BorderRadius.circular(AppRadii.s),
                    ),
                    child: Text(
                      '变量值采用本地加密存储且始终隐藏，不会向模型明文回显。Codex 模式可直接通过 \$VAR_NAME 使用；普通模式通过 bash 的 env_names 显式按名调用。',
                      style: Theme.of(sheetCtx).textTheme.bodySmall?.copyWith(
                            color: AppColors.mutedText,
                            height: 1.4,
                          ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: keys.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.vpn_key_off_outlined,
                                    size: 32,
                                    color: AppColors.mutedText,
                                  ),
                                  const SizedBox(height: 10),
                                  const Text('暂无环境变量'),
                                  const SizedBox(height: 4),
                                  Text(
                                    '例如 GITHUB_TOKEN、JIRA_API_TOKEN、GOOGLE_ACCESS_TOKEN、FEISHU_APP_ID',
                                    textAlign: TextAlign.center,
                                    style: Theme.of(sheetCtx)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(color: AppColors.mutedText),
                                  ),
                                ],
                              ),
                            ),
                          )
                        : ListView.separated(
                            controller: scrollController,
                            itemCount: keys.length,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 1),
                            itemBuilder: (_, idx) {
                              final key = keys[idx];
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 2,
                                ),
                                leading: const Icon(
                                  Icons.key_rounded,
                                  size: 18,
                                ),
                                title: Text(
                                  key,
                                  style: const TextStyle(
                                    fontFamily: 'DejaVuSansMono',
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: const Text('••••••'),
                                onTap: () => openEditor(existingKey: key),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      tooltip: '更新变量值',
                                      icon: const Icon(
                                        Icons.edit_outlined,
                                        size: 18,
                                      ),
                                      onPressed: () =>
                                          openEditor(existingKey: key),
                                    ),
                                    IconButton(
                                      key: ValueKey('env-var-delete-$key'),
                                      tooltip: '删除环境变量',
                                      icon: const Icon(
                                        Icons.delete_outline_rounded,
                                        size: 18,
                                      ),
                                      onPressed: () => confirmDelete(key),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  String _sourceLabel(SkillSource source) => switch (source) {
        SkillSource.user => '自定义',
        SkillSource.bundled => '内置',
        SkillSource.workspace => '工作区',
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final allSkills = provider.skills;
        final enabledCount = allSkills.where((s) => s.enabled).length;
        final q = _query.trim().toLowerCase();
        final filtered = q.isEmpty
            ? allSkills
            : allSkills
                .where((s) =>
                    s.name.toLowerCase().contains(q) ||
                    s.id.toLowerCase().contains(q) ||
                    s.description.toLowerCase().contains(q))
                .toList();

        return Scaffold(
          appBar: AppBar(
            title: const Text('本地 Skills 与密钥'),
            actions: [
              TextButton.icon(
                key: const ValueKey('skills-import-button'),
                onPressed: () => _showImportSkillDialog(provider),
                icon: const Icon(Icons.add_rounded, size: 17),
                label: const Text('导入'),
              ),
              IconButton(
                tooltip: '刷新技能目录',
                icon: const Icon(Icons.refresh_rounded, size: 20),
                onPressed: provider.reloadSkills,
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: _centeredSubpageBody(
            children: [
              const SettingsSectionHeader('密钥变量'),
              Card(
                child: ListTile(
                  key: const ValueKey('settings-env-vars-entry'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  leading: SettingsIconBadge(
                    icon: Icons.vpn_key_outlined,
                    color: cs.primary,
                  ),
                  title: const Text('环境变量与密钥'),
                  subtitle: Text(
                    provider.prefs.envVars.isEmpty
                        ? '未配置 · 供 Skill / CLI 使用的加密密钥变量'
                        : '已配置 ${provider.prefs.envVars.length} 项 · 加密存储，值始终隐藏',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _showEnvVarsSheet(context, provider),
                ),
              ),
              const SizedBox(height: 18),
              SettingsSectionHeader(
                allSkills.isEmpty
                    ? '本地 Skills（SKILL.md）'
                    : '已启用 $enabledCount / ${allSkills.length} 个技能',
              ),
              if (allSkills.isNotEmpty) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: TextField(
                    key: const ValueKey('skills-search-field'),
                    controller: _searchController,
                    decoration: InputDecoration(
                      hintText: '搜索技能名称、ID 或描述...',
                      prefixIcon: const Icon(Icons.search_rounded, size: 19),
                      suffixIcon: _query.isNotEmpty
                          ? IconButton(
                              tooltip: '清空搜索',
                              icon: const Icon(Icons.close_rounded, size: 18),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _query = '');
                              },
                            )
                          : null,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
              ],
              Card(
                child: allSkills.isEmpty
                    ? const ListTile(
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        leading: Icon(Icons.extension_outlined, size: 20),
                        title: Text('未发现本地 SKILL.md'),
                        subtitle: Text(
                          '可将 SKILL.md 放入 /root/workspace/.skills/<id>/ 或点击右上角「导入」',
                        ),
                      )
                    : filtered.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(20),
                            child: Text(
                              '没有匹配「$_query」的技能',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: AppColors.mutedText,
                              ),
                            ),
                          )
                        : Column(
                            children: [
                              for (var i = 0; i < filtered.length; i++) ...[
                                if (i > 0) const Divider(),
                                _buildSkillRow(
                                  context,
                                  filtered[i],
                                  provider,
                                  cs,
                                ),
                              ],
                            ],
                          ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSkillRow(
    BuildContext context,
    SkillInfo skill,
    ChatProvider provider,
    ColorScheme cs,
  ) {
    return InkWell(
      onTap: () => _previewSkill(skill, provider),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.description_outlined,
              size: 20,
              color: skill.enabled ? cs.primary : AppColors.mutedText,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          skill.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              Theme.of(context).textTheme.bodyLarge?.copyWith(
                                    fontWeight: FontWeight.w500,
                                  ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          _sourceLabel(skill.source),
                          style: const TextStyle(
                            fontSize: 10.5,
                            color: AppColors.mutedText,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (skill.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      skill.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: AppColors.mutedText,
                          ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Switch(
              value: skill.enabled,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (v) => provider.setSkillEnabled(skill.id, v),
            ),
          ],
        ),
      ),
    );
  }
}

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
          body: _centeredSubpageBody(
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

// ── Level 2: Linux Sandbox, Storage, Memory & Diagnostics ────────────────────

class EnvironmentSettingsScreen extends StatefulWidget {
  const EnvironmentSettingsScreen({super.key});

  @override
  State<EnvironmentSettingsScreen> createState() =>
      _EnvironmentSettingsScreenState();
}

class _EnvironmentSettingsScreenState extends State<EnvironmentSettingsScreen>
    with WidgetsBindingObserver {
  MachineDiskUsage? _diskUsage;
  MachineDnsStatus? _dnsStatus;
  bool? _storagePermissionGranted;
  bool _loadingHealth = false;
  bool _scheduledPostTransitionLoad = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _diskUsage = MachineHealthProbe.cachedDiskUsage;
    _dnsStatus = MachineHealthProbe.cachedDnsStatus;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_scheduledPostTransitionLoad) return;
    _scheduledPostTransitionLoad = true;
    runAfterRouteTransition(context, () {
      if (!mounted) return;
      _refreshStoragePermission();
      _loadHealth();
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
      _refreshStoragePermission();
    }
  }

  Future<void> _refreshStoragePermission() async {
    try {
      final granted = await NativeBridge.hasStoragePermission();
      if (!mounted || granted == _storagePermissionGranted) return;
      setState(() => _storagePermissionGranted = granted);
    } catch (_) {}
  }

  Future<void> _handleToggleSharedStorage(
    ChatProvider provider,
    bool enabled,
  ) async {
    await provider.setMountSharedStorage(enabled);
    if (!enabled) return;
    bool granted = false;
    try {
      granted = await NativeBridge.hasStoragePermission();
    } catch (_) {
      granted = false;
    }
    if (mounted) {
      setState(() => _storagePermissionGranted = granted);
    }
    if (!granted) {
      try {
        await NativeBridge.requestStoragePermission();
      } catch (_) {}
      await _refreshStoragePermission();
      if (mounted && _storagePermissionGranted != true) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(
            content: Text('已开启挂载选项，请在系统设置授予文件访问权限后生效（下次命令/终端启动生效）'),
            duration: Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _loadHealth({bool force = false}) async {
    if (_loadingHealth) return;
    if (force || (_diskUsage == null && _dnsStatus == null)) {
      setState(() => _loadingHealth = true);
    } else {
      _loadingHealth = true;
    }
    try {
      final probe = MachineHealthProbe();
      final disk = await probe.diskUsage(force: force);
      final dns = await probe.dnsStatus(force: force);
      if (!mounted) return;
      setState(() {
        _diskUsage = disk;
        _dnsStatus = dns;
      });
    } catch (_) {
    } finally {
      if (mounted) {
        setState(() => _loadingHealth = false);
      } else {
        _loadingHealth = false;
      }
    }
  }

  String _healthSummary() {
    if (_loadingHealth) return '检测中...';
    final disk = _diskUsage;
    final dns = _dnsStatus;
    if (disk == null && dns == null) return '本地 Alpine PRoot 沙箱';
    final rootMb = disk?.rootfsBytes != null
        ? '${(disk!.rootfsBytes! / (1024 * 1024)).toStringAsFixed(1)} MB'
        : '未知';
    final wsMb = disk?.workspaceBytes != null
        ? '${(disk!.workspaceBytes! / (1024 * 1024)).toStringAsFixed(1)} MB'
        : '未知';
    final dnsLabel = dns == null ? '未知' : dns.name;
    return 'Rootfs $rootMb · 工作区 $wsMb · DNS: $dnsLabel';
  }

  Future<void> _showMemoryManagerSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => const _MemoryManagerSheet(),
    );
  }

  Future<void> _showDiagnosticsSheet(
    BuildContext context,
    ChatProvider provider,
  ) async {
    final diagLog = await NativeBridge.readDiagnosticLog();
    if (!context.mounted) return;
    final profile = provider.activeProfile;
    final snapshot = StringBuffer()
      ..writeln('ClawChat ${AppConstants.version}')
      ..writeln('Active Format: ${profile.apiFormat}')
      ..writeln('Active Model: ${profile.effectiveModel}')
      ..writeln(
        'Media Models: img=${provider.prefs.imageGenModels.length} '
        'tts=${provider.prefs.ttsModels.length} '
        'stt=${provider.prefs.sttModels.length} '
        'vid=${provider.prefs.videoGenModels.length}',
      )
      ..writeln('Sandbox Health: ${_healthSummary()}')
      ..writeln('--- Codex / MCP Diagnostic Log ---')
      ..writeln(diagLog.trim().isEmpty ? '(暂无记录)' : diagLog.trim());
    final text = snapshot.toString();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.92,
        builder: (_, scrollController) => Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '脱敏诊断快照',
                      style: Theme.of(ctx)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: text));
                      ScaffoldMessenger.of(ctx).showSnackBar(
                        const SnackBar(
                          content: Text('已复制脱敏诊断日志'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('复制'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Expanded(
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.surfaceContainer,
                    borderRadius: BorderRadius.circular(AppRadii.s),
                  ),
                  child: SingleChildScrollView(
                    controller: scrollController,
                    child: SelectableText(
                      text,
                      style: const TextStyle(
                        fontFamily: 'DejaVuSansMono',
                        fontSize: 11.5,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final prefs = provider.prefs;
        return Scaffold(
          appBar: AppBar(title: const Text('Linux 沙箱与数据')),
          body: _centeredSubpageBody(
            children: [
              const SettingsSectionHeader('Alpine Linux 沙箱与工具'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.memory_rounded, size: 20),
                      title: const Text('Alpine Linux 沙箱状态'),
                      subtitle: Text(
                        _healthSummary(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: IconButton(
                        tooltip: '刷新状态',
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        onPressed: () => _loadHealth(force: true),
                      ),
                    ),
                    const Divider(),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.terminal_rounded, size: 20),
                      title: const Text('打开 Linux 终端'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const TerminalScreen(),
                          ),
                        );
                      },
                    ),
                    const Divider(),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.public_rounded, size: 20),
                      title: const Text('打开内置 Agent 浏览器'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const BrowserScreen(),
                          ),
                        );
                      },
                    ),
                    const Divider(),
                    SwitchListTile(
                      key: const ValueKey('settings-mount-shared-storage-tile'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      secondary:
                          const Icon(Icons.sd_storage_outlined, size: 20),
                      title: const Text('挂载手机共享存储（/sdcard）'),
                      subtitle: Text(
                        provider.mountSharedStorage
                            ? (_storagePermissionGranted == false
                                ? '已开启，等待授予系统文件访问权限；授权后 bash / Codex / 终端可访问 /sdcard'
                                : '已开启：bash / Codex / 终端可读写 /sdcard（注意保护隐私文件）')
                            : '默认关闭（最小权限）；开启后才将手机共享存储挂载到 PRoot /sdcard',
                      ),
                      value: provider.mountSharedStorage,
                      onChanged: (v) =>
                          _handleToggleSharedStorage(provider, v),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('记忆与本地数据'),
              Card(
                child: Column(
                  children: [
                    SwitchListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      secondary:
                          const Icon(Icons.psychology_alt_outlined, size: 20),
                      title: const Text('跨会话本地记忆'),
                      subtitle: const Text('允许 Agent 读写本地持久化偏好与笔记'),
                      value: prefs.memoryEnabled,
                      onChanged: (v) => setState(() => prefs.memoryEnabled = v),
                    ),
                    const Divider(),
                    ListTile(
                      key: const ValueKey('settings-memory-manager-entry'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(Icons.fact_check_outlined, size: 20),
                      title: const Text('管理本地记忆'),
                      subtitle:
                          const Text('查看、新增、确认可信来源或删除跨会话记忆（支持撤销）'),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _showMemoryManagerSheet(context),
                    ),
                    const Divider(),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 2,
                      ),
                      leading: const Icon(
                        Icons.cleaning_services_outlined,
                        size: 20,
                      ),
                      title: const Text('清理已保存草稿'),
                      onTap: () async {
                        await provider.clearAllDrafts();
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已清理草稿')),
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('诊断'),
              Card(
                child: ListTile(
                  key: const ValueKey('settings-diagnostics-entry'),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 2,
                  ),
                  leading: const Icon(Icons.bug_report_outlined, size: 20),
                  title: const Text('脱敏诊断日志'),
                  subtitle:
                      const Text('查看 Codex / MCP / 建议回复状态，不含任何密钥或聊天内容'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => _showDiagnosticsSheet(context, provider),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ── Level 2: Appearance & Typography ─────────────────────────────────────────

class AppearanceSettingsScreen extends StatefulWidget {
  const AppearanceSettingsScreen({super.key});

  @override
  State<AppearanceSettingsScreen> createState() =>
      _AppearanceSettingsScreenState();
}

class _AppearanceSettingsScreenState extends State<AppearanceSettingsScreen> {
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final prefs = provider.prefs;
        final scalePct = (prefs.fontScale.clamp(0.85, 1.30) * 100).round();

        return Scaffold(
          appBar: AppBar(title: const Text('外观与显示')),
          body: _centeredSubpageBody(
            children: [
              const SettingsSectionHeader('主题与配色'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.palette_outlined,
                            size: 20,
                            color: cs.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '主题外观',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyLarge
                                  ?.copyWith(fontWeight: FontWeight.w500),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            textStyle: const TextStyle(fontSize: 13),
                          ),
                          segments: const [
                            ButtonSegment(
                              value: 'system',
                              label: Text('自动'),
                            ),
                            ButtonSegment(
                              value: 'light',
                              label: Text('浅色'),
                            ),
                            ButtonSegment(
                              value: 'dark',
                              label: Text('深色'),
                            ),
                          ],
                          selected: {prefs.themeMode},
                          onSelectionChanged: (selection) {
                            final mode = selection.first;
                            setState(() => prefs.themeMode = mode);
                            themeNotifier.value = switch (mode) {
                              'light' => ThemeMode.light,
                              'dark' => ThemeMode.dark,
                              _ => ThemeMode.system,
                            };
                          },
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        '配色方案',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                              color: cs.onSurfaceVariant,
                            ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          key: const ValueKey('settings-theme-accent-segmented'),
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            textStyle: const TextStyle(fontSize: 13),
                          ),
                          segments: const [
                            ButtonSegment(
                              value: PreferencesService.themeAccentMistBlue,
                              label: Text('雾蓝'),
                            ),
                            ButtonSegment(
                              value: PreferencesService.themeAccentGraphite,
                              label: Text('石墨'),
                            ),
                          ],
                          selected: {prefs.themeAccent},
                          onSelectionChanged: (selection) {
                            final accent = selection.first;
                            setState(() => prefs.themeAccent = accent);
                            themeAccentNotifier.value = accent;
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('字体与排版'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.text_fields_rounded, size: 20),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '字体缩放',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyLarge
                                  ?.copyWith(fontWeight: FontWeight.w500),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: cs.primary.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '$scalePct%',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          const Text(
                            'A-',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.mutedText,
                            ),
                          ),
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 16,
                                ),
                              ),
                              child: Slider(
                                min: 0.85,
                                max: 1.30,
                                divisions: 9,
                                value: prefs.fontScale.clamp(0.85, 1.30),
                                onChanged: (v) {
                                  setState(() => prefs.fontScale = v);
                                  fontScaleNotifier.value = v;
                                },
                              ),
                            ),
                          ),
                          const Text(
                            'A+',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainer,
                          borderRadius: BorderRadius.circular(AppRadii.s),
                        ),
                        child: Text(
                          '预览效果：ClawChat 正文与列表排版清晰易读。',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ── Shared Dialogs & Sheets ──────────────────────────────────────────────────

class _ImportSkillDialog extends StatefulWidget {
  const _ImportSkillDialog({required this.provider});

  final ChatProvider provider;

  @override
  State<_ImportSkillDialog> createState() => _ImportSkillDialogState();
}

class _ImportSkillDialogState extends State<_ImportSkillDialog> {
  final TextEditingController _idController = TextEditingController();
  final TextEditingController _contentController = TextEditingController(
    text:
        '---\nname: my-skill\ndescription: 简短描述何时使用此技能\n---\n\n## 步骤\n1. ...\n',
  );
  String? _errorText;
  bool _saving = false;

  @override
  void dispose() {
    _idController.dispose();
    _contentController.dispose();
    super.dispose();
  }

  Future<void> _pickMarkdownFile() async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.any,
        withData: true,
      );
      if (result == null || result.files.isEmpty || !mounted) return;
      final picked = result.files.first;
      String? content;
      if (picked.bytes != null && picked.bytes!.isNotEmpty) {
        content = utf8.decode(picked.bytes!, allowMalformed: true);
      } else if (picked.path != null && picked.path!.isNotEmpty) {
        final file = File(picked.path!);
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          content = utf8.decode(bytes, allowMalformed: true);
        }
      }
      if (!mounted) return;
      if (content == null || content.trim().isEmpty) {
        setState(() => _errorText = '所选文件为空或无法读取，请改用粘贴 SKILL.md 内容。');
        return;
      }
      _contentController.text = content;
      if (_idController.text.trim().isEmpty) {
        final inferred = SkillService.inferIdFromMarkdown(content);
        if (inferred != null) {
          _idController.text = inferred;
        } else {
          final base = picked.name.replaceFirst(RegExp(r'\.[^.]+$'), '');
          final fromName = SkillService.sanitizeId(base);
          if (fromName != null && fromName.toLowerCase() != 'skill') {
            _idController.text = fromName;
          }
        }
      }
      setState(() => _errorText = null);
    } catch (_) {
      if (!mounted) return;
      setState(() => _errorText = '读取文件失败，可直接粘贴 SKILL.md 内容。');
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _errorText = null;
    });
    try {
      final imported = await widget.provider.importSkill(
        id: _idController.text,
        markdownContent: _contentController.text,
      );
      if (mounted) Navigator.pop(context, imported.id);
    } on ArgumentError catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = e.message?.toString() ?? '技能 ID 或内容无效';
        _saving = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorText = '导入失败：$e';
        _saving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('导入本地 SKILL.md'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('import-skill-pick-file-button'),
                onPressed: _saving ? null : _pickMarkdownFile,
                icon: const Icon(Icons.upload_file_outlined, size: 18),
                label: const Text('从本地文件读取 .md'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('import-skill-id-field'),
              controller: _idController,
              decoration: const InputDecoration(
                labelText: 'Skill ID（可留空，默认取头部 name）',
                hintText: 'daily-brief',
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('import-skill-content-field'),
              controller: _contentController,
              maxLines: 9,
              style: const TextStyle(
                fontFamily: 'DejaVuSansMono',
                fontSize: 12,
              ),
              decoration: const InputDecoration(
                labelText: 'SKILL.md 内容',
                alignLabelWithHint: true,
              ),
              onChanged: (_) {
                if (_errorText != null) setState(() => _errorText = null);
              },
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Text(
                _errorText!,
                key: const ValueKey('import-skill-error-text'),
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('import-skill-save-button'),
          onPressed: _saving ? null : _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _EnvVarEditorDialog extends StatefulWidget {
  const _EnvVarEditorDialog({
    required this.provider,
    required this.namePattern,
    required this.protectedNames,
    required this.maxCount,
    this.existingKey,
  });

  final ChatProvider provider;
  final String? existingKey;
  final RegExp namePattern;
  final Set<String> protectedNames;
  final int maxCount;

  @override
  State<_EnvVarEditorDialog> createState() => _EnvVarEditorDialogState();
}

class _EnvVarEditorDialogState extends State<_EnvVarEditorDialog> {
  late final TextEditingController _keyController;
  final TextEditingController _valueController = TextEditingController();
  bool _obscure = true;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _keyController = TextEditingController(text: widget.existingKey ?? '');
  }

  @override
  void dispose() {
    _keyController.dispose();
    _valueController.dispose();
    super.dispose();
  }

  void _save() {
    final name = _keyController.text.trim();
    final value = _valueController.text;
    if (name.isEmpty) {
      setState(() => _errorText = '变量名必填');
      return;
    }
    if (name.length > 128 || !widget.namePattern.hasMatch(name)) {
      setState(() => _errorText = '变量名只能包含字母、数字和下划线，且不能以数字开头');
      return;
    }
    final upper = name.toUpperCase();
    if (widget.protectedNames.contains(upper) ||
        upper.startsWith('PROOT_') ||
        upper.startsWith('CLAWCHAT_')) {
      setState(() => _errorText = '$name 为系统保留变量名，不能覆盖');
      return;
    }
    if (value.isEmpty) {
      setState(() => _errorText = '变量值不能为空');
      return;
    }
    if (value.length > 8192 ||
        value.codeUnits.any((u) => u < 0x20 || u == 0x7f)) {
      setState(() => _errorText = '变量值不能包含换行/控制字符，且不超过 8192 字符');
      return;
    }
    final updated = Map<String, String>.from(widget.provider.prefs.envVars);
    if (!updated.containsKey(name) && updated.length >= widget.maxCount) {
      setState(() => _errorText = '环境变量数量已达上限（${widget.maxCount} 个）');
      return;
    }
    updated[name] = value;
    widget.provider.prefs.envVars = updated;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final isEditing = widget.existingKey != null;
    return AlertDialog(
      title: Text(isEditing ? '更新 ${widget.existingKey}' : '添加环境变量'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('env-var-name-field'),
              controller: _keyController,
              readOnly: isEditing,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(
                labelText: '变量名',
                hintText: '例如 GITHUB_TOKEN',
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('env-var-value-field'),
              controller: _valueController,
              obscureText: _obscure,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: isEditing ? '新变量值（不显示旧值）' : '变量值',
                suffixIcon: IconButton(
                  tooltip: _obscure ? '显示' : '隐藏',
                  icon: Icon(
                    _obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 18,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorText!,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('env-var-save-button'),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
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

class _MemoryManagerSheet extends StatefulWidget {
  const _MemoryManagerSheet();

  @override
  State<_MemoryManagerSheet> createState() => _MemoryManagerSheetState();
}

class _MemoryManagerSheetState extends State<_MemoryManagerSheet> {
  final _factController = TextEditingController();
  List<MemoryFactEntry> _facts = [];
  bool _loading = true;
  bool _busy = false;
  String? _statusMessage;
  MemoryFactEntry? _lastDeleted;

  @override
  void initState() {
    super.initState();
    _loadFacts();
  }

  @override
  void dispose() {
    _factController.dispose();
    super.dispose();
  }

  Future<void> _loadFacts() async {
    setState(() => _loading = true);
    try {
      final list = await MemoryService.listFacts();
      if (!mounted) return;
      setState(() {
        _facts = list;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _addFact() async {
    final text = _factController.text.trim();
    if (text.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _statusMessage = null;
      _lastDeleted = null;
    });
    try {
      await MemoryService.addMemory(text, source: 'user');
      _factController.clear();
      await _loadFacts();
      if (mounted) {
        setState(() => _statusMessage = '已添加为用户确认记忆');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmFact(MemoryFactEntry entry) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _lastDeleted = null;
    });
    try {
      await MemoryService.confirmMemoryText(entry.text);
      await _loadFacts();
      if (mounted) {
        setState(() => _statusMessage = '已将该条记忆升级为「用户确认」');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteFact(MemoryFactEntry entry) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await MemoryService.forgetFact(entry.text);
      await _loadFacts();
      if (mounted) {
        setState(() {
          _lastDeleted = entry;
          _statusMessage = '已删除记忆';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _undoDelete() async {
    final deleted = _lastDeleted;
    if (deleted == null || _busy) return;
    setState(() {
      _busy = true;
      _lastDeleted = null;
    });
    try {
      await MemoryService.addMemory(
        deleted.text,
        source: deleted.trusted ? 'settings' : 'agent_tool',
        preserveUntrustedSource: deleted.trusted ? null : deleted.source,
      );
      await _loadFacts();
      if (mounted) {
        setState(() => _statusMessage = '已撤销删除');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(18, 4, 18, 16 + bottomInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.78,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '本地跨会话记忆（${_facts.length}）',
                      style: Theme.of(context)
                          .textTheme
                          .titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                '用户确认的记忆享有更高优先级，不会被工具采集内容静默降级或覆盖。',
                style: TextStyle(fontSize: 12, color: AppColors.mutedText),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('memory-manager-input'),
                      controller: _factController,
                      decoration: const InputDecoration(
                        hintText: '新增一条长期记住的偏好或事实…',
                        isDense: true,
                      ),
                      onSubmitted: (_) => _addFact(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const ValueKey('memory-manager-add-button'),
                    onPressed: _busy ? null : _addFact,
                    child: const Text('添加'),
                  ),
                ],
              ),
              if (_statusMessage != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(AppRadii.s),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _statusMessage!,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      if (_lastDeleted != null)
                        TextButton(
                          key: const ValueKey('memory-manager-undo-button'),
                          onPressed: _busy ? null : _undoDelete,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('撤销'),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Flexible(
                child: _loading
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(20),
                          child: CircularProgressIndicator(),
                        ),
                      )
                    : _facts.isEmpty
                        ? const Center(
                            child: Padding(
                              padding: EdgeInsets.all(20),
                              child: Text(
                                '暂无已保存记忆',
                                style: TextStyle(color: AppColors.mutedText),
                              ),
                            ),
                          )
                        : ListView.separated(
                            shrinkWrap: true,
                            itemCount: _facts.length,
                            separatorBuilder: (_, __) => const Divider(),
                            itemBuilder: (_, idx) {
                              final entry = _facts[idx];
                              return Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 6),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      entry.text,
                                      style: const TextStyle(fontSize: 13.5),
                                    ),
                                    const SizedBox(height: 6),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: (entry.trusted
                                                    ? AppColors.statusGreen
                                                    : AppColors.statusAmber)
                                                .withValues(alpha: 0.14),
                                            borderRadius:
                                                BorderRadius.circular(999),
                                          ),
                                          child: Text(
                                            entry.trustLabel,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: entry.trusted
                                                  ? AppColors.statusGreen
                                                  : AppColors.statusAmber,
                                            ),
                                          ),
                                        ),
                                        if (!entry.trusted)
                                          TextButton(
                                            key: ValueKey(
                                              'memory-confirm-$idx',
                                            ),
                                            onPressed: _busy
                                                ? null
                                                : () => _confirmFact(entry),
                                            style: TextButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 8,
                                              ),
                                            ),
                                            child: const Text(
                                              '设为可信',
                                              style: TextStyle(fontSize: 12),
                                            ),
                                          ),
                                        TextButton(
                                          key: ValueKey('memory-delete-$idx'),
                                          onPressed: _busy
                                              ? null
                                              : () => _deleteFact(entry),
                                          style: TextButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            foregroundColor:
                                                AppColors.statusRed,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                            ),
                                          ),
                                          child: const Text(
                                            '删除',
                                            style: TextStyle(fontSize: 12),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
