import '../../models/workspace.dart';
import '../native_bridge.dart';
import 'tool_registry.dart';

class WriteFileTool extends Tool {
  WriteFileTool({String? workspaceRoot})
      : _workspaceRoot = WorkspaceMetadata.validateRootPath(workspaceRoot) ??
            kDefaultWorkspaceRoot;

  final String _workspaceRoot;

  @override
  String get name => 'write_file';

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

  static const _allowedRoot = '/root/workspace';

  static final _shellMetacharacters = RegExp(r"[;|&`$(){}!<>*?\[\]~#\\']");

  String? _resolvePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return null;
    final candidate =
        trimmed.startsWith('/') ? trimmed : '$_workspaceRoot/$trimmed';
    final segments = candidate.split('/').where((s) => s.isNotEmpty).toList();
    final resolved = <String>[];
    for (final seg in segments) {
      if (seg == '.') continue;
      if (seg == '..') {
        if (resolved.isEmpty) return null;
        resolved.removeLast();
      } else {
        resolved.add(seg);
      }
    }
    final normalized = '/${resolved.join('/')}';
    if (!normalized.startsWith('$_allowedRoot/')) return null;
    return normalized;
  }

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    return executeWithAllowedScopes(input, const {_allowedRoot});
  }

  Future<String> executeWithAllowedScopes(
    Map<String, dynamic> input,
    Set<String> allowedScopes,
  ) async {
    final path = input['path'] as String;
    final content = input['content'] as String;

    final resolved = _resolvePath(path);
    if (resolved == null) {
      return 'Error: Path must be within $_allowedRoot. Path traversal is not allowed.';
    }

    try {
      final rootfsPath = resolved.substring(1);
      if (_shellMetacharacters.hasMatch(resolved)) {
        return 'Error: Path contains invalid characters.';
      }
      await NativeBridge.writeRootfsFile(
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
