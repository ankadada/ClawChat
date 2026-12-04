import '../native_bridge.dart';
import 'tool_policy.dart';
import 'tool_registry.dart';
import 'workspace_path_utils.dart';

typedef RootfsFileReader = Future<String?> Function(
  String rootfsPath, {
  Set<String> allowedRoots,
});

typedef RootfsFileWriter = Future<void> Function(
  String rootfsPath,
  String content, {
  Set<String> allowedRoots,
});

/// Targeted exact string-replacement file editor inside `/root/workspace`.
///
/// Prefer `edit_file` over `write_file` for incremental modifications so token
/// usage stays low and the approval banner can render a contextual unified diff.
class EditFileTool extends Tool {
  EditFileTool({
    String? workspaceRoot,
    RootfsFileReader? readFile,
    RootfsFileWriter? writeFile,
  })  : _workspaceRoot =
            WorkspacePathUtils.normalizeWorkspaceRoot(workspaceRoot),
        _readFile = readFile ?? _defaultReadFile,
        _writeFile = writeFile ?? _defaultWriteFile;

  static Future<String?> _defaultReadFile(
    String rootfsPath, {
    Set<String> allowedRoots = const {WorkspacePathUtils.allowedRoot},
  }) {
    return NativeBridge.readRootfsFile(
      rootfsPath,
      allowedRoots: allowedRoots,
    );
  }

  static Future<void> _defaultWriteFile(
    String rootfsPath,
    String content, {
    Set<String> allowedRoots = const {WorkspacePathUtils.allowedRoot},
  }) {
    return NativeBridge.writeRootfsFile(
      rootfsPath,
      content,
      allowedRoots: allowedRoots,
    );
  }

  static const int _maxDiffChars = 12000;
  static const int _contextLines = 3;

  final String _workspaceRoot;
  final RootfsFileReader _readFile;
  final RootfsFileWriter _writeFile;

  @override
  String get name => 'edit_file';

  @override
  bool get isMutating => true;

  @override
  String get description =>
      'Perform an exact search-and-replace edit on an existing file inside '
      '/root/workspace (relative paths resolve under $_workspaceRoot). '
      'Prefer this over write_file for targeted edits. Fails if old_string is '
      'not found or matches multiple locations unless replace_all is true.';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'path': {
            'type': 'string',
            'description':
                'File path inside proot (absolute under /root/workspace or relative to $_workspaceRoot)',
          },
          'old_string': {
            'type': 'string',
            'description': 'Exact text snippet to find in the file (must be non-empty)',
          },
          'new_string': {
            'type': 'string',
            'description': 'Replacement text (may be empty to delete old_string)',
          },
          'replace_all': {
            'type': 'boolean',
            'description':
                'Replace all occurrences of old_string when true (default: false)',
          },
        },
        'required': ['path', 'old_string', 'new_string'],
      };

  @override
  String summarize(Map<String, dynamic> input) {
    final path = input['path']?.toString().trim() ?? '';
    return path.isEmpty ? '编辑文件' : '编辑 $path';
  }

  @override
  Future<ToolApprovalPreview?> buildApprovalPreview(
    Map<String, dynamic> input,
  ) async {
    final rawPath = input['path']?.toString() ?? '';
    final oldString = input['old_string']?.toString() ?? '';
    final newString = input['new_string']?.toString() ?? '';
    final replaceAll = input['replace_all'] == true;

    final resolved = WorkspacePathUtils.resolvePath(
      rawPath,
      workspaceRoot: _workspaceRoot,
    );
    if (resolved == null || WorkspacePathUtils.hasUnsafePathCharacters(resolved)) {
      return ToolApprovalPreview(
        title: '编辑文件',
        detail: rawPath.isEmpty ? '无效路径' : rawPath,
      );
    }

    if (oldString.isEmpty) {
      return ToolApprovalPreview(
        title: '编辑文件',
        detail: '$resolved（old_string 为空）',
      );
    }

    try {
      final rootfsPath = WorkspacePathUtils.toRootfsRelativePath(resolved);
      final current = await _readFile(
        rootfsPath,
        allowedRoots: const {WorkspacePathUtils.allowedRoot},
      );
      if (current == null) {
        return ToolApprovalPreview(
          title: '编辑文件',
          detail: '$resolved（文件不存在）',
        );
      }

      final matches = _findMatchOffsets(current, oldString);
      if (matches.isEmpty) {
        return ToolApprovalPreview(
          title: '编辑文件',
          detail: '$resolved（未找到匹配片段）',
        );
      }
      if (matches.length > 1 && !replaceAll) {
        return ToolApprovalPreview(
          title: '编辑文件',
          detail: '$resolved（匹配 ${matches.length} 处，需开启 replace_all 或提供更多上下文）',
        );
      }

      final diff = _buildContextualDiff(
        original: current,
        oldString: oldString,
        newString: newString,
        matchOffsets: replaceAll ? matches : <int>[matches.first],
      );
      final detail = '$resolved（匹配 ${matches.length} 处'
          '${replaceAll ? '，全部替换' : ''}）';
      return ToolApprovalPreview(
        title: '编辑文件',
        detail: detail,
        diff: diff,
      );
    } catch (_) {
      return ToolApprovalPreview(
        title: '编辑文件',
        detail: resolved,
      );
    }
  }

  @override
  Future<String> execute(Map<String, dynamic> input) {
    return executeWithAllowedScopes(
      input,
      const {WorkspacePathUtils.allowedRoot},
    );
  }

  Future<String> executeWithAllowedScopes(
    Map<String, dynamic> input,
    Set<String> allowedScopes,
  ) async {
    final path = input['path']?.toString() ?? '';
    final oldString = input['old_string']?.toString() ?? '';
    final newString = input['new_string']?.toString() ?? '';
    final replaceAll = input['replace_all'] == true;

    final resolved = WorkspacePathUtils.resolvePath(
      path,
      workspaceRoot: _workspaceRoot,
    );
    if (resolved == null) {
      return 'Error: Path must be within ${WorkspacePathUtils.allowedRoot}. Path traversal is not allowed.';
    }
    if (WorkspacePathUtils.hasUnsafePathCharacters(resolved)) {
      return 'Error: Path contains invalid characters.';
    }
    if (oldString.isEmpty) {
      return 'Error: old_string must not be empty.';
    }

    try {
      final rootfsPath = WorkspacePathUtils.toRootfsRelativePath(resolved);
      final current = await _readFile(rootfsPath, allowedRoots: allowedScopes);
      if (current == null) {
        return 'Error: File not found: $path';
      }

      final matches = _findMatchOffsets(current, oldString);
      if (matches.isEmpty) {
        return 'Error: old_string not found in $resolved. Verify exact whitespace and indentation.';
      }
      if (matches.length > 1 && !replaceAll) {
        return 'Error: old_string matched ${matches.length} locations in $resolved. '
            'Provide more surrounding context or set replace_all=true.';
      }

      final updated = replaceAll
          ? current.replaceAll(oldString, newString)
          : current.replaceFirst(oldString, newString);
      if (updated == current) {
        return 'No changes applied to $resolved (old_string equals new_string).';
      }

      await _writeFile(rootfsPath, updated, allowedRoots: allowedScopes);
      final replacedCount = replaceAll ? matches.length : 1;
      return 'Successfully edited $resolved ($replacedCount replacement${replacedCount == 1 ? '' : 's'}).';
    } catch (e) {
      return 'Error editing file: $e';
    }
  }

  static List<int> _findMatchOffsets(String content, String needle) {
    final offsets = <int>[];
    var start = 0;
    while (start <= content.length - needle.length) {
      final idx = content.indexOf(needle, start);
      if (idx < 0) break;
      offsets.add(idx);
      start = idx + needle.length;
    }
    return offsets;
  }

  static String _buildContextualDiff({
    required String original,
    required String oldString,
    required String newString,
    required List<int> matchOffsets,
  }) {
    final lines = original.split('\n');
    final buf = StringBuffer();
    var renderedHunks = 0;

    for (final offset in matchOffsets) {
      if (buf.length >= _maxDiffChars) {
        buf.writeln('... [diff truncated]');
        break;
      }

      final startLineIdx = '\n'.allMatches(original.substring(0, offset)).length;
      final oldLineCount = '\n'.allMatches(oldString).length + 1;
      final endLineIdx = (startLineIdx + oldLineCount - 1).clamp(0, lines.length - 1);

      final ctxStart = (startLineIdx - _contextLines).clamp(0, lines.length - 1);
      final ctxEnd = (endLineIdx + _contextLines).clamp(0, lines.length - 1);

      final lineStartOffset = _lineStartOffset(original, startLineIdx);
      final lineEndOffset = _lineEndOffset(original, endLineIdx);
      final beforeSlice = original.substring(lineStartOffset, lineEndOffset);
      final localStart = offset - lineStartOffset;
      final afterSlice = beforeSlice.replaceRange(
        localStart,
        localStart + oldString.length,
        newString,
      );

      final beforeLines = beforeSlice.split('\n');
      final afterLines = afterSlice.split('\n');

      if (renderedHunks > 0) buf.writeln();
      buf.writeln(
        '@@ -${ctxStart + 1},${ctxEnd - ctxStart + 1} '
        '+${ctxStart + 1},${(ctxEnd - ctxStart + 1) - beforeLines.length + afterLines.length} @@',
      );

      for (var i = ctxStart; i < startLineIdx; i++) {
        buf.writeln('  ${lines[i].replaceAll('\r', '')}');
      }
      for (final line in beforeLines) {
        buf.writeln('- ${line.replaceAll('\r', '')}');
      }
      for (final line in afterLines) {
        buf.writeln('+ ${line.replaceAll('\r', '')}');
      }
      for (var i = endLineIdx + 1; i <= ctxEnd; i++) {
        buf.writeln('  ${lines[i].replaceAll('\r', '')}');
      }
      renderedHunks++;
    }

    final result = buf.toString().trimRight();
    if (result.length > _maxDiffChars) {
      return '${result.substring(0, _maxDiffChars)}\n... [diff truncated]';
    }
    return result;
  }

  static int _lineStartOffset(String text, int targetLineIdx) {
    if (targetLineIdx <= 0) return 0;
    var line = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 10) {
        line++;
        if (line == targetLineIdx) return i + 1;
      }
    }
    return text.length;
  }

  static int _lineEndOffset(String text, int targetLineIdx) {
    var line = 0;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) == 10) {
        if (line == targetLineIdx) return i;
        line++;
      }
    }
    return text.length;
  }
}
