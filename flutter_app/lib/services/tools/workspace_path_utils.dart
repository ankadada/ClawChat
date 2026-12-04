import '../../models/workspace.dart';

/// Shared workspace path validation and normalization helpers used by
/// `read_file`, `write_file`, `edit_file`, and `WorkspaceRulesLoader`.
class WorkspacePathUtils {
  WorkspacePathUtils._();

  static const String allowedRoot = '/root/workspace';

  static final RegExp shellMetacharacters = RegExp(
    r"[;|&`$(){}!<>*?\[\]~#\\']",
  );

  /// Validates [workspaceRoot], falling back to [kDefaultWorkspaceRoot].
  static String normalizeWorkspaceRoot(String? workspaceRoot) {
    return WorkspaceMetadata.validateRootPath(workspaceRoot) ??
        kDefaultWorkspaceRoot;
  }

  /// Resolves [rawPath] against [workspaceRoot] and ensures the canonical path
  /// remains inside `/root/workspace`.
  ///
  /// When [allowRootItself] is `false` (default for file writes/edits), the
  /// exact directory `/root/workspace` itself is rejected.
  static String? resolvePath(
    String rawPath, {
    required String workspaceRoot,
    bool allowRootItself = false,
  }) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;

    final candidate =
        trimmed.startsWith('/') ? trimmed : '$workspaceRoot/$trimmed';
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
    if (allowRootItself && normalized == allowedRoot) {
      return normalized;
    }
    if (!normalized.startsWith('$allowedRoot/')) {
      return null;
    }
    return normalized;
  }

  /// Strips the leading `/` from a resolved rootfs path for [NativeBridge].
  static String toRootfsRelativePath(String resolvedPath) {
    return resolvedPath.startsWith('/')
        ? resolvedPath.substring(1)
        : resolvedPath;
  }

  /// Returns `true` when [resolvedPath] contains shell metacharacters that are
  /// disallowed in workspace file write/edit paths.
  static bool hasUnsafePathCharacters(String resolvedPath) {
    return shellMetacharacters.hasMatch(resolvedPath);
  }
}
