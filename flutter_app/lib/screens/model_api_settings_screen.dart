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
import '../models/model_channel.dart';
import '../models/provider_profile.dart';
import '../providers/chat_provider.dart';
import '../models/model_capabilities.dart' show ProviderKind;
import '../services/fallback_model_selection.dart' show ModelListFetcher;
import '../services/llm_service.dart';
import '../services/model_channel_service.dart';
import '../services/preferences_service.dart';

part 'settings/model_api/shared_channels_section.dart';
part 'settings/model_api/provider_editor_sheet.dart';
part 'settings/model_api/codex_engine_section.dart';
part 'settings/model_api/advanced_model_section.dart';
part 'settings/model_api/multi_model_picker_dialog.dart';
part 'settings/model_api/media_model_picker_dialog.dart';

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
  late final _channelService = ModelChannelService(
    preferencesService: _prefs,
    modelFetcher: widget.modelFetcher,
  );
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
  List<ModelChannel> _channels = [];
  Map<String, bool> _channelHasKey = {};
  String? _syncingChannelId;
  String? _fetchingChannelId;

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
      await _reloadSharedChannels();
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
      if (!freshProfile.hasUsableCredentials) {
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


  void _updateState(VoidCallback fn) => setState(fn);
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
                                          _sharedChannelsSection(theme),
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
                        _sharedChannelsSection(theme),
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
