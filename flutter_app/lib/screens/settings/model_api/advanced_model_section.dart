part of '../../model_api_settings_screen.dart';

extension _ModelApiAdvancedSection on _ModelApiSettingsScreenState {
  Widget _capabilitySummaryPanel(ThemeData theme, CapabilitySummary summary) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(color: theme.colorScheme.outline.withAlpha(45)),
        ),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                summary.detailLabel,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: summary.chips
                    .map((label) => Chip(
                          label: Text(label),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ))
                    .toList(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  int _nearestPreset(int value, List<int> presets) {
    var best = presets.first;
    var bestDist = (value - best).abs();
    for (final p in presets.skip(1)) {
      final d = (value - p).abs();
      if (d < bestDist) {
        best = p;
        bestDist = d;
      }
    }
    return best;
  }

  String _formatCompactTokens(int tokens) {
    if (tokens >= 1000000) {
      return '${(tokens / 1000000).round()}M';
    }
    if (tokens == 131072) return '128K';
    if (tokens == 65536) return '64K';
    if (tokens == 32768) return '32K';
    if (tokens == 16384) return '16K';
    if (tokens == 8192) return '8K';
    if (tokens == 4096) return '4K';
    return '${(tokens / 1000).round()}K';
  }

  String _thinkingDetailLabel(CapabilitySummary summary) {
    final budget = _ModelApiSettingsScreenState._thinkingBudgets[_thinkingLevel];
    if (budget <= 0) {
      return '关闭 · 使用模型默认策略（响应更快、省 Token）';
    }
    if (_apiFormat == ProviderProfile.codexCliFormat) {
      final effort = CodexCliService.reasoningEffortForBudget(budget);
      return 'Codex CLI · model_reasoning_effort = "$effort"';
    }
    final isAnthropicStyle = _apiFormat == ProviderProfile.anthropicFormat ||
        summary.resolvedProfile.provider.kind ==
            ProviderKind.anthropicCompatible;
    if (isAnthropicStyle) {
      return 'Anthropic 扩展思考 · budget_tokens: ${budget ~/ 1000}K';
    }
    final effort = LlmService.openAIReasoningEffortForBudget(budget);
    return 'OpenAI 兼容推理 · reasoning_effort = "$effort"（不支持时自动降级）';
  }

  String? _temperatureDisabledReason(CapabilitySummary summary) {
    if (_apiFormat == ProviderProfile.codexCliFormat) {
      return 'Codex CLI 模式下温度由模型自动控制，无需手动调节';
    }
    final isAnthropicStyle = _apiFormat == ProviderProfile.anthropicFormat ||
        summary.resolvedProfile.provider.kind ==
            ProviderKind.anthropicCompatible;
    if (isAnthropicStyle && _thinkingLevel > 0) {
      return '已开启扩展思考，Anthropic 协议要求由模型固定温度';
    }
    if (!summary.resolvedProfile.capabilities.acceptsTemperature) {
      return '当前推理模型不支持自定义温度，请求时会自动省略';
    }
    return null;
  }

  Widget _advancedSettings(ThemeData theme) {
    final cs = theme.colorScheme;
    final summary = CapabilitySummary.resolve(_draftProfileForSummary());
    final isCodexCli = _apiFormat == ProviderProfile.codexCliFormat;
    final tempDisabledReason = _temperatureDisabledReason(summary);
    final detectedWindow = summary.resolvedProfile.capabilities.maxContextTokens;
    const tempPresets = <(double, String)>[
      (0.0, '0.0 严谨'),
      (0.3, '0.3 稳健'),
      (0.7, '0.7 常规'),
      (1.0, '1.0 发散'),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _settingsGroup(theme, [
          _groupHeader(theme, '生成参数 · 当前档案'),
          // 1) Thinking intensity
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppStrings.thinkingIntensity,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < _ModelApiSettingsScreenState._thinkingBudgets.length; i++)
                      ChoiceChip(
                        key: ValueKey('thinking-chip-${_ModelApiSettingsScreenState._thinkingBudgets[i]}'),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          _ModelApiSettingsScreenState._thinkingLabels[i],
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _thinkingLevel == i,
                        onSelected: (_) {
                          HapticFeedback.selectionClick();
                          _updateState(() => _thinkingLevel = i);
                          _scheduleSave();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  _thinkingDetailLabel(summary),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          // 2) Max output tokens
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '单次最大输出长度',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    if (!isCodexCli)
                      Text(
                        '${_formatCompactTokens(_maxTokens)} tokens',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: cs.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (isCodexCli)
                  Text(
                    'Codex CLI 模式下输出长度由模型自适应控制',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  )
                else ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final preset in _ModelApiSettingsScreenState._maxTokenPresets)
                        ChoiceChip(
                          key: ValueKey('max-tokens-chip-$preset'),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          label: Text(
                            _formatCompactTokens(preset),
                            style: const TextStyle(fontSize: 12),
                          ),
                          selected: _maxTokens == preset,
                          onSelected: (_) {
                            HapticFeedback.selectionClick();
                            _updateState(() => _maxTokens = preset);
                            _scheduleSave();
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '限制单次回复最长 Token；写长代码或完整报告时可调至 16K–32K',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontSize: 11.5,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const Divider(height: 1),
          // 3) Smart Temperature
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        AppStrings.temperature,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Text(
                      tempDisabledReason != null
                          ? '自动'
                          : _temperature.toStringAsFixed(1),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: tempDisabledReason != null
                            ? cs.onSurfaceVariant
                            : cs.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (tempDisabledReason != null)
                  Container(
                    key: const ValueKey('temperature-auto-notice'),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      tempDisabledReason,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  )
                else ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final (presetVal, label) in tempPresets)
                        ChoiceChip(
                          key: ValueKey(
                            'temp-preset-${presetVal.toStringAsFixed(1)}',
                          ),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          label: Text(
                            label,
                            style: const TextStyle(fontSize: 11.5),
                          ),
                          selected: (_temperature - presetVal).abs() < 0.05,
                          onSelected: (_) {
                            HapticFeedback.selectionClick();
                            _updateState(() => _temperature = presetVal);
                            _scheduleSave();
                          },
                        ),
                    ],
                  ),
                  Row(
                    children: [
                      const Text(
                        AppStrings.temperatureLow,
                        style: TextStyle(fontSize: 12),
                      ),
                      Expanded(
                        child: Slider(
                          value: _temperature.clamp(0.0, 1.0),
                          min: 0.0,
                          max: 1.0,
                          divisions: 10,
                          label: _temperature.toStringAsFixed(1),
                          onChanged: (v) {
                            _updateState(() => _temperature = v);
                            _scheduleSave();
                          },
                        ),
                      ),
                      const Text(
                        AppStrings.temperatureHigh,
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ]),
        _settingsGroup(theme, [
          _groupHeader(theme, '上下文与压缩 · 全局'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        AppStrings.contextTokenBudget,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Text(
                      _formatCompactTokens(_contextTokenBudget),
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final budget in _ModelApiSettingsScreenState._validContextTokenBudgets)
                      ChoiceChip(
                        key: ValueKey('context-budget-chip-$budget'),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          _formatCompactTokens(budget),
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _contextTokenBudget == budget,
                        onSelected: (_) {
                          HapticFeedback.selectionClick();
                          _updateState(() => _contextTokenBudget = budget);
                          _scheduleSave();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  detectedWindow != null
                      ? '当前模型参考上限 ${_formatCompactTokens(detectedWindow)}；超过预算约 80% 时自动触发压缩（若模型上限更小会自动适配）'
                      : '超过预算约 80% 时自动触发上下文压缩，保留最近对话并摘要早期历史',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          SwitchListTile(
            title: const Text(AppStrings.autoCompact),
            subtitle: const Text(AppStrings.autoCompactSubtitle),
            value: _autoCompact,
            onChanged: (v) {
              HapticFeedback.lightImpact();
              _updateState(() => _autoCompact = v);
              _scheduleSave();
            },
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '单次最大工具轮数',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Text(
                      '$_agentMaxIterations 轮',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: cs.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final limit in _ModelApiSettingsScreenState._agentMaxIterationsPresets)
                      ChoiceChip(
                        key: ValueKey('agent-max-iterations-chip-$limit'),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          '$limit 轮',
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _agentMaxIterations == limit,
                        onSelected: (_) {
                          HapticFeedback.selectionClick();
                          _updateState(() => _agentMaxIterations = limit);
                          _scheduleSave();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '复杂脚本或数据分析任务容易超过默认 25 轮；达到上限时会提示「继续」而不静默中断',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
        ]),
      ],
    );
  }

  List<String> _allCandidateModels() {
    return ProviderProfile.normalizeSavedModels([
      ..._savedModels,
      ..._availableModels,
      _modelController.text.trim(),
      for (final p in _profiles) ...p.selectableModels,
    ]);
  }

  List<String> _parseFallbackModelsText() {
    return _fallbackModelsController.text
        .split(RegExp(r'[\n,，]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  Future<void> _openAuxModelPicker() async {
    final current = _auxModelController.text.trim();
    final result = await showDialog<List<String>>(
      context: context,
      builder: (_) => _MultiModelPickerDialog(
        title: '选择辅助模型（自动标题）',
        singleSelect: true,
        allowEmpty: true,
        initialSelected: current.isEmpty ? const [] : [current],
        initialAvailable: _allCandidateModels(),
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
    _updateState(() {
      _auxModelController.text = result.isEmpty ? '' : result.first.trim();
    });
    _scheduleSave();
    await _flushSave();
  }

  Future<void> _openFallbackModelsPicker() async {
    final current = _parseFallbackModelsText();
    final result = await showDialog<List<String>>(
      context: context,
      builder: (_) => _MultiModelPickerDialog(
        title: '选择备用模型（按顺序回退）',
        singleSelect: false,
        allowEmpty: true,
        initialSelected: current,
        initialAvailable: _allCandidateModels(),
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
    _updateState(() {
      _fallbackModelsController.text = normalized.join(', ');
    });
    _scheduleSave();
    await _flushSave();
  }

  Widget _auxAndFallbackModelsSettings(ThemeData theme) {
    final currentAux = _auxModelController.text.trim();
    final currentFallbacks = _parseFallbackModelsText();
    final fallbackSet = currentFallbacks.toSet();
    final activeMain = _modelController.text.trim();
    final savedPool = ProviderProfile.normalizeSavedModels([
      ..._savedModels,
      if (activeMain.isNotEmpty) activeMain,
    ]);

    final auxQuickModels = <String>{
      if (currentAux.isNotEmpty) currentAux,
      ...savedPool,
    }.take(6).toList();
    final fallbackQuickModels = <String>{
      ...currentFallbacks,
      ...savedPool.where((m) => m != activeMain),
    }.take(6).toList();

    return KeyedSubtree(
      key: const ValueKey('aux-fallback-models-card'),
      child: _settingsGroup(theme, [
        _groupHeader(theme, '辅助模型与备用模型 · 全局'),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: TextField(
            key: const ValueKey('aux-model-field'),
            controller: _auxModelController,
            onChanged: (_) {
              _updateState(() {});
              _scheduleSave();
            },
            decoration: InputDecoration(
              labelText: '辅助模型（自动标题，可选）',
              hintText: '点右侧选择，或手输模型 ID',
              helperText: '首轮回复后自动生成简短会话标题，不会覆盖你手动重命名的标题',
              helperMaxLines: 2,
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (currentAux.isNotEmpty)
                    IconButton(
                      key: const ValueKey('aux-model-clear-button'),
                      tooltip: '清空辅助模型',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _updateState(() => _auxModelController.clear());
                        _scheduleSave();
                      },
                    ),
                  IconButton(
                    key: const ValueKey('aux-model-picker-button'),
                    tooltip: '从模型列表选择',
                    icon: const Icon(Icons.list_alt_rounded, size: 20),
                    onPressed: _openAuxModelPicker,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (auxQuickModels.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final model in auxQuickModels)
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(
                      model,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    selected: currentAux == model,
                    onSelected: (selected) {
                      _updateState(() {
                        _auxModelController.text = selected ? model : '';
                      });
                      _scheduleSave();
                    },
                  ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
          child: TextField(
            key: const ValueKey('fallback-models-field'),
            controller: _fallbackModelsController,
            onChanged: (_) {
              _updateState(() {});
              _scheduleSave();
            },
            maxLines: 2,
            decoration: InputDecoration(
              labelText: '备用模型列表（逗号分隔，可选）',
              hintText: '点右侧多选，或用逗号分隔输入',
              helperText: '主模型遇限流 (429)、超时或服务端异常 (5xx) 时按顺序自动切换继续',
              helperMaxLines: 2,
              suffixIcon: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (currentFallbacks.isNotEmpty)
                    IconButton(
                      key: const ValueKey('fallback-models-clear-button'),
                      tooltip: '清空备用模型',
                      icon: const Icon(Icons.close_rounded, size: 18),
                      onPressed: () {
                        _updateState(() => _fallbackModelsController.clear());
                        _scheduleSave();
                      },
                    ),
                  IconButton(
                    key: const ValueKey('fallback-models-picker-button'),
                    tooltip: '多选备用模型',
                    icon: const Icon(Icons.checklist_rounded, size: 20),
                    onPressed: _openFallbackModelsPicker,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (fallbackQuickModels.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final model in fallbackQuickModels)
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    selected: fallbackSet.contains(model),
                    label: Text(
                      model,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    onSelected: (selected) {
                      final updated = List<String>.from(currentFallbacks);
                      if (selected) {
                        if (!updated.contains(model)) updated.add(model);
                      } else {
                        updated.remove(model);
                      }
                      _updateState(() {
                        _fallbackModelsController.text = updated.join(', ');
                      });
                      _scheduleSave();
                    },
                  ),
              ],
            ),
          ),
      ]),
    );
  }

}
