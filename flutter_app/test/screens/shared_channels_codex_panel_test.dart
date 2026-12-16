import 'package:clawchat/models/model_channel.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/screens/model_api_settings_screen.dart';
import 'package:clawchat/services/codex_cli_service.dart';
import 'package:clawchat/services/model_channel_service.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:flutter/material.dart';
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
    CodexCliService.prootRunnerForTesting = (String cmd, {int timeout = 30}) async {
      return 'FOUND|aarch64|/usr/local/bin/codex|codex-cli 0.42.0|1';
    };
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
    CodexCliService.prootRunnerForTesting = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
  });

  testWidgets(
      'Codex CLI diagnostics panel displays status and quick-binds to a Shared Model Channel',
      (tester) async {
    final codexProfile = ProviderProfile(
      id: 'codex-prof',
      name: '官方 Codex CLI',
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: '',
      baseUrl: '',
      model: 'gpt-5-codex',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([codexProfile]);
    await prefs.setActiveProfileId(codexProfile.id);

    final channelService = ModelChannelService(preferencesService: prefs);
    await channelService.saveChannel(
      ModelChannel(
        id: 'ch-gateway',
        name: '统一企业网关',
        baseUrl: 'https://gateway.corp.example/v1',
        models: const ['gpt-5.2-codex', 'gpt-5'],
        syncToCodex: true,
        syncToMedia: true,
      ),
      apiKey: 'sk-gateway-secret-001',
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: ModelApiSettingsScreen(initialProfileId: 'codex-prof'),
      ),
    );
    await tester.pumpAndSettle();

    // Scroll to Codex diagnostics panel and verify version & binary status.
    final codexPanel = find.byKey(const ValueKey('codex-cli-status-panel'));
    await tester.scrollUntilVisible(
      codexPanel,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('codex-cli 0.42.0'), findsOneWidget);
    expect(find.textContaining('已安装 (aarch64)'), findsOneWidget);

    // Quick bind Codex profile to the shared channel.
    final bindBtn = find.byKey(const ValueKey('codex-bind-channel-button'));
    await tester.scrollUntilVisible(
      bindBtn,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(bindBtn);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('codex-bind-option-ch-gateway')));
    await tester.pumpAndSettle();

    final updatedCodex =
        prefs.profiles.firstWhere((p) => p.id == 'codex-prof');
    expect(updatedCodex.baseUrl, 'https://gateway.corp.example/v1');
    expect(updatedCodex.apiKey, 'sk-gateway-secret-001');
    expect(updatedCodex.model, 'gpt-5.2-codex');
    expect(find.textContaining('已同步共享通道「统一企业网关」'), findsOneWidget);

    // Shared channel card renders below profile form.
    final channelCard =
        find.byKey(const ValueKey('shared-channel-card-ch-gateway'));
    await tester.scrollUntilVisible(
      channelCard,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(channelCard, findsOneWidget);
    expect(find.text('统一企业网关'), findsOneWidget);
  });

  testWidgets(
      'Codex quick-bind picker disables incompatible official Anthropic channels',
      (tester) async {
    final codexProfile = ProviderProfile(
      id: 'codex-prof',
      name: '官方 Codex CLI',
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: 'sk-old-codex',
      baseUrl: 'https://existing.codex.example/v1',
      model: 'gpt-5-codex',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([codexProfile]);
    await prefs.setActiveProfileId(codexProfile.id);

    final channelService = ModelChannelService(preferencesService: prefs);
    await channelService.saveChannel(
      ModelChannel(
        id: 'ch-ant-official',
        name: 'Anthropic 官方',
        apiFormat: ProviderProfile.anthropicFormat,
        baseUrl: 'https://api.anthropic.com',
        models: const ['claude-sonnet-4'],
        syncToCodex: true,
        syncToMedia: true,
      ),
      apiKey: 'sk-ant-secret',
    );
    await channelService.saveChannel(
      ModelChannel(
        id: 'ch-valid-oai',
        name: '兼容聚合网关',
        apiFormat: ProviderProfile.openaiFormat,
        baseUrl: 'https://gateway.example/v1',
        models: const ['gpt-5-codex'],
        syncToCodex: true,
        syncToMedia: true,
      ),
      apiKey: 'sk-oai-secret',
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: ModelApiSettingsScreen(initialProfileId: 'codex-prof'),
      ),
    );
    await tester.pumpAndSettle();

    final bindBtn = find.byKey(const ValueKey('codex-bind-channel-button'));
    await tester.scrollUntilVisible(
      bindBtn,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(bindBtn);
    await tester.pumpAndSettle();

    final antTileFinder =
        find.byKey(const ValueKey('codex-bind-option-ch-ant-official'));
    final validTileFinder =
        find.byKey(const ValueKey('codex-bind-option-ch-valid-oai'));
    expect(antTileFinder, findsOneWidget);
    expect(validTileFinder, findsOneWidget);

    final antTile = tester.widget<ListTile>(antTileFinder);
    final validTile = tester.widget<ListTile>(validTileFinder);
    expect(antTile.enabled, isFalse);
    expect(antTile.onTap, isNull);
    expect(validTile.enabled, isTrue);

    // Tapping the disabled official Anthropic option does not close the sheet
    // or overwrite the existing Codex profile.
    await tester.tap(antTileFinder, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(antTileFinder, findsOneWidget);
    final unchanged = prefs.profiles.firstWhere((p) => p.id == 'codex-prof');
    expect(unchanged.baseUrl, 'https://existing.codex.example/v1');
    expect(unchanged.apiKey, 'sk-old-codex');
  });

  testWidgets(
      'Media model picker blocks catalog fetch when only an official Anthropic profile exists (unbound or explicit)',
      (tester) async {
    final antProfile = ProviderProfile(
      id: 'ant-only',
      name: 'Anthropic Official',
      apiFormat: ProviderProfile.anthropicFormat,
      apiKey: 'sk-ant-do-not-leak',
      baseUrl: '',
      model: 'claude-sonnet-4',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    await prefs.setProfiles([antProfile]);
    await prefs.setActiveProfileId(antProfile.id);
    prefs.mediaProfileId = null;

    var fetchCalls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: ModelApiSettingsScreen(
          initialProfileId: antProfile.id,
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async {
            fetchCalls++;
            return const ['gpt-image-1'];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final imagePickerBtn = find.byKey(const ValueKey('media-row-image'));
    await tester.scrollUntilVisible(
      imagePickerBtn,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    // Case 1: unbound mediaProfileId -> resolveMediaProfile() returns null -> no fetch.
    await tester.tap(imagePickerBtn);
    await tester.pumpAndSettle();
    expect(fetchCalls, 0);

    // Case 2: explicitly bound to the blank-URL Anthropic profile -> blocked before fetch.
    prefs.mediaProfileId = antProfile.id;
    await tester.pumpWidget(
      MaterialApp(
        home: ModelApiSettingsScreen(
          key: const ValueKey('explicit-ant-screen'),
          initialProfileId: antProfile.id,
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async {
            fetchCalls++;
            return const ['gpt-image-1'];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    final imagePickerBtn2 = find.byKey(const ValueKey('media-row-image'));
    await tester.scrollUntilVisible(
      imagePickerBtn2,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(imagePickerBtn2);
    await tester.pumpAndSettle();
    expect(fetchCalls, 0);
  });
}
