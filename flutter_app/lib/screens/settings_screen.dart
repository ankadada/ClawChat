import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app.dart';
import '../constants.dart';
import '../layout/foldable_layout.dart';
import '../providers/chat_provider.dart';
import '../services/machine_health_probe.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/skill_service.dart';
import '../widgets/claw_brand_mark.dart';
import 'browser_screen.dart';
import 'model_api_settings_screen.dart';
import 'terminal_screen.dart';
import 'workspaces_screen.dart';

/// Streamlined Settings screen organized around the 5 pillars of a pocket
/// personal AI agent: Model, Phone & Accessibility, Skills, Linux Sandbox,
/// and Appearance.
///
/// Automatically adapts between a single-column vertical list on narrow/folded
/// phones and a balanced dual-column layout on unfolded foldables (>= 600dp or
/// book posture). Every interactive row uses overflow-safe vertical or
/// flex-constrained layout so nothing overlaps even on 353dp cover screens or
/// 130% text scale.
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

  Widget _buildModelSection(BuildContext context, ChatProvider provider) {
    final profile = provider.activeProfile;
    final cs = Theme.of(context).colorScheme;
    final hasKey = profile.apiKey.trim().isNotEmpty;

    final formatLabel = switch (profile.apiFormat) {
      'codex_cli' => 'Codex CLI',
      'openai' => 'OpenAI',
      _ => 'Anthropic',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeader('模型与 API'),
        Card(
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 6,
            ),
            leading: _IconBadge(
              icon: profile.apiFormat == 'codex_cli'
                  ? Icons.terminal_rounded
                  : Icons.hub_outlined,
              color: hasKey ? cs.primary : AppColors.statusAmber,
            ),
            title: Text(
              profile.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              hasKey
                  ? (profile.selectableModels.length > 1
                      ? '$formatLabel · ${profile.selectableModels.length} 个模型 · ${profile.model}'
                      : '$formatLabel · ${profile.model}')
                  : '尚未填写 API Key · ${profile.model}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => const ModelApiSettingsScreen(),
                ),
              ).then((_) => provider.notifyProfilesChanged());
            },
          ),
        ),
      ],
    );
  }

  Widget _buildPermissionsSection(BuildContext context, ChatProvider provider) {
    final prefs = provider.prefs;
    final a11yServiceOn = provider.isAccessibilityServiceEnabled;
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeader('手机原生权限与无障碍自动化'),
        Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Approval policy: stacked header + full-width segmented control
              // so it never overlaps on narrow cover screens or large text scale.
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
                                    ?.copyWith(fontWeight: FontWeight.w500),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _approvalLabel(prefs.toolApprovalPolicy),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: AppColors.mutedText),
                              ),
                            ],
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
                            horizontal: 6,
                            vertical: 8,
                          ),
                          textStyle: const TextStyle(fontSize: 12.5),
                        ),
                        segments: const [
                          ButtonSegment(
                            value: PreferencesService.toolApprovalAlways,
                            label: Text(
                              '每次询问',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ButtonSegment(
                            value: PreferencesService.toolApprovalSessionFirst,
                            label: Text(
                              '会话首次',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          ButtonSegment(
                            value: PreferencesService.toolApprovalAuto,
                            label: Text(
                              '仅高危',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                        selected: {prefs.toolApprovalPolicy},
                        onSelectionChanged: (selection) {
                          setState(
                            () => prefs.toolApprovalPolicy = selection.first,
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(),
              SwitchListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                secondary: const Icon(Icons.accessibility_new_rounded, size: 20),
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
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                secondary: const Icon(Icons.phone_outlined, size: 20),
                title: const Text('允许 Agent 直接拨打电话'),
                subtitle: const Text('默认关闭，开启后仍会每次询问确认'),
                value: prefs.allowPhoneCall,
                onChanged: (v) => setState(() => prefs.allowPhoneCall = v),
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
    );
  }

  Widget _buildSkillsSection(BuildContext context, ChatProvider provider) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 0, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '本地 Skills（SKILL.md）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: AppColors.mutedText,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 32),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => _showImportSkillDialog(provider),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text('导入'),
              ),
              IconButton(
                tooltip: '刷新技能目录',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                onPressed: provider.reloadSkills,
              ),
            ],
          ),
        ),
        Card(
          child: provider.skills.isEmpty
              ? const ListTile(
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  leading: Icon(Icons.extension_outlined, size: 20),
                  title: Text('未发现本地 SKILL.md'),
                  subtitle: Text(
                    '可将 SKILL.md 放入 /root/workspace/.skills/<id>/ 或点击右上角导入',
                  ),
                )
              : Column(
                  children: [
                    for (var i = 0; i < provider.skills.length; i++) ...[
                      if (i > 0) const Divider(),
                      InkWell(
                        onTap: () => _previewSkill(
                          provider.skills[i],
                          provider,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.description_outlined,
                                size: 20,
                                color: provider.skills[i].enabled
                                    ? cs.primary
                                    : AppColors.mutedText,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      provider.skills[i].name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyLarge
                                          ?.copyWith(
                                            fontWeight: FontWeight.w500,
                                          ),
                                    ),
                                    if (provider
                                        .skills[i].description.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        provider.skills[i].description,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              color: AppColors.mutedText,
                                            ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Switch(
                                value: provider.skills[i].enabled,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                onChanged: (v) => provider.setSkillEnabled(
                                  provider.skills[i].id,
                                  v,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildEnvironmentSection(BuildContext context, ChatProvider provider) {
    final prefs = provider.prefs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeader('本地环境与工具'),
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
                  onPressed: _loadHealth,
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
              ListTile(
                key: const ValueKey('settings-workspaces-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                leading: const Icon(Icons.folder_outlined, size: 20),
                title: const Text('管理工作区'),
                subtitle: Text(
                  provider.activeWorkspace.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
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
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                secondary: const Icon(Icons.psychology_alt_outlined, size: 20),
                title: const Text('跨会话本地记忆'),
                subtitle: const Text('允许 Agent 读写本地持久化偏好与笔记'),
                value: prefs.memoryEnabled,
                onChanged: (v) => setState(() => prefs.memoryEnabled = v),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey('settings-diagnostics-entry'),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                leading: const Icon(Icons.bug_report_outlined, size: 20),
                title: const Text('脱敏诊断日志'),
                subtitle: const Text('查看 Codex / MCP 握手与运行状态，不含任何密钥或聊天内容'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => _showDiagnosticsSheet(context, provider),
              ),
            ],
          ),
        ),
      ],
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

  Widget _buildAppearanceSection(BuildContext context, ChatProvider provider) {
    final prefs = provider.prefs;
    final cs = Theme.of(context).colorScheme;
    final scalePct = (prefs.fontScale.clamp(0.85, 1.30) * 100).round();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionHeader('外观与关于'),
        Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Theme mode: stacked layout so 3 segments never collide with title.
              Padding(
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
              const Divider(),
              // Font scale: properly aligned slider outside ListTile.subtitle.
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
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
                  ],
                ),
              ),
              const Divider(),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 2,
                ),
                leading: const Icon(Icons.cleaning_services_outlined, size: 20),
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
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 6,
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
                                _buildModelSection(context, provider),
                                const SizedBox(height: 18),
                                _buildPermissionsSection(context, provider),
                                const SizedBox(height: 18),
                                _buildAppearanceSection(context, provider),
                              ],
                            ),
                          ),
                          SizedBox(width: columnGap),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _buildSkillsSection(context, provider),
                                const SizedBox(height: 18),
                                _buildEnvironmentSection(context, provider),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }

              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  _buildModelSection(context, provider),
                  const SizedBox(height: 18),
                  _buildPermissionsSection(context, provider),
                  const SizedBox(height: 18),
                  _buildSkillsSection(context, provider),
                  const SizedBox(height: 18),
                  _buildEnvironmentSection(context, provider),
                  const SizedBox(height: 18),
                  _buildAppearanceSection(context, provider),
                ],
              );
            },
          ),
        );
      },
    );
  }

  String _approvalLabel(String mode) => switch (mode) {
        PreferencesService.toolApprovalAlways => '每次执行工具前都征求同意',
        PreferencesService.toolApprovalAuto =>
          '仅高危工具询问（bash / 写入 / 外发 / 无障碍）',
        _ => '每类工具在当前会话首次调用时询问',
      };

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

class _IconBadge extends StatelessWidget {
  const _IconBadge({required this.icon, required this.color});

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
