part of '../../model_api_settings_screen.dart';

extension _ModelApiMediaCodexSection on _ModelApiSettingsScreenState {
  void _flashSavedBadge() {
    _savedIndicatorTimer?.cancel();
    if (!mounted) return;
    _updateState(() => _showSaved = true);
    _savedIndicatorTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) _updateState(() => _showSaved = false);
    });
  }

  List<String> _mediaModelsFor(_MediaKind kind) => switch (kind) {
        _MediaKind.image => _imageGenModels,
        _MediaKind.tts => _ttsModels,
        _MediaKind.stt => _sttModels,
        _MediaKind.video => _videoGenModels,
      };

  void _saveMediaModels(_MediaKind kind, List<String> models) {
    final normalized = ProviderProfile.normalizeSavedModels(models);
    _updateState(() {
      switch (kind) {
        case _MediaKind.image:
          _imageGenModels = normalized;
          _prefs.imageGenModels = normalized;
        case _MediaKind.tts:
          _ttsModels = normalized;
          _prefs.ttsModels = normalized;
        case _MediaKind.stt:
          _sttModels = normalized;
          _prefs.sttModels = normalized;
        case _MediaKind.video:
          _videoGenModels = normalized;
          _prefs.videoGenModels = normalized;
      }
    });
    _flashSavedBadge();
  }

  void _setDefaultMediaModel(_MediaKind kind, String model) {
    final current = _mediaModelsFor(kind);
    final reordered = [model, ...current.where((m) => m != model)];
    _saveMediaModels(kind, reordered);
  }

  void _removeMediaModel(_MediaKind kind, String model) {
    final next = _mediaModelsFor(kind).where((m) => m != model).toList();
    _saveMediaModels(kind, next);
  }

  Future<void> _pickMediaModels(_MediaKind kind) async {
    final profile = _effectiveMediaProfile();
    if (profile == null || profile.apiKey.trim().isEmpty) {
      _showModelFetchNotice('请先在上方配置包含 API Key 的 OpenAI 兼容或聚合网关代理档案');
      return;
    }
    if (!profile.supportsOpenAiCompatibleApis) {
      _showModelFetchNotice(
        profile.apiFormat == ProviderProfile.anthropicFormat
            ? '当前多模态代理为官方或无效地址的 Anthropic 档案，无法拉取 OpenAI 兼容多模态模型。请切换至 OpenAI 兼容代理或填写 https:// 聚合网关地址。'
            : '当前多模态代理的 Base URL 需留空使用官方地址，或填写 https://（或本地 http://localhost）地址。',
      );
      return;
    }

    final initialCatalog = _cachedMediaCatalogProfileId == profile.id
        ? List<String>.from(_cachedMediaCatalog)
        : <String>[];

    final result =
        await showDialog<({List<String> models, List<String> catalog})>(
      context: context,
      builder: (_) => _MediaModelPickerDialog(
        kind: kind,
        initialSelected: _mediaModelsFor(kind),
        initialCatalog: initialCatalog,
        fetchCatalog: () async {
          if (widget.modelFetcher != null) {
            return widget.modelFetcher!(
              apiFormat: ProviderProfile.openaiFormat,
              apiKey: profile.apiKey.trim(),
              baseUrl: profile.baseUrl.trim().isNotEmpty
                  ? profile.baseUrl.trim()
                  : null,
            );
          }
          return LlmService.fetchModels(
            apiFormat: ProviderProfile.openaiFormat,
            apiKey: profile.apiKey.trim(),
            baseUrl: profile.baseUrl.trim().isNotEmpty
                ? profile.baseUrl.trim()
                : null,
            includeMediaModels: true,
          );
        },
      ),
    );
    if (!mounted || result == null) return;

    if (result.catalog.isNotEmpty) {
      _cachedMediaCatalog = result.catalog;
      _cachedMediaCatalogProfileId = profile.id;
    }
    _saveMediaModels(kind, result.models);
  }

  Widget _mediaModelsSettings(ThemeData theme) {
    final cs = theme.colorScheme;
    final selectedId = _mediaProfileId != null &&
            _profiles.any((p) => p.id == _mediaProfileId)
        ? _mediaProfileId
        : null;

    return _settingsGroup(theme, [
      _groupHeader(theme, '多模态模型（图像 / 语音 / 视频）'),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: Text(
          '复用上方已有代理的 Base URL 与 API Key，对普通对话模型与 Codex CLI 均生效。每类可多选常用模型：点选标签设默认，失败时按顺序自动回退备选模型。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: DropdownButtonFormField<String?>(
          key: const ValueKey('media-profile-selector'),
          value: selectedId,
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: '复用代理档案',
            isDense: true,
          ),
          selectedItemBuilder: (context) => [
            const Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '自动选择（优先 OpenAI 兼容代理）',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            for (final p in _profiles)
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  p.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          items: [
            const DropdownMenuItem<String?>(
              value: null,
              child: Text(
                '自动选择（优先 OpenAI 兼容代理）',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            for (final p in _profiles)
              DropdownMenuItem<String?>(
                value: p.id,
                child: Text(
                  p.displayName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: (value) {
            _updateState(() {
              _mediaProfileId = value;
              _cachedMediaCatalog = [];
              _cachedMediaCatalogProfileId = null;
            });
            _prefs.mediaProfileId = value;
            _flashSavedBadge();
          },
        ),
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.image,
        icon: Icons.image_outlined,
        title: '图像生成',
        models: _imageGenModels,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.tts,
        icon: Icons.record_voice_over_outlined,
        title: '语音合成 (TTS)',
        models: _ttsModels,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.stt,
        icon: Icons.graphic_eq_rounded,
        title: '语音转写 (STT)',
        models: _sttModels,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.video,
        icon: Icons.movie_creation_outlined,
        title: '视频生成',
        models: _videoGenModels,
      ),
    ]);
  }

  Widget _mediaModelRow(
    ThemeData theme, {
    required _MediaKind kind,
    required IconData icon,
    required String title,
    required List<String> models,
  }) {
    final cs = theme.colorScheme;
    final configured = models.isNotEmpty;
    final defaultModel = configured ? models.first : '';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(
            color: configured
                ? cs.primary.withAlpha(90)
                : cs.outline.withAlpha(40),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    icon,
                    size: 18,
                    color: configured ? cs.primary : cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      configured ? '$title（${models.length}）' : title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: ValueKey('media-row-${kind.name}'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => unawaited(_pickMediaModels(kind)),
                    icon: const Icon(Icons.playlist_add_rounded, size: 17),
                    label: Text(configured ? '管理' : '选择'),
                  ),
                ],
              ),
              if (!configured)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '未启用 · 点击「选择」添加常用模型',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                )
              else ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < models.length; i++)
                      InputChip(
                        selected: models[i] == defaultModel,
                        showCheckmark: false,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 230),
                          child: Text(
                            i == 0 ? '默认 · ${models[i]}' : models[i],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: i == 0
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ),
                        onPressed: i == 0
                            ? null
                            : () => _setDefaultMediaModel(kind, models[i]),
                        onDeleted: () => _removeMediaModel(kind, models[i]),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showCodexAuthGuidanceDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Codex CLI 鉴权与接入说明'),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '1. 推荐方式：绑定共享模型通道（BYOK 代理）',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                '在上方「共享模型通道」填写一次 Base URL 与 API Key，再点击「快速绑定」即可自动同步到 Codex CLI。密钥仅保存在系统加密存储中，运行时通过进程环境变量 CLAWCHAT_CODEX_API_KEY 注入，永不写入 config.toml。',
              ),
              SizedBox(height: 12),
              Text(
                '2. 官方 ChatGPT OAuth 模式',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              SizedBox(height: 4),
              Text(
                '若不填写自定义 Base URL，可在终端中执行 codex login 完成官方账号 OAuth 登录，此时无需填写 API Key。',
              ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _quickBindCodexToChannel() async {
    if (_channels.isEmpty) {
      await _openChannelEditor(defaultSyncToCodex: true);
      return;
    }
    final selected = await showModalBottomSheet<ModelChannel>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '选择要绑定到 Codex CLI 的共享通道',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const SizedBox(height: 8),
              for (final channel in _channels)
                Builder(
                  builder: (_) {
                    final compatible =
                        ModelChannelService.isOpenAiCompatibleChannel(channel);
                    return ListTile(
                      key: ValueKey('codex-bind-option-${channel.id}'),
                      enabled: compatible,
                      leading: const Icon(Icons.hub_rounded),
                      title: Text(channel.displayName),
                      subtitle: Text(
                        compatible
                            ? '${channel.hostLabel} · ${channel.models.length} 个模型'
                            : '${channel.hostLabel} · 不兼容 Codex CLI（需 OpenAI 格式或 https:// 网关）',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: !compatible
                          ? const Icon(Icons.block_rounded, size: 18)
                          : ((_channelHasKey[channel.id] ?? false)
                              ? const Icon(Icons.lock_outline, size: 18)
                              : const Icon(Icons.warning_amber_rounded,
                                  size: 18)),
                      onTap:
                          compatible ? () => Navigator.of(ctx).pop(channel) : null,
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || selected == null) return;
    await _syncChannel(
      selected,
      syncDirect: false,
      syncCodex: true,
      syncMedia: false,
      targetCodexProfileId: _editingProfileId,
    );
  }

  Widget _codexDiagnosticRow(
    ThemeData theme, {
    required IconData icon,
    required String label,
    required String value,
    required Color statusColor,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: statusColor),
          const SizedBox(width: 6),
          Text(
            '$label：',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _codexCliStatusPanel(ThemeData theme) {
    final status = _codexStatus;
    final installed = status?.installed == true;
    final missingHost = installed && status?.codeModeHostInstalled == false;
    final ready = installed && !missingHost;
    final cs = theme.colorScheme;
    const okColor = Color(0xFF16A34A);
    const warnColor = Color(0xFFD97706);
    final accentColor = ready ? okColor : cs.primary;

    final linkedChannel = _channelLinkedToProfile(_editingProfileId);
    final hasBaseUrl = _baseUrlController.text.trim().isNotEmpty;
    final hasApiKey = _apiKeyController.text.trim().isNotEmpty;
    final bool authReady;
    final String authSummary;
    if (linkedChannel != null && hasApiKey) {
      authReady = true;
      authSummary = '已同步共享通道「${linkedChannel.displayName}」（环境变量注入）';
    } else if (hasBaseUrl && hasApiKey) {
      authReady = true;
      authSummary = 'BYOK 代理凭据已就绪（环境变量注入，不落盘）';
    } else if (hasBaseUrl && !hasApiKey) {
      authReady = false;
      authSummary = '已设自定义 Base URL，缺少 API Key（建议绑定共享通道）';
    } else {
      authReady = true;
      authSummary = 'ChatGPT OAuth 模式（或绑定共享通道切换 BYOK）';
    }

    final binaryText = _checkingCodex
        ? '正在检测...'
        : installed
            ? '已安装${status?.arch != null ? ' (${status!.arch})' : ''} · ${status?.binaryPath ?? CodexCliService.defaultInstallBinary}'
            : '未安装';
    final versionText = _checkingCodex
        ? '检测中...'
        : !installed
            ? '未检测到版本'
            : '${status?.version ?? '已检测到二进制'}${missingHost ? ' · 缺少 Code Mode 组件' : ' · Code Mode 就绪'}';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Container(
        key: const ValueKey('codex-cli-status-panel'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: accentColor.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(color: accentColor.withValues(alpha: 0.28)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  ready
                      ? Icons.check_circle_outline_rounded
                      : Icons.terminal_rounded,
                  size: 18,
                  color: accentColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _installingCodex
                        ? (_codexInstallProgress ?? '正在安装官方 Codex CLI...')
                        : _checkingCodex
                            ? '正在检测本地官方 Codex CLI...'
                            : ready
                                ? '官方 Codex CLI 诊断面板 · 已就绪'
                                : missingHost
                                    ? '官方 Codex CLI 缺少 Code Mode 运行组件'
                                    : '尚未安装官方 Codex CLI',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: accentColor,
                    ),
                  ),
                ),
                if (!_installingCodex)
                  IconButton(
                    key: const ValueKey('codex-cli-refresh-button'),
                    tooltip: '重新检测',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    icon: const Icon(Icons.refresh_rounded, size: 17),
                    onPressed: _checkingCodex ? null : _checkCodexStatus,
                  ),
              ],
            ),
            const SizedBox(height: 6),
            _codexDiagnosticRow(
              theme,
              icon: installed
                  ? Icons.check_circle_rounded
                  : Icons.cancel_outlined,
              label: '二进制状态',
              value: binaryText,
              statusColor: installed ? okColor : cs.error,
            ),
            _codexDiagnosticRow(
              theme,
              icon: ready ? Icons.verified_outlined : Icons.info_outline,
              label: '检测版本',
              value: versionText,
              statusColor: ready ? okColor : warnColor,
            ),
            _codexDiagnosticRow(
              theme,
              icon: authReady ? Icons.lock_outline : Icons.warning_amber_rounded,
              label: '鉴权/通道',
              value: authSummary,
              statusColor: authReady ? okColor : warnColor,
            ),
            if (!installed && status?.error != null && !_installingCodex) ...[
              const SizedBox(height: 4),
              Text(
                status!.error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.error,
                ),
              ),
            ],
            if (_installingCodex) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ] else ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (!ready)
                    FilledButton.tonalIcon(
                      key: const ValueKey('codex-cli-install-button'),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: _installCodexCli,
                      icon: const Icon(Icons.download_rounded, size: 17),
                      label: Text(
                        missingHost ? '补装 Code Mode 组件' : '一键安装 Codex CLI',
                      ),
                    ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('codex-bind-channel-button'),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => unawaited(_quickBindCodexToChannel()),
                    icon: const Icon(Icons.hub_outlined, size: 17),
                    label: Text(
                      linkedChannel != null
                          ? '切换绑定通道'
                          : (_channels.isNotEmpty ? '快速绑定共享通道' : '新建共享通道并绑定'),
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('codex-auth-guidance-button'),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => unawaited(_showCodexAuthGuidanceDialog()),
                    icon: const Icon(Icons.help_outline_rounded, size: 16),
                    label: const Text('鉴权指引'),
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
