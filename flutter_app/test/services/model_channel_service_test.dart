import 'dart:convert';

import 'package:clawchat/models/model_channel.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/services/model_channel_service.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late Map<String, String> secureStorage;
  late PreferencesService prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    secureStorage = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      final key = args['key']?.toString();
      switch (call.method) {
        case 'read':
          return key == null ? null : secureStorage[key];
        case 'write':
          if (key != null) {
            secureStorage[key] = args['value']?.toString() ?? '';
          }
          return null;
        case 'delete':
          if (key != null) secureStorage.remove(key);
          return null;
        case 'deleteAll':
          secureStorage.clear();
          return null;
        case 'containsKey':
          return key != null && secureStorage.containsKey(key);
        case 'readAll':
          return Map<String, String>.from(secureStorage);
      }
      return null;
    });
    prefs = PreferencesService();
    await prefs.init();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
  });

  test('CRUD stores metadata in SharedPreferences and API key ONLY in secure storage',
      () async {
    const secretKey = 'sk-super-secret-channel-key-987654';
    final service = ModelChannelService(preferencesService: prefs);

    final created = await service.saveChannel(
      ModelChannel(
        id: 'ch-1',
        name: '公司聚合通道',
        baseUrl: 'https://proxy.example.com/v1',
        apiFormat: ProviderProfile.openaiFormat,
        models: const ['gpt-5', 'claude-sonnet-4'],
        syncToCodex: true,
        syncToMedia: true,
      ),
      apiKey: secretKey,
    );

    // 1. Metadata persisted, key strictly isolated in FlutterSecureStorage.
    final loaded = await service.loadChannels();
    expect(loaded, hasLength(1));
    expect(loaded.single.id, created.id);
    expect(loaded.single.name, '公司聚合通道');
    expect(loaded.single.models, ['gpt-5', 'claude-sonnet-4']);

    expect(
      secureStorage[ModelChannelService.secureKeyFor('ch-1')],
      secretKey,
    );
    expect(await service.readApiKey('ch-1'), secretKey);
    expect(await service.hasApiKey('ch-1'), isTrue);

    // 2. Zero plaintext API key anywhere in SharedPreferences or ModelChannel JSON.
    final sp = await SharedPreferences.getInstance();
    for (final k in sp.getKeys()) {
      final raw = sp.get(k)?.toString() ?? '';
      expect(raw.contains(secretKey), isFalse);
      expect(raw.contains('apiKey'), isFalse);
    }
    expect(jsonEncode(loaded.single.toJson()).contains(secretKey), isFalse);

    // 3. Updating metadata with apiKey == null preserves existing secret.
    await service.saveChannel(
      loaded.single.copyWith(name: '公司主通道', models: const ['gpt-5.2']),
    );
    final updated = (await service.loadChannels()).single;
    expect(updated.name, '公司主通道');
    expect(updated.models, ['gpt-5.2']);
    expect(await service.readApiKey('ch-1'), secretKey);

    // 4. Deleting channel removes both metadata and encrypted key.
    await service.deleteChannel('ch-1');
    expect(await service.loadChannels(), isEmpty);
    expect(
      secureStorage.containsKey(ModelChannelService.secureKeyFor('ch-1')),
      isFalse,
    );
    expect(await service.readApiKey('ch-1'), isEmpty);
  });

  test('fetchModels delegates to configured model fetcher and rejects empty key',
      () async {
    String? capturedFormat;
    String? capturedKey;
    String? capturedUrl;

    final service = ModelChannelService(
      preferencesService: prefs,
      modelFetcher: ({
        required String apiFormat,
        required String apiKey,
        String? baseUrl,
      }) async {
        capturedFormat = apiFormat;
        capturedKey = apiKey;
        capturedUrl = baseUrl;
        return const ['gpt-5', 'gpt-5-mini'];
      },
    );

    final models = await service.fetchModels(
      apiFormat: ProviderProfile.openaiFormat,
      apiKey: 'sk-fetch-test',
      baseUrl: 'https://proxy.example.com/v1',
    );
    expect(models, ['gpt-5', 'gpt-5-mini']);
    expect(capturedFormat, ProviderProfile.openaiFormat);
    expect(capturedKey, 'sk-fetch-test');
    expect(capturedUrl, 'https://proxy.example.com/v1');

    expect(
      () => service.fetchModels(
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: '   ',
      ),
      throwsStateError,
    );
  });

  test('one-tap sync updates Direct, Codex CLI, and Multimodal Media profiles without leaking key to prefs',
      () async {
    const channelSecret = 'sk-shared-multi-engine-secret';
    final service = ModelChannelService(preferencesService: prefs);

    await service.saveChannel(
      ModelChannel(
        id: 'ch-corp',
        name: 'Corp Gateway',
        baseUrl: 'https://gw.corp.internal/v1',
        apiFormat: ProviderProfile.openaiFormat,
        models: const ['gpt-5', 'gpt-5-codex', 'claude-sonnet-4'],
        syncToCodex: true,
        syncToMedia: true,
      ),
      apiKey: channelSecret,
    );

    final result = await service.syncChannelToProfiles('ch-corp');
    expect(result.directProfileIds, hasLength(1));
    expect(result.codexProfileId, isNotNull);
    expect(result.mediaProfileId, result.directProfileIds.single);
    expect(result.createdCount, 2);

    final profiles = prefs.profiles;
    final direct =
        profiles.firstWhere((p) => p.id == result.directProfileIds.single);
    final codex = profiles.firstWhere((p) => p.id == result.codexProfileId);

    expect(direct.apiFormat, ProviderProfile.openaiFormat);
    expect(direct.baseUrl, 'https://gw.corp.internal/v1');
    expect(direct.apiKey, channelSecret);
    expect(direct.model, 'gpt-5');
    expect(direct.savedModels, containsAll(['gpt-5', 'gpt-5-codex']));

    expect(codex.apiFormat, ProviderProfile.codexCliFormat);
    expect(codex.baseUrl, 'https://gw.corp.internal/v1');
    expect(codex.apiKey, channelSecret);
    expect(codex.model, 'gpt-5');

    expect(prefs.mediaProfileId, direct.id);

    // Re-syncing after key rotation updates linked profiles in place (no duplicates).
    const rotatedSecret = 'sk-rotated-secret-2';
    await service.saveChannel(
      result.channel.copyWith(models: const ['gpt-5.3', 'gpt-5']),
      apiKey: rotatedSecret,
    );
    final secondSync = await service.syncChannelToProfiles('ch-corp');
    expect(secondSync.createdCount, 0);
    expect(secondSync.updatedCount, 2);
    expect(secondSync.directProfileIds, [direct.id]);
    expect(secondSync.codexProfileId, codex.id);

    final refreshedDirect =
        prefs.profiles.firstWhere((p) => p.id == direct.id);
    final refreshedCodex = prefs.profiles.firstWhere((p) => p.id == codex.id);
    expect(refreshedDirect.apiKey, rotatedSecret);
    expect(refreshedCodex.apiKey, rotatedSecret);

    // Still zero plaintext secrets in SharedPreferences.
    final sp = await SharedPreferences.getInstance();
    for (final k in sp.getKeys()) {
      final raw = sp.get(k)?.toString() ?? '';
      expect(raw.contains(channelSecret), isFalse);
      expect(raw.contains(rotatedSecret), isFalse);
    }
  });

  test('bindCodexProfileToChannel binds a specific Codex profile cleanly',
      () async {
    final existingCodex = ProviderProfile(
      id: 'codex-1',
      name: '我的 Codex',
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
      model: 'gpt-5-codex',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([prefs.activeProfile, existingCodex]);

    final service = ModelChannelService(preferencesService: prefs);
    await service.saveChannel(
      ModelChannel(
        id: 'ch-bind',
        name: 'BYOK Relay',
        baseUrl: 'https://relay.example.com/v1',
        models: const ['gpt-5.2-codex'],
        syncToCodex: true,
        syncToMedia: false,
      ),
      apiKey: 'sk-relay-key',
    );

    final result = await service.bindCodexProfileToChannel(
      channelId: 'ch-bind',
      codexProfileId: 'codex-1',
    );

    expect(result.codexProfileId, 'codex-1');
    expect(result.directProfileIds, isEmpty);
    final bound = prefs.profiles.firstWhere((p) => p.id == 'codex-1');
    expect(bound.baseUrl, 'https://relay.example.com/v1');
    expect(bound.apiKey, 'sk-relay-key');
    expect(bound.model, 'gpt-5.2-codex');
  });
}
