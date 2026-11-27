import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app.dart';
import '../constants.dart';
import '../providers/chat_provider.dart';
import '../services/machine_health_probe.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/skill_service.dart';
import 'browser_screen.dart';
import 'model_api_settings_screen.dart';
import 'terminal_screen.dart';
import 'workspaces_screen.dart';

/// Streamlined Settings screen organized around the 5 pillars of a pocket
/// personal AI agent: Model, Phone & Accessibility, Skills, Linux Sandbox,
/// and Appearance.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  MachineDiskUsage? _diskUsage;
  MachineDnsStatus? _dnsStatus;
  bool _loadingHealth = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadHealth();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        context.read<ChatProvider>().refreshAccessibilityStatus();
      }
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
      context.read<ChatProvider>().refreshAccessibilityStatus();
    }
  }

  Future<void> _loadHealth() async {
    if (_loadingHealth) return;
    setState(() => _loadingHealth = true);
    try {
      final probe = MachineHealthProbe();
      final disk = await probe.diskUsage();
      final dns = await probe.dnsStatus();
      if (!mounted) return;
      setState(() {
        _diskUsage = disk;
        _dnsStatus = dns;
      });
    } catch (_) {
      // Host tests or non-Android environment.
    } finally {
      if (mounted) setState(() => _loadingHealth = false);
    }
  }

  Future<void> _showImportSkillDialog(ChatProvider provider) async {
    final idController = TextEditingController();
    final contentController = TextEditingController(
      text: '---\nname: my-skill\ndescription: 简短描述何时使用此技能\n---\n\n## 步骤\n1. ...\n',
    );
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('导入本地 SKILL.md'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: idController,
                decoration: const InputDecoration(
                  labelText: 'Skill ID（字母/数字/-/_）',
                  hintText: 'daily-brief',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: contentController,
                maxLines: 10,
                style: const TextStyle(
                  fontFamily: 'DejaVuSansMono',
                  fontSize: 12,
                ),
                decoration: const InputDecoration(
                  labelText: 'SKILL.md 内容',
                  alignLabelWithHint: true,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () async {
              try {
                await provider.importSkill(
                  id: idController.text,
                  markdownContent: contentController.text,
                );
                if (ctx.mounted) Navigator.pop(ctx, true);
              } catch (e) {
                if (!ctx.mounted) return;
                ScaffoldMessenger.of(ctx).showSnackBar(
                  SnackBar(content: Text('$e')),
                );
              }
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
    idController.dispose();
    contentController.dispose();
    if (saved == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已导入技能')),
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
                '${skill.id} · ${skill.source.name}',
                style: const TextStyle(fontSize: 12, color: AppColors.mutedText),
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

  @override
  Widget build(BuildContext context) {
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final prefs = provider.prefs;
        final profile = provider.activeProfile;
        final a11yServiceOn = provider.isAccessibilityServiceEnabled;

        return Scaffold(
          appBar: AppBar(title: const Text('设置')),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              // ── 1. Model & API ───────────────────────────────
              const _SectionHeader('模型与 API'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.hub_outlined),
                      title: Text(profile.name),
                      subtitle: Text(
                        profile.apiKey.trim().isEmpty
                            ? '尚未填写 API Key · ${profile.model}'
                            : '${profile.apiFormat.toUpperCase()} · ${profile.model}',
                      ),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const ModelApiSettingsScreen(),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // ── 2. Android Native & Accessibility ────────────
              const _SectionHeader('手机原生权限与无障碍自动化'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.shield_outlined),
                      title: const Text('工具执行审批策略'),
                      subtitle: Text(_approvalLabel(prefs.toolApprovalPolicy)),
                      trailing: DropdownButton<String>(
                        value: prefs.toolApprovalPolicy,
                        underline: const SizedBox.shrink(),
                        items: const [
                          DropdownMenuItem(
                            value: PreferencesService.toolApprovalAlways,
                            child: Text('每次询问'),
                          ),
                          DropdownMenuItem(
                            value: PreferencesService.toolApprovalSessionFirst,
                            child: Text('每会话首次'),
                          ),
                          DropdownMenuItem(
                            value: PreferencesService.toolApprovalAuto,
                            child: Text('仅高危询问'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            setState(() => prefs.toolApprovalPolicy = v);
                          }
                        },
                      ),
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.accessibility_new_rounded),
                      title: const Text('启用 Android 无障碍 UI 自动化'),
                      subtitle: Text(
                        a11yServiceOn
                            ? '系统无障碍服务：已开启（Agent 可使用 android_ui 跨 App 操作）'
                            : '系统无障碍服务：未开启（需在系统设置中手动授权）',
                      ),
                      value: prefs.allowAccessibilityUi,
                      onChanged: (v) => provider.setAllowAccessibilityUi(v),
                    ),
                    ListTile(
                      dense: true,
                      leading: Icon(
                        a11yServiceOn
                            ? Icons.check_circle_outline_rounded
                            : Icons.open_in_new_rounded,
                        size: 18,
                        color: a11yServiceOn
                            ? AppColors.statusGreen
                            : AppColors.statusAmber,
                      ),
                      title: Text(
                        a11yServiceOn
                            ? '查看系统无障碍服务设置'
                            : '前往 Android 系统设置开启 ClawChat 无障碍服务',
                        style: const TextStyle(fontSize: 13),
                      ),
                      onTap: () async {
                        await NativeBridge.openAccessibilitySettings();
                      },
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.phone_outlined),
                      title: const Text('允许 Agent 直接拨打电话'),
                      subtitle: const Text('默认关闭，开启后仍会每次询问确认'),
                      value: prefs.allowPhoneCall,
                      onChanged: (v) => setState(() => prefs.allowPhoneCall = v),
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.sms_outlined),
                      title: const Text('允许 Agent 发送短信'),
                      subtitle: const Text('默认关闭，开启后每次外发仍需二次确认'),
                      value: prefs.allowSms,
                      onChanged: (v) => setState(() => prefs.allowSms = v),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // ── 3. Local Skills (SKILL.md) ───────────────────
              Row(
                children: [
                  const Expanded(child: _SectionHeader('本地 Skills（SKILL.md）')),
                  TextButton.icon(
                    onPressed: () => _showImportSkillDialog(provider),
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: const Text('导入'),
                  ),
                  IconButton(
                    tooltip: '刷新技能目录',
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    onPressed: provider.reloadSkills,
                  ),
                ],
              ),
              Card(
                child: provider.skills.isEmpty
                    ? const ListTile(
                        title: Text('未发现本地 SKILL.md'),
                        subtitle: Text(
                          '可将 SKILL.md 放入 /root/workspace/.skills/<id>/ 或点击右上角导入',
                        ),
                      )
                    : Column(
                        children: [
                          for (var i = 0; i < provider.skills.length; i++) ...[
                            if (i > 0) const Divider(),
                            SwitchListTile(
                              title: Text(provider.skills[i].name),
                              subtitle: Text(
                                provider.skills[i].description,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              secondary: IconButton(
                                tooltip: '查看 SKILL.md',
                                icon: const Icon(
                                  Icons.description_outlined,
                                  size: 20,
                                ),
                                onPressed: () => _previewSkill(
                                  provider.skills[i],
                                  provider,
                                ),
                              ),
                              value: provider.skills[i].enabled,
                              onChanged: (v) => provider.setSkillEnabled(
                                provider.skills[i].id,
                                v,
                              ),
                            ),
                          ],
                        ],
                      ),
              ),
              const SizedBox(height: 18),

              // ── 4. Pocket Machine (Linux / Workspace / Browser) ──
              const _SectionHeader('本地环境与工具'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.memory_rounded),
                      title: const Text('Alpine Linux 沙箱状态'),
                      subtitle: Text(_healthSummary()),
                      trailing: IconButton(
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        onPressed: _loadHealth,
                      ),
                    ),
                    const Divider(),
                    ListTile(
                      leading: const Icon(Icons.terminal_rounded),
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
                      leading: const Icon(Icons.public_rounded),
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
                    ListTile(
                      key: const ValueKey('settings-workspaces-entry'),
                      leading: const Icon(Icons.folder_outlined),
                      title: const Text('管理工作区'),
                      subtitle: Text(provider.activeWorkspace.name),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const WorkspacesScreen(),
                          ),
                        );
                      },
                    ),
                    const Divider(),
                    SwitchListTile(
                      secondary: const Icon(Icons.psychology_alt_outlined),
                      title: const Text('跨会话本地记忆'),
                      subtitle: const Text('允许 Agent 读写本地持久化偏好与笔记'),
                      value: prefs.memoryEnabled,
                      onChanged: (v) => setState(() => prefs.memoryEnabled = v),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // ── 5. Appearance & About ────────────────────────
              const _SectionHeader('外观与关于'),
              Card(
                child: Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.palette_outlined),
                      title: const Text('主题外观'),
                      trailing: SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: 'system', label: Text('自动')),
                          ButtonSegment(value: 'light', label: Text('浅色')),
                          ButtonSegment(value: 'dark', label: Text('深色')),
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
                    const Divider(),
                    ListTile(
                      leading: const Icon(Icons.text_fields_rounded),
                      title: Text(
                        '字体缩放（${(prefs.fontScale * 100).round()}%）',
                      ),
                      subtitle: Slider(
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
                    const Divider(),
                    ListTile(
                      leading: const Icon(Icons.cleaning_services_outlined),
                      title: const Text('清理已保存草稿'),
                      onTap: () async {
                        await provider.clearAllDrafts();
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已清理草稿')),
                        );
                      },
                    ),
                    const Divider(),
                    ListTile(
                      leading: const Icon(Icons.info_outline_rounded),
                      title: const Text('ClawChat'),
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
          ),
        );
      },
    );
  }

  String _approvalLabel(String mode) => switch (mode) {
        PreferencesService.toolApprovalAlways => '每次执行工具前都征求同意',
        PreferencesService.toolApprovalAuto => '仅高危工具询问（bash / 写入 / 外发 / 无障碍）',
        _ => '每类工具在当前会话首次调用时询问',
      };

  String _healthSummary() {
    if (_loadingHealth) return '检测中...';
    final disk = _diskUsage;
    final dns = _dnsStatus;
    if (disk == null && dns == null) return '本地 Alpine PRoot 沙箱';
    final rootMb =
        disk?.rootfsBytes != null ? '${(disk!.rootfsBytes! / (1024 * 1024)).toStringAsFixed(1)} MB' : '未知';
    final wsMb = disk?.workspaceBytes != null
        ? '${(disk!.workspaceBytes! / (1024 * 1024)).toStringAsFixed(1)} MB'
        : '未知';
    final dnsLabel = dns == null ? '未知' : dns.name;
    return 'Rootfs $rootMb · 工作区 $wsMb · DNS: $dnsLabel';
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.title);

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
