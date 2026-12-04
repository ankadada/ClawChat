import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../constants.dart';
import '../../providers/chat_provider.dart';
import '../../services/machine_health_probe.dart';
import '../../services/memory_service.dart';
import '../../services/native_bridge.dart';
import '../../widgets/smooth_page_transitions.dart';
import '../browser_screen.dart';
import '../terminal_screen.dart';
import 'settings_shared_widgets.dart';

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
          body: centeredSubpageBody(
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
