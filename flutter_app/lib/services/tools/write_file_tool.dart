import '../native_bridge.dart';
import 'edit_file_tool.dart';
import 'tool_policy.dart';
import 'tool_registry.dart';
import 'workspace_path_utils.dart';

class WriteFileTool extends Tool {
  WriteFileTool({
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

  static const int _maxPreviewLines = 150;
  static const int _maxPreviewChars = 12000;

  final String _workspaceRoot;
  final RootfsFileReader _readFile;
  final RootfsFileWriter _writeFile;

  @override
  String get name => 'write_file';

  @override
  bool get isMutating => true;

  @override
  String get description =>
      'Write content to a file in the Alpine Linux filesystem. '
      'Creates the file if it doesn\'t exist, overwrites if it does. '
      'Parent directories are created automatically. '
      'Path must stay within /root/workspace (relative paths resolve under $_workspaceRoot).';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'path': {
            'type': 'string',
            'description':
                'File path inside proot (absolute under /root/workspace or relative to $_workspaceRoot)',
          },
          'content': {
            'type': 'string',
            'description': 'The content to write to the file',
          },
        },
        'required': ['path', 'content'],
      };

  @override
  String summarize(Map<String, dynamic> input) {
    final path = input['path']?.toString().trim() ?? '';
    return path.isEmpty ? '写入文件' : '写入 $path';
  }

  @override
  Future<ToolApprovalPreview?> buildApprovalPreview(
    Map<String, dynamic> input,
  ) async {
    final rawPath = input['path']?.toString() ?? '';
    final content = input['content']?.toString() ?? '';
    final resolved = WorkspacePathUtils.resolvePath(
      rawPath,
      workspaceRoot: _workspaceRoot,
    );
    if (resolved == null || WorkspacePathUtils.hasUnsafePathCharacters(resolved)) {
      return ToolApprovalPreview(
        title: '写入文件',
        detail: rawPath.isEmpty ? '无效路径' : rawPath,
      );
    }

    String? existing;
    try {
      existing = await _readFile(
        WorkspacePathUtils.toRootfsRelativePath(resolved),
        allowedRoots: const {WorkspacePathUtils.allowedRoot},
      );
    } catch (_) {}

    final newLines = content.isEmpty ? const <String>[] : content.split('\n');
    final isOverwrite = existing != null;
    final statusLabel = isOverwrite ? '覆盖已有文件' : '新建文件';
    final detail =
        '$resolved（$statusLabel，共 ${newLines.length} 行，${content.length} 字符）';

    final buf = StringBuffer()
      ..writeln('@@ ${isOverwrite ? 'overwrite' : 'new file'} +1,${newLines.length} @@');
    final showCount =
        newLines.length > _maxPreviewLines ? _maxPreviewLines : newLines.length;
    for (var i = 0; i < showCount; i++) {
      buf.writeln('+ ${newLines[i]}');
      if (buf.length >= _maxPreviewChars) {
        buf.writeln('... [preview truncated]');
        break;
      }
    }
    if (newLines.length > showCount && buf.length < _maxPreviewChars) {
      buf.writeln('... (+${newLines.length - showCount} more lines)');
    }

    return ToolApprovalPreview(
      title: isOverwrite ? '覆盖写入文件' : '新建文件',
      detail: detail,
      diff: buf.toString().trimRight(),
    );
  }

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    return executeWithAllowedScopes(
      input,
      const {WorkspacePathUtils.allowedRoot},
    );
  }

  Future<String> executeWithAllowedScopes(
    Map<String, dynamic> input,
    Set<String> allowedScopes,
  ) async {
    final path = input['path'] as String;
    final content = input['content'] as String;

    final resolved = WorkspacePathUtils.resolvePath(
      path,
      workspaceRoot: _workspaceRoot,
    );
    if (resolved == null) {
      return 'Error: Path must be within ${WorkspacePathUtils.allowedRoot}. Path traversal is not allowed.';
    }

    try {
      final rootfsPath = WorkspacePathUtils.toRootfsRelativePath(resolved);
      if (WorkspacePathUtils.hasUnsafePathCharacters(resolved)) {
        return 'Error: Path contains invalid characters.';
      }
      await _writeFile(
        rootfsPath,
        content,
        allowedRoots: allowedScopes,
      );
      return 'Successfully wrote ${content.length} bytes to $resolved';
    } catch (e) {
      return 'Error writing file: $e';
    }
  }
}
