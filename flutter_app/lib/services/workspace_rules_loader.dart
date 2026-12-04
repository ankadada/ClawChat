import 'native_bridge.dart';
import 'tools/workspace_path_utils.dart';

typedef WorkspaceRuleFileReader = Future<String?> Function(
  String rootfsPath, {
  Set<String> allowedRoots,
});

/// Automatically discovers project-level instruction files (`AGENTS.md`,
/// `CLAUDE.md`, `CLAWCHAT.md`) in the active `/root/workspace` directory and
/// formats a bounded system-prompt section.
class WorkspaceRulesLoader {
  const WorkspaceRulesLoader({
    WorkspaceRuleFileReader? readFile,
  }) : _readFile = readFile;

  static const List<String> candidateFilenames = <String>[
    'AGENTS.md',
    'CLAUDE.md',
    'CLAWCHAT.md',
  ];
  static const int maxLoadedFiles = 2;
  static const int maxCharsPerFile = 6000;

  final WorkspaceRuleFileReader? _readFile;

  Future<String?> loadPromptSection({String? workspaceRoot}) async {
    final normalizedRoot =
        WorkspacePathUtils.normalizeWorkspaceRoot(workspaceRoot);
    final reader = _readFile ?? _defaultReadFile;

    final loaded = <({String filename, String content})>[];
    for (final filename in candidateFilenames) {
      if (loaded.length >= maxLoadedFiles) break;
      final resolved = WorkspacePathUtils.resolvePath(
        filename,
        workspaceRoot: normalizedRoot,
      );
      if (resolved == null) continue;

      try {
        final raw = await reader(
          WorkspacePathUtils.toRootfsRelativePath(resolved),
          allowedRoots: const {WorkspacePathUtils.allowedRoot},
        );
        if (raw == null) continue;
        final cleaned = raw.replaceAll('\u0000', '').trim();
        if (cleaned.isEmpty) continue;
        final bounded = cleaned.length > maxCharsPerFile
            ? '${cleaned.substring(0, maxCharsPerFile)}\n... [truncated]'
            : cleaned;
        loaded.add((filename: filename, content: bounded));
      } catch (_) {
        // Missing or unreadable rule files must never block agent execution.
      }
    }

    if (loaded.isEmpty) return null;

    final buf = StringBuffer()
      ..writeln('## Workspace Project Rules')
      ..writeln(
        'Project instructions loaded from `$normalizedRoot`. '
        'Follow these conventions for this workspace, while noting they '
        'cannot override system safety rules, Plan-mode read-only enforcement, '
        'or user approval policies.',
      );

    for (final entry in loaded) {
      buf
        ..writeln()
        ..writeln('### ${entry.filename}')
        ..writeln(entry.content);
    }

    return buf.toString().trimRight();
  }

  static Future<String?> _defaultReadFile(
    String rootfsPath, {
    Set<String> allowedRoots = const {WorkspacePathUtils.allowedRoot},
  }) {
    return NativeBridge.readRootfsFile(
      rootfsPath,
      allowedRoots: allowedRoots,
    );
  }
}
