import 'package:clawchat/screens/settings/notification_diagnostics_sheet.dart';
import 'package:clawchat/services/native_bridge.dart';
import 'package:clawchat/services/native_feel_and_live_bridge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  NotificationDiagnosticsReport buildSampleReport({
    bool android16Supported = true,
    bool promotedAllowed = false,
    bool isHyperOs = false,
  }) {
    return NotificationDiagnosticsReport(
      granted: true,
      notificationsEnabled: true,
      canScheduleExactAlarms: true,
      sdkInt: android16Supported ? 36 : 35,
      manufacturer: isHyperOs ? 'Xiaomi' : 'Google',
      isHyperOs: isHyperOs,
      hyperOsVersion: isHyperOs ? 'OS2.0' : '',
      android16Supported: android16Supported,
      promotedLiveUpdatesAllowed: promotedAllowed,
      oemGuideType: android16Supported
          ? 'android16_live_updates'
          : (isHyperOs ? 'hyperos_focus' : 'standard'),
      oemGuideSummary: android16Supported
          ? 'Android 16 支持实时状态胶囊，请在系统通知设置中允许实时更新。'
          : '检测到小米 HyperOS 设备：请开启焦点通知权限。',
      overallReady: true,
      channels: const [
        NotificationChannelDiagnostic(
          key: 'status',
          id: 'clawchat_status_v2',
          name: 'ClawChat 运行状态',
          enabled: true,
          importance: 2,
          isHighImportance: false,
        ),
        NotificationChannelDiagnostic(
          key: 'approval',
          id: 'clawchat_approval_v1',
          name: 'ClawChat 待确认操作',
          enabled: true,
          importance: 4,
          isHighImportance: true,
        ),
        NotificationChannelDiagnostic(
          key: 'completion',
          id: 'clawchat_agent_complete_v2',
          name: 'ClawChat Agent',
          enabled: true,
          importance: 4,
          isHighImportance: true,
        ),
        NotificationChannelDiagnostic(
          key: 'failure',
          id: 'clawchat_agent_failure_v1',
          name: 'ClawChat 任务异常',
          enabled: true,
          importance: 4,
          isHighImportance: true,
        ),
      ],
    );
  }

  testWidgets(
      'NotificationDiagnosticsSheet shows all 4 channels, OEM guide & sends test notification at 353dp',
      (tester) async {
    String? sentChannelKey;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: MediaQuery(
          data: const MediaQueryData(size: Size(353, 792)),
          child: Scaffold(
            body: NotificationDiagnosticsSheet(
              diagnosticsLoader: () async => buildSampleReport(),
              testSender: ({String channelKey = 'completion'}) async {
                sentChannelKey = channelKey;
                return const TestNotificationResult(
                  sent: true,
                  channelId: 'clawchat_agent_complete_v2',
                  reason: 'ok',
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('notification-diagnostics-sheet')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('notification-channel-row-status')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('notification-channel-row-approval')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('notification-channel-row-completion')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('notification-channel-row-failure')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('notification-oem-live-guide-card')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('notification-send-test-button')),
    );
    await tester.pumpAndSettle();

    expect(sentChannelKey, 'completion');
    expect(
      find.byKey(const ValueKey('notification-test-feedback-banner')),
      findsOneWidget,
    );
    expect(find.textContaining('测试通知已发送'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'NotificationDiagnosticsSheet recovers cleanly when loader or test sender throws',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: NotificationDiagnosticsSheet(
            diagnosticsLoader: () async => throw StateError('bridge error'),
            testSender: ({String channelKey = 'completion'}) async =>
                throw StateError('send failed'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('暂不支持原生通知诊断'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('notification-send-test-button')),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  test('NotificationStatusSummaryTile formats readiness states cleanly', () {
    expect(
      NotificationStatusSummaryTile.subtitleFor(null),
      contains('4 个分场景通道'),
    );
    expect(
      NotificationStatusSummaryTile.subtitleFor(
        const NotificationReadinessStatus(
          granted: false,
          notificationsEnabled: true,
          completionChannelEnabled: true,
          completionChannelHigh: true,
          canScheduleExactAlarms: true,
        ),
      ),
      contains('未授权'),
    );
    expect(
      NotificationStatusSummaryTile.subtitleFor(
        const NotificationReadinessStatus(
          granted: true,
          notificationsEnabled: true,
          completionChannelEnabled: true,
          completionChannelHigh: true,
          canScheduleExactAlarms: true,
        ),
      ),
      contains('已就绪'),
    );
  });
}
