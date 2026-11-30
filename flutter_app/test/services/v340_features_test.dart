import 'dart:io';

import 'package:clawchat/models/chat_models.dart';
import 'package:clawchat/models/scheduled_task.dart';
import 'package:clawchat/providers/chat_provider.dart';
import 'package:clawchat/screens/mermaid_preview_screen.dart';
import 'package:clawchat/screens/terminal_screen.dart';
import 'package:clawchat/services/chat_export_service.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:clawchat/services/workspace_git_service.dart';
import 'package:clawchat/widgets/math_renderer.dart';
import 'package:clawchat/widgets/tool_call_card.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WorkspaceGitService', () {
    test('parses branch, porcelain status, and unified diff cleanly', () {
      const sample = '''
__CLAW_GIT_BRANCH__
feature/diff-view
__CLAW_GIT_STATUS__
 M lib/main.dart
A  lib/new_file.dart
R  old.dart -> renamed.dart
?? notes.txt
__CLAW_GIT_DIFF__
diff --git a/lib/main.dart b/lib/main.dart
@@ -1,2 +1,2 @@
-old
+new
''';
      final snap = WorkspaceGitService.parseInspectOutput(sample);
      expect(snap.isRepo, isTrue);
      expect(snap.branch, 'feature/diff-view');
      expect(snap.entries.length, 4);
      expect(snap.entries[0].path, 'lib/main.dart');
      expect(snap.entries[0].shortBadge, 'M');
      expect(snap.entries[1].shortBadge, 'A');
      expect(snap.entries[2].originalPath, 'old.dart');
      expect(snap.entries[2].path, 'renamed.dart');
      expect(snap.entries[3].isUntracked, isTrue);
      expect(snap.diffText, contains('+new'));
    });

    test('rejects path traversal and quotes shell paths safely', () async {
      final svc = WorkspaceGitService(commandRunner: (_, {timeout = 15}) async {
        fail('commandRunner must not execute on path traversal');
      });
      final bad = await svc.inspect('/root/workspace', filePath: '../etc/passwd');
      expect(bad.isRepo, isFalse);
      expect(bad.error, isNotNull);

      expect(
        WorkspaceGitService.shellQuote("/root/workspace/o'reilly"),
        "'/root/workspace/o'\\''reilly'",
      );
    });
  });

  group('TerminalScreen.extractLoopbackUrls', () {
    test('strips ANSI escapes and normalizes 0.0.0.0 and [::1] to 127.0.0.1', () {
      const raw = '''
\x1B[32m  ➜  Local:   http://localhost:5173/\x1B[0m
  ➜  Network: http://0.0.0.0:8080/api
  ➜  IPv6:    http://[::1]:3000/app,
  Duplicate:  http://localhost:5173/
  External:   https://example.com:8443/
''';
      final urls = TerminalScreen.extractLoopbackUrls(raw);
      expect(urls, [
        'http://localhost:5173/',
        'http://127.0.0.1:8080/api',
        'http://127.0.0.1:3000/app',
      ]);
    });
  });

  group('ScheduledTask & ScheduleService', () {
    test('computeNextRun handles hourly, daily, and skips weekend for weekdays', () {
      // Friday 2026-11-27 10:00
      final friday = DateTime(2026, 11, 27, 10, 0);
      expect(
        ScheduledTask.computeNextRun(
          ScheduleCadence.hourly,
          hour: 0,
          minute: 15,
          after: friday,
        ),
        DateTime(2026, 11, 27, 10, 15),
      );
      expect(
        ScheduledTask.computeNextRun(
          ScheduleCadence.daily,
          hour: 9,
          minute: 30,
          after: friday,
        ),
        DateTime(2026, 11, 28, 9, 30),
      );
      // Weekdays after Friday 10:00 for 09:00 must jump to Monday 2026-11-30 09:00.
      expect(
        ScheduledTask.computeNextRun(
          ScheduleCadence.weekdays,
          hour: 9,
          minute: 0,
          after: friday,
        ),
        DateTime(2026, 11, 30, 9, 0),
      );
    });

    test('persists tasks/history, detects due tasks, and disables once task on start', () async {
      final tmpDir = await Directory.systemTemp.createTemp('claw_sched_test_');
      addTearDown(() => tmpDir.delete(recursive: true));

      final service = ScheduleService(storageDirProvider: () async => tmpDir);
      final now = DateTime(2026, 11, 30, 8, 0);
      final onceTask = ScheduledTask(
        id: 'task-once',
        title: '晨间摘要',
        prompt: '总结今天工作区任务',
        cadence: ScheduleCadence.once,
        hour: 8,
        minute: 30,
        createdAt: now,
      );
      await service.upsertTask(onceTask, now: now);

      expect(service.dueTasks(DateTime(2026, 11, 30, 8, 29)), isEmpty);
      final due = service.dueTasks(DateTime(2026, 11, 30, 8, 30));
      expect(due.map((t) => t.id), ['task-once']);

      final runRec = await service.recordRunStart(
        due.first,
        sessionId: 'sess-1',
        now: DateTime(2026, 11, 30, 8, 30),
      );
      await service.recordRunFinish(
        runRec.id,
        status: 'ok',
        summary: '已完成摘要',
      );

      // Reload from disk in a fresh service instance.
      final reloaded = ScheduleService(storageDirProvider: () async => tmpDir);
      await reloaded.load();
      expect(reloaded.tasks.length, 1);
      expect(reloaded.tasks.first.enabled, isFalse);
      expect(reloaded.tasks.first.lastSessionId, 'sess-1');
      expect(reloaded.history.length, 1);
      expect(reloaded.history.first.status, 'ok');
      expect(reloaded.history.first.summary, '已完成摘要');
    });
  });

  group('ChatExportService', () {
    test('formats markdown with timestamps, summary, tool duration, and writes to workspace', () async {
      final session = ChatSession(
        id: 'exp-1',
        title: 'API 设计 / 复盘',
        contextSummary: ContextSummary(
          version: 1,
          text: '之前讨论了认证方案。',
          coveredMessageCount: 2,
          coveredDigest: 'abc',
          sourceEstimatedTokens: 500,
          summaryEstimatedTokens: 60,
          createdAt: DateTime(2026, 11, 30, 9, 0),
          updatedAt: DateTime(2026, 11, 30, 9, 0),
        ),
        messages: [
          ChatMessage(
            role: 'user',
            content: [TextContent('检查一下目录')],
            timestamp: DateTime(2026, 11, 30, 9, 10),
          ),
          ChatMessage(
            role: 'assistant',
            content: [
              ToolUseContent(id: 'tu1', name: 'bash', input: {'command': 'ls'}),
              TextContent('目录正常', reasoningContent: '先列目录确认'),
            ],
            timestamp: DateTime(2026, 11, 30, 9, 11),
          ),
          ChatMessage(
            role: 'user',
            content: [
              ToolResultContent(
                toolUseId: 'tu1',
                output: 'README.md',
                durationMs: 1500,
              ),
            ],
          ),
        ],
      );

      String? writtenPath;
      String? writtenContent;
      final saved = await ChatExportService.saveSessionMarkdownToWorkspace(
        session,
        workspaceRootPath: '/root/workspace',
        workspaceName: '默认工作区',
        now: DateTime(2026, 11, 30, 9, 15),
        writeFile: (path, content) async {
          writtenPath = path;
          writtenContent = content;
          return true;
        },
      );

      expect(saved, startsWith('/root/workspace/exports/20261130-0915-'));
      expect(saved, endsWith('.md'));
      expect(writtenPath, saved);
      expect(writtenContent, contains('# API 设计 / 复盘'));
      expect(writtenContent, contains('之前讨论了认证方案。'));
      expect(writtenContent, contains('1.5s'));
      expect(writtenContent, contains('思考过程'));
      expect(writtenContent, contains('README.md'));
    });
  });

  group('LaTeX Math, Mermaid Parser & Tool Duration', () {
    test('formatLatexToUnicode and looksLikeInlineMath handle formulas and ignore prices', () {
      expect(looksLikeInlineMath('10 and '), isFalse);
      expect(looksLikeInlineMath('100.00'), isFalse);
      expect(looksLikeInlineMath(r'E = mc^2'), isTrue);
      expect(looksLikeInlineMath(r'\alpha + \beta'), isTrue);

      expect(formatLatexToUnicode(r'E = mc^2'), 'E = mc²');
      expect(
        formatLatexToUnicode(r'\frac{a + b}{2} \leq \sqrt{x_1^2 + \pi}'),
        '(a + b)/2 ≤ √(x₁² + π)',
      );
      expect(
        formatLatexToUnicode(r'\sum_{i=1}^{n} x_i \to \infty'),
        '∑ᵢ₌₁ⁿ xᵢ → ∞',
      );
    });

    test('parseMermaidDiagram parses flowchart, sequenceDiagram, and unsupported fallback', () {
      final flow = parseMermaidDiagram('''
flowchart LR
  A[Start] --> B{Valid?}
  B -->|Yes| C((Done))
''');
      expect(flow.kind, MermaidDiagramKind.flowchart);
      expect(flow.horizontal, isTrue);
      expect(flow.nodes.length, 3);
      expect(flow.edges.length, 2);
      expect(flow.edges[1].label, 'Yes');

      final seq = parseMermaidDiagram('''
sequenceDiagram
  Alice->>Bob: Ping
  Bob-->>Alice: Pong
''');
      expect(seq.kind, MermaidDiagramKind.sequence);
      expect(seq.participants, ['Alice', 'Bob']);
      expect(seq.messages.length, 2);

      final html = buildMermaidPreviewHtml('flowchart TD\nA-->B');
      expect(html, contains('Mermaid Flowchart'));
      expect(html, contains('A--&gt;B'));
    });

    test('formatToolDuration and ToolResultContent durationMs serialize properly', () {
      expect(formatToolDuration(320), '320ms');
      expect(formatToolDuration(1840), '1.8s');
      expect(formatToolDuration(72000), '1m12s');

      final tr = ToolResultContent(
        toolUseId: 'id-1',
        output: 'ok',
        durationMs: 420,
      );
      expect(tr.toJson()['duration_ms'], 420);
      expect(tr.toApiJson().containsKey('duration_ms'), isFalse);
      final roundtrip = ToolResultContent.fromToolResultJson(tr.toJson());
      expect(roundtrip.durationMs, 420);
    });
  });

  group('Contextual Follow-up Suggestions', () {
    test('parseFollowUpSuggestions strips formatting and caps at 2 concise items', () {
      expect(
        ChatProvider.parseFollowUpSuggestions(
          '1. 「处理下下一个待办工单」\n- 导出本次结果。\n3. 第三条会被截断忽略',
        ),
        ['处理下下一个待办工单', '导出本次结果'],
      );
      expect(
        ChatProvider.parseFollowUpSuggestions('["确认，继续执行"]'),
        ['确认，继续执行'],
      );
      expect(ChatProvider.parseFollowUpSuggestions('无\nnone'), isEmpty);
    });

    test('extractHeuristicFollowUpSuggestions extracts contextual action or stays quiet', () {
      expect(
        ChatProvider.extractHeuristicFollowUpSuggestions(
          lastUserText: '解绑手机号',
          lastAssistantText: '请确认移除该手机号登录入口。确认后我会在 Jira 留言。',
        ),
        ['确认，继续执行'],
      );
      expect(
        ChatProvider.extractHeuristicFollowUpSuggestions(
          lastUserText: '跑测试',
          lastAssistantText: '构建报错：Null check operator used on a null value',
        ),
        ['帮我定位并修复这个问题'],
      );
      expect(
        ChatProvider.extractHeuristicFollowUpSuggestions(
          lastUserText: '今天几号',
          lastAssistantText: '今天是 11 月 30 日。',
        ),
        isEmpty,
      );
    });
  });
}
