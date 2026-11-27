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
}
