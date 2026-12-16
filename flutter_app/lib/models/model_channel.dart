import 'package:uuid/uuid.dart';

import 'provider_profile.dart';

/// Non-secret metadata for a shared upstream model channel ("一次配置，多引擎共享").
///
/// Security invariant: [ModelChannel] NEVER stores an API key. Credentials for
/// a channel live exclusively in `FlutterSecureStorage` under
/// `clawchat.channel.key.<id>`.
class ModelChannel {
  final String id;
  final String name;
  final String baseUrl;
  final String apiFormat;
  final List<String> models;
  final List<String> linkedProfileIds;
  final bool syncToCodex;
  final bool syncToMedia;
  final DateTime updatedAt;

  ModelChannel({
    String? id,
    required this.name,
    required this.baseUrl,
    String apiFormat = ProviderProfile.openaiFormat,
    List<String> models = const [],
    List<String> linkedProfileIds = const [],
    this.syncToCodex = true,
    this.syncToMedia = true,
    DateTime? updatedAt,
  })  : id = id?.trim().isNotEmpty == true ? id!.trim() : const Uuid().v4(),
        apiFormat = normalizeApiFormat(apiFormat),
        models = List.unmodifiable(ProviderProfile.normalizeSavedModels(models)),
        linkedProfileIds = List.unmodifiable(_normalizeIds(linkedProfileIds)),
        updatedAt = updatedAt ?? DateTime.now();

  static String normalizeApiFormat(Object? raw) {
    final value = raw?.toString().trim();
    if (value == ProviderProfile.anthropicFormat) {
      return ProviderProfile.anthropicFormat;
    }
    return ProviderProfile.openaiFormat;
  }

  static List<String> _normalizeIds(Iterable<String> raw) {
    final seen = <String>{};
    final result = <String>[];
    for (final item in raw) {
      final trimmed = item.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        result.add(trimmed);
      }
    }
    return result;
  }

  String get displayName => name.trim().isEmpty ? '未命名通道' : name.trim();

  String get hostLabel {
    final trimmed = baseUrl.trim();
    if (trimmed.isEmpty) {
      return apiFormat == ProviderProfile.anthropicFormat
          ? 'api.anthropic.com'
          : 'api.openai.com';
    }
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.host.isNotEmpty) {
      return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
    }
    return trimmed;
  }

  ModelChannel copyWith({
    String? id,
    String? name,
    String? baseUrl,
    String? apiFormat,
    List<String>? models,
    List<String>? linkedProfileIds,
    bool? syncToCodex,
    bool? syncToMedia,
    DateTime? updatedAt,
  }) {
    return ModelChannel(
      id: id ?? this.id,
      name: name ?? this.name,
      baseUrl: baseUrl ?? this.baseUrl,
      apiFormat: apiFormat ?? this.apiFormat,
      models: models ?? this.models,
      linkedProfileIds: linkedProfileIds ?? this.linkedProfileIds,
      syncToCodex: syncToCodex ?? this.syncToCodex,
      syncToMedia: syncToMedia ?? this.syncToMedia,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// Serializes ONLY non-secret metadata. Plaintext API keys are NEVER written.
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'baseUrl': baseUrl,
        'apiFormat': apiFormat,
        if (models.isNotEmpty) 'models': models,
        if (linkedProfileIds.isNotEmpty) 'linkedProfileIds': linkedProfileIds,
        'syncToCodex': syncToCodex,
        'syncToMedia': syncToMedia,
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory ModelChannel.fromJson(Map<String, dynamic> json) {
    final rawModels = json['models'];
    final parsedModels = rawModels is List
        ? rawModels.map((e) => e?.toString() ?? '').toList()
        : const <String>[];
    final rawLinked = json['linkedProfileIds'];
    final parsedLinked = rawLinked is List
        ? rawLinked.map((e) => e?.toString() ?? '').toList()
        : const <String>[];
    final updatedAt = DateTime.tryParse(json['updatedAt']?.toString() ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    return ModelChannel(
      id: json['id']?.toString(),
      name: json['name']?.toString().trim() ?? '',
      baseUrl: json['baseUrl']?.toString().trim() ?? '',
      apiFormat: normalizeApiFormat(json['apiFormat']),
      models: parsedModels,
      linkedProfileIds: parsedLinked,
      syncToCodex: json['syncToCodex'] is bool
          ? json['syncToCodex'] as bool
          : true,
      syncToMedia: json['syncToMedia'] is bool
          ? json['syncToMedia'] as bool
          : true,
      updatedAt: updatedAt,
    );
  }
}
