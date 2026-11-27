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
import '../services/fallback_model_selection.dart';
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
  int _contextTokenBudget = AppConstants.defaultContextTokenBudget;
  double _temperature = AppConstants.defaultTemperature;
  bool _autoCompact = true;
  Timer? _saveDebounce;
  Timer? _savedIndicatorTimer;
  bool _hasPendingSave = false;
  bool _showSaved = false;
  CodexInstallStatus? _codexStatus;
  bool _checkingCodex = false;
  bool _installingCodex = false;
  String? _codexInstallProgress;
  String? _mediaProfileId;
  String _imageGenModel = '';
  String _ttsModel = '';
  String _sttModel = '';
  String _videoGenModel = '';
  List<String> _cachedMediaCatalog = [];
  String? _cachedMediaCatalogProfileId;

  static const _validContextTokenBudgets = [32768, 65536, 200000];
  static const _thinkingBudgets = [0, 4096, 10000, 20000, 32000];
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
        final savedMediaProfileId = _prefs.mediaProfileId;
        _mediaProfileId = savedMediaProfileId != null &&
                profiles.any((p) => p.id == savedMediaProfileId)
            ? savedMediaProfileId
            : null;
        _imageGenModel = _prefs.imageGenModel;
        _ttsModel = _prefs.ttsModel;
        _sttModel = _prefs.sttModel;
        _videoGenModel = _prefs.videoGenModel;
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
    setState(() {
      _installingCodex = true;
      _codexInstallProgress = '正在准备安装官方 Codex CLI...';
    });
    try {
      final status = await CodexCliService.installOfficialCodex(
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

  Future<void> _addFallbackTarget() async {
    final profile = _editingProfile;
    if (profile == null) return;
    final candidates = _profiles.where((p) => p.id != profile.id).toList();
    if (candidates.isEmpty) {
      _showModelFetchNotice(AppStrings.noFallbackProfilesAvailable);
      return;
    }
    final target = await _showFallbackTargetDialog(candidates: candidates);
    if (target == null) return;
    _replaceEditingFallbackTargets([
      ...profile.fallbackTargets,
      target,
    ]);
  }

  Future<void> _editFallbackTarget(int index) async {
    final profile = _editingProfile;
    if (profile == null ||
        index < 0 ||
        index >= profile.fallbackTargets.length) {
      return;
    }
    final candidates = _profiles.where((p) => p.id != profile.id).toList();
    if (candidates.isEmpty) {
      _showModelFetchNotice(AppStrings.noFallbackProfilesAvailable);
      return;
    }
    final target = await _showFallbackTargetDialog(
      candidates: candidates,
      initial: profile.fallbackTargets[index],
    );
    if (target == null) return;
    final next = [...profile.fallbackTargets];
    next[index] = target;
    _replaceEditingFallbackTargets(next);
  }

  Future<ModelFallbackTarget?> _showFallbackTargetDialog({
    required List<ProviderProfile> candidates,
    ModelFallbackTarget? initial,
  }) async {
    return showDialog<ModelFallbackTarget>(
      context: context,
      builder: (ctx) => _FallbackTargetDialog(
        candidates: candidates,
        initial: initial,
        modelFetcher: widget.modelFetcher ?? LlmService.fetchModels,
      ),
    );
  }

  void _replaceEditingFallbackTargets(List<ModelFallbackTarget> targets) {
    final editingId = _editingProfileId;
    final index = _profiles.indexWhere((profile) => profile.id == editingId);
    if (index < 0) return;
    setState(() {
      _profiles[index] = _profiles[index].copyWith(
        fallbackTargets: _sanitizeFallbackTargetsForProfile(
          _profiles[index],
          targets,
        ),
      );
    });
    _scheduleSave();
  }

  List<ModelFallbackTarget> _sanitizeFallbackTargetsForProfile(
    ProviderProfile profile,
    List<ModelFallbackTarget> targets,
  ) {
    final ids = _profiles.map((p) => p.id).toSet();
    final seen = <String>{};
    final sanitized = <ModelFallbackTarget>[];
    for (final target in targets) {
      final targetId = target.targetProfileId.trim();
      if (targetId.isEmpty ||
          targetId == profile.id ||
          !ids.contains(targetId)) {
        continue;
      }
      final modelOverride = target.modelOverride.trim();
      final key = '$targetId\n$modelOverride';
      if (!seen.add(key)) continue;
      sanitized.add(target.copyWith(
        targetProfileId: targetId,
        modelOverride: modelOverride,
      ));
    }
    return sanitized;
  }

  void _toggleAllFallbackTargets(bool enabled) {
    final profile = _editingProfile;
    if (profile == null || profile.fallbackTargets.isEmpty) return;
    _replaceEditingFallbackTargets(
      profile.fallbackTargets
          .map((target) => target.copyWith(enabled: enabled))
          .toList(),
    );
  }

  void _toggleFallbackTarget(int index, bool enabled) {
    final profile = _editingProfile;
    if (profile == null ||
        index < 0 ||
        index >= profile.fallbackTargets.length) {
      return;
    }
    final next = [...profile.fallbackTargets];
    next[index] = next[index].copyWith(enabled: enabled);
    _replaceEditingFallbackTargets(next);
  }

  void _moveFallbackTarget(int index, int delta) {
    final profile = _editingProfile;
    if (profile == null) return;
    final targetIndex = index + delta;
    if (index < 0 ||
        index >= profile.fallbackTargets.length ||
        targetIndex < 0 ||
        targetIndex >= profile.fallbackTargets.length) {
      return;
    }
    final next = [...profile.fallbackTargets];
    final item = next.removeAt(index);
    next.insert(targetIndex, item);
    _replaceEditingFallbackTargets(next);
  }

  void _removeFallbackTarget(int index) {
    final profile = _editingProfile;
    if (profile == null ||
        index < 0 ||
        index >= profile.fallbackTargets.length) {
      return;
    }
    final next = [...profile.fallbackTargets]..removeAt(index);
    _replaceEditingFallbackTargets(next);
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

  Future<void> _pickMediaModel(_MediaKind kind) async {
    final profile = _effectiveMediaProfile();
    if (profile == null || profile.apiKey.trim().isEmpty) {
      _showModelFetchNotice('请先在上方配置包含 API Key 的代理档案');
      return;
    }

    final currentModel = switch (kind) {
      _MediaKind.image => _imageGenModel,
      _MediaKind.tts => _ttsModel,
      _MediaKind.stt => _sttModel,
      _MediaKind.video => _videoGenModel,
    };

    final initialCatalog = _cachedMediaCatalogProfileId == profile.id
        ? List<String>.from(_cachedMediaCatalog)
        : <String>[];

    final result = await showDialog<({String model, List<String> catalog})>(
      context: context,
      builder: (_) => _MediaModelPickerDialog(
        kind: kind,
        currentModel: currentModel,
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

    setState(() {
      if (result.catalog.isNotEmpty) {
        _cachedMediaCatalog = result.catalog;
        _cachedMediaCatalogProfileId = profile.id;
      }
      switch (kind) {
        case _MediaKind.image:
          _imageGenModel = result.model;
          _prefs.imageGenModel = result.model;
        case _MediaKind.tts:
          _ttsModel = result.model;
          _prefs.ttsModel = result.model;
        case _MediaKind.stt:
          _sttModel = result.model;
          _prefs.sttModel = result.model;
        case _MediaKind.video:
          _videoGenModel = result.model;
          _prefs.videoGenModel = result.model;
      }
    });
    _flashSavedBadge();
  }

  void _clearMediaModel(_MediaKind kind) {
    setState(() {
      switch (kind) {
        case _MediaKind.image:
          _imageGenModel = '';
          _prefs.imageGenModel = '';
        case _MediaKind.tts:
          _ttsModel = '';
          _prefs.ttsModel = '';
        case _MediaKind.stt:
          _sttModel = '';
          _prefs.sttModel = '';
        case _MediaKind.video:
          _videoGenModel = '';
          _prefs.videoGenModel = '';
      }
    });
    _flashSavedBadge();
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
          '复用上方已有代理的 Base URL 与 API Key，配置后普通对话模型与 Codex CLI 均可直接调用生图、语音合成/转写与视频生成。',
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
        model: _imageGenModel,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.tts,
        icon: Icons.record_voice_over_outlined,
        title: '语音合成 (TTS)',
        model: _ttsModel,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.stt,
        icon: Icons.graphic_eq_rounded,
        title: '语音转写 (STT)',
        model: _sttModel,
      ),
      _mediaModelRow(
        theme,
        kind: _MediaKind.video,
        icon: Icons.movie_creation_outlined,
        title: '视频生成',
        model: _videoGenModel,
      ),
    ]);
  }

  Widget _mediaModelRow(
    ThemeData theme, {
    required _MediaKind kind,
    required IconData icon,
    required String title,
    required String model,
  }) {
    final cs = theme.colorScheme;
    final configured = model.trim().isNotEmpty;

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
        child: InkWell(
          key: ValueKey('media-row-${kind.name}'),
          borderRadius: BorderRadius.circular(AppRadii.s),
          onTap: () => unawaited(_pickMediaModel(kind)),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 19,
                  color: configured ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        configured ? model : '未启用（点击选择模型）',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: configured
                              ? cs.primary
                              : cs.onSurfaceVariant,
                          fontFamily: configured ? 'DejaVuSansMono' : null,
                          fontSize: configured ? 11.5 : 12,
                        ),
                      ),
                    ],
                  ),
                ),
                if (configured)
                  IconButton(
                    tooltip: '清除',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    icon: const Icon(Icons.close_rounded, size: 17),
                    onPressed: () => _clearMediaModel(kind),
                  )
                else
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _fallbackSettings(ThemeData theme) {
    final profile = _editingProfile;
    if (profile == null) return const SizedBox.shrink();

    final targets = profile.fallbackTargets;
    final hasEnabledTargets = targets.any((target) => target.enabled);
    return _settingsGroup(theme, [
      _groupHeader(
        theme,
        AppStrings.modelFallback,
        trailing: TextButton.icon(
          onPressed: () => unawaited(_addFallbackTarget()),
          icon: const Icon(Icons.add),
          label: const Text(AppStrings.addFallbackTarget),
        ),
      ),
      SwitchListTile(
        title: const Text(AppStrings.modelFallbackEnabled),
        subtitle: Text(targets.isEmpty
            ? AppStrings.modelFallbackDisabled
            : AppStrings.modelFallbackSubtitle),
        value: targets.isNotEmpty && hasEnabledTargets,
        onChanged: targets.isEmpty ? null : _toggleAllFallbackTargets,
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(
          AppStrings.modelFallbackPrivacyNotice,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
      if (targets.isEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Text(
            AppStrings.modelFallbackDisabled,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        )
      else
        for (var i = 0; i < targets.length; i++)
          _fallbackTargetTile(theme, targets[i], i, targets.length),
    ]);
  }

  Widget _fallbackTargetTile(
    ThemeData theme,
    ModelFallbackTarget target,
    int index,
    int count,
  ) {
    ProviderProfile? targetProfile;
    for (final profile in _profiles) {
      if (profile.id == target.targetProfileId) {
        targetProfile = profile;
        break;
      }
    }
    if (targetProfile == null) return const SizedBox.shrink();
    final model = target.effectiveModelFor(targetProfile);
    final summary = CapabilitySummary.resolve(
      targetProfile.copyWith(model: model),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(AppRadii.s),
          border: Border.all(color: theme.colorScheme.outline.withAlpha(40)),
        ),
        child: ListTile(
          leading: CircleAvatar(
            backgroundColor: target.enabled
                ? theme.colorScheme.primary.withAlpha(20)
                : theme.colorScheme.surfaceContainerHighest,
            foregroundColor: target.enabled
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
            child: Text('${index + 1}'),
          ),
          title: Text(
            targetProfile.displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          subtitle: Text(
            '$model\n${summary.detailLabel}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          isThreeLine: true,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Switch(
                value: target.enabled,
                onChanged: (value) => _toggleFallbackTarget(index, value),
              ),
              PopupMenuButton<String>(
                tooltip: AppStrings.editFallbackTarget,
                onSelected: (value) {
                  switch (value) {
                    case 'edit':
                      unawaited(_editFallbackTarget(index));
                    case 'up':
                      _moveFallbackTarget(index, -1);
                    case 'down':
                      _moveFallbackTarget(index, 1);
                    case 'remove':
                      _removeFallbackTarget(index);
                  }
                },
                itemBuilder: (context) => [
                  const PopupMenuItem(
                    value: 'edit',
                    child: Text(AppStrings.editFallbackTarget),
                  ),
                  PopupMenuItem(
                    value: 'up',
                    enabled: index > 0,
                    child: const Text(AppStrings.moveFallbackTargetUp),
                  ),
                  PopupMenuItem(
                    value: 'down',
                    enabled: index < count - 1,
                    child: const Text(AppStrings.moveFallbackTargetDown),
                  ),
                  const PopupMenuItem(
                    value: 'remove',
                    child: Text(AppStrings.removeFallbackTarget),
                  ),
                ],
              ),
            ],
          ),
          onTap: () => unawaited(_editFallbackTarget(index)),
        ),
      ),
    );
  }

  Widget _codexCliStatusPanel(ThemeData theme) {
    final status = _codexStatus;
    final installed = status?.installed == true;
    final cs = theme.colorScheme;
    final accentColor = installed ? const Color(0xFF16A34A) : cs.primary;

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
                  installed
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
                            : installed
                                ? '官方 Codex CLI 已就绪'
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
              '在下方填好 API Key、Base URL 与模型即可在聊天中直接使用；API Key 仅通过进程环境变量注入，不会写入 config.toml。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            if (_installingCodex) ...[
              const SizedBox(height: 10),
              const LinearProgressIndicator(),
            ] else if (!installed) ...[
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  key: const ValueKey('codex-cli-install-button'),
                  onPressed: _installCodexCli,
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: const Text('一键安装官方 Codex CLI'),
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

  Widget _advancedSettings(ThemeData theme) {
    return _settingsGroup(theme, [
      _groupHeader(theme, AppStrings.advancedModelSettings),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${AppStrings.thinkingIntensity}: '
                '${_thinkingLabels[_thinkingLevel]}'),
            Slider(
              value: _thinkingLevel.toDouble(),
              min: 0,
              max: 4,
              divisions: 4,
              label: _thinkingLabels[_thinkingLevel],
              onChanged: (v) {
                setState(() => _thinkingLevel = v.round());
                _scheduleSave();
              },
            ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(AppStrings.contextTokenBudget),
            const SizedBox(height: 8),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: SegmentedButton<int>(
                segments: const [
                  ButtonSegment(
                    value: 32768,
                    label: Text(AppStrings.tokens32k),
                  ),
                  ButtonSegment(
                    value: 65536,
                    label: Text(AppStrings.tokens64k),
                  ),
                  ButtonSegment(
                    value: 200000,
                    label: Text(AppStrings.tokens200k),
                  ),
                ],
                selected: {_contextTokenBudget},
                onSelectionChanged: (v) {
                  HapticFeedback.lightImpact();
                  setState(() => _contextTokenBudget = v.first);
                  _scheduleSave();
                },
              ),
            ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${AppStrings.temperature}: '
                '${_temperature.toStringAsFixed(1)}'),
            Row(
              children: [
                const Text(
                  AppStrings.temperatureLow,
                  style: TextStyle(fontSize: 12),
                ),
                Expanded(
                  child: Slider(
                    value: _temperature,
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
        ),
      ),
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
    ]);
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
                                          _fallbackSettings(theme),
                                        ],
                                      ),
                                    ),
                                    SizedBox(width: gap),
                                    Expanded(
                                      child: Column(
                                        children: [
                                          _profileForm(theme),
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
                        _mediaModelsSettings(theme),
                        _fallbackSettings(theme),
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
    super.dispose();
  }
}

class _FallbackTargetDialog extends StatefulWidget {
  final List<ProviderProfile> candidates;
  final ModelFallbackTarget? initial;
  final ModelListFetcher modelFetcher;

  const _FallbackTargetDialog({
    required this.candidates,
    this.initial,
    required this.modelFetcher,
  });

  @override
  State<_FallbackTargetDialog> createState() => _FallbackTargetDialogState();
}

class _FallbackTargetDialogState extends State<_FallbackTargetDialog> {
  late String _selectedProfileId;
  late TextEditingController _customModelController;
  late bool _enabled;
  var _knownModels = <String>[];
  var _selectedModel = const FallbackModelSelection.targetDefault();
  var _fetchingModels = false;
  var _modelFetchGeneration = 0;

  ProviderProfile get _selectedProfile {
    return widget.candidates.firstWhere(
      (profile) => profile.id == _selectedProfileId,
      orElse: () => widget.candidates.first,
    );
  }

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _selectedProfileId = widget.candidates.any(
      (profile) => profile.id == initial?.targetProfileId,
    )
        ? initial!.targetProfileId
        : widget.candidates.first.id;
    _customModelController = TextEditingController(
      text: initial?.modelOverride.trim() ?? '',
    );
    _enabled = initial?.enabled ?? true;
    _selectedModel = FallbackModelSelection.selectedValueForOverride(
      modelOverride: _customModelController.text,
      knownModels: _knownModels,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_fetchTargetModels(silent: true));
    });
  }

  @override
  void dispose() {
    _customModelController.dispose();
    super.dispose();
  }

  Future<void> _fetchTargetModels({bool silent = false}) async {
    final profile = _selectedProfile;
    final profileId = profile.id;
    final requestGeneration = ++_modelFetchGeneration;
    final apiKey = profile.apiKey.trim();
    if (apiKey.isEmpty &&
        profile.apiFormat != ProviderProfile.anthropicFormat) {
      if (!silent) _showNotice(AppStrings.apiKeyRequiredToUse);
      setState(() {
        _knownModels = const [];
        _fetchingModels = false;
        _syncSelectionWithKnownModels();
      });
      return;
    }

    setState(() => _fetchingModels = true);
    try {
      final models = await widget.modelFetcher(
        apiFormat: profile.apiFormat,
        apiKey: apiKey,
        baseUrl:
            profile.baseUrl.trim().isNotEmpty ? profile.baseUrl.trim() : null,
      );
      if (!_isCurrentModelFetch(requestGeneration, profileId)) return;
      setState(() {
        _knownModels = FallbackModelSelection.normalizeKnownModels(models);
        _fetchingModels = false;
        _syncSelectionWithKnownModels();
      });
      if (!silent && models.any(LlmService.isPresetModel)) {
        _showNotice(AppStrings.modelFetchPresetNotice);
      }
    } catch (e) {
      if (!_isCurrentModelFetch(requestGeneration, profileId)) return;
      setState(() {
        _knownModels = const [];
        _fetchingModels = false;
        _syncSelectionWithKnownModels();
      });
      if (!silent) _showNotice(AppStrings.modelFetchFailed(_briefError(e)));
    }
  }

  bool _isCurrentModelFetch(int requestGeneration, String profileId) {
    return mounted &&
        requestGeneration == _modelFetchGeneration &&
        _selectedProfileId == profileId;
  }

  void _syncSelectionWithKnownModels() {
    if (_selectedModel.kind == FallbackModelSelectionKind.custom) {
      final customModel = _customModelController.text.trim();
      if (_knownModels.contains(customModel)) {
        _selectedModel = FallbackModelSelection.known(customModel);
      }
      return;
    }
    _selectedModel = FallbackModelSelection.selectedValueForOverride(
      modelOverride: _customModelController.text,
      knownModels: _knownModels,
    );
  }

  void _selectProfile(String profileId) {
    setState(() {
      _selectedProfileId = profileId;
      _knownModels = const [];
      _customModelController.clear();
      _selectedModel = const FallbackModelSelection.targetDefault();
    });
    unawaited(_fetchTargetModels(silent: true));
  }

  void _selectModel(FallbackModelSelection value) {
    setState(() {
      _selectedModel = value;
      switch (value.kind) {
        case FallbackModelSelectionKind.targetDefault:
          _customModelController.clear();
        case FallbackModelSelectionKind.known:
          _customModelController.text = value.modelId!;
        case FallbackModelSelectionKind.custom:
          if (_knownModels.contains(_customModelController.text.trim())) {
            _customModelController.clear();
          }
      }
    });
  }

  FallbackModelSelection get _dropdownSelection {
    if (_selectedModel.kind != FallbackModelSelectionKind.known ||
        _knownModels.contains(_selectedModel.modelId)) {
      return _selectedModel;
    }
    return const FallbackModelSelection.custom();
  }

  void _save() {
    Navigator.pop(
      context,
      ModelFallbackTarget(
        targetProfileId: _selectedProfileId,
        modelOverride: FallbackModelSelection.modelOverrideForSelection(
          selection: _dropdownSelection,
          customModel: _customModelController.text,
        ),
        enabled: _enabled,
      ),
    );
  }

  void _showNotice(String message) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  String _briefError(Object error) {
    final text = error.toString().replaceFirst('Exception: ', '');
    return text.length > 160 ? '${text.substring(0, 160)}...' : text;
  }

  @override
  Widget build(BuildContext context) {
    final selectedProfile = _selectedProfile;
    final dropdownSelection = _dropdownSelection;
    final showCustomField =
        dropdownSelection.kind == FallbackModelSelectionKind.custom;

    return AlertDialog(
      title: Text(
        widget.initial == null
            ? AppStrings.addFallbackTarget
            : AppStrings.editFallbackTarget,
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButtonFormField<String>(
              key: const ValueKey('fallback_target_profile_selector'),
              value: _selectedProfileId,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: AppStrings.fallbackTargetProfile,
              ),
              items: [
                for (final profile in widget.candidates)
                  DropdownMenuItem(
                    value: profile.id,
                    child: Text(
                      profile.displayName,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (value) {
                if (value != null) _selectProfile(value);
              },
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: DropdownButtonFormField<FallbackModelSelection>(
                    key: const ValueKey('fallback_model_selector'),
                    value: dropdownSelection,
                    isExpanded: true,
                    itemHeight: null,
                    menuMaxHeight: 360,
                    decoration: const InputDecoration(
                      labelText: AppStrings.fallbackModelSelection,
                      helperText: AppStrings.fallbackModelSelectHelper,
                    ),
                    selectedItemBuilder: (context) => [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          '${AppStrings.fallbackUseTargetDefault}: '
                          '${selectedProfile.effectiveModel}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      for (final model in _knownModels)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            model,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      const Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          AppStrings.fallbackCustomModel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    items: [
                      DropdownMenuItem(
                        value: const FallbackModelSelection.targetDefault(),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Text(
                            '${AppStrings.fallbackUseTargetDefault}: '
                            '${selectedProfile.effectiveModel}',
                            maxLines: 2,
                            softWrap: true,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      for (final model in _knownModels)
                        DropdownMenuItem(
                          value: FallbackModelSelection.known(model),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            child: Text(
                              model,
                              maxLines: 2,
                              softWrap: true,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                      const DropdownMenuItem(
                        value: FallbackModelSelection.custom(),
                        child: Text(
                          AppStrings.fallbackCustomModel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) _selectModel(value);
                    },
                  ),
                ),
                const SizedBox(width: 8),
                IconButton(
                  tooltip: AppStrings.fetchModelsButton,
                  onPressed: _fetchingModels
                      ? null
                      : () => unawaited(_fetchTargetModels()),
                  icon: _fetchingModels
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                ),
              ],
            ),
            if (_knownModels.isEmpty && !_fetchingModels)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    AppStrings.fallbackNoModelCatalog,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ),
              ),
            if (showCustomField) ...[
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('fallback_custom_model_input'),
                controller: _customModelController,
                decoration: const InputDecoration(
                  labelText: AppStrings.fallbackCustomModelLabel,
                  helperText: AppStrings.manualModelHint,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        FilledButton(
          key: const ValueKey('fallback_target_save'),
          onPressed: _save,
          child: const Text(AppStrings.save),
        ),
      ],
    );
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
  });

  final List<String> initialSelected;
  final List<String> initialAvailable;
  final String apiFormat;
  final String apiKey;
  final String baseUrl;
  final ModelListFetcher modelFetcher;
  final ValueChanged<List<String>> onCatalogFetched;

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
          const Expanded(
            child: Text(
              '选择该代理下的模型',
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
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text(AppStrings.cancel),
        ),
        FilledButton(
          key: const ValueKey('multi-model-confirm-button'),
          onPressed: _selectedOrder.isEmpty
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
  final String currentModel;
  final List<String> initialCatalog;
  final Future<List<String>> Function() fetchCatalog;

  const _MediaModelPickerDialog({
    required this.kind,
    required this.currentModel,
    required this.initialCatalog,
    required this.fetchCatalog,
  });

  @override
  State<_MediaModelPickerDialog> createState() =>
      _MediaModelPickerDialogState();
}

class _MediaModelPickerDialogState extends State<_MediaModelPickerDialog> {
  final _searchController = TextEditingController();
  late final TextEditingController _customController;
  late List<String> _catalog;
  late String _selected;
  bool _recommendedOnly = true;
  bool _fetching = false;
  String? _fetchError;

  @override
  void initState() {
    super.initState();
    _selected = widget.currentModel.trim();
    _customController = TextEditingController(text: _selected);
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
        _catalog = fetched;
        _fetching = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _fetching = false;
        _fetchError = '拉取失败，可直接手动输入模型 ID';
      });
    }
  }

  void _confirm(String model) {
    final trimmed = model.trim();
    Navigator.pop(
      context,
      (model: trimmed, catalog: _catalog),
    );
  }

  @override
  Widget build(BuildContext context) {
    final query = _searchController.text.trim().toLowerCase();
    final recommended = _catalog
        .where((m) => widget.kind.matchesCategory(m))
        .toList(growable: false);
    final baseList = (_recommendedOnly && recommended.isNotEmpty)
        ? recommended
        : _catalog;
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
        height: 410,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const ValueKey('media-model-custom-input'),
              controller: _customController,
              textInputAction: TextInputAction.done,
              onChanged: (v) => setState(() => _selected = v.trim()),
              onSubmitted: (v) {
                if (v.trim().isNotEmpty) _confirm(v);
              },
              decoration: InputDecoration(
                isDense: true,
                labelText: '模型 ID（可直接输入或从下方点选）',
                hintText: widget.kind.hint,
              ),
            ),
            const SizedBox(height: 8),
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
                        _fetching ? '正在拉取模型列表...' : '暂无匹配模型，请在上方直接输入模型 ID',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      itemCount: filtered.length,
                      itemBuilder: (_, index) {
                        final model = filtered[index];
                        final isSelected = model == _selected;
                        return ListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 6),
                          leading: Icon(
                            isSelected
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_off_rounded,
                            size: 18,
                            color: isSelected
                                ? Theme.of(context).colorScheme.primary
                                : null,
                          ),
                          title: Text(
                            model,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          onTap: () {
                            setState(() {
                              _selected = model;
                              _customController.text = model;
                            });
                          },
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
          onPressed: () => _confirm(_customController.text),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
