import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../constants.dart';
import '../models/provider_profile.dart';
import '../models/workspace.dart';
import 'prompt_cache_settings.dart';
import 'tools/tool_policy.dart';

part 'preferences_agent_mode.dart';

enum ConflictResolution { merge, replace, skip }

class PromptProfile {
  final String id;
  final String name;
  final String systemPrompt;
  final DateTime createdAt;
  final DateTime updatedAt;

  const PromptProfile({
    required this.id,
    required this.name,
    required this.systemPrompt,
    required this.createdAt,
    required this.updatedAt,
  });

  PromptProfile copyWith({
    String? id,
    String? name,
    String? systemPrompt,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return PromptProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      systemPrompt: systemPrompt ?? this.systemPrompt,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'systemPrompt': systemPrompt,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory PromptProfile.fromJson(Map<String, dynamic> json) {
    final now = DateTime.now();
    final id = json['id']?.toString().trim();
    final name = json['name']?.toString().trim();
    final systemPrompt = json['systemPrompt']?.toString();
    if (id == null ||
        id.isEmpty ||
        name == null ||
        name.isEmpty ||
        systemPrompt == null ||
        systemPrompt.trim().isEmpty) {
      throw const FormatException('Invalid prompt profile');
    }
    return PromptProfile(
      id: id,
      name: name,
      systemPrompt: systemPrompt,
      createdAt: DateTime.tryParse(json['createdAt']?.toString() ?? '') ?? now,
      updatedAt: DateTime.tryParse(json['updatedAt']?.toString() ?? '') ?? now,
    );
  }
}

class PreferencesService {
  static const _keyApiKey = 'api_key';
  static const _keyApiFormat = 'api_format';
  static const _keyBaseUrl = 'base_url';
  static const _keyModel = 'model';
  static const _keyMaxTokens = 'max_tokens';
  static const _keySystemPrompt = 'system_prompt';
  static const _keyThinkingBudget = 'thinking_budget';
  static const _keyContextLength = 'context_length';
  static const _keyContextTokenBudget = 'context_token_budget';
  static const _keyAutoCompact = 'auto_compact';
  static const _keyTemperature = 'temperature';
  static const _keyEnvVars = 'env_vars';
  static const _keyDarkMode = 'dark_mode';
  static const _keyThemeAccent = 'theme_accent';
  static const String themeAccentMistBlue = 'mist_blue';
  static const String themeAccentGraphite = 'graphite';
  static const _keyFontSize = 'font_size';
  static const _keyNotifyOnComplete = 'notify_on_complete';
  static const _keyPrivacyMode = 'privacy_mode';
  static const _keyDeveloperMode = 'developer_mode';
  static const _keyFloatingAssistEnabled = 'floating_assist_enabled';
  static const _keyAgentMaxIterations = 'agent_max_iterations';
  static const _keyMaxConcurrentAgents = 'max_concurrent_agents';
  static const _keyAllowPhoneCall = 'allow_phone_call';
  static const _keyAllowSms = 'allow_sms';
  static const _keyAnthropicPromptCacheEnabled =
      'anthropic_prompt_cache_enabled';
  static const _keySettingsInitialized = 'settings_initialized_v1';
  static const _keyMemoryEnabled = 'memory_enabled';
  static const _keyToolApprovalPolicy = 'tool_approval_policy';
  static const _keyDeniedToolNames = 'denied_tool_names';
  static const _keyBashCommandDenyPatterns = 'bash_command_deny_patterns';
  static const _keyBashCommandAllowPrefixes = 'bash_command_allow_prefixes';
  static const _keyAuxModel = 'aux_model';
  static const _keyFallbackModels = 'fallback_models';
  static const _keyVoiceConversationMode = 'voice_conversation_mode';
  static const _keyMountSharedStorage = 'mount_shared_storage';
  static const _keyQuickPromptTemplates = 'quick_prompt_templates';
  static const _keyDualPaneSidebarWidth = 'dual_pane_sidebar_width';
  static const _keyTerminalFontSize = 'terminal_font_size';
  static const _keyAllowAccessibilityUi = 'allow_accessibility_ui';
  static const _keyDisabledSkills = 'disabled_skills';
  static const _keyMediaProfileId = 'media_profile_id';
  static const _keyImageGenModel = 'image_gen_model';
  static const _keyTtsModel = 'tts_model';
  static const _keySttModel = 'stt_model';
  static const _keyVideoGenModel = 'video_gen_model';
  static const _keyImageGenModels = 'image_gen_models';
  static const _keyTtsModels = 'tts_models';
  static const _keySttModels = 'stt_models';
  static const _keyVideoGenModels = 'video_gen_models';
  static const _keyProviderProfiles = 'provider_profiles';
  static const _keyActiveProfileId = 'active_provider_profile_id';
  static const _keyModelGroups = 'model_groups';
  static const _keyActiveModelGroupId = 'active_model_group_id';
  static const _keyPromptProfiles = 'prompt_profiles';
  static const _keyWorkspaces = 'workspaces';
  static const _keyActiveWorkspaceId = 'active_workspace_id';

  static const toolApprovalAlways = 'always';
  static const toolApprovalSessionFirst = 'session_first';
  static const toolApprovalAuto = 'auto';
  static const toolApprovalSandboxAuto = 'sandbox_auto';
  static const defaultToolApprovalPolicy = toolApprovalSessionFirst;
  static const defaultDualPaneSidebarWidth = 280.0;
  static const int defaultAgentMaxIterations = 25;
  static const int maxAgentMaxIterations = 99;
  static const int defaultMaxConcurrentAgents = 3;
  static const int maxMaxConcurrentAgents = 5;
  static const validContextTokenBudgets = [
    32768,
    65536,
    131072,
    200000,
    400000,
    1000000,
  ];
  static const validMaxOutputTokens = [4096, 8192, 16384, 32768, 65536];
  static const validThinkingBudgets = [0, 4096, 10000, 20000, 32000];
  static const _validContextTokenBudgets = validContextTokenBudgets;

  static const _secureStorage = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  static PreferencesService? _instance;
  Map<String, String> _cachedEnvVars = {};
  List<ProviderProfile> _cachedProfiles = [];
  List<ModelGroup> _cachedModelGroups = [];
  List<WorkspaceMetadata> _cachedWorkspaces = [];
  String? _cachedActiveWorkspaceId;
  String? _cachedActiveProfileId;
  String? _cachedActiveModelGroupId;
  bool _profilesCorruptedOnLoad = false;

  late SharedPreferences _prefs;
  bool _initialized = false;

  factory PreferencesService() {
    return _instance ??= PreferencesService._();
  }

  PreferencesService._();

  @visibleForTesting
  static void resetForTesting() {
    _instance = null;
  }

  Future<void> init() async {
    if (_initialized) return;
    _prefs = await SharedPreferences.getInstance();
    await _migrateApiKeyToSecureStorage();
    await _migrateEnvVarsToSecureStorage();
    await _migrateLegacyDisabledSkills();
    await _loadProviderProfiles();
    await _loadModelGroups();
    _cachedEnvVars =
        _decodeEnvVars(await _secureStorage.read(key: _keyEnvVars));
    await _loadWorkspaces();
    PromptCacheSettings.setAnthropicPromptCacheEnabledForProcess(
      _prefs.getBool(_keyAnthropicPromptCacheEnabled) ?? true,
    );
    _initialized = true;
  }

  /// v2.x stored `disabled_skills` as a JSON-encoded String (`["id1", ...]`),
  /// while v3.x uses SharedPreferences `List<String>`. Calling `getStringList`
  /// on a legacy String throws a `TypeError` and breaks all skill loading, so
  /// we read untyped `get()` and transparently migrate in place.
  Future<void> _migrateLegacyDisabledSkills() async {
    final raw = _prefs.get(_keyDisabledSkills);
    if (raw is! String) return;
    final parsed = _parseLegacyDisabledSkillsString(raw);
    await _prefs.setStringList(_keyDisabledSkills, parsed);
  }

  List<String> _parseLegacyDisabledSkillsString(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        final ids = decoded
            .whereType<String>()
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList()
          ..sort();
        return ids;
      }
    } catch (_) {
      // Recover cleanly from corrupt legacy preference values.
    }
    return const [];
  }

  /// Migrates API key from plaintext SharedPreferences to secure storage.
  /// Also handles legacy base64-encoded keys from older versions.
  Future<void> _migrateApiKeyToSecureStorage() async {
    final oldKey = _prefs.getString(_keyApiKey);
    if (oldKey == null) return;

    // Handle legacy base64 encoding
    String plainKey = oldKey;
    try {
      final decoded = utf8.decode(base64Decode(oldKey));
      if (decoded.isNotEmpty && decoded != oldKey) {
        plainKey = decoded;
      }
    } catch (_) {
      // Already plaintext or corrupted — use as-is.
    }

    // Move to secure storage and remove from SharedPreferences
    await _secureStorage.write(key: _keyApiKey, value: plainKey);
    await _prefs.remove(_keyApiKey);
  }

  Future<void> _migrateEnvVarsToSecureStorage() async {
    final oldVars = _prefs.getString(_keyEnvVars);
    if (oldVars == null) return;

    try {
      final existing = await _secureStorage.read(key: _keyEnvVars);
      if (existing == null) {
        final decoded = _decodeEnvVars(oldVars);
        if (decoded.isNotEmpty) {
          await _secureStorage.write(
            key: _keyEnvVars,
            value: jsonEncode(decoded),
          );
        } else {
          await _secureStorage.delete(key: _keyEnvVars);
        }
      }
      await _prefs.remove(_keyEnvVars);
    } catch (e) {
      debugPrint('Failed to migrate environment variables: $e');
    }
  }

  bool get hasCorruptedProfiles => _profilesCorruptedOnLoad;

  Future<void> _loadProviderProfiles() async {
    _profilesCorruptedOnLoad = false;
    final storedProfiles = await _secureStorage.read(key: _keyProviderProfiles);
    if (storedProfiles != null && storedProfiles.isNotEmpty) {
      try {
        final decoded = jsonDecode(storedProfiles);
        if (decoded is List) {
          _cachedProfiles = decoded
              .whereType<Map>()
              .map((item) => ProviderProfile.fromJson(Map<String, dynamic>.from(item)))
              .toList();
          if (decoded.isNotEmpty && _cachedProfiles.isEmpty) _profilesCorruptedOnLoad = true;
        } else {
          _profilesCorruptedOnLoad = true;
        }
      } catch (e) {
        _profilesCorruptedOnLoad = true;
        debugPrint('Failed to read provider profiles (preserving raw secret): ${e.runtimeType}');
      }
    }
    if (_profilesCorruptedOnLoad) {
      await _ensureAtLeastOneProfile();
      return;
    }
    if (_cachedProfiles.isEmpty) {
      await _migrateLegacyProviderProfile();
    } else {
      _cachedActiveProfileId = _prefs.getString(_keyActiveProfileId);
      await _ensureValidActiveProfile();
      await _deleteLegacyApiConfig();
    }
    await _ensureAtLeastOneProfile();
    await _sanitizeCachedProviderFallbacks();
  }

  Future<void> _migrateLegacyProviderProfile() async {
    final legacyApiKey = await _secureStorage.read(key: _keyApiKey);
    final legacyApiFormat = _prefs.getString(_keyApiFormat);
    final legacyBaseUrl = _prefs.getString(_keyBaseUrl);
    final legacyModel = _prefs.getString(_keyModel);
    final legacyMaxTokens = _prefs.getInt(_keyMaxTokens);
    final legacyThinkingBudget = _prefs.getInt(_keyThinkingBudget);
    final legacyTemperature = _prefs.getDouble(_keyTemperature);
    final hasLegacyConfig = [legacyApiKey, legacyApiFormat, legacyBaseUrl, legacyModel]
            .any((value) => value != null && value.isNotEmpty) ||
        legacyMaxTokens != null ||
        legacyThinkingBudget != null ||
        legacyTemperature != null;

    if (!hasLegacyConfig) return;

    final profile = ProviderProfile.defaults().copyWith(
      apiKey: legacyApiKey ?? '',
      apiFormat: legacyApiFormat,
      baseUrl: legacyBaseUrl ?? '',
      model: legacyModel,
      maxTokens: legacyMaxTokens,
      thinkingBudget: legacyThinkingBudget,
      temperature: legacyTemperature,
    );
    _cachedProfiles = [profile];
    _cachedActiveProfileId = profile.id;
    await _prefs.setString(_keyActiveProfileId, profile.id);
    await _persistProfilesNow();
    await _deleteLegacyApiConfig();
  }

  Future<void> _deleteLegacyApiConfig() async {
    await _secureStorage.delete(key: _keyApiKey);
    for (final k in [_keyApiKey, _keyApiFormat, _keyBaseUrl, _keyModel, _keyMaxTokens, _keyThinkingBudget, _keyTemperature]) {
      await _prefs.remove(k);
    }
  }

  Future<void> _ensureValidActiveProfile() async {
    if (_cachedProfiles.isEmpty) return;
    final hasActive =
        _cachedProfiles.any((p) => p.id == _cachedActiveProfileId);
    if (hasActive) return;
    _cachedActiveProfileId = _cachedProfiles.first.id;
    await _prefs.setString(_keyActiveProfileId, _cachedActiveProfileId!);
  }

  Future<void> _ensureAtLeastOneProfile() async {
    if (_cachedProfiles.isEmpty) {
      _cachedProfiles = [ProviderProfile.defaults()];
      _cachedActiveProfileId = _cachedProfiles.first.id;
      if (_profilesCorruptedOnLoad) return;
      await _prefs.setString(_keyActiveProfileId, _cachedActiveProfileId!);
      await _persistProfiles();
      return;
    }
    await _ensureValidActiveProfile();
  }

  Future<void> _sanitizeCachedProviderFallbacks() async {
    final before = jsonEncode(_cachedProfiles.map((p) => p.toJson()).toList());
    _cachedProfiles = _sanitizeProviderFallbacks(_cachedProfiles);
    final after = jsonEncode(_cachedProfiles.map((p) => p.toJson()).toList());
    if (before != after) {
      await _persistProfiles();
    }
  }

  int _activeProfileIndex() {
    if (_cachedProfiles.isEmpty) return -1;
    final index =
        _cachedProfiles.indexWhere((p) => p.id == _cachedActiveProfileId);
    if (index >= 0) return index;
    return 0;
  }

  ProviderProfile get _activeProfile {
    final index = _activeProfileIndex();
    if (index < 0) {
      throw StateError('PreferencesService has no provider profiles');
    }
    return _cachedProfiles[index];
  }

  void _replaceActiveProfile(ProviderProfile profile) {
    final previousProfiles = _copyProfiles(_cachedProfiles);
    final previousActiveProfileId = _cachedActiveProfileId;
    final index = _activeProfileIndex();
    if (index < 0) {
      throw StateError('PreferencesService has no provider profiles');
    }
    _cachedProfiles[index] = profile;
    _cachedProfiles = _sanitizeProviderFallbacks(_cachedProfiles);
    _persistProfilesAfterSyncMutation(
      previousProfiles,
      previousActiveProfileId,
    );
  }

  Future<void> _persistProfilesNow() {
    if (_profilesCorruptedOnLoad) throw StateError('Refusing to overwrite corrupted provider profiles');
    return _secureStorage.write(key: _keyProviderProfiles, value: jsonEncode(_cachedProfiles.map((p) => p.toJson()).toList()));
  }

  Future<void> _persistProfiles() async {
    try {
      await _persistProfilesNow();
    } catch (e) {
      debugPrint('Failed to persist provider profiles: $e');
      rethrow;
    }
  }

  void _persistProfilesAfterSyncMutation(
    List<ProviderProfile> previousProfiles,
    String? previousActiveProfileId,
  ) {
    unawaited(_persistProfiles().catchError((Object e) {
      _cachedProfiles = previousProfiles;
      _cachedActiveProfileId = previousActiveProfileId;
      debugPrint('Reverted provider profiles after persist failure: $e');
    }));
  }

  List<ProviderProfile> _copyProfiles(List<ProviderProfile> profiles) {
    return profiles.map((p) => p.copyWith()).toList();
  }

  List<ProviderProfile> _sanitizeProviderFallbacks(
    List<ProviderProfile> profiles,
  ) {
    if (profiles.isEmpty) return [ProviderProfile.defaults()];
    final copied = profiles.map((p) => p.copyWith()).toList();
    final ids = copied.map((profile) => profile.id).toSet();
    return copied.map((profile) {
      final seen = <String>{};
      final targets = <ModelFallbackTarget>[];
      for (final target in profile.fallbackTargets) {
        final targetId = target.targetProfileId.trim();
        if (targetId.isEmpty ||
            targetId == profile.id ||
            !ids.contains(targetId)) {
          continue;
        }
        final modelOverride = target.modelOverride.trim();
        final key = '$targetId\n$modelOverride';
        if (!seen.add(key)) continue;
        targets.add(target.copyWith(
          targetProfileId: targetId,
          modelOverride: modelOverride,
        ));
      }
      return profile.copyWith(fallbackTargets: targets);
    }).toList(growable: false);
  }

  Future<void> _loadModelGroups() async {
    final rawGroups = _prefs.getString(_keyModelGroups);
    if (rawGroups != null && rawGroups.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawGroups);
        if (decoded is List) {
          _cachedModelGroups = decoded
              .whereType<Map>()
              .map((item) => ModelGroup.fromJson(
                    Map<String, dynamic>.from(item),
                  ))
              .toList();
        }
      } catch (e) {
        debugPrint('Failed to read model groups: $e');
        _cachedModelGroups = [];
      }
    }
    _cachedActiveModelGroupId = _prefs.getString(_keyActiveModelGroupId);
    if (!_profilesCorruptedOnLoad) await _sanitizeCachedModelGroups();
  }

  Future<void> _sanitizeCachedModelGroups() async {
    final before =
        jsonEncode(_cachedModelGroups.map((g) => g.toJson()).toList());
    final beforeActive = _cachedActiveModelGroupId;
    _cachedModelGroups = _sanitizeModelGroups(_cachedModelGroups);
    if (_cachedActiveModelGroupId != null &&
        !_cachedModelGroups
            .any((group) => group.id == _cachedActiveModelGroupId)) {
      _cachedActiveModelGroupId = null;
    }
    final after =
        jsonEncode(_cachedModelGroups.map((g) => g.toJson()).toList());
    if (before != after) {
      await _persistModelGroups();
    }
    if (beforeActive != _cachedActiveModelGroupId) {
      await _persistActiveModelGroupId();
    }
  }

  List<ModelGroup> _sanitizeModelGroups(List<ModelGroup> groups) {
    if (groups.isEmpty || _cachedProfiles.isEmpty) return const [];
    final profileIds = _cachedProfiles.map((profile) => profile.id).toSet();
    final seenGroups = <String>{};
    final sanitized = <ModelGroup>[];
    for (final group in groups) {
      final groupId = group.id.trim();
      final primaryProfileId = group.primaryProfileId.trim();
      if (groupId.isEmpty ||
          primaryProfileId.isEmpty ||
          !profileIds.contains(primaryProfileId) ||
          !seenGroups.add(groupId)) {
        continue;
      }
      final seenTargets = <String>{};
      final targets = <ModelFallbackTarget>[];
      for (final target in group.fallbackTargets) {
        final targetId = target.targetProfileId.trim();
        if (targetId.isEmpty ||
            targetId == primaryProfileId ||
            !profileIds.contains(targetId)) {
          continue;
        }
        final modelOverride = target.modelOverride.trim();
        final key = '$targetId\n$modelOverride';
        if (!seenTargets.add(key)) continue;
        targets.add(target.copyWith(
          targetProfileId: targetId,
          modelOverride: modelOverride,
        ));
      }
      sanitized.add(group.copyWith(
        id: groupId,
        name: group.displayName,
        primaryProfileId: primaryProfileId,
        fallbackTargets: targets,
      ));
    }
    return sanitized;
  }

  Future<void> _persistModelGroups() {
    if (_cachedModelGroups.isEmpty) {
      return _prefs.remove(_keyModelGroups);
    }
    return _prefs.setString(
      _keyModelGroups,
      jsonEncode(_cachedModelGroups.map((group) => group.toJson()).toList()),
    );
  }

  Future<void> _persistActiveModelGroupId() {
    final id = _cachedActiveModelGroupId;
    if (id == null || id.isEmpty) {
      return _prefs.remove(_keyActiveModelGroupId);
    }
    return _prefs.setString(_keyActiveModelGroupId, id);
  }

  List<ModelGroup> _copyModelGroups(List<ModelGroup> groups) {
    return groups
        .map((group) => group.copyWith(
              fallbackTargets: group.fallbackTargets
                  .map((target) => target.copyWith())
                  .toList(),
            ))
        .toList();
  }

  List<ProviderProfile> get profiles {
    return _cachedProfiles.map((p) => p.copyWith()).toList();
  }

  set profiles(List<ProviderProfile> value) {
    unawaited(setProfiles(value).catchError((Object e) {
      debugPrint('Failed to set provider profiles: $e');
    }));
  }

  Future<void> setProfiles(List<ProviderProfile> value, {bool allowOverwriteCorrupted = false}) async {
    if (_profilesCorruptedOnLoad && !allowOverwriteCorrupted) {
      throw StateError('Refusing to overwrite corrupted provider profiles');
    }
    final prevCorrupted = _profilesCorruptedOnLoad;
    final previousProfiles = _copyProfiles(_cachedProfiles);
    final previousActiveProfileId = _cachedActiveProfileId;
    final previousModelGroups = _copyModelGroups(_cachedModelGroups);
    final previousActiveModelGroupId = _cachedActiveModelGroupId;
    _cachedProfiles = _sanitizeProviderFallbacks(value);
    if (!_cachedProfiles.any((p) => p.id == _cachedActiveProfileId)) {
      _cachedActiveProfileId = _cachedProfiles.first.id;
    }
    _cachedModelGroups = _sanitizeModelGroups(_cachedModelGroups);
    if (_cachedActiveModelGroupId != null && !_cachedModelGroups.any((g) => g.id == _cachedActiveModelGroupId)) {
      _cachedActiveModelGroupId = null;
    }
    try {
      _profilesCorruptedOnLoad = false;
      await _persistProfiles();
      await _prefs.setString(_keyActiveProfileId, _cachedActiveProfileId!);
      await _persistModelGroups();
      await _persistActiveModelGroupId();
    } catch (e) {
      _profilesCorruptedOnLoad = prevCorrupted;
      _cachedProfiles = previousProfiles;
      _cachedActiveProfileId = previousActiveProfileId;
      _cachedModelGroups = previousModelGroups;
      _cachedActiveModelGroupId = previousActiveModelGroupId;
      debugPrint('Reverted provider profiles after setProfiles failure: $e');
      rethrow;
    }
  }

  String? get activeProfileId {
    return _cachedActiveProfileId;
  }

  set activeProfileId(String? value) {
    unawaited(setActiveProfileId(value).catchError((Object e) {
      debugPrint('Failed to set active provider profile: $e');
    }));
  }

  Future<void> setActiveProfileId(String? value) async {
    final previousProfiles = _copyProfiles(_cachedProfiles);
    final previousActiveProfileId = _cachedActiveProfileId;

    if (value != null && _cachedProfiles.any((p) => p.id == value)) {
      _cachedActiveProfileId = value;
    } else if (_cachedProfiles.isNotEmpty) {
      _cachedActiveProfileId = _cachedProfiles.first.id;
    } else {
      _cachedProfiles = [ProviderProfile.defaults()];
      _cachedActiveProfileId = _cachedProfiles.first.id;
    }

    try {
      if (_cachedProfiles.length != previousProfiles.length ||
          previousProfiles.isEmpty) {
        await _persistProfiles();
      }
      if (_cachedActiveProfileId != null) {
        await _prefs.setString(_keyActiveProfileId, _cachedActiveProfileId!);
      } else {
        await _prefs.remove(_keyActiveProfileId);
      }
    } catch (e) {
      _cachedProfiles = previousProfiles;
      _cachedActiveProfileId = previousActiveProfileId;
      debugPrint('Reverted active provider profile after persist failure: $e');
      rethrow;
    }
  }

  ProviderProfile get activeProfile => _activeProfile.copyWith();

  List<ModelGroup> get modelGroups => _copyModelGroups(_cachedModelGroups);

  String? get activeModelGroupId => _cachedActiveModelGroupId;

  ModelGroup? modelGroupById(String? id) {
    final normalized = id?.trim();
    if (normalized == null || normalized.isEmpty) return null;
    for (final group in _cachedModelGroups) {
      if (group.id == normalized) {
        return group.copyWith(
          fallbackTargets:
              group.fallbackTargets.map((target) => target.copyWith()).toList(),
        );
      }
    }
    return null;
  }

  Future<void> setModelGroups(List<ModelGroup> value) async {
    final previousGroups = _copyModelGroups(_cachedModelGroups);
    final previousActiveModelGroupId = _cachedActiveModelGroupId;
    _cachedModelGroups = _sanitizeModelGroups(value);
    if (_cachedActiveModelGroupId != null &&
        !_cachedModelGroups
            .any((group) => group.id == _cachedActiveModelGroupId)) {
      _cachedActiveModelGroupId = null;
    }
    try {
      await _persistModelGroups();
      await _persistActiveModelGroupId();
    } catch (e) {
      _cachedModelGroups = previousGroups;
      _cachedActiveModelGroupId = previousActiveModelGroupId;
      debugPrint('Reverted model groups after persist failure: $e');
      rethrow;
    }
  }

  Future<void> setActiveModelGroupId(String? value) async {
    final previousActiveModelGroupId = _cachedActiveModelGroupId;
    final normalized = value?.trim();
    if (normalized != null &&
        normalized.isNotEmpty &&
        _cachedModelGroups.any((group) => group.id == normalized)) {
      _cachedActiveModelGroupId = normalized;
    } else {
      _cachedActiveModelGroupId = null;
    }
    try {
      await _persistActiveModelGroupId();
    } catch (e) {
      _cachedActiveModelGroupId = previousActiveModelGroupId;
      debugPrint('Reverted active model group after persist failure: $e');
      rethrow;
    }
  }

  Future<void> updateActiveProfile(ProviderProfile profile) async {
    final previousProfiles = _copyProfiles(_cachedProfiles);
    final previousActiveProfileId = _cachedActiveProfileId;
    final index = _activeProfileIndex();
    if (index < 0) {
      throw StateError('PreferencesService has no provider profiles');
    }
    _cachedProfiles[index] = profile.copyWith(id: _cachedProfiles[index].id);
    _cachedProfiles = _sanitizeProviderFallbacks(_cachedProfiles);

    try {
      await _persistProfiles();
    } catch (e) {
      _cachedProfiles = previousProfiles;
      _cachedActiveProfileId = previousActiveProfileId;
      debugPrint('Reverted active provider profile after update failure: $e');
      rethrow;
    }
  }

  String? get apiKey {
    final value = _activeProfile.apiKey.trim();
    return value.isEmpty ? null : value;
  }

  set apiKey(String? v) {
    _replaceActiveProfile(_activeProfile.copyWith(apiKey: v ?? ''));
  }

  String? get apiFormat => _activeProfile.apiFormat;
  set apiFormat(String? v) => _replaceActiveProfile(
      _activeProfile.copyWith(apiFormat: v ?? 'anthropic'));

  String? get baseUrl {
    final value = _activeProfile.baseUrl.trim();
    return value.isEmpty ? null : value;
  }

  set baseUrl(String? v) => _replaceActiveProfile(
        _activeProfile.copyWith(baseUrl: v ?? ''),
      );

  String? get model {
    final value = _activeProfile.model.trim();
    return value.isEmpty ? null : value;
  }

  set model(String? v) => _replaceActiveProfile(
        _activeProfile.copyWith(model: v ?? ''),
      );

  int? get maxTokens => _activeProfile.maxTokens;
  set maxTokens(int? v) => _replaceActiveProfile(
        _activeProfile.copyWith(maxTokens: v),
      );

  String? get systemPrompt => _prefs.getString(_keySystemPrompt);
  set systemPrompt(String? v) => v != null
      ? _prefs.setString(_keySystemPrompt, v)
      : _prefs.remove(_keySystemPrompt);

  List<PromptProfile> get promptProfiles {
    final raw = _prefs.getString(_keyPromptProfiles);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final profiles = decoded
          .whereType<Map>()
          .map((item) => PromptProfile.fromJson(
                Map<String, dynamic>.from(item),
              ))
          .toList();
      profiles.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      return profiles;
    } catch (_) {
      return const [];
    }
  }

  Future<PromptProfile> savePromptProfile({
    String? id,
    required String name,
    required String systemPrompt,
  }) async {
    final trimmedName = name.trim();
    final trimmedPrompt = systemPrompt.trim();
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Prompt profile name is empty');
    }
    if (trimmedPrompt.isEmpty) {
      throw ArgumentError.value(
        systemPrompt,
        'systemPrompt',
        'Prompt profile prompt is empty',
      );
    }

    final existing = promptProfiles;
    final now = DateTime.now();
    final existingIndex =
        id == null ? -1 : existing.indexWhere((profile) => profile.id == id);
    final profile = existingIndex >= 0
        ? existing[existingIndex].copyWith(
            name: trimmedName,
            systemPrompt: trimmedPrompt,
            updatedAt: now,
          )
        : PromptProfile(
            id: id?.trim().isNotEmpty == true ? id!.trim() : const Uuid().v4(),
            name: trimmedName,
            systemPrompt: trimmedPrompt,
            createdAt: now,
            updatedAt: now,
          );
    final next = List<PromptProfile>.from(existing);
    if (existingIndex >= 0) {
      next[existingIndex] = profile;
    } else {
      next.insert(0, profile);
    }
    await _savePromptProfiles(next);
    return profile;
  }

  Future<void> deletePromptProfile(String id) async {
    final next = promptProfiles.where((profile) => profile.id != id).toList();
    await _savePromptProfiles(next);
  }

  Future<({int imported, int skipped})> importPromptProfiles(
    List<PromptProfile> importedProfiles,
    ConflictResolution resolution,
  ) async {
    final existing = promptProfiles;
    final existingIds = existing.map((profile) => profile.id).toSet();
    final seenImportedIds = <String>{};
    var imported = 0;
    var skipped = 0;

    switch (resolution) {
      case ConflictResolution.replace:
        final next = <PromptProfile>[];
        for (final profile in importedProfiles) {
          if (!seenImportedIds.add(profile.id)) {
            skipped++;
            continue;
          }
          next.add(profile);
          imported++;
        }
        await _savePromptProfiles(next);
      case ConflictResolution.merge:
      case ConflictResolution.skip:
        final merged = List<PromptProfile>.from(existing);
        for (final profile in importedProfiles) {
          if (!seenImportedIds.add(profile.id) ||
              existingIds.contains(profile.id)) {
            skipped++;
            continue;
          }
          merged.add(profile);
          imported++;
        }
        await _savePromptProfiles(merged);
    }

    return (imported: imported, skipped: skipped);
  }

  Future<void> _savePromptProfiles(List<PromptProfile> profiles) {
    return _prefs.setString(
      _keyPromptProfiles,
      jsonEncode(profiles.map((profile) => profile.toJson()).toList()),
    );
  }

  // ── Workspaces ───────────────────────────────────────────────────────
  //
  // A workspace is a named view of the agent's local tree. The default one is
  // created on first read so an install that predates workspaces keeps working
  // without touching any session.

  /// Every persisted workspace, default first when present.
  List<WorkspaceMetadata> get workspaces =>
      List.unmodifiable(_cachedWorkspaces);

  /// The workspace a new session and the file browser start from. Never null
  /// once [init] ran: a missing or dangling id falls back to the default.
  WorkspaceMetadata get activeWorkspace {
    final activeId = _cachedActiveWorkspaceId;
    for (final workspace in _cachedWorkspaces) {
      if (workspace.id == activeId) return workspace;
    }
    for (final workspace in _cachedWorkspaces) {
      if (workspace.isDefault) return workspace;
    }
    return _cachedWorkspaces.isNotEmpty
        ? _cachedWorkspaces.first
        : WorkspaceMetadata.defaultWorkspace();
  }

  String? get activeWorkspaceId => activeWorkspace.id;

  WorkspaceMetadata? workspaceById(String? id) {
    if (id == null || id.isEmpty) return null;
    for (final workspace in _cachedWorkspaces) {
      if (workspace.id == id) return workspace;
    }
    return null;
  }

  /// The workspace a session belongs to: its own attachment, else the active
  /// one. Persisted sessions that predate workspaces fall back cleanly.
  WorkspaceMetadata workspaceForSession(String? workspaceId) =>
      workspaceById(workspaceId) ?? activeWorkspace;

  /// Creates or updates a workspace. Names are trimmed and bounded; ids must
  /// already be valid (the caller owns id generation).
  Future<WorkspaceMetadata> saveWorkspace({
    required String id,
    required String name,
    String rootPath = kDefaultWorkspaceRoot,
  }) async {
    final validName = WorkspaceMetadata.validateName(name) ?? '工作区';
    final validRoot =
        WorkspaceMetadata.validateRootPath(rootPath) ?? kDefaultWorkspaceRoot;
    final existing = workspaceById(id);
    final workspace = existing == null
        ? WorkspaceMetadata(
            id: id,
            name: validName,
            rootPath: validRoot,
          )
        : WorkspaceMetadata(
            id: existing.id,
            name: validName,
            rootPath: validRoot,
            createdAt: existing.createdAt,
            attributes: existing.attributes,
          );
    final updated = [
      for (final item in _cachedWorkspaces)
        if (item.id != workspace.id) item,
      workspace,
    ];
    await _persistWorkspaces(updated);
    return workspace;
  }

  Future<void> setActiveWorkspace(String id) async {
    if (workspaceById(id) == null) return;
    _cachedActiveWorkspaceId = id;
    await _prefs.setString(_keyActiveWorkspaceId, id);
  }

  /// Removes a workspace. The default workspace cannot be removed, and removing
  /// the active one falls back to the default. Sessions keep their stored id,
  /// so [workspaceForSession] resolves them to the active workspace instead of
  /// losing context.
  Future<bool> deleteWorkspace(String id) async {
    final workspace = workspaceById(id);
    if (workspace == null) return false;
    if (workspace.isDefault) return false;
    final remaining = _cachedWorkspaces
        .where((item) => item.id != id)
        .toList(growable: false);
    if (remaining.isEmpty) return false;
    await _persistWorkspaces(remaining);
    if (_cachedActiveWorkspaceId == id) {
      final fallback = remaining.firstWhere(
        (item) => item.isDefault,
        orElse: () => remaining.first,
      );
      await setActiveWorkspace(fallback.id);
    }
    return true;
  }

  Future<void> _persistWorkspaces(List<WorkspaceMetadata> workspaces) async {
    final withDefault = _ensureDefaultWorkspace(workspaces);
    _cachedWorkspaces = List.unmodifiable(withDefault);
    await _prefs.setString(
      _keyWorkspaces,
      jsonEncode(withDefault.map((item) => item.toJson()).toList()),
    );
  }

  List<WorkspaceMetadata> _ensureDefaultWorkspace(
    List<WorkspaceMetadata> workspaces,
  ) {
    if (workspaces.any((item) => item.isDefault)) return workspaces;
    return [WorkspaceMetadata.defaultWorkspace(), ...workspaces];
  }

  Future<void> _loadWorkspaces() async {
    final raw = _prefs.getString(_keyWorkspaces);
    final parsed = <WorkspaceMetadata>[];
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final seen = <String>{};
          for (final entry in decoded) {
            final workspace = WorkspaceMetadata.tryFromJson(entry);
            if (workspace == null) continue;
            if (!seen.add(workspace.id)) continue;
            parsed.add(workspace);
          }
        }
      } catch (_) {
        // A corrupt list is replaced by the default workspace below.
        parsed.clear();
      }
    }
    final workspaces = _ensureDefaultWorkspace(parsed);
    _cachedWorkspaces = List.unmodifiable(workspaces);
    if (raw == null || parsed.isEmpty) {
      await _prefs.setString(
        _keyWorkspaces,
        jsonEncode(workspaces.map((item) => item.toJson()).toList()),
      );
    } else if (parsed.length != workspaces.length) {
      await _prefs.setString(
        _keyWorkspaces,
        jsonEncode(workspaces.map((item) => item.toJson()).toList()),
      );
    }
    final storedActive = _prefs.getString(_keyActiveWorkspaceId);
    final active = workspaces.any((item) => item.id == storedActive)
        ? storedActive
        : workspaces.first.id;
    _cachedActiveWorkspaceId = active;
    if (active != storedActive) {
      await _prefs.setString(_keyActiveWorkspaceId, active!);
    }
  }

  int get thinkingBudget => _activeProfile.thinkingBudget;
  set thinkingBudget(int v) => _replaceActiveProfile(
        _activeProfile.copyWith(thinkingBudget: v),
      );

  int get contextLength => _prefs.getInt(_keyContextLength) ?? 100000;
  set contextLength(int v) => _prefs.setInt(_keyContextLength, v);

  int get contextTokenBudget {
    final stored = _prefs.getInt(_keyContextTokenBudget);
    if (stored != null) {
      final normalized = _normalizeContextTokenBudget(stored);
      if (normalized != stored) {
        _prefs.setInt(_keyContextTokenBudget, normalized);
      }
      return normalized;
    }
    final legacy = _prefs.getInt(_keyContextLength);
    if (legacy == null) return AppConstants.defaultContextTokenBudget;
    final migrated = _normalizeContextTokenBudget(legacy ~/ 3);
    _prefs.setInt(_keyContextTokenBudget, migrated);
    return migrated;
  }

  set contextTokenBudget(int v) =>
      _prefs.setInt(_keyContextTokenBudget, _normalizeContextTokenBudget(v));

  static int _normalizeContextTokenBudget(int value) {
    var nearest = _validContextTokenBudgets.first;
    var nearestDistance = (value - nearest).abs();
    for (final budget in _validContextTokenBudgets.skip(1)) {
      final distance = (value - budget).abs();
      if (distance < nearestDistance) {
        nearest = budget;
        nearestDistance = distance;
      }
    }
    return nearest;
  }

  bool get autoCompact => _prefs.getBool(_keyAutoCompact) ?? true;
  set autoCompact(bool v) => _prefs.setBool(_keyAutoCompact, v);

  double get temperature => _activeProfile.temperature;
  set temperature(double v) => _replaceActiveProfile(
        _activeProfile.copyWith(temperature: v),
      );

  Map<String, String> get envVars {
    return Map<String, String>.from(_cachedEnvVars);
  }

  set envVars(Map<String, String> vars) {
    _cachedEnvVars = Map<String, String>.from(vars);
    if (_initialized) {
      _prefs.remove(_keyEnvVars).catchError((e) {
        debugPrint('Failed to remove plaintext environment variables: $e');
        return false;
      });
    }
    if (_cachedEnvVars.isEmpty) {
      _secureStorage.delete(key: _keyEnvVars).catchError((e) {
        debugPrint('Failed to delete environment variables: $e');
      });
    } else {
      _secureStorage
          .write(
        key: _keyEnvVars,
        value: jsonEncode(_cachedEnvVars),
      )
          .catchError((e) {
        debugPrint('Failed to persist environment variables: $e');
      });
    }
  }

  Map<String, String> _decodeEnvVars(String? json) {
    if (json == null || json.isEmpty) return {};
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return {};
      return decoded.map<String, String>(
        (key, value) => MapEntry(key.toString(), value?.toString() ?? ''),
      );
    } catch (_) {
      return {};
    }
  }

  // 'system' | 'light' | 'dark'
  String get themeMode => _prefs.getString(_keyDarkMode) ?? 'system';
  set themeMode(String v) => _prefs.setString(_keyDarkMode, v);

  // 'mist_blue' | 'graphite'
  String get themeAccent {
    final raw = _prefs.getString(_keyThemeAccent);
    return raw == themeAccentGraphite ? themeAccentGraphite : themeAccentMistBlue;
  }

  set themeAccent(String v) {
    final normalized =
        v == themeAccentGraphite ? themeAccentGraphite : themeAccentMistBlue;
    _prefs.setString(_keyThemeAccent, normalized);
  }

  // 0.8 = small, 1.0 = default, 1.2 = large, 1.4 = extra large
  double get fontScale => _prefs.getDouble(_keyFontSize) ?? 1.0;
  set fontScale(double v) => _prefs.setDouble(_keyFontSize, v);

  bool get notifyOnComplete => _prefs.getBool(_keyNotifyOnComplete) ?? true;
  set notifyOnComplete(bool v) => _prefs.setBool(_keyNotifyOnComplete, v);

  bool get privacyMode => _prefs.getBool(_keyPrivacyMode) ?? true;
  set privacyMode(bool v) => _prefs.setBool(_keyPrivacyMode, v);

  bool get developerMode =>
      _initialized ? (_prefs.getBool(_keyDeveloperMode) ?? false) : false;
  set developerMode(bool v) => _prefs.setBool(_keyDeveloperMode, v);

  bool get floatingAssistEnabled =>
      _initialized ? (_prefs.getBool(_keyFloatingAssistEnabled) ?? false) : false;
  set floatingAssistEnabled(bool v) =>
      _prefs.setBool(_keyFloatingAssistEnabled, v);

  int get agentMaxIterations =>
      (_prefs.getInt(_keyAgentMaxIterations) ?? defaultAgentMaxIterations)
          .clamp(1, maxAgentMaxIterations)
          .toInt();
  set agentMaxIterations(int v) => _prefs.setInt(
        _keyAgentMaxIterations,
        v.clamp(1, maxAgentMaxIterations).toInt(),
      );

  int get maxConcurrentAgents =>
      (_prefs.getInt(_keyMaxConcurrentAgents) ?? defaultMaxConcurrentAgents)
          .clamp(1, maxMaxConcurrentAgents)
          .toInt();
  set maxConcurrentAgents(int v) => _prefs.setInt(
        _keyMaxConcurrentAgents,
        v.clamp(1, maxMaxConcurrentAgents).toInt(),
      );

  bool get allowPhoneCall =>
      _initialized ? (_prefs.getBool(_keyAllowPhoneCall) ?? false) : false;
  set allowPhoneCall(bool v) => _prefs.setBool(_keyAllowPhoneCall, v);

  bool get allowSms =>
      _initialized ? (_prefs.getBool(_keyAllowSms) ?? false) : false;
  set allowSms(bool v) => _prefs.setBool(_keyAllowSms, v);

  bool get anthropicPromptCacheEnabled => _initialized
      ? (_prefs.getBool(_keyAnthropicPromptCacheEnabled) ?? true)
      : PromptCacheSettings.anthropicPromptCacheEnabled;
  set anthropicPromptCacheEnabled(bool v) {
    PromptCacheSettings.setAnthropicPromptCacheEnabledForProcess(v);
    _prefs.setBool(_keyAnthropicPromptCacheEnabled, v);
  }

  bool get memoryEnabled =>
      _initialized ? (_prefs.getBool(_keyMemoryEnabled) ?? true) : true;
  set memoryEnabled(bool v) => _prefs.setBool(_keyMemoryEnabled, v);

  String get toolApprovalPolicy {
    return normalizeToolApprovalPolicy(
        _prefs.getString(_keyToolApprovalPolicy));
  }

  set toolApprovalPolicy(String v) {
    _prefs.setString(_keyToolApprovalPolicy, normalizeToolApprovalPolicy(v));
  }

  Set<String> get deniedToolNames {
    final values = _prefs.getStringList(_keyDeniedToolNames) ?? const [];
    return values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet();
  }

  set deniedToolNames(Set<String> values) {
    final normalized = values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    _prefs.setStringList(_keyDeniedToolNames, normalized);
  }

  List<String> get bashCommandDenyPatterns {
    final values =
        _prefs.getStringList(_keyBashCommandDenyPatterns) ?? const [];
    return values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }

  set bashCommandDenyPatterns(List<String> values) {
    _prefs.setStringList(
      _keyBashCommandDenyPatterns,
      values
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toList(growable: false),
    );
  }

  /// Safe shell command prefixes explicitly allowed by the user (e.g. `git`,
  /// `ls`, `python3`). Always evaluated *after* deny patterns and only for
  /// single simple commands without shell chaining/redirection operators.
  List<String> get bashCommandAllowPrefixes {
    if (!_initialized) return const [];
    final values =
        _prefs.getStringList(_keyBashCommandAllowPrefixes) ?? const [];
    return values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList(growable: false);
  }

  set bashCommandAllowPrefixes(List<String> values) {
    if (!_initialized) return;
    final normalized = values
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet()
        .toList()
      ..sort();
    _prefs.setStringList(_keyBashCommandAllowPrefixes, normalized);
  }

  /// Optional lightweight auxiliary model used for background session titles
  /// and context summarization so cheap housekeeping doesn't burn primary quota.
  String? get auxModel {
    if (!_initialized) return null;
    final v = _prefs.getString(_keyAuxModel)?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  set auxModel(String? model) {
    if (!_initialized) return;
    final trimmed = model?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _prefs.remove(_keyAuxModel);
    } else {
      _prefs.setString(_keyAuxModel, trimmed);
    }
  }

  /// Ordered backup model IDs tried sequentially when the primary model fails
  /// due to rate limits (429), server errors (5xx), or transient timeouts.
  List<String> get fallbackModels {
    if (!_initialized) return const [];
    final raw = _prefs.getStringList(_keyFallbackModels) ?? const [];
    final seen = <String>{};
    final out = <String>[];
    for (final item in raw) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(trimmed);
      }
    }
    return List.unmodifiable(out);
  }

  set fallbackModels(List<String> models) {
    if (!_initialized) return;
    final seen = <String>{};
    final out = <String>[];
    for (final item in models) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(trimmed);
      }
    }
    if (out.isEmpty) {
      _prefs.remove(_keyFallbackModels);
    } else {
      _prefs.setStringList(_keyFallbackModels, out);
    }
  }

  /// Hands-free voice conversation mode: recognized speech auto-submits and
  /// completed assistant replies are read aloud automatically.
  bool get voiceConversationMode => _initialized
      ? (_prefs.getBool(_keyVoiceConversationMode) ?? false)
      : false;

  set voiceConversationMode(bool v) {
    if (_initialized) _prefs.setBool(_keyVoiceConversationMode, v);
  }

  /// Opt-in mounting of Android shared storage (`/sdcard`) into PRoot.
  /// Strictly off by default so agent bash cannot touch shared storage unless
  /// the user explicitly turns it on in Settings and grants OS permission.
  bool get mountSharedStorage => _initialized
      ? (_prefs.getBool(_keyMountSharedStorage) ?? false)
      : false;

  set mountSharedStorage(bool v) {
    if (_initialized) _prefs.setBool(_keyMountSharedStorage, v);
  }

  static const List<String> defaultQuickPromptTemplates = [
    '请用要点总结上面的内容',
    '检查当前工作区的 git diff 并指出潜在问题',
    '翻译成自然地道的英文：',
    '查看我今天的日程并整理待办优先级',
  ];

  /// User-editable quick prompt snippets appended to the chat composer (never
  /// auto-submitted so the user can review or add context first).
  List<String> get quickPromptTemplates {
    if (!_initialized) return defaultQuickPromptTemplates;
    final stored = _prefs.getStringList(_keyQuickPromptTemplates);
    if (stored == null) return defaultQuickPromptTemplates;
    return List.unmodifiable(
      stored.map((e) => e.trim()).where((e) => e.isNotEmpty),
    );
  }

  set quickPromptTemplates(List<String> templates) {
    if (!_initialized) return;
    final cleaned = templates
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    _prefs.setStringList(_keyQuickPromptTemplates, cleaned);
  }

  static String normalizeToolApprovalPolicy(String? value) {
    return switch (value) {
      toolApprovalAlways => toolApprovalAlways,
      toolApprovalAuto => toolApprovalAuto,
      toolApprovalSandboxAuto => toolApprovalSandboxAuto,
      toolApprovalSessionFirst => toolApprovalSessionFirst,
      _ => defaultToolApprovalPolicy,
    };
  }

  double get dualPaneSidebarWidth {
    final value = _prefs.getDouble(_keyDualPaneSidebarWidth);
    if (value == null || !value.isFinite) return defaultDualPaneSidebarWidth;
    return value.clamp(200.0, 2000.0).toDouble();
  }

  set dualPaneSidebarWidth(double value) {
    if (!value.isFinite) return;
    _prefs.setDouble(
      _keyDualPaneSidebarWidth,
      value.clamp(200.0, 2000.0).toDouble(),
    );
  }

  double? get terminalFontSize {
    final value = _prefs.getDouble(_keyTerminalFontSize);
    if (value == null || !value.isFinite) return null;
    return value.clamp(12.0, 18.0).toDouble();
  }

  set terminalFontSize(double? value) {
    if (value == null || !value.isFinite) {
      _prefs.remove(_keyTerminalFontSize);
      return;
    }
    _prefs.setDouble(
      _keyTerminalFontSize,
      value.clamp(12.0, 18.0).toDouble(),
    );
  }

  /// Opt-in toggle for Android Accessibility Service UI automation (`android_ui`).
  bool get allowAccessibilityUi =>
      _initialized ? (_prefs.getBool(_keyAllowAccessibilityUi) ?? false) : false;
  set allowAccessibilityUi(bool v) {
    if (_initialized) _prefs.setBool(_keyAllowAccessibilityUi, v);
  }

  /// Skill IDs explicitly disabled by the user. Skills are enabled by default
  /// once discovered in bundled or workspace SKILL.md directories.
  Set<String> get disabledSkills {
    if (!_initialized) return const {};
    final raw = _prefs.get(_keyDisabledSkills);
    if (raw is List) {
      return raw
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toSet();
    }
    if (raw is String) {
      return _parseLegacyDisabledSkillsString(raw).toSet();
    }
    return const {};
  }

  set disabledSkills(Set<String> ids) {
    if (!_initialized) return;
    final sorted = ids.map((s) => s.trim()).where((s) => s.isNotEmpty).toList()
      ..sort();
    _prefs.setStringList(_keyDisabledSkills, sorted);
  }

  // ── Multimodal Media Models (reuses ProviderProfile credentials) ────

  /// Optional provider profile ID whose Base URL + API Key are reused for
  /// image/TTS/STT/video generation. Null means auto-select the active or
  /// first OpenAI-compatible profile with an API key.
  String? get mediaProfileId {
    if (!_initialized) return null;
    final v = _prefs.getString(_keyMediaProfileId)?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  set mediaProfileId(String? id) {
    if (!_initialized) return;
    final trimmed = id?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _prefs.remove(_keyMediaProfileId);
    } else {
      _prefs.setString(_keyMediaProfileId, trimmed);
    }
  }

  List<String> _readMediaModelList(String listKey, String defaultKey) {
    if (!_initialized) return const [];
    final defaultModel = (_prefs.getString(defaultKey) ?? '').trim();
    final stored = _prefs.getStringList(listKey) ?? const [];
    final seen = <String>{};
    final result = <String>[];
    if (defaultModel.isNotEmpty && seen.add(defaultModel)) {
      result.add(defaultModel);
    }
    for (final raw in stored) {
      final id = raw.trim();
      if (id.isNotEmpty && seen.add(id)) {
        result.add(id);
      }
    }
    return List<String>.unmodifiable(result);
  }

  void _writeMediaModelList(
    String listKey,
    String defaultKey,
    List<String> models, {
    String? preferredDefault,
  }) {
    if (!_initialized) return;
    final seen = <String>{};
    final cleaned = <String>[];
    final pref = preferredDefault?.trim();
    if (pref != null && pref.isNotEmpty && seen.add(pref)) {
      cleaned.add(pref);
    }
    for (final raw in models) {
      final id = raw.trim();
      if (id.isNotEmpty && seen.add(id)) {
        cleaned.add(id);
      }
    }
    if (cleaned.isEmpty) {
      _prefs.remove(listKey);
      _prefs.setString(defaultKey, '');
    } else {
      _prefs.setStringList(listKey, cleaned);
      _prefs.setString(defaultKey, cleaned.first);
    }
  }

  void _setDefaultMediaModel(String listKey, String defaultKey, String value) {
    if (!_initialized) return;
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      _prefs.remove(listKey);
      _prefs.setString(defaultKey, '');
      return;
    }
    final existing = _readMediaModelList(listKey, defaultKey);
    _writeMediaModelList(
      listKey,
      defaultKey,
      existing,
      preferredDefault: trimmed,
    );
  }

  /// Primary (default) image generation model, or empty if disabled.
  String get imageGenModel {
    final list = imageGenModels;
    return list.isEmpty ? '' : list.first;
  }

  set imageGenModel(String v) =>
      _setDefaultMediaModel(_keyImageGenModels, _keyImageGenModel, v);

  /// Ordered image generation models (first = default, rest = fallbacks).
  List<String> get imageGenModels =>
      _readMediaModelList(_keyImageGenModels, _keyImageGenModel);

  set imageGenModels(List<String> models) =>
      _writeMediaModelList(_keyImageGenModels, _keyImageGenModel, models);

  /// Primary (default) TTS model, or empty if disabled.
  String get ttsModel {
    final list = ttsModels;
    return list.isEmpty ? '' : list.first;
  }

  set ttsModel(String v) =>
      _setDefaultMediaModel(_keyTtsModels, _keyTtsModel, v);

  /// Ordered TTS models (first = default, rest = fallbacks).
  List<String> get ttsModels =>
      _readMediaModelList(_keyTtsModels, _keyTtsModel);

  set ttsModels(List<String> models) =>
      _writeMediaModelList(_keyTtsModels, _keyTtsModel, models);

  /// Primary (default) STT model, or empty if disabled.
  String get sttModel {
    final list = sttModels;
    return list.isEmpty ? '' : list.first;
  }

  set sttModel(String v) =>
      _setDefaultMediaModel(_keySttModels, _keySttModel, v);

  /// Ordered STT models (first = default, rest = fallbacks).
  List<String> get sttModels =>
      _readMediaModelList(_keySttModels, _keySttModel);

  set sttModels(List<String> models) =>
      _writeMediaModelList(_keySttModels, _keySttModel, models);

  /// Primary (default) video generation model, or empty if disabled.
  String get videoGenModel {
    final list = videoGenModels;
    return list.isEmpty ? '' : list.first;
  }

  set videoGenModel(String v) =>
      _setDefaultMediaModel(_keyVideoGenModels, _keyVideoGenModel, v);

  /// Ordered video generation models (first = default, rest = fallbacks).
  List<String> get videoGenModels =>
      _readMediaModelList(_keyVideoGenModels, _keyVideoGenModel);

  set videoGenModels(List<String> models) =>
      _writeMediaModelList(_keyVideoGenModels, _keyVideoGenModel, models);

  /// Resolves the provider profile supplying Base URL + API Key for media tools.
  ProviderProfile? resolveMediaProfile() {
    final preferredId = mediaProfileId;
    if (preferredId != null) {
      for (final p in _cachedProfiles) {
        if (p.id == preferredId) return p.copyWith();
      }
    }
    bool usable(ProviderProfile p) =>
        p.apiKey.trim().isNotEmpty && p.supportsOpenAiCompatibleApis;
    final active = _activeProfile;
    if (usable(active) && active.apiFormat == ProviderProfile.openaiFormat) {
      return active.copyWith();
    }
    for (final p in _cachedProfiles) {
      if (usable(p) && p.apiFormat == ProviderProfile.openaiFormat) {
        return p.copyWith();
      }
    }
    if (usable(active)) return active.copyWith();
    for (final p in _cachedProfiles) {
      if (usable(p)) return p.copyWith();
    }
    return null;
  }

  /// Whether the non-secret settings have been initialized on this install.
  ///
  /// Android backup excludes `FlutterSharedPreferences.xml`, so an absent
  /// marker after a restore is what tells `SettingsBackupMirror` to import the
  /// allowlisted snapshot exactly once.
  bool get settingsInitialized =>
      _prefs.getBool(_keySettingsInitialized) ?? false;

  bool get setupComplete =>
      _initialized ? (_prefs.getBool(_keySettingsInitialized) ?? false) : false;
  set setupComplete(bool v) {
    if (_initialized) _prefs.setBool(_keySettingsInitialized, v);
  }

  /// Marks the non-secret settings as initialized on this install.
  ///
  /// The mirror awaits this only after every restored write succeeded, so an
  /// interrupted restore is retried on the next launch instead of being
  /// silently skipped.
  Future<void> markSettingsInitialized() async {
    await _prefs.setBool(_keySettingsInitialized, true);
  }

  /// Non-secret identity metadata for every provider profile.
  ///
  /// A restored device has no credential-bearing profile, but model groups and
  /// the active selection reference profile IDs. The mirror keeps only the
  /// identity and display metadata needed to rebuild a keyless placeholder;
  /// the API key, base URL and capability overrides never leave the encrypted
  /// store.
  List<Map<String, dynamic>> exportProfileMetadata() {
    return _cachedProfiles
        .map((profile) => {
              'id': profile.id,
              'name': profile.name,
              'apiFormat': profile.apiFormat,
              'model': profile.model,
              'maxTokens': profile.maxTokens,
              'thinkingBudget': profile.thinkingBudget,
              'temperature': profile.temperature,
              if (profile.fallbackTargets.isNotEmpty)
                'fallbackTargets': profile.fallbackTargets
                    .map((target) => target.toJson())
                    .toList(),
            })
        .toList();
  }

  /// Adds a keyless placeholder for every restored profile ID that is missing
  /// locally, so restored model groups still resolve. Existing profiles are
  /// never modified. Await the persistence before restoring settings.
  Future<int> restoreProfilePlaceholders(
    List<Map<String, dynamic>> metadata,
  ) async {
    if (metadata.isEmpty) return 0;
    final previousProfiles = _copyProfiles(_cachedProfiles);
    final previousActiveProfileId = _cachedActiveProfileId;
    final next = _copyProfiles(_cachedProfiles);
    final existingIds = next.map((profile) => profile.id).toSet();
    var added = 0;
    for (final raw in metadata) {
      final id = raw['id']?.toString().trim();
      if (id == null || id.isEmpty || !existingIds.add(id)) continue;
      try {
        // Explicit allowlist: fromJson only ever sees these fields, so a
        // tampered mirror file cannot smuggle a key or base URL back in.
        next.add(ProviderProfile.fromJson({
          'id': id,
          'name': raw['name'],
          'apiFormat': raw['apiFormat'],
          'model': raw['model'],
          'maxTokens': raw['maxTokens'],
          'thinkingBudget': raw['thinkingBudget'],
          'temperature': raw['temperature'],
          if (raw['fallbackTargets'] != null)
            'fallbackTargets': raw['fallbackTargets'],
        }));
        added++;
      } catch (error) {
        debugPrint('Skipped an unreadable restored provider profile: $error');
      }
    }
    if (added == 0) return 0;
    try {
      _cachedProfiles = _sanitizeProviderFallbacks(next);
      await _persistProfiles();
    } catch (error) {
      _cachedProfiles = previousProfiles;
      _cachedActiveProfileId = previousActiveProfileId;
      debugPrint('Reverted restored provider placeholders: $error');
      rethrow;
    }
    return added;
  }

  /// Restores one allowlisted mirror snapshot: profile placeholders first, then
  /// the settings that reference them. Every write is awaited; the caller must
  /// write the fresh-restore marker only after this future completes.
  Future<void> restoreFromMirror({
    required Map<String, dynamic> settings,
    required List<Map<String, dynamic>> providerProfiles,
  }) async {
    await restoreProfilePlaceholders(providerProfiles);
    await importAllSettings(settings);
  }

  Map<String, dynamic> exportAllSettings() {
    return {
      'activeProfileId': activeProfileId,
      'activeModelGroupId': activeModelGroupId,
      'modelGroups': modelGroups.map((group) => group.toJson()).toList(),
      'systemPrompt': _prefs.getString(_keySystemPrompt),
      'themeMode': themeMode,
      'themeAccent': themeAccent,
      'fontScale': fontScale,
      'contextLength': contextLength,
      'contextTokenBudget': contextTokenBudget,
      'autoCompact': autoCompact,
      'agentMaxIterations': agentMaxIterations,
      'maxConcurrentAgents': maxConcurrentAgents,
      'toolApprovalPolicy': toolApprovalPolicy,
      'notifyOnComplete': notifyOnComplete,
      'privacyMode': privacyMode,
      'allowPhoneCall': allowPhoneCall,
      'allowSms': allowSms,
      'anthropicPromptCacheEnabled': anthropicPromptCacheEnabled,
      'memoryEnabled': memoryEnabled,
      'deniedToolNames': deniedToolNames.toList()..sort(),
      'bashCommandDenyPatterns': bashCommandDenyPatterns,
      'bashCommandAllowPrefixes': bashCommandAllowPrefixes,
      'auxModel': auxModel,
      'fallbackModels': fallbackModels,
      'mountSharedStorage': mountSharedStorage,
      'voiceConversationMode': voiceConversationMode,
      'quickPromptTemplates': quickPromptTemplates,
      'mediaProfileId': mediaProfileId,
      'imageGenModels': imageGenModels,
      'ttsModels': ttsModels,
      'sttModels': sttModels,
      'videoGenModels': videoGenModels,
      'allowAccessibilityUi': allowAccessibilityUi,
      'temperature': temperature,
    };
  }

  Future<void> importAllSettings(Map<String, dynamic> settings) async {
    if (settings.containsKey('systemPrompt')) {
      final value = settings['systemPrompt'];
      if (value is String) {
        systemPrompt = value;
      } else if (value == null) {
        systemPrompt = null;
      }
    }
    if (settings['themeMode'] is String) {
      themeMode = settings['themeMode'] as String;
    }
    if (settings['themeAccent'] is String) {
      themeAccent = settings['themeAccent'] as String;
    }
    final importedFontScale = _finiteDouble(settings['fontScale']);
    if (importedFontScale != null) fontScale = importedFontScale;

    final importedContextTokenBudget =
        _intValue(settings['contextTokenBudget']);
    if (importedContextTokenBudget != null) {
      contextTokenBudget = importedContextTokenBudget;
    } else {
      final importedContextLength = _intValue(settings['contextLength']);
      if (importedContextLength != null) {
        contextLength = importedContextLength;
        contextTokenBudget = importedContextLength ~/ 3;
      }
    }

    if (settings['autoCompact'] is bool) {
      autoCompact = settings['autoCompact'] as bool;
    }
    final importedAgentMaxIterations =
        _intValue(settings['agentMaxIterations']);
    if (importedAgentMaxIterations != null) {
      agentMaxIterations = importedAgentMaxIterations;
    }
    final importedMaxConcurrentAgents =
        _intValue(settings['maxConcurrentAgents']);
    if (importedMaxConcurrentAgents != null) {
      maxConcurrentAgents = importedMaxConcurrentAgents;
    }
    if (settings['toolApprovalPolicy'] is String) {
      toolApprovalPolicy = settings['toolApprovalPolicy'] as String;
    }
    if (settings['notifyOnComplete'] is bool) {
      notifyOnComplete = settings['notifyOnComplete'] as bool;
    }
    if (settings['privacyMode'] is bool) {
      privacyMode = settings['privacyMode'] as bool;
    }
    if (settings['allowPhoneCall'] is bool) {
      allowPhoneCall = settings['allowPhoneCall'] as bool;
    }
    if (settings['allowSms'] is bool) {
      allowSms = settings['allowSms'] as bool;
    }
    if (settings['anthropicPromptCacheEnabled'] is bool) {
      anthropicPromptCacheEnabled =
          settings['anthropicPromptCacheEnabled'] as bool;
    }
    if (settings['memoryEnabled'] is bool) {
      memoryEnabled = settings['memoryEnabled'] as bool;
    }
    final importedDeniedToolNames = _stringList(settings['deniedToolNames']);
    if (importedDeniedToolNames != null) {
      deniedToolNames = importedDeniedToolNames.toSet();
    }
    final importedBashDenyPatterns =
        _stringList(settings['bashCommandDenyPatterns']);
    if (importedBashDenyPatterns != null) {
      bashCommandDenyPatterns = importedBashDenyPatterns;
    }
    final importedBashAllowPrefixes =
        _stringList(settings['bashCommandAllowPrefixes']);
    if (importedBashAllowPrefixes != null) {
      bashCommandAllowPrefixes = importedBashAllowPrefixes;
    }
    if (settings.containsKey('auxModel')) {
      final value = settings['auxModel'];
      if (value is String) {
        auxModel = value;
      } else if (value == null) {
        auxModel = null;
      }
    }
    final importedFallbackModels = _stringList(settings['fallbackModels']);
    if (importedFallbackModels != null) {
      fallbackModels = importedFallbackModels;
    }
    if (settings['mountSharedStorage'] is bool) {
      mountSharedStorage = settings['mountSharedStorage'] as bool;
    }
    if (settings['voiceConversationMode'] is bool) {
      voiceConversationMode = settings['voiceConversationMode'] as bool;
    }
    final importedQuickTemplates =
        _stringList(settings['quickPromptTemplates']);
    if (importedQuickTemplates != null) {
      quickPromptTemplates = importedQuickTemplates;
    }
    if (settings.containsKey('mediaProfileId')) {
      final value = settings['mediaProfileId'];
      if (value is String) {
        mediaProfileId = value;
      } else if (value == null) {
        mediaProfileId = null;
      }
    }
    final importedImageGenModels = _stringList(settings['imageGenModels']);
    if (importedImageGenModels != null) {
      imageGenModels = importedImageGenModels;
    }
    final importedTtsModels = _stringList(settings['ttsModels']);
    if (importedTtsModels != null) {
      ttsModels = importedTtsModels;
    }
    final importedSttModels = _stringList(settings['sttModels']);
    if (importedSttModels != null) {
      sttModels = importedSttModels;
    }
    final importedVideoGenModels = _stringList(settings['videoGenModels']);
    if (importedVideoGenModels != null) {
      videoGenModels = importedVideoGenModels;
    }
    if (settings['allowAccessibilityUi'] is bool) {
      allowAccessibilityUi = settings['allowAccessibilityUi'] as bool;
    }
    final importedTemperature = _finiteDouble(settings['temperature']);
    if (importedTemperature != null) temperature = importedTemperature;
    final importedModelGroups = _modelGroupList(settings['modelGroups']);
    final previousGroups = _copyModelGroups(_cachedModelGroups);
    final previousActiveModelGroupId = _cachedActiveModelGroupId;
    if (importedModelGroups != null) {
      _cachedModelGroups = _sanitizeModelGroups(importedModelGroups);
      if (_cachedActiveModelGroupId != null &&
          !_cachedModelGroups
              .any((group) => group.id == _cachedActiveModelGroupId)) {
        _cachedActiveModelGroupId = null;
      }
    }
    if (settings.containsKey('activeModelGroupId')) {
      final value = settings['activeModelGroupId']?.toString().trim();
      _cachedActiveModelGroupId = value != null &&
              value.isNotEmpty &&
              _cachedModelGroups.any((group) => group.id == value)
          ? value
          : null;
    }
    if (settings.containsKey('activeProfileId')) {
      final value = settings['activeProfileId']?.toString().trim();
      if (value != null &&
          value.isNotEmpty &&
          _cachedProfiles.any((profile) => profile.id == value)) {
        _cachedActiveProfileId = value;
      }
    }
    try {
      await _persistImportedSettings();
    } catch (error) {
      _cachedModelGroups = previousGroups;
      _cachedActiveModelGroupId = previousActiveModelGroupId;
      debugPrint(
          'Reverted imported model groups after persist failure: $error');
      rethrow;
    }
  }

  /// Writes every non-secret setting that [importAllSettings] can change.
  ///
  /// The import path re-writes the current normalized values with `await`
  /// instead of trusting the fire-and-forget setters, so a caller can persist
  /// a "restore finished" marker only after the bytes are on disk. Writing an
  /// unchanged value is harmless and keeps this function independent of which
  /// keys the snapshot carried.
  Future<void> _persistImportedSettings() async {
    await Future.wait(<Future<void>>[
      _writeString(_keySystemPrompt, systemPrompt),
      _writeString(_keyDarkMode, themeMode),
      _writeString(_keyThemeAccent, themeAccent),
      _writeDouble(_keyFontSize, fontScale),
      _writeInt(_keyContextLength, contextLength),
      _writeInt(_keyContextTokenBudget, contextTokenBudget),
      _writeBool(_keyAutoCompact, autoCompact),
      _writeInt(_keyAgentMaxIterations, agentMaxIterations),
      _writeInt(_keyMaxConcurrentAgents, maxConcurrentAgents),
      _writeString(_keyToolApprovalPolicy, toolApprovalPolicy),
      _writeBool(_keyNotifyOnComplete, notifyOnComplete),
      _writeBool(_keyPrivacyMode, privacyMode),
      _writeBool(_keyAllowPhoneCall, allowPhoneCall),
      _writeBool(_keyAllowSms, allowSms),
      _writeBool(
        _keyAnthropicPromptCacheEnabled,
        anthropicPromptCacheEnabled,
      ),
      _writeBool(_keyMemoryEnabled, memoryEnabled),
      _writeStringList(_keyDeniedToolNames, deniedToolNames.toList()..sort()),
      _writeStringList(_keyBashCommandDenyPatterns, bashCommandDenyPatterns),
      _writeStringList(_keyBashCommandAllowPrefixes, bashCommandAllowPrefixes),
      _writeString(_keyAuxModel, auxModel),
      _writeStringList(_keyFallbackModels, fallbackModels),
      _writeBool(_keyMountSharedStorage, mountSharedStorage),
      _writeBool(_keyVoiceConversationMode, voiceConversationMode),
      _writeStringList(_keyQuickPromptTemplates, quickPromptTemplates),
      _writeString(_keyMediaProfileId, mediaProfileId),
      _writeStringList(_keyImageGenModels, imageGenModels),
      _writeStringList(_keyTtsModels, ttsModels),
      _writeStringList(_keySttModels, sttModels),
      _writeStringList(_keyVideoGenModels, videoGenModels),
      _writeBool(_keyAllowAccessibilityUi, allowAccessibilityUi),
    ]);
    await _persistModelGroups();
    await _persistActiveModelGroupId();
    final activeProfileId = _cachedActiveProfileId;
    if (activeProfileId != null && activeProfileId.isNotEmpty) {
      await _prefs.setString(_keyActiveProfileId, activeProfileId);
    }
    // `temperature` lives on the active provider profile (secure storage), so
    // persist profiles as well; this is the same write the setter queued.
    await _persistProfiles();
  }

  Future<void> _writeString(String key, String? value) async {
    if (value == null) {
      await _prefs.remove(key);
    } else {
      await _prefs.setString(key, value);
    }
  }

  Future<void> _writeBool(String key, bool value) async {
    await _prefs.setBool(key, value);
  }

  Future<void> _writeInt(String key, int value) async {
    await _prefs.setInt(key, value);
  }

  Future<void> _writeDouble(String key, double value) async {
    await _prefs.setDouble(key, value);
  }

  Future<void> _writeStringList(String key, List<String> value) async {
    await _prefs.setStringList(key, value);
  }

  Future<({int imported, int skipped})> importProfiles(
    List<ProviderProfile> importedProfiles,
    ConflictResolution resolution,
  ) async {
    final existing = profiles;
    final existingIds = existing.map((p) => p.id).toSet();
    var imported = 0;
    var skipped = 0;

    switch (resolution) {
      case ConflictResolution.replace:
        final seenIds = <String>{};
        final next = <ProviderProfile>[];
        for (final profile in importedProfiles) {
          if (!seenIds.add(profile.id)) {
            skipped++;
            continue;
          }
          next.add(profile);
          imported++;
        }
        await setProfiles(next);
      case ConflictResolution.merge:
      case ConflictResolution.skip:
        final merged = List<ProviderProfile>.from(existing);
        final seenImportedIds = <String>{};
        for (final profile in importedProfiles) {
          if (!seenImportedIds.add(profile.id) ||
              existingIds.contains(profile.id)) {
            skipped++;
          } else {
            merged.add(profile);
            imported++;
          }
        }
        await setProfiles(merged);
    }

    return (imported: imported, skipped: skipped);
  }

  int? _intValue(Object? value) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '');
  }

  double? _finiteDouble(Object? value) {
    final parsed = value is num
        ? value.toDouble()
        : double.tryParse(value?.toString() ?? '');
    if (parsed == null || !parsed.isFinite) return null;
    return parsed;
  }

  List<String>? _stringList(Object? value) {
    if (value is! List) return null;
    return value
        .map((item) => item?.toString().trim() ?? '')
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
  }

  List<ModelGroup>? _modelGroupList(Object? value) {
    if (value == null) return null;
    if (value is! List) return null;
    try {
      final groups = <ModelGroup>[];
      for (final item in value) {
        if (item is! Map) {
          throw const FormatException('Invalid model group');
        }
        groups.add(
          ModelGroup.fromJson(Map<String, dynamic>.from(item)),
        );
      }
      return groups;
    } catch (_) {
      return null;
    }
  }
}
