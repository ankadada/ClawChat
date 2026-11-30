import 'package:clawchat/l10n/app_strings.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/screens/model_api_settings_screen.dart';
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
    secureStorage = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (call) async {
      final args = Map<String, dynamic>.from(call.arguments as Map? ?? {});
      final key = args['key']?.toString();
      switch (call.method) {
        case 'read':
          return key == null ? null : secureStorage[key];
        case 'write':
          if (key != null) secureStorage[key] = args['value']?.toString() ?? '';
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

  testWidgets('initial load failure is sanitized and retryable',
      (tester) async {
    var attempts = 0;
    await tester.pumpWidget(MaterialApp(
      home: ModelApiSettingsScreen(
        settingsLoadGate: () async {
          if (++attempts == 1) throw StateError('private storage detail');
        },
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.modelSettingsLoadFailed), findsOneWidget);
    expect(find.textContaining('private storage detail'), findsNothing);
    await tester.tap(find.text(AppStrings.retry));
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.modelSettingsLoadFailed), findsNothing);
    expect(attempts, 2);
  });

  testWidgets(
      'omits unused chat fallback card and supports multi-model media configuration with custom IDs',
      (tester) async {
    await prefs.setProfiles([
      ProviderProfile(
        id: 'corp',
        name: '公司代理',
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-corp-key',
        baseUrl: 'https://proxy.corp.example/v1',
        model: 'deepseek-chat',
        maxTokens: 8192,
        thinkingBudget: 0,
        temperature: 0.7,
      ),
    ]);
    prefs.activeProfileId = 'corp';

    await tester.pumpWidget(MaterialApp(
      home: ModelApiSettingsScreen(
        modelFetcher: ({
          required String apiFormat,
          required String apiKey,
          String? baseUrl,
        }) async =>
            const [
          'qwen/qwen-audio-3.1-tts-plus',
          'elevenlabs/eleven_multilingual_v2',
        ],
      ),
    ));
    await tester.pumpAndSettle();

    // Dead chat fallback UI card should no longer appear.
    expect(find.text(AppStrings.modelFallback), findsNothing);

    final ttsBtn = find.byKey(const ValueKey('media-row-tts'));
    await tester.scrollUntilVisible(
      ttsBtn,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(ttsBtn);
    await tester.pumpAndSettle();

    await tester.tap(find.text('qwen/qwen-audio-3.1-tts-plus'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('media-model-custom-input')),
      'elevenlabs/eleven_v3',
    );
    await tester.tap(find.byKey(const ValueKey('media-model-custom-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('media-model-confirm-button')));
    await tester.pumpAndSettle();

    expect(prefs.ttsModels, [
      'qwen/qwen-audio-3.1-tts-plus',
      'elevenlabs/eleven_v3',
    ]);
    expect(prefs.ttsModel, 'qwen/qwen-audio-3.1-tts-plus');
  });

  testWidgets(
      'aux model and fallback models support searchable picker dialogs, clear buttons, and toggle chips',
      (tester) async {
    await prefs.setProfiles([
      ProviderProfile(
        id: 'byok',
        name: 'BYOK',
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-byok',
        baseUrl: 'https://proxy.example/v1',
        model: 'byok-openai/gpt-5',
        savedModels: const [
          'byok-openai/gpt-5',
          'byok-openai-codex/gpt-6.1-terra',
        ],
        maxTokens: 8192,
        thinkingBudget: 0,
        temperature: 0.7,
      ),
    ]);
    prefs.activeProfileId = 'byok';

    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(
          size: Size(353, 792),
          textScaler: TextScaler.linear(1.3),
        ),
        child: ModelApiSettingsScreen(
          modelFetcher: ({
            required String apiFormat,
            required String apiKey,
            String? baseUrl,
          }) async =>
              const [
            'byok-openai/gpt-5',
            'byok-openai/gpt-5-mini',
            'byok-openai-codex/gpt-6.1-terra',
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final auxPicker = find.byKey(const ValueKey('aux-model-picker-button'));
    await tester.scrollUntilVisible(
      auxPicker,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    // 1) Pick auxiliary model via searchable dialog (1-tap select).
    await tester.tap(auxPicker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('byok-openai-codex/gpt-6.1-terra').last);
    await tester.pumpAndSettle();
    expect(prefs.auxModel, 'byok-openai-codex/gpt-6.1-terra');

    // Clear auxiliary model via clear button.
    await tester.tap(find.byKey(const ValueKey('aux-model-clear-button')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(prefs.auxModel, isNull);

    // 2) Pick fallback models via multi-select dialog.
    final fallbackPicker =
        find.byKey(const ValueKey('fallback-models-picker-button'));
    await tester.scrollUntilVisible(
      fallbackPicker,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(fallbackPicker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('byok-openai-codex/gpt-6.1-terra').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('multi-model-confirm-button')));
    await tester.pumpAndSettle();
    expect(prefs.fallbackModels, ['byok-openai-codex/gpt-6.1-terra']);

    // FilterChip reflects selected state and toggles removal cleanly.
    final chip = find.widgetWithText(
      FilterChip,
      'byok-openai-codex/gpt-6.1-terra',
    );
    await tester.scrollUntilVisible(
      chip,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(tester.widget<FilterChip>(chip).selected, isTrue);
    await tester.tap(chip);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(prefs.fallbackModels, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'generation & context cards configure thinking chips, maxTokens, 32K..1M context budgets & smart temperature',
      (tester) async {
    await prefs.setProfiles([
      ProviderProfile(
        id: 'std',
        name: '标准代理',
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-std',
        baseUrl: 'https://proxy.example/v1',
        model: 'deepseek-chat',
        maxTokens: 8192,
        thinkingBudget: 0,
        temperature: 0.7,
      ),
      ProviderProfile(
        id: 'claude-native',
        name: 'Claude',
        apiFormat: ProviderProfile.anthropicFormat,
        apiKey: 'sk-ant',
        baseUrl: 'https://api.anthropic.com',
        model: 'claude-sonnet-4-20250514',
        maxTokens: 8192,
        thinkingBudget: 20000,
        temperature: 0.7,
      ),
    ]);
    prefs.activeProfileId = 'std';

    await tester.pumpWidget(const MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(353, 792),
          textScaler: TextScaler.linear(1.3),
        ),
        child: ModelApiSettingsScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    // 1) Thinking chip updates profile thinkingBudget and shows OpenAI reasoning_effort mapping.
    final thinkHigh = find.byKey(const ValueKey('thinking-chip-20000'));
    await tester.scrollUntilVisible(
      thinkHigh,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(thinkHigh);
    await tester.pumpAndSettle();
    expect(find.textContaining('reasoning_effort = "high"'), findsOneWidget);

    // 2) Max output tokens chip updates profile.maxTokens.
    final max32k = find.byKey(const ValueKey('max-tokens-chip-32768'));
    await tester.scrollUntilVisible(
      max32k,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(max32k);
    await tester.pumpAndSettle();

    // 3) Temperature quick preset works on standard non-reasoning chat model.
    final temp03 = find.byKey(const ValueKey('temp-preset-0.3'));
    await tester.scrollUntilVisible(
      temp03,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(temp03);
    await tester.pumpAndSettle();

    // 4) Context budget supports 128K / 400K / 1M cleanly.
    final ctx400k = find.byKey(const ValueKey('context-budget-chip-400000'));
    await tester.scrollUntilVisible(
      ctx400k,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(ctx400k);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(prefs.activeProfile.thinkingBudget, 20000);
    expect(prefs.activeProfile.maxTokens, 32768);
    expect(prefs.activeProfile.temperature, closeTo(0.3, 0.01));
    expect(prefs.contextTokenBudget, 400000);
    expect(tester.takeException(), isNull);

    // 5) Anthropic profile with thinking enabled shows smart temperature auto notice.
    await tester.pumpWidget(const MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: Size(353, 792),
          textScaler: TextScaler.linear(1.3),
        ),
        child: ModelApiSettingsScreen(
          key: ValueKey('claude-view'),
          initialProfileId: 'claude-native',
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final autoNotice = find.byKey(const ValueKey('temperature-auto-notice'));
    await tester.scrollUntilVisible(
      autoNotice,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(autoNotice, findsOneWidget);
    expect(find.textContaining('Anthropic 协议要求由模型固定温度'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
