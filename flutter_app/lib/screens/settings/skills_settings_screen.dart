import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../providers/chat_provider.dart';
import '../../services/skill_service.dart';
import '../../widgets/smooth_page_transitions.dart';
import 'settings_dialogs.dart';
import 'settings_shared_widgets.dart';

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
      builder: (_) => ImportSkillDialog(provider: provider),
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
              builder: (_) => EnvVarEditorDialog(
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
          body: centeredSubpageBody(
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


