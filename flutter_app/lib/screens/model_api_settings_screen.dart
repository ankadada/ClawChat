import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app.dart' show AppRadii;
import '../constants.dart';
import '../l10n/app_strings.dart';
import '../layout/foldable_layout.dart';
import '../services/capability_summary.dart';
import '../services/codex_cli_service.dart';
import '../models/provider_profile.dart';
import '../providers/chat_provider.dart';
import '../models/model_capabilities.dart' show ProviderKind;
import '../services/fallback_model_selection.dart' show ModelListFetcher;
import '../services/llm_service.dart';
import '../services/preferences_service.dart';

class ModelApiSettingsScreen extends StatefulWidget {
  final String? initialProfileId;
  final ModelListFetcher? modelFetcher;
  final Future<void> Function()? settingsLoadGate;

  const ModelApiSettingsScreen({
    super.key,
    this.initialProfileId,
    this.modelFetcher,
    this.settingsLoadGate,
  });

  @override
  State<ModelApiSettingsScreen> createState() => _ModelApiSettingsScreenState();
}

class _ModelApiSettingsScreenState extends State<ModelApiSettingsScreen> {
  final _prefs = PreferencesService();
  final _nameController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _baseUrlController = TextEditingController();
  final _modelController = TextEditingController();
  final _auxModelController = TextEditingController();
  final _fallbackModelsController = TextEditingController();

  List<ProviderProfile> _profiles = [];
  String? _activeProfileId;
  String? _editingProfileId;
  String _apiFormat = ProviderProfile.anthropicFormat;
  bool _loading = true;
  String? _loadError;
  int _loadGeneration = 0;
  List<String> _availableModels = [];
  List<String> _savedModels = [];
  bool _fetchingModels = false;
  bool _manualModelInput = false;
  int _thinkingLevel = 0;
  int _maxTokens = AppConstants.defaultMaxTokens;
  int _contextTokenBudget = AppConstants.defaultContextTokenBudget;
  double _temperature = AppConstants.defaultTemperature;
  bool _autoCompact = true;
  int _agentMaxIterations = PreferencesService.defaultAgentMaxIterations;
  Timer? _saveDebounce;
  Timer? _savedIndicatorTimer;
  bool _hasPendingSave = false;
  bool _showSaved = false;
  CodexInstallStatus? _codexStatus;
  bool _checkingCodex = false;
  bool _installingCodex = false;
  String? _codexInstallProgress;
  String? _mediaProfileId;
  List<String> _imageGenModels = [];
  List<String> _ttsModels = [];
  List<String> _sttModels = [];
  List<String> _videoGenModels = [];
  List<String> _cachedMediaCatalog = [];
  String? _cachedMediaCatalogProfileId;

  static const _validContextTokenBudgets =
      PreferencesService.validContextTokenBudgets;
  static const _maxTokenPresets = PreferencesService.validMaxOutputTokens;
  static const _agentMaxIterationsPresets = [15, 25, 50, 80, 99];
  static const _thinkingBudgets = PreferencesService.validThinkingBudgets;
  static const _thinkingLabels = [
    AppStrings.thinkingOff,
    AppStrings.thinkingLow,
    AppStrings.thinkingMedium,
    AppStrings.thinkingHigh,
    AppStrings.thinkingMax,
  ];

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final generation = ++_loadGeneration;
    if (mounted) setState(() => _loading = true);
    try {
      await widget.settingsLoadGate?.call();
      await _prefs.init();
      if (!mounted || generation != _loadGeneration) return;
      final profiles = _prefs.profiles;
      if (profiles.isEmpty) throw StateError('profiles unavailable');
      final activeProfileId = _prefs.activeProfileId ?? profiles.first.id;
      final initialProfileId = widget.initialProfileId;
      final editingProfileId =
          profiles.any((profile) => profile.id == initialProfileId)
              ? initialProfileId
              : activeProfileId;
      final editingProfile = profiles.firstWhere(
        (profile) => profile.id == editingProfileId,
        orElse: () => profiles.first,
      );
      setState(() {
        _profiles = profiles;
        _activeProfileId = activeProfileId;
        _editingProfileId = editingProfile.id;
        _loadProfileIntoForm(editingProfile);
        final contextTokenBudget = _prefs.contextTokenBudget;
        _contextTokenBudget =
            _validContextTokenBudgets.contains(contextTokenBudget)
                ? contextTokenBudget
                : AppConstants.defaultContextTokenBudget;
        _autoCompact = _prefs.autoCompact;
        _agentMaxIterations = _prefs.agentMaxIterations;
        final savedMediaProfileId = _prefs.mediaProfileId;
        _mediaProfileId = savedMediaProfileId != null &&
                profiles.any((p) => p.id == savedMediaProfileId)
            ? savedMediaProfileId
            : null;
        _imageGenModels = List<String>.from(_prefs.imageGenModels);
        _ttsModels = List<String>.from(_prefs.ttsModels);
        _sttModels = List<String>.from(_prefs.sttModels);
        _videoGenModels = List<String>.from(_prefs.videoGenModels);
        _auxModelController.text = _prefs.auxModel ?? '';
        _fallbackModelsController.text = _prefs.fallbackModels.join(', ');
        _loadError = null;
      });
    } catch (_) {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loadError = AppStrings.modelSettingsLoadFailed);
      }
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loading = false);
      }
    }
  }

  ProviderProfile? get _editingProfile {
    final id = _editingProfileId;
    if (id == null) return null;
    for (final profile in _profiles) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  ProviderProfile _draftProfileForSummary() {
    final profile = _editingProfile ?? ProviderProfile.defaults();
    return profile.copyWith(
      apiFormat: _apiFormat,
      baseUrl: _baseUrlController.text.trim(),
      model: _modelController.text.trim(),
    );
  }

  ProviderProfile _profileById(String id) {
    return _profiles.firstWhere(
      (profile) => profile.id == id,
      orElse: () => _profiles.first,
    );
  }

  void _loadProfileIntoForm(ProviderProfile profile) {
    _nameController.text = profile.name;
    _apiKeyController.text = profile.apiKey;
    _baseUrlController.text = profile.baseUrl;
    _modelController.text = profile.effectiveModel;
    _apiFormat = profile.apiFormat;
    _thinkingLevel = _thinkingBudgets.indexOf(profile.thinkingBudget);
    if (_thinkingLevel < 0) _thinkingLevel = 0;
    _maxTokens = _nearestPreset(profile.maxTokens, _maxTokenPresets);
    _temperature = profile.temperature;
    _availableModels = [];
    _savedModels = List<String>.from(profile.selectableModels);
    _manualModelInput = false;
    if (_apiFormat == ProviderProfile.codexCliFormat) {
      unawaited(_checkCodexStatus());
    }
  }

  Future<void> _checkCodexStatus() async {
    if (_checkingCodex) return;
    setState(() => _checkingCodex = true);
    try {
      final status = await CodexCliService.checkInstallation();
      if (!mounted) return;
      setState(() => _codexStatus = status);
    } finally {
      if (mounted) setState(() => _checkingCodex = false);
    }
  }

  Future<void> _installCodexCli() async {
    if (_installingCodex) return;
    final onlyMissingHost =
        _codexStatus?.installed == true &&
        _codexStatus?.codeModeHostInstalled == false;
    setState(() {
      _installingCodex = true;
      _codexInstallProgress = onlyMissingHost
          ? '正在下载并安装 Codex Code Mode 运行组件...'
          : '正在准备安装官方 Codex CLI...';
    });
    try {
      final CodexInstallStatus status;
      if (onlyMissingHost) {
        final ok = await CodexCliService.ensureCodeModeHostInstalled(
          onProgress: (msg) {
            if (mounted) setState(() => _codexInstallProgress = msg);
          },
        );
        status = await CodexCliService.checkInstallation();
        if (!mounted) return;
        setState(() => _codexStatus = status);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              ok && status.codeModeHostInstalled
                  ? 'Codex Code Mode 运行组件安装成功'
                  : 'Code Mode 运行组件安装失败，请检查网络连接',
            ),
          ),
        );
      } else {
        status = await CodexCliService.installOfficialCodex(
          onProgress: (msg) {
            if (mounted) setState(() => _codexInstallProgress = msg);
          },
        );
        if (!mounted) return;
        setState(() => _codexStatus = status);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              status.installed
                  ? '官方 Codex CLI 安装成功（${status.version ?? status.binaryPath ?? '已就绪'}）'
                  : (status.error ?? '安装失败，请检查网络连接'),
            ),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _installingCodex = false;
          _codexInstallProgress = null;
        });
      }
    }
  }

  void _scheduleSave() {
    _hasPendingSave = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_flushSave()),
    );
  }

  Future<bool> _flushSave({
    bool showIndicator = true,
    bool showErrors = true,
  }) async {
    if (!_hasPendingSave) return true;
    _saveDebounce?.cancel();
    _saveDebounce = null;
    _hasPendingSave = false;

    final editingId = _editingProfileId;
    final index = _profiles.indexWhere((profile) => profile.id == editingId);
    if (index >= 0) {
      final currentModel = _modelController.text.trim();
      final normalizedSaved = ProviderProfile.normalizeSavedModels(
        _savedModels,
        ensureModel: currentModel,
      );
      _profiles[index] = _profiles[index].copyWith(
        name: _nameController.text.trim(),
        apiKey: _apiKeyController.text.trim(),
        baseUrl: _baseUrlController.text.trim(),
        model: currentModel,
        savedModels: normalizedSaved,
        apiFormat: _apiFormat,
        maxTokens: _maxTokens,
        thinkingBudget: _thinkingBudgets[_thinkingLevel],
        temperature: _temperature,
      );
      try {
        await _prefs.setProfiles(_profiles);
        await _prefs.setActiveProfileId(_activeProfileId);
      } catch (e) {
        if (showErrors) _showProfileSaveError(e);
        await _loadSettings();
        return false;
      }
      if (mounted) {
        try {
          context.read<ChatProvider>().notifyProfilesChanged();
        } catch (_) {
          // Standalone tests may mount without ChatProvider.
        }
      }
    }
    _prefs.contextTokenBudget = _contextTokenBudget;
    _prefs.autoCompact = _autoCompact;
    _prefs.agentMaxIterations = _agentMaxIterations;
    final auxTrimmed = _auxModelController.text.trim();
    _prefs.auxModel = auxTrimmed.isEmpty ? null : auxTrimmed;
    _prefs.fallbackModels = _fallbackModelsController.text
        .split(RegExp(r'[\n,，]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();

    if (!showIndicator || !mounted) return true;
    setState(() => _showSaved = true);
    _savedIndicatorTimer?.cancel();
    _savedIndicatorTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _showSaved = false);
    });
    return true;
  }

  void _showProfileSaveError(Object _) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(
          AppStrings.providerProfileSaveFailedSafe,
        ),
      ),
    );
  }

  Future<void> _editProfile(
    ProviderProfile profile, {
    bool makeActive = false,
  }) async {
    final chatProvider = context.read<ChatProvider>();
    if (!await _flushSave(showIndicator: false)) return;
    HapticFeedback.selectionClick();
    final freshProfile = _profileById(profile.id);
    if (makeActive) {
      if (freshProfile.apiKey.trim().isEmpty) {
        if (!mounted) return;
        setState(() {
          _editingProfileId = freshProfile.id;
          _loadProfileIntoForm(freshProfile);
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content:
                Text(AppStrings.profileNeedsApiKey(freshProfile.displayName)),
          ),
        );
        return;
      }
      try {
        await chatProvider.switchProfile(freshProfile.id);
      } catch (e) {
        _showProfileSaveError(e);
        return;
      }
      if (!mounted) return;
    }
    setState(() {
      if (makeActive) {
        _activeProfileId = freshProfile.id;
      }
      _editingProfileId = freshProfile.id;
      _loadProfileIntoForm(freshProfile);
    });
  }

  Future<void> _addProfile() async {
    if (!await _flushSave(showIndicator: false)) return;
    HapticFeedback.lightImpact();
    final profile =
        ProviderProfile.defaults(name: AppStrings.newProviderProfile);
    setState(() {
      _profiles = [..._profiles, profile];
      _editingProfileId = profile.id;
      _loadProfileIntoForm(profile);
    });
    try {
      await _prefs.setProfiles(_profiles);
    } catch (e) {
      _showProfileSaveError(e);
      await _loadSettings();
    }
  }

  Future<bool> _confirmDeleteProfile(ProviderProfile profile) async {
    if (_profiles.length <= 1) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text(AppStrings.cannotDeleteLastProfile)),
        );
      }
      return false;
    }

    final isActive = profile.id == _activeProfileId;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          isActive
              ? AppStrings.deleteActiveProfileTitle
              : AppStrings.deleteProviderProfileTitle,
        ),
        content: Text(
          isActive
              ? AppStrings.deleteActiveProfileConfirm(profile.displayName)
              : AppStrings.deleteProviderProfileConfirm(profile.displayName),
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
    return confirmed == true;
  }

  Future<void> _deleteProfile(ProviderProfile profile) async {
    final chatProvider = context.read<ChatProvider>();
    if (!await _flushSave(showIndicator: false)) return;
    final remaining = _profiles.where((p) => p.id != profile.id).toList();
    if (remaining.isEmpty) return;
    final newActiveId =
        _activeProfileId == profile.id ? remaining.first.id : _activeProfileId;
    final newEditingId =
        _editingProfileId == profile.id ? newActiveId : _editingProfileId;
    final editingProfile = remaining.firstWhere(
      (p) => p.id == newEditingId,
      orElse: () => remaining.first,
    );

    setState(() {
      _profiles = remaining;
      _activeProfileId = newActiveId;
      _editingProfileId = editingProfile.id;
      _loadProfileIntoForm(editingProfile);
    });
    try {
      await _prefs.setProfiles(_profiles);
      if (_activeProfileId != null) {
        await chatProvider.switchProfile(_activeProfileId!);
      }
    } catch (e) {
      _showProfileSaveError(e);
      await _loadSettings();
    }
  }

  Future<void> _fetchModels() async {
    final apiKey = _apiKeyController.text.trim();
    if (apiKey.isEmpty) {
      _showModelFetchNotice(AppStrings.apiKeyRequiredToUse);
      return;
    }

    setState(() => _fetchingModels = true);
    try {
      final models = await (widget.modelFetcher ?? LlmService.fetchModels)(
        apiFormat: _apiFormat,
        apiKey: apiKey,
        baseUrl: _baseUrlController.text.trim().isNotEmpty
            ? _baseUrlController.text.trim()
            : null,
      );
      if (!mounted) return;
      final showingPresets = models.any(LlmService.isPresetModel);
      setState(() {
        _availableModels = models;
        _fetchingModels = false;
        _manualModelInput = models.isEmpty;
        if (models.isNotEmpty && _modelController.text.isEmpty) {
          _modelController.text = models.first;
          _scheduleSave();
        }
      });
      if (showingPresets) {
        _showModelFetchNotice(AppStrings.modelFetchPresetNotice);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchingModels = false;
        _manualModelInput = true;
      });
      _showModelFetchNotice(AppStrings.modelFetchFailedSafe);
    }
  }

  void _showModelFetchNotice(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Widget _settingsGroup(ThemeData theme, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withAlpha(120),
          borderRadius: BorderRadius.circular(AppRadii.m),
          border: Border.all(color: theme.colorScheme.outline.withAlpha(45)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children,
          ),
        ),
      ),
    );
  }

  Widget _groupHeader(
    ThemeData theme,
    String title, {
    Widget? trailing,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.titleSmall?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    );
  }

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
    final needsApiKey = profile.apiKey.trim().isEmpty;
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
                  setState(() {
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
            setState(() {});
            _scheduleSave();
          },
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: TextField(
          controller: _baseUrlController,
          onChanged: (_) {
            setState(() {});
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
                              setState(() => _manualModelInput = true);
                            } else if (v != null) {
                              setState(() {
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
                            setState(() {});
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
            setState(() => _availableModels = catalog);
          }
        },
      ),
    );
    if (result == null || !mounted) return;
    final normalized = ProviderProfile.normalizeSavedModels(result);
    if (normalized.isEmpty) return;
    setState(() {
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
                        setState(() {
                          _modelController.text = m;
                          _savedModels = models;
                        });
                        _scheduleSave();
                      },
                      onDeleted: models.length > 1
                          ? () {
                              final next = models.where((x) => x != m).toList();
                              setState(() {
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

  void _flashSavedBadge() {
    _savedIndicatorTimer?.cancel();
    if (!mounted) return;
    setState(() => _showSaved = true);
    _savedIndicatorTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _showSaved = false);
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
    setState(() {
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
            setState(() {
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

  static int _nearestPreset(int value, List<int> presets) {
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

  static String _formatCompactTokens(int tokens) {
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
    final budget = _thinkingBudgets[_thinkingLevel];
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
                    for (var i = 0; i < _thinkingBudgets.length; i++)
                      ChoiceChip(
                        key: ValueKey('thinking-chip-${_thinkingBudgets[i]}'),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        label: Text(
                          _thinkingLabels[i],
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: _thinkingLevel == i,
                        onSelected: (_) {
                          HapticFeedback.selectionClick();
                          setState(() => _thinkingLevel = i);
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
                      for (final preset in _maxTokenPresets)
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
                            setState(() => _maxTokens = preset);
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
                            setState(() => _temperature = presetVal);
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
                            setState(() => _temperature = v);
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
                    for (final budget in _validContextTokenBudgets)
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
                          setState(() => _contextTokenBudget = budget);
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
              setState(() => _autoCompact = v);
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
                    for (final limit in _agentMaxIterationsPresets)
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
                          setState(() => _agentMaxIterations = limit);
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
            setState(() => _availableModels = catalog);
          }
        },
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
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
            setState(() => _availableModels = catalog);
          }
        },
      ),
    );
    if (result == null || !mounted) return;
    final normalized = ProviderProfile.normalizeSavedModels(result);
    setState(() {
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
              setState(() {});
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
                        setState(() => _auxModelController.clear());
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
                      setState(() {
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
              setState(() {});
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
                        setState(() => _fallbackModelsController.clear());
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
                      setState(() {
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text(AppStrings.settingsModelApi),
        actions: [
          Center(
            child: AnimatedOpacity(
              opacity: _showSaved ? 1 : 0,
              duration: const Duration(milliseconds: 180),
              child: Padding(
                padding: const EdgeInsets.only(right: 16),
                child: Text(
                  AppStrings.saved,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      body: _loading && _profiles.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : _loadError != null && _profiles.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.error_outline, size: 40),
                        const SizedBox(height: 12),
                        Text(_loadError!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          onPressed: _loadSettings,
                          icon: const Icon(Icons.refresh),
                          label: const Text(AppStrings.retry),
                        ),
                      ],
                    ),
                  ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final mq = MediaQuery.of(context);
                    final size = constraints.biggest.isFinite
                        ? constraints.biggest
                        : mq.size;
                    final foldable = FoldableLayout.resolve(
                      size,
                      mq.displayFeatures,
                      bottomInset: mq.viewInsets.bottom,
                    );
                    if (foldable.useDualPane(size)) {
                      final gap = math.max(8.0, foldable.hingeGapWidth);
                      return SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 1080),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_loadError != null)
                                  ListTile(
                                    leading: const Icon(Icons.error_outline),
                                    title: Text(_loadError!),
                                    trailing: TextButton(
                                      onPressed: _loadSettings,
                                      child: const Text(AppStrings.retry),
                                    ),
                                  ),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        children: [
                                          _profileList(theme),
                                          _mediaModelsSettings(theme),
                                        ],
                                      ),
                                    ),
                                    SizedBox(width: gap),
                                    Expanded(
                                      child: Column(
                                        children: [
                                          _profileForm(theme),
                                          _auxAndFallbackModelsSettings(theme),
                                          _advancedSettings(theme),
                                        ],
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
                    return ListView(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      children: [
                        if (_loadError != null)
                          ListTile(
                            leading: const Icon(Icons.error_outline),
                            title: Text(_loadError!),
                            trailing: TextButton(
                              onPressed: _loadSettings,
                              child: const Text(AppStrings.retry),
                            ),
                          ),
                        _profileList(theme),
                        _profileForm(theme),
                        _auxAndFallbackModelsSettings(theme),
                        _mediaModelsSettings(theme),
                        _advancedSettings(theme),
                      ],
                    );
                  },
                ),
    );
  }

  @override
  void dispose() {
    unawaited(_flushSave(showIndicator: false, showErrors: false));
    _saveDebounce?.cancel();
    _savedIndicatorTimer?.cancel();
    _nameController.dispose();
    _apiKeyController.dispose();
    _baseUrlController.dispose();
    _modelController.dispose();
    _auxModelController.dispose();
    _fallbackModelsController.dispose();
    super.dispose();
  }
}

/// Searchable multi-model selector so a single proxy/provider profile can
/// attach and switch between multiple models without duplicating credentials.
class _MultiModelPickerDialog extends StatefulWidget {
  const _MultiModelPickerDialog({
    required this.initialSelected,
    required this.initialAvailable,
    required this.apiFormat,
    required this.apiKey,
    required this.baseUrl,
    required this.modelFetcher,
    required this.onCatalogFetched,
    this.title = '选择该代理下的模型',
    this.singleSelect = false,
    this.allowEmpty = false,
  });

  final List<String> initialSelected;
  final List<String> initialAvailable;
  final String apiFormat;
  final String apiKey;
  final String baseUrl;
  final ModelListFetcher modelFetcher;
  final ValueChanged<List<String>> onCatalogFetched;
  final String title;
  final bool singleSelect;
  final bool allowEmpty;

  @override
  State<_MultiModelPickerDialog> createState() =>
      _MultiModelPickerDialogState();
}

class _MultiModelPickerDialogState extends State<_MultiModelPickerDialog> {
  final _searchController = TextEditingController();
  final _customController = TextEditingController();
  late List<String> _selectedOrder;
  late Set<String> _selectedSet;
  late List<String> _catalog;
  bool _fetching = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _selectedOrder = List<String>.from(widget.initialSelected);
    _selectedSet = _selectedOrder.toSet();
    _catalog = List<String>.from(widget.initialAvailable);
    if (_catalog.isEmpty && widget.apiKey.isNotEmpty) {
      unawaited(_fetchCatalog());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _customController.dispose();
    super.dispose();
  }

  Future<void> _fetchCatalog() async {
    if (_fetching) return;
    if (widget.apiKey.isEmpty &&
        widget.apiFormat != ProviderProfile.anthropicFormat) {
      setState(() => _fetchError = AppStrings.apiKeyRequiredToUse);
      return;
    }
    setState(() {
      _fetching = true;
      _fetchError = null;
    });
    try {
      final fetched = await widget.modelFetcher(
        apiFormat: widget.apiFormat,
        apiKey: widget.apiKey,
        baseUrl: widget.baseUrl.isNotEmpty ? widget.baseUrl : null,
      );
      if (!mounted) return;
      final dedup = ProviderProfile.normalizeSavedModels(fetched);
      setState(() {
        _catalog = dedup;
        _fetching = false;
      });
      widget.onCatalogFetched(dedup);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _fetchError = '拉取模型列表失败，可直接手动输入模型 ID 添加';
      });
    }
  }

  void _toggleModel(String model) {
    if (widget.singleSelect) {
      Navigator.pop(context, [model]);
      return;
    }
    setState(() {
      if (_selectedSet.contains(model)) {
        _selectedSet.remove(model);
        _selectedOrder.remove(model);
      } else {
        _selectedSet.add(model);
        _selectedOrder.add(model);
      }
    });
  }

  void _addCustomModel() {
    final id = _customController.text.trim();
    if (id.isEmpty) return;
    if (widget.singleSelect) {
      Navigator.pop(context, [id]);
      return;
    }
    setState(() {
      if (_selectedSet.add(id)) {
        _selectedOrder.add(id);
      }
      if (!_catalog.contains(id)) {
        _catalog.insert(0, id);
      }
      _customController.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final combined = ProviderProfile.normalizeSavedModels([
      ..._selectedOrder,
      ..._catalog,
    ]);
    final filtered = query.isEmpty
        ? combined
        : combined.where((m) => m.toLowerCase().contains(query)).toList();

    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              widget.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: '拉取代理模型列表',
            icon: _fetching
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded, size: 20),
            onPressed: _fetching ? null : _fetchCatalog,
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('multi-model-search-input'),
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索模型名（如 claude / gpt / gemini）',
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 16),
                        onPressed: () {
                          _searchController.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('multi-model-custom-input'),
                    controller: _customController,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _addCustomModel(),
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '手动添加自定义模型 ID',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  key: const ValueKey('multi-model-custom-add'),
                  tooltip: '添加模型',
                  onPressed: _addCustomModel,
                  icon: const Icon(Icons.add_rounded, size: 18),
                ),
              ],
            ),
            if (_fetchError != null) ...[
              const SizedBox(height: 6),
              Text(
                _fetchError!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        _fetching ? '正在拉取模型列表...' : '暂无匹配模型，可在上方手动添加',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (_, index) {
                        final model = filtered[index];
                        final checked = _selectedSet.contains(model);
                        if (widget.singleSelect) {
                          return ListTile(
                            dense: true,
                            contentPadding:
                                const EdgeInsets.symmetric(horizontal: 6),
                            leading: Icon(
                              checked
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              size: 20,
                              color: checked
                                  ? Theme.of(context).colorScheme.primary
                                  : Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                            ),
                            title: Text(
                              model,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13),
                            ),
                            onTap: () => _toggleModel(model),
                          );
                        }
                        return CheckboxListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 4),
                          controlAffinity: ListTileControlAffinity.leading,
                          value: checked,
                          title: Text(
                            model,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          onChanged: (_) => _toggleModel(model),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        if (widget.singleSelect && widget.allowEmpty && _selectedOrder.isNotEmpty)
          TextButton(
            key: const ValueKey('multi-model-clear-button'),
            onPressed: () => Navigator.pop(context, const <String>[]),
            child: const Text('清空'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        if (!widget.singleSelect)
          FilledButton(
            key: const ValueKey('multi-model-confirm-button'),
            onPressed: (!widget.allowEmpty && _selectedOrder.isEmpty)
                ? null
                : () => Navigator.pop(context, _selectedOrder),
            child: Text('确定（已选 ${_selectedOrder.length}）'),
          ),
      ],
    );
  }
}

enum _MediaKind {
  image,
  tts,
  stt,
  video;

  String get title => switch (this) {
        _MediaKind.image => '选择图像生成模型',
        _MediaKind.tts => '选择语音合成 (TTS) 模型',
        _MediaKind.stt => '选择语音转写 (STT) 模型',
        _MediaKind.video => '选择视频生成模型',
      };

  String get hint => switch (this) {
        _MediaKind.image => '如 gpt-image-2 / gemini-3-pro-image / seedream',
        _MediaKind.tts => '如 qwen-audio-3.1-tts-plus / eleven_multilingual_v2',
        _MediaKind.stt => '如 elevenlabs/scribe_v2 / whisper-1',
        _MediaKind.video => '如 doubao-seedance / minimax-h3 / wan-3.0',
      };

  bool matchesCategory(String modelId) {
    final lower = modelId.toLowerCase();
    return switch (this) {
      _MediaKind.image => RegExp(
          r'image|banana|seedream|dall|flux|imagen|ideogram|midjourney|kolors',
        ).hasMatch(lower),
      _MediaKind.tts =>
        RegExp(r'tts|eleven|speech|audio|voice').hasMatch(lower) &&
            !lower.contains('scribe') &&
            !lower.contains('whisper'),
      _MediaKind.stt =>
        RegExp(r'scribe|whisper|stt|transcrib|asr').hasMatch(lower),
      _MediaKind.video => RegExp(
          r'video|seedance|minimax-h|wan-|wan_|wan\.|sora|veo|kling|runway|luma|hailuo',
        ).hasMatch(lower),
    };
  }
}

class _MediaModelPickerDialog extends StatefulWidget {
  final _MediaKind kind;
  final List<String> initialSelected;
  final List<String> initialCatalog;
  final Future<List<String>> Function() fetchCatalog;

  const _MediaModelPickerDialog({
    required this.kind,
    required this.initialSelected,
    required this.initialCatalog,
    required this.fetchCatalog,
  });

  @override
  State<_MediaModelPickerDialog> createState() =>
      _MediaModelPickerDialogState();
}

class _MediaModelPickerDialogState extends State<_MediaModelPickerDialog> {
  final _searchController = TextEditingController();
  final _customController = TextEditingController();
  late List<String> _catalog;
  late List<String> _selectedOrder;
  late Set<String> _selectedSet;
  bool _recommendedOnly = true;
  bool _fetching = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _selectedOrder = ProviderProfile.normalizeSavedModels(
      widget.initialSelected,
    );
    _selectedSet = _selectedOrder.toSet();
    _catalog = List<String>.from(widget.initialCatalog);
    if (_catalog.isEmpty) {
      unawaited(_loadCatalog());
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    _customController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog() async {
    if (_fetching) return;
    setState(() {
      _fetching = true;
      _fetchError = null;
    });
    try {
      final fetched = await widget.fetchCatalog();
      if (!mounted) return;
      setState(() {
        _catalog = List<String>.from(fetched);
        _fetching = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _fetchError = '拉取失败，可直接手动添加模型 ID';
      });
    }
  }

  void _toggleModel(String model) {
    setState(() {
      if (_selectedSet.contains(model)) {
        _selectedSet.remove(model);
        _selectedOrder.remove(model);
      } else {
        _selectedSet.add(model);
        _selectedOrder.add(model);
      }
    });
  }

  void _addCustomModel() {
    final id = _customController.text.trim();
    if (id.isEmpty) return;
    setState(() {
      if (_selectedSet.add(id)) {
        _selectedOrder.add(id);
      }
      if (!_catalog.contains(id)) {
        _catalog.insert(0, id);
      }
      _customController.clear();
    });
  }

  void _confirm() {
    final pendingCustom = _customController.text.trim();
    final result = List<String>.from(_selectedOrder);
    if (pendingCustom.isNotEmpty && !result.contains(pendingCustom)) {
      result.add(pendingCustom);
    }
    Navigator.pop(
      context,
      (models: result, catalog: _catalog),
    );
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final recommended = _catalog
        .where((m) => widget.kind.matchesCategory(m))
        .toList(growable: false);
    final baseList = (_recommendedOnly && recommended.isNotEmpty)
        ? ProviderProfile.normalizeSavedModels([
            ..._selectedOrder,
            ...recommended,
          ])
        : ProviderProfile.normalizeSavedModels([
            ..._selectedOrder,
            ..._catalog,
          ]);
    final filtered = query.isEmpty
        ? baseList
        : baseList.where((m) => m.toLowerCase().contains(query)).toList();

    return AlertDialog(
      title: Row(
        children: [
          Expanded(
            child: Text(
              widget.kind.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          IconButton(
            tooltip: '拉取代理模型列表',
            icon: _fetching
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded, size: 20),
            onPressed: _fetching ? null : _loadCatalog,
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        height: 430,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('media-model-search-input'),
              controller: _searchController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索代理返回的模型...',
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.clear_rounded, size: 16),
                        onPressed: () {
                          _searchController.clear();
                          setState(() {});
                        },
                      ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('media-model-custom-input'),
                    controller: _customController,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _addCustomModel(),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '手动添加（${widget.kind.hint}）',
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  key: const ValueKey('media-model-custom-add'),
                  tooltip: '添加模型',
                  onPressed: _addCustomModel,
                  icon: const Icon(Icons.add_rounded, size: 18),
                ),
              ],
            ),
            if (recommended.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children: [
                  ChoiceChip(
                    label: Text('推荐分类 (${recommended.length})'),
                    selected: _recommendedOnly,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _recommendedOnly = true),
                  ),
                  ChoiceChip(
                    label: Text('全部模型 (${_catalog.length})'),
                    selected: !_recommendedOnly,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => setState(() => _recommendedOnly = false),
                  ),
                ],
              ),
            ],
            if (_fetchError != null) ...[
              const SizedBox(height: 6),
              Text(
                _fetchError!,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
              ),
            ],
            const SizedBox(height: 8),
            Expanded(
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        _fetching ? '正在拉取模型列表...' : '暂无匹配模型，可在上方手动添加',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (_, index) {
                        final model = filtered[index];
                        final checked = _selectedSet.contains(model);
                        final orderIndex = _selectedOrder.indexOf(model);
                        return CheckboxListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 4),
                          controlAffinity: ListTileControlAffinity.leading,
                          value: checked,
                          title: Text(
                            model,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: orderIndex == 0
                              ? Text(
                                  '默认首选',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color:
                                        Theme.of(context).colorScheme.primary,
                                  ),
                                )
                              : orderIndex > 0
                                  ? Text(
                                      '备选 #$orderIndex（失败自动回退）',
                                      style: const TextStyle(fontSize: 11),
                                    )
                                  : null,
                          onChanged: (_) => _toggleModel(model),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        FilledButton(
          key: const ValueKey('media-model-confirm-button'),
          onPressed: _confirm,
          child: Text('确定（已选 ${_selectedOrder.length}）'),
        ),
      ],
    );
  }
}
