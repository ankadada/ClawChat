import 'package:uuid/uuid.dart';

import '../constants.dart';
import 'model_capabilities.dart';

class ModelFallbackTarget {
  final String targetProfileId;
  final String modelOverride;
  final bool enabled;

  const ModelFallbackTarget({
    required this.targetProfileId,
    this.modelOverride = '',
    this.enabled = true,
  });

  String get effectiveModelOverride => modelOverride.trim();

  bool get hasModelOverride => effectiveModelOverride.isNotEmpty;

  String effectiveModelFor(ProviderProfile targetProfile) {
    return hasModelOverride
        ? effectiveModelOverride
        : targetProfile.effectiveModel;
  }

  ModelFallbackTarget copyWith({
    String? targetProfileId,
    String? modelOverride,
    bool? enabled,
  }) {
    return ModelFallbackTarget(
      targetProfileId: targetProfileId ?? this.targetProfileId,
      modelOverride: modelOverride ?? this.modelOverride,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toJson() => {
        'targetProfileId': targetProfileId,
        'modelOverride': modelOverride,
        'enabled': enabled,
      };

  factory ModelFallbackTarget.fromJson(Map<String, dynamic> json) {
    final targetProfileId = json['targetProfileId']?.toString().trim();
    if (targetProfileId == null || targetProfileId.isEmpty) {
      throw const FormatException('Invalid fallback target profile id');
    }
    final enabled = json['enabled'];
    return ModelFallbackTarget(
      targetProfileId: targetProfileId,
      modelOverride: json['modelOverride']?.toString().trim() ?? '',
      enabled: enabled is bool ? enabled : true,
    );
  }
}

class ModelGroup {
  final String id;
  final String name;
  final String primaryProfileId;
  final List<ModelFallbackTarget> fallbackTargets;

  ModelGroup({
    String? id,
    required this.name,
    required this.primaryProfileId,
    this.fallbackTargets = const [],
  }) : id = id?.trim().isNotEmpty == true ? id!.trim() : const Uuid().v4();

  String get displayName => name.trim().isEmpty ? '未命名模型组' : name.trim();

  ModelGroup copyWith({
    String? id,
    String? name,
    String? primaryProfileId,
    List<ModelFallbackTarget>? fallbackTargets,
  }) {
    return ModelGroup(
      id: id ?? this.id,
      name: name ?? this.name,
      primaryProfileId: primaryProfileId ?? this.primaryProfileId,
      fallbackTargets: fallbackTargets ?? this.fallbackTargets,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'primaryProfileId': primaryProfileId,
        if (fallbackTargets.isNotEmpty)
          'fallbackTargets':
              fallbackTargets.map((target) => target.toJson()).toList(),
      };

  factory ModelGroup.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim();
    final name = json['name']?.toString().trim();
    final primaryProfileId = json['primaryProfileId']?.toString().trim();
    if (id == null ||
        id.isEmpty ||
        name == null ||
        name.isEmpty ||
        primaryProfileId == null ||
        primaryProfileId.isEmpty) {
      throw const FormatException('Invalid model group');
    }
    return ModelGroup(
      id: id,
      name: name,
      primaryProfileId: primaryProfileId,
      fallbackTargets: _fallbackTargets(json['fallbackTargets']),
    );
  }

  static List<ModelFallbackTarget> _fallbackTargets(Object? value) {
    if (value == null) return const [];
    if (value is! List) {
      throw const FormatException('Invalid model group fallback targets');
    }
    final targets = <ModelFallbackTarget>[];
    for (final item in value) {
      if (item is! Map) {
        throw const FormatException('Invalid model group fallback target');
      }
      targets.add(
        ModelFallbackTarget.fromJson(Map<String, dynamic>.from(item)),
      );
    }
    return targets;
  }
}

class ProviderProfile {
  static const anthropicFormat = 'anthropic';
  static const openaiFormat = 'openai';
  static const codexCliFormat = 'codex_cli';

  final String id;
  String name;
  String apiFormat;
  String apiKey;
  String baseUrl;
  String model;
  /// Additional models configured under the same proxy/provider so users can
  /// switch models without duplicating Base URL and API Key.
  final List<String> savedModels;
  int maxTokens;
  int thinkingBudget;
  double temperature;
  CapabilityOverride? capabilityOverride;
  final List<ModelFallbackTarget> fallbackTargets;

  ProviderProfile({
    String? id,
    required this.name,
    required this.apiFormat,
    required this.apiKey,
    required this.baseUrl,
    required this.model,
    List<String> savedModels = const [],
    required this.maxTokens,
    required this.thinkingBudget,
    required this.temperature,
    this.capabilityOverride,
    this.fallbackTargets = const [],
  })  : id = id ?? const Uuid().v4(),
        savedModels = List.unmodifiable(normalizeSavedModels(savedModels));

  static List<String> normalizeSavedModels(
    Iterable<String> raw, {
    String? ensureModel,
  }) {
    final seen = <String>{};
    final result = <String>[];
    for (final item in raw) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        result.add(trimmed);
      }
    }
    final ensured = ensureModel?.trim();
    if (ensured != null && ensured.isNotEmpty && seen.add(ensured)) {
      result.insert(0, ensured);
    }
    return result;
  }

  /// All models selectable under this provider (always includes [effectiveModel]).
  List<String> get selectableModels =>
      normalizeSavedModels(savedModels, ensureModel: effectiveModel);

  factory ProviderProfile.defaults({String name = '默认配置'}) {
    return ProviderProfile(
      name: name,
      apiFormat: anthropicFormat,
      apiKey: '',
      baseUrl: '',
      model: AppConstants.defaultModel,
      maxTokens: AppConstants.defaultMaxTokens,
      thinkingBudget: 0,
      temperature: AppConstants.defaultTemperature,
    );
  }

  String get displayName => name.trim().isEmpty ? '未命名配置' : name.trim();

  String get effectiveModel =>
      model.trim().isEmpty ? AppConstants.defaultModel : model.trim();

  bool get hasEnabledFallbackTargets =>
      fallbackTargets.any((target) => target.enabled);

  /// Official Codex CLI in ChatGPT OAuth mode (no custom Base URL) does not
  /// require an API key; all other profiles (including BYOK Codex CLI with a
  /// custom Base URL) require a non-empty API key.
  bool get requiresApiKey =>
      apiFormat != codexCliFormat || baseUrl.trim().isNotEmpty;

  bool get hasUsableCredentials =>
      !requiresApiKey || apiKey.trim().isNotEmpty;

  static bool isValidBearerBaseUrl(String rawBaseUrl) {
    final trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty || RegExp(r'\s').hasMatch(trimmed)) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'https') return true;
    if (scheme == 'http') {
      final host = uri.host.toLowerCase();
      return host == 'localhost' || host == '127.0.0.1' || host == '::1';
    }
    return false;
  }

  static bool supportsOpenAiCompatibleEndpoint({
    required String apiFormat,
    required String baseUrl,
  }) {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) return apiFormat != anthropicFormat;
    if (!isValidBearerBaseUrl(trimmed)) return false;
    if (apiFormat == anthropicFormat) {
      final host =
          Uri.parse(trimmed).host.toLowerCase().replaceAll(RegExp(r'\.+$'), '');
      if (host == 'anthropic.com' || host.endsWith('.anthropic.com')) {
        return false;
      }
    }
    return true;
  }

  bool get supportsOpenAiCompatibleApis => supportsOpenAiCompatibleEndpoint(
        apiFormat: apiFormat,
        baseUrl: baseUrl,
      );

  ProviderProfile copyWith({
    String? id,
    String? name,
    String? apiFormat,
    String? apiKey,
    String? baseUrl,
    String? model,
    List<String>? savedModels,
    int? maxTokens,
    int? thinkingBudget,
    double? temperature,
    CapabilityOverride? capabilityOverride,
    List<ModelFallbackTarget>? fallbackTargets,
    bool clearCapabilityOverride = false,
  }) {
    return ProviderProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      apiFormat: apiFormat ?? this.apiFormat,
      apiKey: apiKey ?? this.apiKey,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
      savedModels: savedModels ?? this.savedModels,
      maxTokens: maxTokens ?? this.maxTokens,
      thinkingBudget: thinkingBudget ?? this.thinkingBudget,
      temperature: temperature ?? this.temperature,
      capabilityOverride: clearCapabilityOverride
          ? null
          : (capabilityOverride ?? this.capabilityOverride),
      fallbackTargets: fallbackTargets ?? this.fallbackTargets,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'apiFormat': apiFormat,
        'apiKey': apiKey,
        'baseUrl': baseUrl,
        'model': model,
        if (savedModels.isNotEmpty) 'savedModels': savedModels,
        'maxTokens': maxTokens,
        'thinkingBudget': thinkingBudget,
        'temperature': temperature,
        if (capabilityOverride != null && !capabilityOverride!.isEmpty)
          'capabilityOverride': capabilityOverride!.toJson(),
        if (fallbackTargets.isNotEmpty)
          'fallbackTargets':
              fallbackTargets.map((target) => target.toJson()).toList(),
      };

  factory ProviderProfile.fromJson(Map<String, dynamic> json) {
    final rawSaved = json['savedModels'];
    final parsedSaved = rawSaved is List
        ? rawSaved.map((e) => e?.toString() ?? '').toList()
        : const <String>[];
    return ProviderProfile(
      id: _stringValue(json['id'], fallback: const Uuid().v4()),
      name: _stringValue(json['name'], fallback: '默认配置'),
      apiFormat: _normalizeApiFormat(json['apiFormat']),
      apiKey: _stringValue(json['apiKey']),
      baseUrl: _stringValue(json['baseUrl']),
      model: _stringValue(
        json['model'],
        fallback: AppConstants.defaultModel,
      ),
      savedModels: parsedSaved,
      maxTokens: _intValue(
        json['maxTokens'],
        fallback: AppConstants.defaultMaxTokens,
      ),
      thinkingBudget: _intValue(json['thinkingBudget']),
      temperature: _doubleValue(
        json['temperature'],
        fallback: AppConstants.defaultTemperature,
      ),
      capabilityOverride: _capabilityOverride(json['capabilityOverride']),
      fallbackTargets: _fallbackTargets(json['fallbackTargets']),
    );
  }

  static String _normalizeApiFormat(Object? value) {
    final text = value?.toString();
    if (text == openaiFormat) return openaiFormat;
    if (text == codexCliFormat) return codexCliFormat;
    return anthropicFormat;
  }

  static String _stringValue(Object? value, {String fallback = ''}) {
    final text = value?.toString();
    return text == null || text.isEmpty ? fallback : text;
  }

  static int _intValue(Object? value, {int fallback = 0}) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '') ?? fallback;
  }

  static double _doubleValue(Object? value, {double fallback = 0}) {
    if (value is double) return value;
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? fallback;
  }

  static CapabilityOverride? _capabilityOverride(Object? value) {
    if (value is! Map) return null;
    final override = CapabilityOverride.fromJson(
      Map<String, dynamic>.from(value),
    );
    return override.isEmpty ? null : override;
  }

  static List<ModelFallbackTarget> _fallbackTargets(Object? value) {
    if (value == null) return const [];
    if (value is! List) {
      throw const FormatException('Invalid fallback targets');
    }
    final targets = <ModelFallbackTarget>[];
    for (final item in value) {
      if (item is! Map) {
        throw const FormatException('Invalid fallback target');
      }
      targets.add(
        ModelFallbackTarget.fromJson(Map<String, dynamic>.from(item)),
      );
    }
    return targets;
  }
}
