part of '../../model_api_settings_screen.dart';

extension _ModelApiSharedChannelsSection on _ModelApiSettingsScreenState {
  Future<void> _reloadSharedChannels() async {
    try {
      final channels = await _channelService.loadChannels();
      final keyStatus = <String, bool>{};
      for (final channel in channels) {
        keyStatus[channel.id] = await _channelService.hasApiKey(channel.id);
      }
      if (!mounted) return;
      _updateState(() {
        _channels = channels;
        _channelHasKey = keyStatus;
      });
    } catch (_) {
      // Keep existing state if channel storage read fails.
    }
  }

  ModelChannel? _channelLinkedToProfile(String? profileId) {
    if (profileId == null) return null;
    for (final channel in _channels) {
      if (channel.linkedProfileIds.contains(profileId)) {
        return channel;
      }
    }
    return null;
  }

  Future<void> _openChannelEditor({
    ModelChannel? existing,
    bool defaultSyncToCodex = true,
  }) async {
    if (!await _flushSave(showIndicator: false)) return;
    final hasExistingKey =
        existing != null ? (_channelHasKey[existing.id] ?? false) : false;
    var initialKey = '';
    if (existing != null) {
      try {
        initialKey = await _channelService.readApiKey(existing.id);
      } catch (_) {
        if (!mounted) return;
        _showModelFetchNotice('读取通道加密密钥失败，请检查系统安全存储后重试');
        return;
      }
    }
    if (!mounted) return;

    final result = await showModalBottomSheet<
        ({ModelChannel channel, String? apiKey, bool syncAfterSave})>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _SharedChannelEditorSheet(
        existing: existing,
        hasExistingKey: hasExistingKey,
        initialApiKey: initialKey,
        defaultSyncToCodex: defaultSyncToCodex,
        fetchModels: ({
          required String apiFormat,
          required String apiKey,
          String? baseUrl,
        }) =>
            _channelService.fetchModels(
          apiFormat: apiFormat,
          apiKey: apiKey,
          baseUrl: baseUrl,
        ),
      ),
    );
    if (!mounted || result == null) return;

    try {
      final saved = await _channelService.saveChannel(
        result.channel,
        apiKey: result.apiKey,
      );
      await _reloadSharedChannels();
      if (result.syncAfterSave) {
        await _syncChannel(saved);
      } else {
        _flashSavedBadge();
      }
    } catch (_) {
      _showModelFetchNotice('保存共享通道失败，请稍后重试');
    }
  }

  Future<void> _fetchModelsForChannel(ModelChannel channel) async {
    if (_fetchingChannelId != null) return;
    final String apiKey;
    try {
      apiKey = await _channelService.readApiKey(channel.id);
    } catch (_) {
      _showModelFetchNotice('读取通道加密密钥失败，请稍后重试');
      return;
    }
    if (apiKey.isEmpty) {
      _showModelFetchNotice('该通道尚未配置 API Key，请先点击「编辑」填写');
      return;
    }
    _updateState(() => _fetchingChannelId = channel.id);
    try {
      final fetched = await _channelService.fetchModels(
        apiFormat: channel.apiFormat,
        apiKey: apiKey,
        baseUrl: channel.baseUrl,
      );
      if (!mounted) return;
      if (fetched.isEmpty) {
        _showModelFetchNotice('未拉取到可用模型，请检查 Base URL 或网络');
        return;
      }
      final merged = ProviderProfile.normalizeSavedModels([
        ...channel.models,
        ...fetched,
      ]);
      await _channelService.saveChannel(channel.copyWith(models: merged));
      await _reloadSharedChannels();
      _showModelFetchNotice('已为「${channel.displayName}」更新 ${fetched.length} 个模型');
    } catch (_) {
      _showModelFetchNotice(AppStrings.modelFetchFailedSafe);
    } finally {
      if (mounted) _updateState(() => _fetchingChannelId = null);
    }
  }

  Future<void> _syncChannel(
    ModelChannel channel, {
    bool syncDirect = true,
    bool? syncCodex,
    bool? syncMedia,
    String? targetCodexProfileId,
  }) async {
    if (_syncingChannelId != null) return;
    if (!await _flushSave(showIndicator: false)) return;
    _updateState(() => _syncingChannelId = channel.id);
    try {
      final result = await _channelService.syncChannelToProfiles(
        channel.id,
        syncDirect: syncDirect,
        syncCodex: syncCodex,
        syncMedia: syncMedia,
        targetCodexProfileId: targetCodexProfileId,
      );
      if (!mounted) return;
      final refreshedProfiles = _prefs.profiles;
      final editingId = _editingProfileId;
      final currentEditing = refreshedProfiles.firstWhere(
        (p) => p.id == editingId,
        orElse: () => refreshedProfiles.first,
      );
      _updateState(() {
        _profiles = refreshedProfiles;
        _activeProfileId = _prefs.activeProfileId ?? refreshedProfiles.first.id;
        _editingProfileId = currentEditing.id;
        _mediaProfileId = _prefs.mediaProfileId;
        _cachedMediaCatalog = [];
        _cachedMediaCatalogProfileId = null;
        _loadProfileIntoForm(currentEditing);
      });
      await _reloadSharedChannels();
      if (mounted) {
        try {
          context.read<ChatProvider>().notifyProfilesChanged();
        } catch (_) {
          // Standalone tests may mount without ChatProvider.
        }
      }
      final targets = <String>[
        if (result.directProfileIds.isNotEmpty) '直连引擎',
        if (result.codexProfileId != null) 'Codex CLI',
        if (result.mediaProfileId != null) '多模态',
      ];
      final skipped = <String>[
        if (result.codexSkippedIncompatible) 'Codex CLI',
        if (result.mediaSkippedIncompatible) '多模态',
      ];
      if (targets.isEmpty) {
        _showModelFetchNotice(
          skipped.isNotEmpty
              ? '「${channel.displayName}」不兼容 ${skipped.join(' / ')}（需 OpenAI 格式或有效的 https:// / 本地 http://localhost 聚合网关地址），未修改任何档案'
              : '未对「${channel.displayName}」执行同步，请检查同步目标配置',
        );
      } else if (skipped.isNotEmpty) {
        _showModelFetchNotice(
          '已同步「${channel.displayName}」至 ${targets.join(' / ')}；已跳过不兼容的 ${skipped.join(' / ')}',
        );
        _flashSavedBadge();
      } else {
        _showModelFetchNotice(
          '已同步「${channel.displayName}」至 ${targets.join(' / ')}',
        );
        _flashSavedBadge();
      }
    } catch (_) {
      _showModelFetchNotice('同步通道失败，请确认配置与加密存储可用');
    } finally {
      if (mounted) _updateState(() => _syncingChannelId = null);
    }
  }

  Future<void> _confirmAndDeleteChannel(ModelChannel channel) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除共享模型通道'),
        content: Text(
          '确定删除「${channel.displayName}」？将同时从加密存储中移除该通道的 API Key（已同步生成的代理档案会保留）。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text(AppStrings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(AppStrings.delete),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _channelService.deleteChannel(channel.id);
      await _reloadSharedChannels();
    } catch (_) {
      _showModelFetchNotice('删除共享通道失败，请稍后重试');
    }
  }

  Widget _sharedChannelsSection(ThemeData theme) {
    final cs = theme.colorScheme;
    return _settingsGroup(theme, [
      _groupHeader(
        theme,
        '共享模型通道',
        trailing: TextButton.icon(
          key: const ValueKey('add-shared-channel-button'),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 10),
          ),
          onPressed: () => unawaited(_openChannelEditor()),
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('新增通道'),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Text(
          '一次配置 Base URL、API Key 与模型清单，一键同步到直连引擎、Codex CLI 与多模态工具。API Key 仅保存在加密存储中。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
      if (_channels.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: Container(
            key: const ValueKey('shared-channels-empty-card'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(AppRadii.s),
              border: Border.all(color: cs.outline.withAlpha(40)),
            ),
            child: Row(
              children: [
                Icon(Icons.hub_outlined, size: 20, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '尚未添加共享通道。点击右上角「新增通道」即可统一管理多引擎凭据。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        )
      else
        for (final channel in _channels) _sharedChannelCard(theme, channel),
    ]);
  }

  Widget _sharedChannelCard(ThemeData theme, ModelChannel channel) {
    final cs = theme.colorScheme;
    final hasKey = _channelHasKey[channel.id] ?? false;
    final isSyncing = _syncingChannelId == channel.id;
    final isFetching = _fetchingChannelId == channel.id;
    final formatLabel = channel.apiFormat == ProviderProfile.anthropicFormat
        ? 'Anthropic'
        : 'OpenAI';

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
      child: DecoratedBox(
        key: ValueKey('shared-channel-card-${channel.id}'),
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(
            color: hasKey
                ? cs.primary.withAlpha(80)
                : cs.outline.withAlpha(45),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.hub_rounded,
                    size: 18,
                    color: hasKey ? cs.primary : cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      channel.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  _channelBadge(theme, formatLabel, cs.primary),
                  const SizedBox(width: 4),
                  _channelBadge(
                    theme,
                    hasKey ? 'Key 已加密' : '未设 Key',
                    hasKey ? const Color(0xFF16A34A) : cs.error,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '${channel.hostLabel} · ${channel.models.length} 个模型'
                '${channel.linkedProfileIds.isNotEmpty ? ' · 已关联 ${channel.linkedProfileIds.length} 个档案' : ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  _channelTargetPill(theme, '直连引擎', true),
                  _channelTargetPill(theme, 'Codex CLI', channel.syncToCodex),
                  _channelTargetPill(theme, '多模态媒体', channel.syncToMedia),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  FilledButton.tonalIcon(
                    key: ValueKey('shared-channel-sync-${channel.id}'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 32),
                    ),
                    onPressed: isSyncing
                        ? null
                        : () => unawaited(_syncChannel(channel)),
                    icon: isSyncing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 16),
                    label: const Text('一键同步'),
                  ),
                  OutlinedButton.icon(
                    key: ValueKey('shared-channel-fetch-${channel.id}'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 32),
                    ),
                    onPressed: isFetching
                        ? null
                        : () => unawaited(_fetchModelsForChannel(channel)),
                    icon: isFetching
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.cloud_download_outlined, size: 16),
                    label: const Text('拉取模型'),
                  ),
                  IconButton(
                    tooltip: '编辑通道',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    onPressed: () =>
                        unawaited(_openChannelEditor(existing: channel)),
                  ),
                  IconButton(
                    tooltip: '删除通道',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    icon: Icon(Icons.delete_outline, size: 18, color: cs.error),
                    onPressed: () =>
                        unawaited(_confirmAndDeleteChannel(channel)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _channelBadge(ThemeData theme, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: color,
          fontWeight: FontWeight.w600,
          fontSize: 10.5,
        ),
      ),
    );
  }

  Widget _channelTargetPill(ThemeData theme, String label, bool enabled) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: enabled
            ? cs.secondaryContainer.withValues(alpha: 0.7)
            : cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        enabled ? '✓ $label' : label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: enabled ? cs.onSecondaryContainer : cs.onSurfaceVariant,
          fontSize: 11,
        ),
      ),
    );
  }
}

class _SharedChannelEditorSheet extends StatefulWidget {
  final ModelChannel? existing;
  final bool hasExistingKey;
  final String initialApiKey;
  final bool defaultSyncToCodex;
  final Future<List<String>> Function({
    required String apiFormat,
    required String apiKey,
    String? baseUrl,
  }) fetchModels;

  const _SharedChannelEditorSheet({
    required this.existing,
    required this.hasExistingKey,
    required this.initialApiKey,
    required this.defaultSyncToCodex,
    required this.fetchModels,
  });

  @override
  State<_SharedChannelEditorSheet> createState() =>
      _SharedChannelEditorSheetState();
}

class _SharedChannelEditorSheetState extends State<_SharedChannelEditorSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _baseUrlCtrl;
  late final TextEditingController _apiKeyCtrl;
  late final TextEditingController _manualModelCtrl;
  late String _apiFormat;
  late bool _syncToCodex;
  late bool _syncToMedia;
  late List<String> _selectedModels;
  List<String> _fetchedModels = [];
  bool _fetching = false;
  bool _apiKeyDirty = false;
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _baseUrlCtrl = TextEditingController(text: e?.baseUrl ?? '');
    _apiKeyCtrl = TextEditingController(text: widget.initialApiKey);
    _manualModelCtrl = TextEditingController();
    _apiFormat = e?.apiFormat ?? ProviderProfile.openaiFormat;
    _syncToCodex = e?.syncToCodex ?? widget.defaultSyncToCodex;
    _syncToMedia = e?.syncToMedia ?? true;
    _selectedModels = List<String>.from(e?.models ?? const []);
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _baseUrlCtrl.dispose();
    _apiKeyCtrl.dispose();
    _manualModelCtrl.dispose();
    super.dispose();
  }

  Future<void> _handleFetchModels() async {
    final key = _apiKeyCtrl.text.trim();
    if (key.isEmpty) {
      setState(() => _statusMessage = '请先填写 API Key 再拉取模型列表');
      return;
    }
    setState(() {
      _fetching = true;
      _statusMessage = null;
    });
    try {
      final models = await widget.fetchModels(
        apiFormat: _apiFormat,
        apiKey: key,
        baseUrl: _baseUrlCtrl.text.trim(),
      );
      if (!mounted) return;
      setState(() {
        _fetchedModels = models;
        if (_selectedModels.isEmpty && models.isNotEmpty) {
          _selectedModels = models.take(6).toList();
        }
        _statusMessage = models.isEmpty
            ? '未从 /models 拉取到模型，可手动输入模型 ID'
            : '已获取 ${models.length} 个模型，点击下方标签勾选';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _statusMessage = AppStrings.modelFetchFailedSafe);
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  void _addManualModel() {
    final model = _manualModelCtrl.text.trim();
    if (model.isEmpty) return;
    setState(() {
      _selectedModels =
          ProviderProfile.normalizeSavedModels([..._selectedModels, model]);
      _manualModelCtrl.clear();
    });
  }

  void _submit({required bool syncAfterSave}) {
    final name = _nameCtrl.text.trim();
    final baseUrl = _baseUrlCtrl.text.trim();
    final channel = (widget.existing ??
            ModelChannel(
              name: name.isEmpty ? '共享通道' : name,
              baseUrl: baseUrl,
            ))
        .copyWith(
      name: name.isEmpty ? '共享通道' : name,
      baseUrl: baseUrl,
      apiFormat: _apiFormat,
      models: _selectedModels,
      syncToCodex: _syncToCodex,
      syncToMedia: _syncToMedia,
    );
    final keyText = _apiKeyCtrl.text.trim();
    final String? apiKeyToWrite;
    if (widget.existing == null || _apiKeyDirty || keyText.isNotEmpty) {
      apiKeyToWrite = keyText;
    } else {
      apiKeyToWrite = null;
    }
    Navigator.of(context).pop((
      channel: channel,
      apiKey: apiKeyToWrite,
      syncAfterSave: syncAfterSave,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final catalog = ProviderProfile.normalizeSavedModels([
      ..._selectedModels,
      ..._fetchedModels,
    ]);

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 4, 16, 16 + viewInsets.bottom),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.existing == null ? '新增共享模型通道' : '编辑共享模型通道',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('channel-editor-name'),
                controller: _nameCtrl,
                decoration: const InputDecoration(
                  labelText: '通道名称',
                  hintText: '例如：公司聚合代理 / OpenRouter',
                ),
              ),
              const SizedBox(height: 10),
              SegmentedButton<String>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(
                    value: ProviderProfile.openaiFormat,
                    label: Text('OpenAI 兼容'),
                  ),
                  ButtonSegment(
                    value: ProviderProfile.anthropicFormat,
                    label: Text('Anthropic'),
                  ),
                ],
                selected: {_apiFormat},
                onSelectionChanged: (sel) =>
                    setState(() => _apiFormat = sel.first),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('channel-editor-baseurl'),
                controller: _baseUrlCtrl,
                decoration: InputDecoration(
                  labelText: 'Base URL',
                  hintText: _apiFormat == ProviderProfile.anthropicFormat
                      ? 'https://api.anthropic.com'
                      : 'https://api.openai.com/v1',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('channel-editor-apikey'),
                controller: _apiKeyCtrl,
                obscureText: true,
                onChanged: (_) => _apiKeyDirty = true,
                decoration: InputDecoration(
                  labelText: 'API Key（仅写入加密存储）',
                  hintText: widget.hasExistingKey
                      ? '已保存加密 Key，修改后将覆盖'
                      : 'sk-...',
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('channel-editor-manual-model'),
                      controller: _manualModelCtrl,
                      onSubmitted: (_) => _addManualModel(),
                      decoration: const InputDecoration(
                        labelText: '添加模型 ID',
                        hintText: 'gpt-5 / claude-sonnet-4',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: '添加模型',
                    onPressed: _addManualModel,
                    icon: const Icon(Icons.add_circle_outline),
                  ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('channel-editor-fetch-models'),
                    onPressed: _fetching ? null : _handleFetchModels,
                    icon: _fetching
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('拉取 /models'),
                  ),
                ],
              ),
              if (_statusMessage != null) ...[
                const SizedBox(height: 6),
                Text(
                  _statusMessage!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              if (catalog.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final model in catalog.take(24))
                      FilterChip(
                        selected: _selectedModels.contains(model),
                        visualDensity: VisualDensity.compact,
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: Text(
                            model,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                        onSelected: (selected) {
                          setState(() {
                            if (selected) {
                              _selectedModels =
                                  ProviderProfile.normalizeSavedModels(
                                [..._selectedModels, model],
                              );
                            } else {
                              _selectedModels = _selectedModels
                                  .where((m) => m != model)
                                  .toList();
                            }
                          });
                        },
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('同步到 Codex CLI 引擎'),
                subtitle: const Text('自动复用同一 Base URL、加密 Key 与模型'),
                value: _syncToCodex,
                onChanged: (v) => setState(() => _syncToCodex = v),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: const Text('设为多模态媒体通道'),
                subtitle: const Text('供图像、语音与视频工具复用'),
                value: _syncToMedia,
                onChanged: (v) => setState(() => _syncToMedia = v),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const ValueKey('channel-editor-save-only'),
                      onPressed: () => _submit(syncAfterSave: false),
                      child: const Text('仅保存'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: FilledButton.icon(
                      key: const ValueKey('channel-editor-save-and-sync'),
                      onPressed: () => _submit(syncAfterSave: true),
                      icon: const Icon(Icons.sync_rounded, size: 18),
                      label: const Text('保存并一键同步'),
                    ),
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
