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
      _showModelFetchNotice('请先在上方配置包含 API Key 的代理档案');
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

  Widget _codexCliStatusPanel(ThemeData theme) {
    final status = _codexStatus;
    final installed = status?.installed == true;
    final missingHost = installed && status?.codeModeHostInstalled == false;
    final ready = installed && !missingHost;
    final cs = theme.colorScheme;
    final accentColor = ready ? const Color(0xFF16A34A) : cs.primary;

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
                                ? '官方 Codex CLI 已就绪'
                                : missingHost
                                    ? '官方 Codex CLI 缺少 Code Mode 运行组件'
                                    : '尚未安装官方 Codex CLI',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: accentColor,
                    ),
                  ),
                ),
                if (!_installingCodex)
                  IconButton(
                    tooltip: '重新检测',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    icon: const Icon(Icons.refresh_rounded, size: 17),
                    onPressed: _checkingCodex ? null : _checkCodexStatus,
                  ),
              ],
            ),
            if (installed && status?.version != null) ...[
              const SizedBox(height: 2),
              Text(
                '${status!.version} · ${status.binaryPath ?? CodexCliService.defaultInstallBinary}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ] else if (!installed && status?.error != null && !_installingCodex) ...[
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
            const SizedBox(height: 6),
            Text(
              missingHost
                  ? 'GPT-6 / Code Mode 模型（如 gpt-6.2-sol）依赖 codex-code-mode-host 才能调用工具与 MCP；点击下方补装，或在聊天时会自动补装。'
                  : '在下方填好 API Key、Base URL 与模型即可在聊天中直接使用；API Key 仅通过进程环境变量注入，不会写入 config.toml。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            if (_installingCodex) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ] else if (!ready) ...[
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  key: const ValueKey('codex-cli-install-button'),
                  onPressed: _installCodexCli,
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: Text(
                    missingHost ? '补装 Code Mode 运行组件' : '一键安装官方 Codex CLI',
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

}
