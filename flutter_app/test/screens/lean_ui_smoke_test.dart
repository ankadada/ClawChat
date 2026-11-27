import 'dart:io';

import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/browser_screen.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/settings_screen.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemDraftStorage implements DraftProtectedStorage {
  String? _val;
  @override
  Future<String?> read(String key) async => _val;
  @override
  Future<void> write(String key, String value) async => _val = value;
  @override
  Future<void> delete(String key) async => _val = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    tempDir = await Directory.systemTemp.createTemp('clawchat_ui_smoke_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (_) async => tempDir.path);
    messenger.setMockMethodCallHandler(secureStorageChannel, (_) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<ChatProvider> buildReadyProvider() async {
    final provider = ChatProvider(
      draftStore: DraftStore(storage: _MemDraftStorage()),
      browserService: BrowserService(),
      skillService: SkillService(
        userSkillsDirProvider: () async =>
            Directory('${tempDir.path}/skills')..createSync(recursive: true),
        extraScanDirsProvider: () async => const [],
        assetLoader: (_) async => throw StateError('skip'),
      ),
    );
    await provider.init();
    return provider;
  }

  Widget wrapWithProviders(ChatProvider provider, Widget child) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ChatProvider>.value(value: provider),
        ChangeNotifierProvider<BrowserService>.value(
          value: provider.browserService,
        ),
      ],
      child: MaterialApp(home: child),
    );
  }

  testWidgets('ChatScreen renders pocket-agent welcome starters and quick tools', (tester) async {
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const ChatScreen()));
    await tester.pumpAndSettle();

    expect(find.text('口袋本地 Agent'), findsOneWidget);
    expect(find.text('浏览器自动化'), findsOneWidget);
    expect(find.text('内置浏览器'), findsOneWidget);
    expect(find.text('Linux 终端'), findsOneWidget);
  });

  testWidgets('BrowserScreen renders clean idle launcher without requiring native WebView', (tester) async {
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const BrowserScreen()));
    await tester.pumpAndSettle();

    expect(find.text('内置 Agent 浏览器'), findsOneWidget);
    expect(find.text('Hacker News'), findsOneWidget);
  });

  testWidgets('SettingsScreen exposes Accessibility UI Automation and SKILL.md controls', (tester) async {
    final provider = (await tester.runAsync(buildReadyProvider))!;
    addTearDown(provider.dispose);

    await tester.pumpWidget(wrapWithProviders(provider, const SettingsScreen()));
    await tester.pumpAndSettle();

    expect(find.text('模型与 API'), findsOneWidget);
    expect(find.text('启用 Android 无障碍 UI 自动化'), findsOneWidget);

    await tester.scrollUntilVisible(find.text('本地 Skills（SKILL.md）'), 250);
    expect(find.text('本地 Skills（SKILL.md）'), findsOneWidget);
  });
}
