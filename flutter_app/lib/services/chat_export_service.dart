import '../models/chat_models.dart';
import '../widgets/tool_call_card.dart';
import 'native_bridge.dart';

/// Exports a [ChatSession] into a clean, readable Markdown document with
/// timestamps, tool summaries, and optional workspace file saving.
class ChatExportService {
  static String formatSessionMarkdown(
    ChatSession session, {
    String? workspaceName,
    DateTime? exportedAt,
  }) {
    final now = exportedAt ?? DateTime.now();
    final buf = StringBuffer();
    final title = session.title.trim().isEmpty ? '新对话' : session.title.trim();

    buf.writeln('# $title');
    buf.writeln();
    buf.writeln('- 导出时间：${_formatDateTime(now)}');
    if (workspaceName != null && workspaceName.trim().isNotEmpty) {
      buf.writeln('- 工作区：${workspaceName.trim()}');
    }
    buf.writeln('- 消息条数：${session.messages.length}');
    buf.writeln();

    final summary = session.contextSummary;
    if (summary != null && summary.text.trim().isNotEmpty) {
      buf.writeln('> **已压缩的早期上下文**（涵盖前 ${summary.coveredMessageCount} 条消息）');
      buf.writeln('>');
      for (final line in summary.text.trim().split('\n')) {
        buf.writeln('> $line');
      }
      buf.writeln();
    }

    // Build tool result lookup so tool calls can include duration and status.
    final resultsById = <String, ToolResultContent>{};
    for (final msg in session.messages) {
      for (final block in msg.content) {
        if (block is ToolResultContent) {
          resultsById[block.toolUseId] = block;
        }
      }
    }

    for (final msg in session.messages) {
      final isToolCarrier = msg.role == 'user' &&
          msg.content.isNotEmpty &&
          msg.content.every((c) => c is ToolResultContent);
      if (isToolCarrier) continue;
      final roleLabel = msg.role == 'user' ? '你' : '助手';
      buf.writeln('---');
      buf.writeln();
      buf.writeln('## $roleLabel · ${_formatDateTime(msg.timestamp)}');
      buf.writeln();

      for (final block in msg.content) {
        if (block is TextContent) {
          final reasoning = block.reasoningContent?.trim() ?? '';
          if (reasoning.isNotEmpty) {
            buf.writeln('<details>');
            buf.writeln('<summary>思考过程</summary>');
            buf.writeln();
            buf.writeln(reasoning);
            buf.writeln();
            buf.writeln('</details>');
            buf.writeln();
          }
          final text = block.text.trim();
          if (text.isNotEmpty) {
            buf.writeln(text);
            buf.writeln();
          }
        } else if (block is ToolUseContent) {
          final result = resultsById[block.id];
          final duration = result?.durationMs != null
              ? ' · ${formatToolDuration(result!.durationMs!)}'
              : '';
          final status = result == null
              ? '运行中'
              : (result.isError ? '失败' : '完成');
          buf.writeln('- **工具 `${block.name}`**（$status$duration）');
          if (result != null && result.output.trim().isNotEmpty) {
            final snippet = result.output.trim();
            final preview = snippet.length > 600
                ? '${snippet.substring(0, 600)}\n...(已截断)'
                : snippet;
            buf.writeln();
            buf.writeln('```text');
            buf.writeln(preview);
            buf.writeln('```');
          }
          buf.writeln();
        } else if (block is ImageContent) {
          buf.writeln('_[图片附件：${block.mediaType}]_');
          buf.writeln();
        }
      }
    }

    return buf.toString().trimRight();
  }

  /// Generates a safe relative path under `exports/` for [session].
  static String buildExportRelativePath(
    ChatSession session, {
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    final stamp = '${ts.year}'
        '${ts.month.toString().padLeft(2, '0')}'
        '${ts.day.toString().padLeft(2, '0')}-'
        '${ts.hour.toString().padLeft(2, '0')}'
        '${ts.minute.toString().padLeft(2, '0')}';
    final rawTitle = session.title.trim().isEmpty ? 'chat' : session.title.trim();
    final slug = rawTitle
        .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^-|-$'), '');
    final safeSlug = slug.isEmpty
        ? 'chat'
        : (slug.length > 36 ? slug.substring(0, 36) : slug);
    return 'exports/$stamp-$safeSlug.md';
  }

  /// Writes [session] as Markdown into `<workspaceRootPath>/exports/<file>.md`
  /// and returns the rootfs path.
  static Future<String> saveSessionMarkdownToWorkspace(
    ChatSession session, {
    required String workspaceRootPath,
    String? workspaceName,
    Future<bool> Function(String path, String content)? writeFile,
    DateTime? now,
  }) async {
    final normalizedRoot = workspaceRootPath.endsWith('/')
        ? workspaceRootPath.substring(0, workspaceRootPath.length - 1)
        : workspaceRootPath;
    final relative = buildExportRelativePath(session, now: now);
    final targetPath = '$normalizedRoot/$relative';
    final markdown = formatSessionMarkdown(
      session,
      workspaceName: workspaceName,
      exportedAt: now,
    );
    final writer = writeFile ?? NativeBridge.writeRootfsFile;
    final ok = await writer(targetPath, markdown);
    if (!ok) {
      throw StateError('无法写入导出文件：$targetPath');
    }
    return targetPath;
  }

  static String _formatDateTime(DateTime value) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${value.year}-${two(value.month)}-${two(value.day)} '
        '${two(value.hour)}:${two(value.minute)}';
  }
}
