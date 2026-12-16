import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/provider_profile.dart';
import 'package:clawchat/services/engine_handoff_service.dart';
import 'package:clawchat/widgets/chat/engine_handoff_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ChatSession _buildSampleSession() {
  return ChatSession(
    id: 'sess-handoff-1',
    title: '实现 HTML 沙盒预览',
    messages: [
      // m0: User goal with checklist items
      ChatMessage.user(
        '请重构代码渲染并补齐安全单测\n- 拆分 CodeBlockCard\n- 拦截外链跳转',
      ),
      // m1: Assistant reads file, updates todos, edits file
      ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(
            id: 'tu-read',
            name: 'read_file',
            input: {'path': 'lib/widgets/streaming_text.dart'},
          ),
          ToolUseContent(
            id: 'tu-todo',
            name: 'todo_write',
            input: {
              'todos': [
                {'content': '分析现有 Markdown 渲染流程', 'status': 'completed'},
                {'content': '抽离 CodeBlockCard 与 HTML 预览', 'status': 'in_progress'},
                {'content': '补齐单元测试并跑 flutter test', 'status': 'pending'},
              ],
            },
          ),
          ToolUseContent(
            id: 'tu-edit',
            name: 'edit_file',
            input: {
              'path': 'lib/widgets/code_block_card.dart',
              'old_string': 'return CodeBlock();',
              'new_string': 'return HtmlCodePreviewCard();\n// sandboxed',
            },
          ),
        ],
      ),
      // m2: Tool results
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(
            toolUseId: 'tu-read',
            output: '1\tclass StreamingText {}',
          ),
          ToolResultContent(
            toolUseId: 'tu-todo',
            output: 'Updated task checklist (1/3 completed)',
          ),
          ToolResultContent(
            toolUseId: 'tu-edit',
            output: '@@ -1,1 +1,2 @@\n-return CodeBlock();\n+return HtmlCodePreviewCard();\n+// sandboxed',
          ),
        ],
      ),
      // m3: Assistant runs tests via bash and fails first, then passes
      ChatMessage(
        role: 'assistant',
        content: [
          ToolUseContent(
            id: 'tu-bash-1',
            name: 'bash',
            input: {'command': 'flutter test test/widgets/html_code_preview_test.dart'},
          ),
          ToolUseContent(
            id: 'tu-codex-change',
            name: 'codex_file_change',
            input: {
              'files': ['edit: lib/screens/html_preview_screen.dart'],
            },
          ),
          ToolUseContent(
            id: 'tu-bash-2',
            name: 'codex_bash',
            input: {'command': 'flutter analyze --no-fatal-infos'},
          ),
        ],
      ),
      // m4: Tool results for bash & codex tools
      ChatMessage(
        role: 'user',
        content: [
          ToolResultContent(
            toolUseId: 'tu-bash-1',
            output: 'Some tests failed.\nexit code: 1',
            isError: true,
          ),
          ToolResultContent(
            toolUseId: 'tu-codex-change',
            output: 'edit: lib/screens/html_preview_screen.dart',
          ),
          ToolResultContent(
            toolUseId: 'tu-bash-2',
            output: 'No issues found!\nexit code: 0',
            metadata: const {'exit_code': 0},
          ),
        ],
      ),
      // m5: Follow-up user instruction
      ChatMessage.user('请切换到 Codex CLI 继续补齐剩余测试'),
    ],
  );
}

void main() {
  test('extracts goals, todos, read/changed files, verifications, and provenance deterministically',
      () {
    final session = _buildSampleSession();

    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.direct,
    );

    expect(packet.sourceEngine, HandoffEngineKind.direct);
    expect(packet.targetEngine, HandoffEngineKind.codexCli);

    // Goals with provenance m0
    expect(packet.goals, hasLength(3));
    expect(packet.goals.first.text, '请重构代码渲染并补齐安全单测');
    expect(packet.goals.first.provenance.messageIndex, 0);
    expect(packet.goals.first.provenance.tag, 'm0');

    // Todos split with provenance m1#t1
    expect(packet.completedTodos, hasLength(1));
    expect(packet.completedTodos.single.content, '分析现有 Markdown 渲染流程');
    expect(packet.completedTodos.single.provenance.messageIndex, 1);
    expect(packet.completedTodos.single.provenance.toolIndex, 1);
    expect(packet.completedTodos.single.provenance.tag, 'm1#t1');

    expect(packet.pendingTodos, hasLength(2));
    expect(packet.pendingTodos.first.isInProgress, isTrue);

    // Files read & changed with provenance
    expect(packet.filesRead.map((f) => f.path),
        ['lib/widgets/streaming_text.dart']);
    expect(packet.filesRead.single.provenance.tag, 'm1#t0');

    expect(packet.filesChanged.map((f) => f.path), [
      'lib/widgets/code_block_card.dart',
      'lib/screens/html_preview_screen.dart',
    ]);
    expect(packet.filesChanged.first.diffSummary, '+2/-1');
    expect(packet.filesChanged.first.provenance.tag, 'm1#t2');
    expect(packet.filesChanged.last.provenance.tag, 'm3#t1');

    // Verifications with exit codes and pass/fail state
    expect(packet.verifications, hasLength(2));
    expect(packet.verifications.first.passed, isFalse);
    expect(packet.verifications.first.exitCode, 1);
    expect(packet.verifications.first.provenance.tag, 'm3#t0');

    expect(packet.lastVerification, isNotNull);
    expect(packet.lastVerification!.passed, isTrue);
    expect(packet.lastVerification!.exitCode, 0);
    expect(packet.lastVerification!.provenance.tag, 'm3#t2');

    // Recent user turns ignore tool_result messages
    expect(packet.recentUserMessages, hasLength(2));
    expect(packet.recentUserMessages.first.provenance.messageIndex, 0);
    expect(packet.recentUserMessages.last.provenance.messageIndex, 5);
  });

  test('toHandoffPrompt renders structured markdown and strictly enforces maxChars bound',
      () {
    final session = _buildSampleSession();
    final packet = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.direct,
    );

    final fullPrompt = packet.toHandoffPrompt(maxChars: 6000);
    expect(fullPrompt, contains('Cross-Engine Handoff (Direct -> Codex CLI)'));
    expect(fullPrompt, contains('## Goals'));
    expect(fullPrompt, contains('## Task Progress'));
    expect(fullPrompt, contains('## Files Changed'));
    expect(fullPrompt, contains('lib/widgets/code_block_card.dart'));
    expect(fullPrompt, contains('## Verification Outcomes'));
    expect(fullPrompt, contains('[PASS exit=0, m3#t2]'));
    expect(fullPrompt.length, lessThanOrEqualTo(6000));

    final boundedPrompt = packet.toHandoffPrompt(maxChars: 240);
    expect(boundedPrompt.length, lessThanOrEqualTo(240));
    expect(boundedPrompt, endsWith('...[truncated]'));
  });

  testWidgets(
      'EngineHandoffSheet shows structured summary and returns selected target profile + handoff prompt',
      (tester) async {
    final session = _buildSampleSession();
    final directToCodex = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.direct,
    );
    final codexProfile = ProviderProfile(
      id: 'codex-main',
      name: '官方 Codex',
      apiFormat: ProviderProfile.codexCliFormat,
      apiKey: 'sk-codex',
      baseUrl: 'https://proxy.example.com/v1',
      model: 'gpt-5-codex',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );
    final directProfile = ProviderProfile(
      id: 'direct-main',
      name: 'Claude 直连',
      apiFormat: ProviderProfile.anthropicFormat,
      apiKey: 'sk-ant',
      baseUrl: 'https://api.anthropic.com',
      model: 'claude-sonnet-4',
      maxTokens: 8192,
      thinkingBudget: 0,
      temperature: 0.7,
    );

    EngineHandoffSelection? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: ElevatedButton(
              onPressed: () async {
                result = await EngineHandoffSheet.show(
                  context,
                  packet: directToCodex,
                  availableProfiles: [directProfile, codexProfile],
                );
              },
              child: const Text('OPEN_HANDOFF'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('OPEN_HANDOFF'));
    await tester.pumpAndSettle();

    expect(find.textContaining('已完成 1 / 待办 2'), findsOneWidget);
    expect(find.text('lib/widgets/code_block_card.dart'), findsOneWidget);
    expect(find.text('通过 (exit 0)'), findsOneWidget);
    expect(find.text('切换到 Codex CLI 接着做'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('engine-handoff-confirm-button')));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.targetProfile.id, 'codex-main');
    expect(result!.handoffPrompt, contains('Direct -> Codex CLI'));

    // Also verify reverse direction CTA label (Codex CLI -> Direct)
    final codexToDirect = EngineHandoffService.buildPacket(
      session: session,
      sourceEngine: HandoffEngineKind.codexCli,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EngineHandoffSheet(
            packet: codexToDirect,
            availableProfiles: [directProfile, codexProfile],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('切回直连引擎接着做'), findsOneWidget);
  });
}
