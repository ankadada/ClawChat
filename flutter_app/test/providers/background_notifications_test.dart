import 'dart:async';
import 'dart:io';

import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/models/scheduled_task.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/chat_screen.dart';
import 'package:clawchat/screens/settings_subpages.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/draft_store.dart';
import 'package:clawchat/services/llm_service.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:clawchat/services/skill_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _InMemoryDraftStorage implements DraftProtectedStorage {
  String? _value;

  @override
  Future<String?> read(String key) async => _value;

  @override
  Future<void> write(String key, String value) async => _value = value;

  @override
  Future<void> delete(String key) async => _value = null;
}

class _ControlledLlmService extends LlmService {
  _ControlledLlmService(super.config, this._streamFactory);

  final Stream<StreamEvent> Function() _streamFactory;

  @override
  Stream<StreamEvent> chatStream({
    required String system,
    required List<Map<String, dynamic>> messages,
    List<ToolDefinition> tools = const [],
  }) =>
      _streamFactory();

  @override
  Future<LlmResponse> chat({
    required String system,
    required List<Map<String, dynamic>> messages,
    List<ToolDefinition> tools = const [],
    int? maxTokensOverride,
    double? temperatureOverride,
    bool omitTemperature = false,
  }) async {
    return const LlmResponse(
      content: [ContentBlock(type: 'text', text: '["下一步查看详情"]')],
      stopReason: 'end_turn',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  late Map<String, String> secureStorage;
  late Directory tempDir;

  setUp(() {
    secureStorage = {};
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    tempDir = Directory.systemTemp.createTempSync('clawchat_bg_notify_test_');
    NativeBridge.showAgentCompleteNotificationForTesting = null;
    NativeBridge.syncScheduledTaskWakeupForTesting = null;

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      return tempDir.path;
    });
    messenger.setMockMethodCallHandler(secureStorageChannel, (call) async {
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
        case 'readAll':
          return Map<String, String>.from(secureStorage);
      }
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(secureStorageChannel, null);
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    NativeBridge.showAgentCompleteNotificationForTesting = null;
    NativeBridge.syncScheduledTaskWakeupForTesting = null;
    PreferencesService.resetForTesting();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<ChatProvider> buildProvider({
    required Stream<StreamEvent> Function() streamFactory,
  }) async {
    final scheduleService = ScheduleService(
      storageDirProvider: () async => tempDir,
    );
    final skillService = SkillService(
      userSkillsDirProvider: () async =>
          Directory('${tempDir.path}/skills')..createSync(recursive: true),
      extraScanDirsProvider: () async => const [],
      assetLoader: (_) async => throw StateError('skip assets in unit test'),
    );

    final provider = ChatProvider(
      draftStore: DraftStore(storage: _InMemoryDraftStorage()),
      skillService: skillService,
      scheduleService: scheduleService,
      enableScheduleTicker: false,
      llmFactory: (config) => _ControlledLlmService(config, streamFactory),
    );
    await provider.init();
    await provider.prefs.updateActiveProfile(
      provider.activeProfile.copyWith(
        apiFormat: ProviderProfile.openaiFormat,
        apiKey: 'sk-test-key',
        baseUrl: 'https://example.invalid/v1',
        model: 'gpt-4o-mini',
      ),
    );
    return provider;
  }

  test('notifyOnComplete gates Android background completion notifications', () async {
    final notified = <({String sessionId, String title, String preview})>[];
    NativeBridge.showAgentCompleteNotificationForTesting = ({
      required String sessionId,
      required String sessionTitle,
      required String preview,
    }) async {
      notified.add((sessionId: sessionId, title: sessionTitle, preview: preview));
    };

    final provider = await buildProvider(
      streamFactory: () async* {
        yield TextDelta('后台汇总已完成');
        yield StreamDone(
          const LlmResponse(
            content: [ContentBlock(type: 'text', text: '后台汇总已完成')],
            stopReason: 'end_turn',
          ),
        );
      },
    );
    addTearDown(provider.dispose);

    provider.setAppInBackground(true);
    expect(provider.notifyOnComplete, isTrue);

    await provider.sendMessage('跑个后台任务');
    expect(notified.length, 1);
    expect(notified.first.preview, contains('后台汇总已完成'));

    // Disabling notifyOnComplete suppresses subsequent completion notifications.
    provider.setNotifyOnComplete(false);
    await provider.sendMessage('第二次静默后台任务');
    expect(notified.length, 1);
  });

  test('saving, disabling, and running due schedules syncs alarm without stealing focus', () async {
    final syncEvents = <({int? nextRunAtMs, String? taskTitle, String? taskId})>[];
    NativeBridge.syncScheduledTaskWakeupForTesting = ({
      int? nextRunAtMs,
      String? taskTitle,
      String? taskId,
    }) async {
      syncEvents.add((
        nextRunAtMs: nextRunAtMs,
        taskTitle: taskTitle,
        taskId: taskId,
      ));
      return true;
    };

    final provider = await buildProvider(
      streamFactory: () async* {
        yield TextDelta('每日简报已整理完成');
        yield StreamDone(
          const LlmResponse(
            content: [ContentBlock(type: 'text', text: '每日简报已整理完成')],
            stopReason: 'end_turn',
          ),
        );
      },
    );
    addTearDown(provider.dispose);

    final activeSessionId = provider.currentSessionId!;

    syncEvents.clear();
    final saved = await provider.saveScheduledTask(
      ScheduledTask(
        id: 'task-1',
        title: '晨间简报',
        prompt: '总结今日安排',
        cadence: ScheduleCadence.daily,
        hour: 9,
        minute: 0,
        enabled: true,
        createdAt: DateTime(2026, 11, 30, 8, 0),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(syncEvents, isNotEmpty);
    expect(syncEvents.last.taskId, 'task-1');
    expect(syncEvents.last.taskTitle, '晨间简报');
    expect(syncEvents.last.nextRunAtMs, saved.nextRunAt?.millisecondsSinceEpoch);

    // Running a scheduled task does NOT steal active session focus and emits in-app notice.
    await provider.runScheduledTaskNow('task-1');
    expect(provider.currentSessionId, activeSessionId);
    expect(provider.inAppCompletionNotice, isNotNull);
    expect(provider.inAppCompletionNotice!.sessionTitle, contains('晨间简报'));

    // Disabling cancels native alarm (nextRunAtMs == null).
    await provider.toggleScheduledTask('task-1', false);
    await Future<void>.delayed(Duration.zero);
    expect(syncEvents.last.nextRunAtMs, isNull);
  });

  testWidgets(
    'background session finishing while user chats in another session shows in-app banner & jumps on tap',
    (tester) async {
      final controller = StreamController<StreamEvent>();
      late ChatProvider provider;
      late String sessionAId;
      late Future<void> runFuture;

      await tester.runAsync(() async {
        provider = await buildProvider(
          streamFactory: () => controller.stream,
        );
        final sessionA = provider.currentSession!;
        sessionAId = sessionA.id;
        await provider.renameSession(sessionA.id, '长耗时分析');

        runFuture = provider.sendMessage('分析全部数据', sessionId: sessionA.id);
        for (var i = 0; i < 40 && !controller.hasListener; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }

        // Switch to Session B while Session A is still running in the foreground app.
        final sessionB = await provider.createNewSession(reuseEmpty: false);
        expect(provider.currentSessionId, sessionB.id);
      });
      addTearDown(provider.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ChatProvider>.value(value: provider),
            ChangeNotifierProvider<BrowserService>(
              create: (_) => BrowserService(),
            ),
          ],
          child: MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: const MediaQuery(
              data: MediaQueryData(
                size: Size(353, 792),
                textScaler: TextScaler.linear(1.3),
              ),
              child: ChatScreen(),
            ),
          ),
        ),
      );
      await tester.pump();

      // Finish Session A while viewing Session B.
      await tester.runAsync(() async {
        controller.add(TextDelta('关键结论：留存提升 12%'));
        controller.add(
          StreamDone(
            const LlmResponse(
              content: [ContentBlock(type: 'text', text: '关键结论：留存提升 12%')],
              stopReason: 'end_turn',
            ),
          ),
        );
        await controller.close();
        await runFuture;
      });
      await tester.pump();

      expect(
        find.byKey(const ValueKey('chat-background-complete-banner')),
        findsOneWidget,
      );
      expect(find.textContaining('长耗时分析'), findsOneWidget);
      expect(find.textContaining('留存提升 12%'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Tap "查看" jumps straight back to Session A and clears the banner.
      await tester.tap(
        find.byKey(const ValueKey('chat-background-complete-open')),
      );
      await tester.pump();
      expect(provider.currentSessionId, sessionAId);
      expect(
        find.byKey(const ValueKey('chat-background-complete-banner')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'PermissionsSettingsScreen renders notification toggle, channel status & exact alarm rows cleanly',
    (tester) async {
      late ChatProvider provider;
      await tester.runAsync(() async {
        provider = await buildProvider(
          streamFactory: () async* {},
        );
      });
      addTearDown(provider.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider<ChatProvider>.value(
          value: provider,
          child: MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: const MediaQuery(
              data: MediaQueryData(
                size: Size(353, 792),
                textScaler: TextScaler.linear(1.3),
              ),
              child: PermissionsSettingsScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = find.byKey(
        const ValueKey('settings-notify-on-complete-switch'),
      );
      await tester.scrollUntilVisible(toggle, 200);
      expect(toggle, findsOneWidget);
      expect(
        find.byKey(const ValueKey('settings-notification-status-entry')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('settings-exact-alarm-entry')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      expect(provider.notifyOnComplete, isTrue);
      await tester.tap(toggle);
      await tester.pump();
      expect(provider.notifyOnComplete, isFalse);
    },
  );
}
