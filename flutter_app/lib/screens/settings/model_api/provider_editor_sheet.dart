part of '../../model_api_settings_screen.dart';

extension _ModelApiProfileSection on _ModelApiSettingsScreenState {
  Widget _profileList(ThemeData theme) {
    return _settingsGroup(theme, [
      _groupHeader(
        theme,
        AppStrings.providerProfiles,
        trailing: IconButton(
          icon: const Icon(Icons.add),
          tooltip: AppStrings.addProviderProfile,
          onPressed: () => unawaited(_addProfile()),
        ),
      ),
      ..._profiles.map((profile) => _profileTile(theme, profile)),
    ]);
  }

  Widget _profileTile(ThemeData theme, ProviderProfile profile) {
    final isActive = profile.id == _activeProfileId;
    final isEditing = profile.id == _editingProfileId;
    final needsApiKey = !profile.hasUsableCredentials;
    final capabilitySummary = CapabilitySummary.resolve(profile);

    return Dismissible(
      key: ValueKey(profile.id),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) async {
        if (!await _confirmDeleteProfile(profile)) return false;
        await _deleteProfile(profile);
        return false;
      },
      background: Container(
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        decoration: BoxDecoration(
          color: theme.colorScheme.error,
          borderRadius: BorderRadius.circular(AppRadii.s),
        ),
        child: Icon(Icons.delete, color: theme.colorScheme.onError),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: isEditing
                ? theme.colorScheme.primary.withAlpha(18)
                : theme.colorScheme.surface,
            borderRadius: BorderRadius.circular(AppRadii.s),
            border: Border.all(
              color: isActive
                  ? theme.colorScheme.primary.withAlpha(160)
                  : theme.colorScheme.outline.withAlpha(40),
            ),
          ),
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: theme.colorScheme.primary.withAlpha(20),
              foregroundColor: theme.colorScheme.primary,
              child: Icon(
                switch (profile.apiFormat) {
                  ProviderProfile.openaiFormat => Icons.api,
                  ProviderProfile.codexCliFormat => Icons.terminal_rounded,
                  _ => Icons.auto_awesome,
                },
              ),
            ),
            title: Row(
              children: [
                Expanded(
                  child: Text(
                    profile.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                ),
                if (isActive)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Icon(
                      Icons.check_circle,
                      size: 18,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                if (needsApiKey)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Tooltip(
                      message: AppStrings.apiKeyRequiredToUse,
                      child: Icon(
                        Icons.warning_amber_outlined,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
            subtitle: Text(
              needsApiKey
                  ? '${capabilitySummary.detailLabel}\n${AppStrings.apiKeyRequiredToUse}'
                  : (profile.selectableModels.length > 1
                      ? '${profile.selectableModels.length} 个模型 · ${capabilitySummary.detailLabel}'
                      : capabilitySummary.detailLabel),
              maxLines: needsApiKey ? 2 : 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: AppStrings.editProviderProfile,
              onPressed: () => unawaited(_editProfile(profile)),
            ),
            onTap: () => unawaited(_editProfile(profile, makeActive: true)),
          ),
        ),
      ),
    );
  }

  Widget _profileForm(ThemeData theme) {
    final profile = _editingProfile;
    if (profile == null) return const SizedBox.shrink();

    return _settingsGroup(theme, [
      _groupHeader(theme, AppStrings.providerProfileDetails),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: TextField(
          controller: _nameController,
          onChanged: (_) => _scheduleSave(),
          decoration: const InputDecoration(
            labelText: AppStrings.providerProfileName,
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(AppStrings.apiFormat),
            const SizedBox(height: 8),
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
                    value: ProviderProfile.anthropicFormat,
                    label: Text(
                      'Anthropic',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: ProviderProfile.openaiFormat,
                    label: Text(
                      'OpenAI',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ButtonSegment(
                    value: ProviderProfile.codexCliFormat,
                    label: Text(
                      'Codex CLI',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                selected: {_apiFormat},
                onSelectionChanged: (selection) {
                  final v = selection.first;
                  _updateState(() {
                    _apiFormat = v;
                    _availableModels = [];
                    _manualModelInput = false;
                  });
                  if (v == ProviderProfile.codexCliFormat) {
                    unawaited(_checkCodexStatus());
                  }
                  _scheduleSave();
                },
              ),
            ),
            const SizedBox(height: 6),
            Text(
              switch (_apiFormat) {
                ProviderProfile.codexCliFormat =>
                  '本地沙箱正版官方 Codex CLI · 自动托管配置，无需手动编辑 config.toml',
                ProviderProfile.openaiFormat => AppStrings.openaiCompatibleSubtitle,
                _ => 'Anthropic Messages 协议（Claude 官方或兼容代理）',
              },
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      if (_apiFormat == ProviderProfile.codexCliFormat)
        _codexCliStatusPanel(theme),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: TextField(
          controller: _apiKeyController,
          obscureText: true,
          decoration: InputDecoration(
            labelText: 'API Key',
            hintText: _apiFormat == ProviderProfile.anthropicFormat
                ? 'sk-ant-...'
                : 'sk-...',
            errorText: _apiKeyController.text.trim().isEmpty
                ? AppStrings.apiKeyRequiredToUse
                : null,
          ),
          onChanged: (_) {
            _updateState(() {});
            _scheduleSave();
          },
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: TextField(
          controller: _baseUrlController,
          onChanged: (_) {
            _updateState(() {});
            _scheduleSave();
          },
          decoration: InputDecoration(
            labelText: AppStrings.baseUrlOptional,
            hintText: _apiFormat == ProviderProfile.anthropicFormat
                ? 'https://api.anthropic.com'
                : 'https://api.openai.com',
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: _fetchingModels
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator(),
                      ),
                    )
                  : (_availableModels.isNotEmpty && !_manualModelInput)
                      ? DropdownButtonFormField<String>(
                          value: _availableModels.any(
                            (m) => m == _modelController.text,
                          )
                              ? _modelController.text
                              : null,
                          isExpanded: true,
                          itemHeight: null,
                          menuMaxHeight: 360,
                          decoration: const InputDecoration(
                            labelText: AppStrings.selectModel,
                          ),
                          selectedItemBuilder: (context) => [
                            ..._availableModels.map(
                              (m) => Align(
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  m,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                            const Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                AppStrings.manualInput,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                          items: [
                            ..._availableModels.map(
                              (m) => DropdownMenuItem(
                                value: m,
                                child: Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  child: Text(
                                    m,
                                    maxLines: 2,
                                    softWrap: true,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ),
                            ),
                            const DropdownMenuItem(
                              value: '__manual__',
                              child: Text(
                                AppStrings.manualInput,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                          onChanged: (v) {
                            if (v == '__manual__') {
                              _updateState(() => _manualModelInput = true);
                            } else if (v != null) {
                              _updateState(() {
                                _modelController.text = v;
                                _savedModels =
                                    ProviderProfile.normalizeSavedModels(
                                  [..._savedModels, v],
                                  ensureModel: v,
                                );
                              });
                              _scheduleSave();
                            }
                          },
                        )
                      : TextField(
                          controller: _modelController,
                          onChanged: (_) {
                            _updateState(() {});
                            _scheduleSave();
                          },
                          decoration: const InputDecoration(
                            labelText: AppStrings.model,
                            hintText: AppConstants.defaultModel,
                          ),
                        ),
            ),
            const SizedBox(width: 8),
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: AppStrings.fetchModelsButton,
              onPressed: _fetchingModels ? null : _fetchModels,
            ),
          ],
        ),
      ),
      _savedModelsPanel(theme),
      _capabilitySummaryPanel(
          theme,
          CapabilitySummary.resolve(
            _draftProfileForSummary(),
          )),
    ]);
  }

  Future<void> _openMultiModelPicker() async {
    final activeModel = _modelController.text.trim();
    final initialSelected = ProviderProfile.normalizeSavedModels(
      _savedModels,
      ensureModel: activeModel,
    );
    final result = await showDialog<List<String>>(
      context: context,
      builder: (_) => _MultiModelPickerDialog(
        initialSelected: initialSelected,
        initialAvailable: _availableModels,
        apiFormat: _apiFormat,
        apiKey: _apiKeyController.text.trim(),
        baseUrl: _baseUrlController.text.trim(),
        modelFetcher: widget.modelFetcher ?? LlmService.fetchModels,
        onCatalogFetched: (catalog) {
          if (mounted && catalog.isNotEmpty) {
            _updateState(() => _availableModels = catalog);
          }
        },
      ),
    );
    if (result == null || !mounted) return;
    final normalized = ProviderProfile.normalizeSavedModels(result);
    if (normalized.isEmpty) return;
    _updateState(() {
      _savedModels = normalized;
      if (!normalized.contains(_modelController.text.trim())) {
        _modelController.text = normalized.first;
      }
    });
    _scheduleSave();
    await _flushSave();
  }

  Widget _savedModelsPanel(ThemeData theme) {
    final currentModel = _modelController.text.trim();
    final models = ProviderProfile.normalizeSavedModels(
      _savedModels,
      ensureModel: currentModel,
    );
    final cs = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(color: cs.outline.withAlpha(45)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '该代理已启用模型（${models.length}）',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const ValueKey('manage-profile-models-button'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 32),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: _openMultiModelPicker,
                    icon: const Icon(Icons.playlist_add_rounded, size: 17),
                    label: const Text('多选 / 添加'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final m in models)
                    InputChip(
                      selected: m == currentModel,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 240),
                        child: Text(
                          m,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: m == currentModel
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        ),
                      ),
                      onPressed: () {
                        _updateState(() {
                          _modelController.text = m;
                          _savedModels = models;
                        });
                        _scheduleSave();
                      },
                      onDeleted: models.length > 1
                          ? () {
                              final next = models.where((x) => x != m).toList();
                              _updateState(() {
                                _savedModels = next;
                                if (_modelController.text.trim() == m &&
                                    next.isNotEmpty) {
                                  _modelController.text = next.first;
                                }
                              });
                              _scheduleSave();
                            }
                          : null,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '点选模型可设为默认；在聊天页顶部可一键切换该代理下的全部已启用模型。',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  ProviderProfile? _effectiveMediaProfile() {
    if (_mediaProfileId != null) {
      for (final p in _profiles) {
        if (p.id == _mediaProfileId) return p;
      }
    }
    return _prefs.resolveMediaProfile() ?? _editingProfile;
  }

}
