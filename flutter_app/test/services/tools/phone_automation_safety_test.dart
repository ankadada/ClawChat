import 'dart:async';

import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/widgets/chat/phone_takeover_banner.dart';
import 'package:clawchat/widgets/chat/tool_approval_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late PreferencesService prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, (_) async => null);
    prefs = PreferencesService();
    await prefs.init();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureStorageChannel, null);
    PreferencesService.resetForTesting();
  });

  test('forcePromptOnce never auto-approves or persists into session memory', () async {
    final provider = ChatProvider(
      prefs: prefs,
      enableScheduleTicker: false,
    );
    addTearDown(provider.dispose);

    prefs.toolApprovalPolicy = PreferencesService.toolApprovalSandboxAuto;
    // Approve regular android_ui for session first.
    final initialFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'dump'},
        risk: ToolRisk.dangerous,
        operationId: 'op-1',
      ),
      sessionId: 's1',
      sessionTitle: 'Test',
    );
    expect(provider.pendingApprovalForSession('s1'), isNotNull);
    provider.respondToToolApproval(true, allowForSession: true, sessionId: 's1');
    expect(await initialFuture, isTrue);

    // Subsequent normal android_ui auto-approves via session memory.
    final normalOk = await provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'scroll', 'direction': 'down'},
        risk: ToolRisk.dangerous,
        operationId: 'op-2',
      ),
      sessionId: 's1',
      sessionTitle: 'Test',
    );
    expect(normalOk, isTrue);

    // Irreversible forcePromptOnce MUST still prompt!
    final forcedFuture = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'click', 'node_id': 9},
        risk: ToolRisk.dangerous,
        operationId: 'op-irrev-1',
        forcePromptOnce: true,
        preview: ToolApprovalPreview(
          title: '不可逆高危操作确认 · 支付',
          detail: '点击「立即支付 ¥89.00」',
        ),
      ),
      sessionId: 's1',
      sessionTitle: 'Test',
    );
    final pending = provider.pendingApprovalForSession('s1');
    expect(pending, isNotNull);
    expect(pending!.request.forcePromptOnce, isTrue);

    // Notification detail carries irreversible preview.
    final notifDetail = ChatProvider.formatApprovalNotificationDetail(
      pending.request,
      const {},
    );
    expect(notifDetail, contains('不可逆高危操作确认 · 支付'));
    expect(notifDetail, contains('立即支付'));

    // Approving from native notification MUST still succeed without memorizing for session.
    expect(
      provider.handleNativeToolApprovalDecision(
        sessionId: 's1',
        approvalId: 'op-irrev-1',
        approved: true,
      ),
      isTrue,
    );
    expect(await forcedFuture, isTrue);

    // A second forcePromptOnce request STILL prompts even after native approval.
    final forcedSecond = provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'click', 'node_id': 10},
        risk: ToolRisk.dangerous,
        operationId: 'op-irrev-2',
        forcePromptOnce: true,
      ),
      sessionId: 's1',
      sessionTitle: 'Test',
    );
    expect(provider.pendingApprovalForSession('s1'), isNotNull);
    provider.respondToToolApproval(false, sessionId: 's1');
    expect(await forcedSecond, isFalse);
  });

  test('request_takeover bypasses pre-execution approval prompt', () async {
    final provider = ChatProvider(
      prefs: prefs,
      enableScheduleTicker: false,
    );
    addTearDown(provider.dispose);

    prefs.toolApprovalPolicy = PreferencesService.toolApprovalAlways;
    final ok = await provider.requestToolApprovalForTesting(
      const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'request_takeover', 'reason': '请完成验证码'},
        risk: ToolRisk.dangerous,
        operationId: 'op-takeover',
      ),
      sessionId: 's2',
      sessionTitle: 'Test',
    );
    expect(ok, isTrue);
    expect(provider.pendingApprovalForSession('s2'), isNull);
  });

  testWidgets('ToolApprovalBanner hides session-allow and policy pill for forcePromptOnce', (tester) async {
    bool? decision;
    bool? sessionAllow;
    final approval = PendingToolApproval(
      request: const ToolApprovalRequest(
        toolName: 'android_ui',
        arguments: {'action': 'click', 'node_id': 12},
        risk: ToolRisk.dangerous,
        operationId: 'op-banner',
        forcePromptOnce: true,
        preview: ToolApprovalPreview(
          title: '不可逆高危操作确认 · 支付',
          detail: '将在 com.taobao.taobao 中执行：点击「立即支付」',
        ),
      ),
      completer: Completer<bool>(),
      sessionId: 's1',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ToolApprovalBanner(
            approval: approval,
            policyMode: PreferencesService.toolApprovalAuto,
            onChangePolicy: (_) {},
            onRespond: (approved, {bool allowForSession = false, bool allowBashPrefix = false}) {
              decision = approved;
              sessionAllow = allowForSession;
            },
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('approval-irreversible-badge')), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-policy-pill')), findsNothing);
    expect(find.byKey(const ValueKey('approval-allow-session-button')), findsNothing);
    expect(find.byKey(const ValueKey('approval-allow-once-button')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('approval-allow-once-button')));
    expect(decision, isTrue);
    expect(sessionAllow, isFalse);
  });

  testWidgets('PhoneTakeoverBanner renders reason and fires done and skip callbacks', (tester) async {
    var doneCount = 0;
    var skipCount = 0;
    final prompt = PhoneTakeoverPrompt(
      requestId: 'req-ui',
      sessionId: 's1',
      reason: '请完成滑块验证码后点击继续',
      startedAt: DateTime(2026, 12, 6),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PhoneTakeoverBanner(
            prompt: prompt,
            onDone: () => doneCount++,
            onSkip: () => skipCount++,
          ),
        ),
      ),
    );

    expect(find.text('请完成滑块验证码后点击继续'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('takeover-done-button')));
    await tester.tap(find.byKey(const ValueKey('takeover-skip-button')));
    expect(doneCount, 1);
    expect(skipCount, 1);
  });
}
