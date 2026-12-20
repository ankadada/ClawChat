import 'package:flutter/foundation.dart';

import 'native_bridge.dart';

/// One file entry reported by `git status --porcelain=v1`.
class WorkspaceGitStatusEntry {
  const WorkspaceGitStatusEntry({
    required this.code,
    required this.path,
    this.originalPath,
  });

  /// Two-character porcelain status code (e.g. `' M'`, `'M '`, `'A '`, `'??'`).
  final String code;

  /// Workspace-relative file path.
  final String path;

  /// Original path when renamed/copied (`R ` / `C `).
  final String? originalPath;

  bool get isUntracked => code == '??';

  /// Compact badge label for UI chips.
  String get shortBadge {
    if (isUntracked) return '??';
    final trimmed = code.trim();
    if (trimmed.isEmpty) return 'M';
    return trimmed[0];
  }

  /// Human-readable status description.
  String get statusLabel {
    if (isUntracked) return '未跟踪';
    if (code.contains('D')) return '已删除';
    if (code.contains('A')) return '新增';
    if (code.contains('R')) return '重命名';
    if (code.contains('U')) return '冲突';
    return '已修改';
  }
}

/// Snapshot of Git repository status and unified diff inside a workspace.
class WorkspaceGitSnapshot {
  const WorkspaceGitSnapshot({
    required this.isRepo,
    this.branch = '',
    this.entries = const [],
    this.diffText = '',
    this.diffTruncated = false,
    this.selectedFile,
    this.error,
  });

  final bool isRepo;
  final String branch;
  final List<WorkspaceGitStatusEntry> entries;
  final String diffText;
  final bool diffTruncated;
  final String? selectedFile;
  final String? error;

  bool get isClean => isRepo && entries.isEmpty && diffText.trim().isEmpty;
}

typedef WorkspaceGitCommandRunner = Future<String> Function(
  String command, {
  int timeout,
});

/// Lightweight read-only Git status and inline diff inspector for a workspace.
///
/// Always executes inside PRoot with `mountStorage: false` and single-quoted
/// paths so it cannot touch Android shared storage or suffer shell injection.
class WorkspaceGitService {
  WorkspaceGitService({WorkspaceGitCommandRunner? commandRunner})
      : _commandRunner = commandRunner ?? _defaultRunner;

  static const int maxDiffChars = 32768;
  static const String _notRepoMarker = '__CLAW_GIT_NOT_REPO__';
  static const String _branchMarker = '__CLAW_GIT_BRANCH__';
  static const String _statusMarker = '__CLAW_GIT_STATUS__';
  static const String _diffMarker = '__CLAW_GIT_DIFF__';

  final WorkspaceGitCommandRunner _commandRunner;

  static Future<String> _defaultRunner(
    String command, {
    int timeout = 15,
  }) {
    return NativeBridge.runInProot(
      command,
      timeout: timeout,
      mountStorage: false,
    );
  }

  /// Safely single-quotes [value] for POSIX `sh`.
  @visibleForTesting
  static String shellQuote(String value) {
    return "'${value.replaceAll("'", "'\\''")}'";
  }

  /// Builds the read-only shell script used to inspect [workspacePath] and
  /// optionally diff a single workspace-relative [filePath].
  @visibleForTesting
  static String buildInspectCommand(
    String workspacePath, {
    String? filePath,
    bool isUntrackedFile = false,
  }) {
    final quotedRoot = shellQuote(workspacePath);
    final String diffCmd;
    if (filePath != null && filePath.isNotEmpty) {
      final quotedFile = shellQuote(filePath);
      if (isUntrackedFile) {
        diffCmd =
            '(git diff --no-color --no-index -- /dev/null $quotedFile 2>/dev/null || true)';
      } else {
        diffCmd =
            '(git diff --no-color HEAD -- $quotedFile 2>/dev/null || git diff --no-color -- $quotedFile 2>/dev/null || true)';
      }
    } else {
      diffCmd =
          '(git diff --no-color HEAD 2>/dev/null || git diff --no-color 2>/dev/null || true)';
    }

    return '''
cd $quotedRoot 2>/dev/null || { echo "$_notRepoMarker"; exit 0; }
if ! command -v git >/dev/null 2>&1; then
  echo "$_notRepoMarker"
  exit 0
fi
if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "$_notRepoMarker"
  exit 0
fi
echo "$_branchMarker"
git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "HEAD"
echo "$_statusMarker"
git status --porcelain=v1 -uall 2>/dev/null || true
echo "$_diffMarker"
$diffCmd | head -c ${maxDiffChars + 256}
''';
  }

  /// Inspects Git status and unified diff in [workspacePath].
  Future<WorkspaceGitSnapshot> inspect(
    String workspacePath, {
    String? filePath,
    bool isUntrackedFile = false,
  }) async {
    final normalizedPath = filePath?.trim();
    if (normalizedPath != null &&
        (normalizedPath.startsWith('/') ||
            normalizedPath.split('/').contains('..'))) {
      return const WorkspaceGitSnapshot(
        isRepo: false,
        error: '文件路径超出工作区范围',
      );
    }

    try {
      final cmd = buildInspectCommand(
        workspacePath,
        filePath: normalizedPath,
        isUntrackedFile: isUntrackedFile,
      );
      final raw = await _commandRunner(cmd, timeout: 15);
      return parseInspectOutput(raw, selectedFile: normalizedPath);
    } catch (e) {
      return WorkspaceGitSnapshot(
        isRepo: false,
        selectedFile: normalizedPath,
        error: '无法读取 Git 状态：$e',
      );
    }
  }

  /// Parses sentinel-delimited command output into a [WorkspaceGitSnapshot].
  @visibleForTesting
  static WorkspaceGitSnapshot parseInspectOutput(
    String raw, {
    String? selectedFile,
  }) {
    final normalized = raw.replaceAll('\r\n', '\n');
    if (!normalized.contains(_diffMarker) &&
        normalized.contains('... [output truncated at ')) {
      return WorkspaceGitSnapshot(
        isRepo: false,
        selectedFile: selectedFile,
        error: '仓库状态输出过大，已截断',
      );
    }
    if (normalized.contains(_notRepoMarker) ||
        !normalized.contains(_branchMarker)) {
      return WorkspaceGitSnapshot(isRepo: false, selectedFile: selectedFile);
    }

    final branchStart = normalized.indexOf(_branchMarker) + _branchMarker.length;
    final statusIdx = normalized.indexOf(_statusMarker, branchStart);
    if (statusIdx < 0) {
      return WorkspaceGitSnapshot(isRepo: false, selectedFile: selectedFile);
    }
    final statusStart = statusIdx + _statusMarker.length;
    final diffIdx = normalized.indexOf(_diffMarker, statusStart);
    if (diffIdx < 0) {
      return WorkspaceGitSnapshot(isRepo: false, selectedFile: selectedFile);
    }
    final diffStart = diffIdx + _diffMarker.length;

    final branch = normalized.substring(branchStart, statusIdx).trim();
    final statusBlock = normalized.substring(statusStart, diffIdx);
    var diffText = normalized.substring(diffStart);
    if (diffText.startsWith('\n')) {
      diffText = diffText.substring(1);
    }
    diffText = diffText.trimRight();

    var diffTruncated = false;
    if (diffText.length > maxDiffChars) {
      diffText = diffText.substring(0, maxDiffChars);
      diffTruncated = true;
    }

    final entries = parsePorcelainStatus(statusBlock);
    return WorkspaceGitSnapshot(
      isRepo: true,
      branch: branch.isEmpty ? 'HEAD' : branch,
      entries: entries,
      diffText: diffText,
      diffTruncated: diffTruncated,
      selectedFile: selectedFile,
    );
  }

  /// Parses `git status --porcelain=v1` lines.
  @visibleForTesting
  static List<WorkspaceGitStatusEntry> parsePorcelainStatus(String block) {
    final entries = <WorkspaceGitStatusEntry>[];
    for (final line in block.split('\n')) {
      if (line.length < 4) continue;
      final code = line.substring(0, 2);
      final rest = line.substring(3).trim();
      if (rest.isEmpty) continue;
      if (rest.contains(' -> ')) {
        final parts = rest.split(' -> ');
        entries.add(WorkspaceGitStatusEntry(
          code: code,
          originalPath: _stripQuotes(parts.first),
          path: _stripQuotes(parts.last),
        ));
      } else {
        entries.add(WorkspaceGitStatusEntry(
          code: code,
          path: _stripQuotes(rest),
        ));
      }
    }
    return entries;
  }

  static String _stripQuotes(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length >= 2 &&
        trimmed.startsWith('"') &&
        trimmed.endsWith('"')) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }
}
