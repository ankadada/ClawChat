import 'dart:async';

import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/services/preferences_service.dart';
import 'package:clawchat/services/tools/tool_policy.dart';
import 'package:clawchat/widgets/chat/tool_approval_banner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Widget wrap(Widget child) => MaterialApp(
        home: Scaffold(body: child),
      );

  testWidgets('renders colored diff preview and toggles to raw JSON arguments',
      (tester) async {
    final approval = PendingToolApproval(
      request: const ToolApprovalRequest(
        toolName: 'edit_file',
        arguments: {
          'path': 'main.dart',
          'old_string': 'oldVal',
          'new_string': 'newVal',
        },
        risk: ToolRisk.moderate,
        operationId: 'op-diff-1',
        preview: ToolApprovalPreview(
          title: '编辑文件',
          detail: '/root/workspace/main.dart（匹配 1 处）',
          diff: '@@ -1,3 +1,3 @@\n  final a = 1;\n- final b = oldVal;\n+ final b = newVal;',
        ),
      ),
      completer: Completer<bool>(),
    );

    await tester.pumpWidget(
      wrap(
        ToolApprovalBanner(
          approval: approval,
          policyMode: PreferencesService.toolApprovalSessionFirst,
          onChangePolicy: (_) {},
          onRespond: (_, {allowForSession = false, allowBashPrefix = false}) {},
        ),
      ),
    );

    expect(find.text('编辑文件 · edit_file'), findsOneWidget);
    expect(find.text('/root/workspace/main.dart（匹配 1 处）'), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-diff-preview')), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-raw-args-preview')), findsNothing);
    expect(find.text('- final b = oldVal;'), findsOneWidget);
    expect(find.text('+ final b = newVal;'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('approval-toggle-raw-args')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('approval-diff-preview')), findsNothing);
    expect(find.byKey(const ValueKey('approval-raw-args-preview')), findsOneWidget);
    expect(find.text('查看变更差异'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('approval-toggle-raw-args')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('approval-diff-preview')), findsOneWidget);
  });

  testWidgets('falls back to raw JSON view when preview is null',
      (tester) async {
    final approval = PendingToolApproval(
      request: const ToolApprovalRequest(
        toolName: 'bash',
        arguments: {'command': 'ls -la'},
        risk: ToolRisk.dangerous,
        operationId: 'op-raw-1',
      ),
      completer: Completer<bool>(),
    );

    await tester.pumpWidget(
      wrap(
        ToolApprovalBanner(
          approval: approval,
          policyMode: PreferencesService.toolApprovalSessionFirst,
          onChangePolicy: (_) {},
          onRespond: (_, {allowForSession = false, allowBashPrefix = false}) {},
        ),
      ),
    );

    expect(find.text('请求执行工具：bash'), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-diff-preview')), findsNothing);
    expect(find.byKey(const ValueKey('approval-raw-args-preview')), findsOneWidget);
    expect(find.byKey(const ValueKey('approval-toggle-raw-args')), findsNothing);
  });
}
