import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants.dart';
import '../models/model_channel.dart';
import '../models/provider_profile.dart';
import 'fallback_model_selection.dart' show ModelListFetcher;
import 'llm_service.dart';
import 'preferences_service.dart';

/// Result summary returned after syncing a [ModelChannel] into engine profiles.
class ChannelSyncResult {
  final ModelChannel channel;
  final List<String> directProfileIds;
  final String? codexProfileId;
  final String? mediaProfileId;
  final int createdCount;
  final int updatedCount;
  final bool codexSkippedIncompatible;
  final bool mediaSkippedIncompatible;

  const ChannelSyncResult({
    required this.channel,
    required this.directProfileIds,
    this.codexProfileId,
    this.mediaProfileId,
    required this.createdCount,
    required this.updatedCount,
    this.codexSkippedIncompatible = false,
    this.mediaSkippedIncompatible = false,
  });

  int get totalAffectedProfiles => createdCount + updatedCount;
  bool get hasSkippedTargets =>
      codexSkippedIncompatible || mediaSkippedIncompatible;
}

/// Manages shared model channels: non-secret metadata in `SharedPreferences`,
/// API keys exclusively in `FlutterSecureStorage` (`clawchat.channel.key.<id>`),
/// `/models` discovery via [LlmService.fetchModels], and one-tap syncing to
/// Direct Provider profiles, Codex CLI profiles, and Multimodal Media settings.
class ModelChannelService {
  static const String prefsChannelsKey = 'shared_model_channels_v1';
  static const String secureKeyPrefix = 'clawchat.channel.key.';

  static const FlutterSecureStorage _defaultSecureStorage =
      FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );

  final PreferencesService _prefsService;
  final FlutterSecureStorage _secureStorage;
  final ModelListFetcher? _modelFetcher;

  ModelChannelService({
    PreferencesService? preferencesService,
    FlutterSecureStorage? secureStorage,
    ModelListFetcher? modelFetcher,
  })  : _prefsService = preferencesService ?? PreferencesService(),
        _secureStorage = secureStorage ?? _defaultSecureStorage,
        _modelFetcher = modelFetcher;

  static String secureKeyFor(String channelId) => '$secureKeyPrefix$channelId';

  static bool isOpenAiCompatibleChannel(ModelChannel channel) =>
      ProviderProfile.supportsOpenAiCompatibleEndpoint(
        apiFormat: channel.apiFormat,
        baseUrl: channel.baseUrl,
      );

  Future<List<ModelChannel>> loadChannels() async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString(prefsChannelsKey);
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final channels = <ModelChannel>[];
      final seenIds = <String>{};
      for (final item in decoded) {
        if (item is! Map) continue;
        final channel = ModelChannel.fromJson(Map<String, dynamic>.from(item));
        if (seenIds.add(channel.id)) {
          channels.add(channel);
        }
      }
      return channels;
    } catch (e) {
      debugPrint('Failed to decode shared model channels: $e');
      return const [];
    }
  }

  Future<void> _persistChannelMetadata(List<ModelChannel> channels) async {
    final sp = await SharedPreferences.getInstance();
    if (channels.isEmpty) {
      await sp.remove(prefsChannelsKey);
      return;
    }
    final payload = channels.map((c) => c.toJson()).toList(growable: false);
    await sp.setString(prefsChannelsKey, jsonEncode(payload));
  }

  /// Reads the API key for [channelId] from encrypted storage.
  Future<String> readApiKey(String channelId) async {
    final value = await _secureStorage.read(key: secureKeyFor(channelId));
    return value?.trim() ?? '';
  }

  /// Whether [channelId] currently has a non-empty API key in secure storage.
  Future<bool> hasApiKey(String channelId) async {
    return (await readApiKey(channelId)).isNotEmpty;
  }

  /// Writes or clears the API key for [channelId] in encrypted storage only.
  Future<void> writeApiKey(String channelId, String apiKey) async {
    final trimmed = apiKey.trim();
    final key = secureKeyFor(channelId);
    if (trimmed.isEmpty) {
      await _secureStorage.delete(key: key);
    } else {
      await _secureStorage.write(key: key, value: trimmed);
    }
  }

  /// Creates or updates a [ModelChannel].
  ///
  /// When [apiKey] is non-null, writes it exclusively to [FlutterSecureStorage]
  /// (deleting the key when trimmed empty). When [apiKey] is null, preserves
  /// any previously stored secret for existing channels.
  Future<ModelChannel> saveChannel(
    ModelChannel channel, {
    String? apiKey,
  }) async {
    final existing = await loadChannels();
    final normalized = channel.copyWith(
      name: channel.name.trim(),
      baseUrl: channel.baseUrl.trim(),
      updatedAt: DateTime.now(),
    );
    if (apiKey != null) {
      await writeApiKey(normalized.id, apiKey);
    }
    final next = List<ModelChannel>.from(existing);
    final index = next.indexWhere((c) => c.id == normalized.id);
    if (index >= 0) {
      next[index] = normalized;
    } else {
      next.add(normalized);
    }
    await _persistChannelMetadata(next);
    return normalized;
  }

  /// Deletes channel metadata from [SharedPreferences] and removes its API key
  /// from [FlutterSecureStorage].
  Future<void> deleteChannel(String channelId) async {
    final existing = await loadChannels();
    final next = existing.where((c) => c.id != channelId).toList();
    await _secureStorage.delete(key: secureKeyFor(channelId));
    await _persistChannelMetadata(next);
  }

  /// Fetches available model IDs from `/models` for the given channel params.
  Future<List<String>> fetchModels({
    required String apiFormat,
    required String apiKey,
    String? baseUrl,
    bool includeMediaModels = false,
  }) async {
    final trimmedKey = apiKey.trim();
    if (trimmedKey.isEmpty) {
      throw StateError('API Key is required to fetch models');
    }
    final trimmedUrl = baseUrl?.trim();
    final effectiveUrl =
        (trimmedUrl != null && trimmedUrl.isNotEmpty) ? trimmedUrl : null;
    if (_modelFetcher != null) {
      return _modelFetcher(
        apiFormat: apiFormat,
        apiKey: trimmedKey,
        baseUrl: effectiveUrl,
      );
    }
    return LlmService.fetchModels(
      apiFormat: apiFormat,
      apiKey: trimmedKey,
      baseUrl: effectiveUrl,
      includeMediaModels: includeMediaModels,
    );
  }

  /// Finds the channel linked to [profileId], if any.
  Future<ModelChannel?> findChannelForProfile(String profileId) async {
    final channels = await loadChannels();
    for (final channel in channels) {
      if (channel.linkedProfileIds.contains(profileId)) {
        return channel;
      }
    }
    return null;
  }

  /// Syncs a channel's Base URL, API Key (from [FlutterSecureStorage]), and
  /// models into Direct Provider profiles, Codex CLI profile, and Multimodal
  /// Media profile using [PreferencesService] public APIs.
  Future<ChannelSyncResult> syncChannelToProfiles(
    String channelId, {
    bool syncDirect = true,
    bool? syncCodex,
    bool? syncMedia,
    String? targetDirectProfileId,
    String? targetCodexProfileId,
  }) async {
    await _prefsService.init();
    final channels = await loadChannels();
    final channelIndex = channels.indexWhere((c) => c.id == channelId);
    if (channelIndex < 0) {
      throw StateError('Shared model channel not found: $channelId');
    }
    final channel = channels[channelIndex];
    final apiKey = await readApiKey(channel.id);

    final openAiCompatible = isOpenAiCompatibleChannel(channel);
    final requestedCodex = syncCodex ?? channel.syncToCodex;
    final requestedMedia = syncMedia ?? channel.syncToMedia;
    final shouldSyncCodex = requestedCodex && openAiCompatible;
    final shouldSyncMedia = requestedMedia && openAiCompatible;
    final codexSkippedIncompatible = requestedCodex && !openAiCompatible;
    final mediaSkippedIncompatible = requestedMedia && !openAiCompatible;

    final profiles = List<ProviderProfile>.from(_prefsService.profiles);
    final linkedIds = List<String>.from(channel.linkedProfileIds);
    final updatedDirectIds = <String>[];
    String? syncedCodexId;
    var createdCount = 0;
    var updatedCount = 0;

    void linkProfileId(String id) {
      if (!linkedIds.contains(id)) linkedIds.add(id);
    }

    ProviderProfile applyChannelToProfile(
      ProviderProfile existing, {
      required String apiFormat,
    }) {
      final currentModel = existing.model.trim();
      final channelModels = channel.models;
      final nextModel = channelModels.isNotEmpty
          ? (channelModels.contains(currentModel)
              ? currentModel
              : channelModels.first)
          : existing.effectiveModel;
      final mergedSaved = channelModels.isNotEmpty
          ? ProviderProfile.normalizeSavedModels(
              channelModels,
              ensureModel: nextModel,
            )
          : ProviderProfile.normalizeSavedModels(
              existing.savedModels,
              ensureModel: nextModel,
            );
      String effectiveEndpoint(String format, String rawUrl) {
        final trimmed = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
        final resolved = trimmed.isNotEmpty
            ? trimmed
            : switch (format) {
                ProviderProfile.anthropicFormat => 'https://api.anthropic.com',
                ProviderProfile.openaiFormat => 'https://api.openai.com',
                _ => '',
              };
        final uri = Uri.tryParse(resolved);
        if (uri == null || uri.scheme.isEmpty || uri.host.isEmpty) {
          return resolved.toLowerCase();
        }
        final portPart = uri.hasPort ? ':${uri.port}' : '';
        final pathPart = uri.path.replaceAll(RegExp(r'/+$'), '');
        final queryPart = uri.hasQuery ? '?${uri.query}' : '';
        return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$portPart$pathPart$queryPart';
      }

      final sameProviderEndpoint = existing.apiFormat == apiFormat &&
          effectiveEndpoint(existing.apiFormat, existing.baseUrl) ==
              effectiveEndpoint(apiFormat, channel.baseUrl);
      final resolvedApiKey = apiKey.isNotEmpty
          ? apiKey
          : (sameProviderEndpoint ? existing.apiKey : '');
      return existing.copyWith(
        apiFormat: apiFormat,
        apiKey: resolvedApiKey,
        baseUrl: channel.baseUrl,
        model: nextModel,
        savedModels: mergedSaved,
      );
    }

    // 1. Direct provider profile(s) (Anthropic or OpenAI-compatible).
    if (syncDirect) {
      final candidateIndexes = <int>[];
      if (targetDirectProfileId != null) {
        final idx =
            profiles.indexWhere((p) => p.id == targetDirectProfileId);
        if (idx >= 0 && profiles[idx].apiFormat != ProviderProfile.codexCliFormat) {
          candidateIndexes.add(idx);
        }
      }
      if (candidateIndexes.isEmpty) {
        for (var i = 0; i < profiles.length; i++) {
          final p = profiles[i];
          if (linkedIds.contains(p.id) &&
              p.apiFormat != ProviderProfile.codexCliFormat) {
            candidateIndexes.add(i);
          }
        }
      }
      if (candidateIndexes.isNotEmpty) {
        for (final idx in candidateIndexes) {
          final next = applyChannelToProfile(
            profiles[idx],
            apiFormat: channel.apiFormat,
          );
          profiles[idx] = next;
          updatedDirectIds.add(next.id);
          linkProfileId(next.id);
          updatedCount++;
        }
      } else {
        final firstModel = channel.models.isNotEmpty
            ? channel.models.first
            : AppConstants.defaultModel;
        final created = ProviderProfile(
          name: channel.displayName,
          apiFormat: channel.apiFormat,
          apiKey: apiKey,
          baseUrl: channel.baseUrl,
          model: firstModel,
          savedModels: ProviderProfile.normalizeSavedModels(
            channel.models,
            ensureModel: firstModel,
          ),
          maxTokens: AppConstants.defaultMaxTokens,
          thinkingBudget: 0,
          temperature: AppConstants.defaultTemperature,
        );
        profiles.add(created);
        updatedDirectIds.add(created.id);
        linkProfileId(created.id);
        createdCount++;
      }
    }

    // 2. Codex CLI profile.
    if (shouldSyncCodex) {
      var codexIdx = -1;
      if (targetCodexProfileId != null) {
        codexIdx = profiles.indexWhere((p) => p.id == targetCodexProfileId);
      }
      if (codexIdx < 0) {
        codexIdx = profiles.indexWhere(
          (p) =>
              linkedIds.contains(p.id) &&
              p.apiFormat == ProviderProfile.codexCliFormat,
        );
      }

      if (codexIdx >= 0) {
        final next = applyChannelToProfile(
          profiles[codexIdx],
          apiFormat: ProviderProfile.codexCliFormat,
        );
        profiles[codexIdx] = next;
        syncedCodexId = next.id;
        linkProfileId(next.id);
        updatedCount++;
      } else {
        final firstModel = channel.models.isNotEmpty
            ? channel.models.first
            : AppConstants.defaultModel;
        final created = ProviderProfile(
          name: '${channel.displayName} (Codex CLI)',
          apiFormat: ProviderProfile.codexCliFormat,
          apiKey: apiKey,
          baseUrl: channel.baseUrl,
          model: firstModel,
          savedModels: ProviderProfile.normalizeSavedModels(
            channel.models,
            ensureModel: firstModel,
          ),
          maxTokens: AppConstants.defaultMaxTokens,
          thinkingBudget: 0,
          temperature: AppConstants.defaultTemperature,
        );
        profiles.add(created);
        syncedCodexId = created.id;
        linkProfileId(created.id);
        createdCount++;
      }
    }

    // Remove stale linked profile IDs that no longer exist.
    final validProfileIds = profiles.map((p) => p.id).toSet();
    final cleanedLinkedIds =
        linkedIds.where(validProfileIds.contains).toList(growable: false);

    // Persist profiles first so mediaProfileId references a valid saved profile.
    await _prefsService.setProfiles(profiles);

    // 3. Multimodal Media profile binding.
    // If a profile updated by THIS sync became incompatible with OpenAI media
    // APIs while bound as mediaProfileId, unbind it so its key is never routed
    // to an invalid/official endpoint. Unrelated selections are untouched.
    final currentMediaId = _prefsService.mediaProfileId;
    if (currentMediaId != null && updatedDirectIds.contains(currentMediaId)) {
      final currentMedia =
          profiles.where((p) => p.id == currentMediaId).firstOrNull;
      if (currentMedia != null && !currentMedia.supportsOpenAiCompatibleApis) {
        _prefsService.mediaProfileId = null;
      }
    }

    String? syncedMediaProfileId;
    if (shouldSyncMedia) {
      for (final id in updatedDirectIds) {
        final match = profiles.where((p) => p.id == id).firstOrNull;
        if (match != null && match.supportsOpenAiCompatibleApis) {
          syncedMediaProfileId = match.id;
          break;
        }
      }
      if (syncedMediaProfileId == null) {
        for (final id in cleanedLinkedIds) {
          final match = profiles.where((p) => p.id == id).firstOrNull;
          if (match != null &&
              match.apiFormat != ProviderProfile.codexCliFormat &&
              match.supportsOpenAiCompatibleApis) {
            syncedMediaProfileId = match.id;
            break;
          }
        }
      }
      if (syncedMediaProfileId == null && syncedCodexId != null) {
        final codexMatch =
            profiles.where((p) => p.id == syncedCodexId).firstOrNull;
        if (codexMatch != null && codexMatch.supportsOpenAiCompatibleApis) {
          syncedMediaProfileId = codexMatch.id;
        }
      }
      if (syncedMediaProfileId != null) {
        _prefsService.mediaProfileId = syncedMediaProfileId;
      }
    }

    final updatedChannel = channel.copyWith(
      linkedProfileIds: cleanedLinkedIds,
      updatedAt: DateTime.now(),
    );
    final nextChannels = List<ModelChannel>.from(channels);
    nextChannels[channelIndex] = updatedChannel;
    await _persistChannelMetadata(nextChannels);

    return ChannelSyncResult(
      channel: updatedChannel,
      directProfileIds: List.unmodifiable(updatedDirectIds),
      codexProfileId: syncedCodexId,
      mediaProfileId: syncedMediaProfileId,
      createdCount: createdCount,
      updatedCount: updatedCount,
      codexSkippedIncompatible: codexSkippedIncompatible,
      mediaSkippedIncompatible: mediaSkippedIncompatible,
    );
  }

  /// Quick-binds an existing (or newly created) Codex CLI profile to a shared
  /// channel without overwriting unrelated direct/media profiles unless desired.
  Future<ChannelSyncResult> bindCodexProfileToChannel({
    required String channelId,
    String? codexProfileId,
  }) {
    return syncChannelToProfiles(
      channelId,
      syncDirect: false,
      syncCodex: true,
      syncMedia: false,
      targetCodexProfileId: codexProfileId,
    );
  }
}
