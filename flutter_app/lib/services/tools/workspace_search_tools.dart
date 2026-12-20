import 'dart:convert';
import 'dart:typed_data';

import '../../models/workspace_file.dart';
import '../native_bridge.dart';
import 'tool_registry.dart';
import 'workspace_path_utils.dart';

typedef WorkspaceDirLister = Future<Map<String, dynamic>> Function({
  required String path,
  Iterable<String>? allowedRoots,
  int maxEntries,
});

typedef WorkspaceBytesReader = Future<Uint8List?> Function(
  String path, {
  Iterable<String>? allowedRoots,
  int maxBytes,
});

/// Read-only directory listing tool for the embedded Alpine workspace.
/// Stays available in `AgentMode.plan` where `bash` is disabled.
class ListDirTool extends Tool {
  ListDirTool({
    String? workspaceRoot,
    WorkspaceDirLister? listDirectory,
  })  : _workspaceRoot =
            WorkspacePathUtils.normalizeWorkspaceRoot(workspaceRoot),
        _listDirectory = listDirectory ?? NativeBridge.listRootfsDirectory;

  final String _workspaceRoot;
  final WorkspaceDirLister _listDirectory;

  @override
  String get name => 'list_dir';

  @override
  bool get isMutating => false;

  @override
  String get description =>
      'List entries in a directory inside the Alpine Linux workspace '
      '(read-only, available in Plan mode). Path may be absolute inside '
      '/root/workspace or relative to $_workspaceRoot (default: ".").';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'path': {
            'type': 'string',
            'description':
                'Directory path inside /root/workspace (default: ".")',
          },
          'max_entries': {
            'type': 'integer',
            'description': 'Maximum entries to return (1-200, default: 100)',
          },
        },
      };

  @override
  String summarize(Map<String, dynamic> input) {
    final path = input['path']?.toString().trim() ?? '.';
    return '列出目录 ${path.isEmpty ? '.' : path}';
  }

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    final rawPath = (input['path']?.toString() ?? '.').trim();
    final targetPath = rawPath.isEmpty ? '.' : rawPath;
    final resolved = WorkspacePathUtils.resolvePath(
      targetPath,
      workspaceRoot: _workspaceRoot,
      allowRootItself: true,
    );
    if (resolved == null) {
      return 'Error: Path traversal detected. Paths must stay within /root/workspace.';
    }

    final rawMax = input['max_entries'];
    final maxEntries = (rawMax is num ? rawMax.toInt() : 100).clamp(1, 200);
    try {
      final raw = await _listDirectory(
        path: resolved,
        allowedRoots: const [WorkspacePathUtils.allowedRoot],
        maxEntries: maxEntries,
      );
      final listing = WorkspaceFileListing.fromNative(raw);
      if (listing.isEmpty) {
        return 'Directory is empty: $resolved';
      }
      final entries = List<WorkspaceFileEntry>.from(listing.entries)
        ..sort((a, b) {
          if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        });
      final buf = StringBuffer();
      for (final entry in entries) {
        if (entry.isSymbolicLink) {
          buf.writeln('${entry.name} -> (symlink)');
        } else if (entry.isDirectory) {
          buf.writeln('${entry.name}/');
        } else {
          buf.writeln('${entry.name} (${entry.sizeBytes} bytes)');
        }
      }
      if (listing.truncated) {
        buf.writeln('... [truncated]');
      }
      return buf.toString().trimRight();
    } catch (e) {
      return 'Error listing directory "$resolved": $e';
    }
  }
}

/// Read-only regex text search tool for the embedded Alpine workspace.
/// Stays available in `AgentMode.plan` where `bash` is disabled.
class GrepTool extends Tool {
  static const int _maxDepth = 8;
  static const int _maxDirsVisited = 100;
  static const int _maxFilesScanned = 200;
  static const int _maxFileBytes = 256 * 1024;
  static const int _maxOutputChars = 32 * 1024;
  static const int _maxLineChars = 300;
  static const int _maxRegexLineChars = 4096;
  static const int _maxPatternChars = 256;
  static const int _maxDirEntries = 200;
  static const Set<String> _skippedDirs = {
    '.git',
    'node_modules',
    '.dart_tool',
    'build',
  };

  GrepTool({
    String? workspaceRoot,
    WorkspaceDirLister? listDirectory,
    WorkspaceBytesReader? readBytes,
  })  : _workspaceRoot =
            WorkspacePathUtils.normalizeWorkspaceRoot(workspaceRoot),
        _listDirectory = listDirectory ?? NativeBridge.listRootfsDirectory,
        _readBytes = readBytes ?? NativeBridge.readRootfsFileBytes;

  final String _workspaceRoot;
  final WorkspaceDirLister _listDirectory;
  final WorkspaceBytesReader _readBytes;

  @override
  String get name => 'grep';

  @override
  bool get isMutating => false;

  @override
  String get description =>
      'Search file contents inside the Alpine Linux workspace using a regex '
      'pattern (read-only, available in Plan mode). Skips binary files, '
      'symlinks, and common build/cache directories.';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'pattern': {
            'type': 'string',
            'description': 'Regular expression pattern to search for',
          },
          'path': {
            'type': 'string',
            'description':
                'File or directory path inside /root/workspace (default: ".")',
          },
          'case_sensitive': {
            'type': 'boolean',
            'description': 'Case-sensitive match (default: false)',
          },
          'max_matches': {
            'type': 'integer',
            'description': 'Maximum matches to return (1-200, default: 50)',
          },
        },
        'required': ['pattern'],
      };

  @override
  String summarize(Map<String, dynamic> input) {
    final pattern = input['pattern']?.toString().trim() ?? '';
    final shortPattern =
        pattern.length > 40 ? '${pattern.substring(0, 37)}...' : pattern;
    return shortPattern.isEmpty ? '搜索文本' : '搜索 "$shortPattern"';
  }

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    final pattern = input['pattern']?.toString() ?? '';
    if (pattern.isEmpty) {
      return 'Error: pattern is required.';
    }
    if (pattern.length > _maxPatternChars) {
      return 'Error: pattern too long (max $_maxPatternChars chars).';
    }
    final caseSensitive = input['case_sensitive'] == true;
    final RegExp regex;
    try {
      regex = RegExp(pattern, caseSensitive: caseSensitive);
    } on FormatException catch (e) {
      return 'Error: invalid regex pattern "$pattern": ${e.message}';
    }

    final rawPath = (input['path']?.toString() ?? '.').trim();
    final targetPath = rawPath.isEmpty ? '.' : rawPath;
    final resolved = WorkspacePathUtils.resolvePath(
      targetPath,
      workspaceRoot: _workspaceRoot,
      allowRootItself: true,
    );
    if (resolved == null) {
      return 'Error: Path traversal detected. Paths must stay within /root/workspace.';
    }

    final rawMax = input['max_matches'];
    final maxMatches = (rawMax is num ? rawMax.toInt() : 50).clamp(1, 200);
    final matches = <String>[];
    var filesAttempted = 0;
    var filesScanned = 0;
    var unreadableFiles = 0;
    var dirsVisited = 0;
    var outputChars = 0;
    var hasTruncated = false;
    var stopScanning = false;

    Future<void> scanFile(String filePath) async {
      if (stopScanning || matches.length >= maxMatches || filesAttempted >= _maxFilesScanned) {
        hasTruncated = true;
        stopScanning = true;
        return;
      }
      filesAttempted++;
      Uint8List? bytes;
      try {
        bytes = await _readBytes(
          filePath,
          allowedRoots: const [WorkspacePathUtils.allowedRoot],
          maxBytes: _maxFileBytes,
        );
      } catch (_) {
        unreadableFiles++;
        return;
      }
      if (bytes == null) {
        unreadableFiles++;
        return;
      }
      if (bytes.isEmpty) {
        filesScanned++;
        return;
      }
      // Skip binary files containing NUL bytes.
      for (final b in bytes) {
        if (b == 0) return;
      }
      filesScanned++;
      final text = utf8.decode(bytes, allowMalformed: true);
      final lines = const LineSplitter().convert(text);
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (line.length > _maxRegexLineChars) {
          hasTruncated = true;
          continue;
        }
        if (!regex.hasMatch(line)) continue;
        final trimmed = line.length > _maxLineChars
            ? '${line.substring(0, _maxLineChars - 3)}...'
            : line;
        final formatted = '$filePath:${i + 1}: $trimmed';
        if (outputChars + formatted.length > _maxOutputChars) {
          hasTruncated = true;
          stopScanning = true;
          return;
        }
        matches.add(formatted);
        outputChars += formatted.length + 1;
        if (matches.length >= maxMatches) {
          hasTruncated = true;
          stopScanning = true;
          return;
        }
      }
    }

    Future<bool> walkDir(String dirPath, int depth) async {
      if (stopScanning) return true;
      if (depth > _maxDepth || dirsVisited >= _maxDirsVisited) {
        hasTruncated = true;
        if (dirsVisited >= _maxDirsVisited) stopScanning = true;
        return true;
      }
      dirsVisited++;
      final Map<String, dynamic> raw;
      try {
        raw = await _listDirectory(
          path: dirPath,
          allowedRoots: const [WorkspacePathUtils.allowedRoot],
          maxEntries: _maxDirEntries,
        );
      } catch (_) {
        return false;
      }
      final listing = WorkspaceFileListing.fromNative(raw);
      if (listing.truncated) hasTruncated = true;
      for (final entry in listing.entries) {
        if (stopScanning || matches.length >= maxMatches || filesAttempted >= _maxFilesScanned) {
          hasTruncated = true;
          stopScanning = true;
          break;
        }
        if (entry.isSymbolicLink) continue;
        if (entry.isDirectory) {
          if (_skippedDirs.contains(entry.name)) continue;
          if (!await walkDir(entry.path, depth + 1)) hasTruncated = true;
        } else {
          await scanFile(entry.path);
        }
      }
      return true;
    }

    final walkedAsDir = await walkDir(resolved, 0);
    if (!walkedAsDir) {
      await scanFile(resolved);
    }

    if (matches.isEmpty) {
      final notes = <String>[
        if (unreadableFiles > 0) '$unreadableFiles unreadable',
        if (hasTruncated) 'search truncated',
      ];
      final suffix = notes.isEmpty ? '' : ' (${notes.join(', ')})';
      return filesScanned == 0
          ? 'No readable text files found at "$resolved"$suffix.'
          : 'No matches found for "$pattern" in "$resolved" ($filesScanned files scanned)$suffix.';
    }
    final buf = StringBuffer(matches.join('\n'));
    if (hasTruncated || unreadableFiles > 0) {
      final notes = <String>[
        if (hasTruncated) 'results truncated',
        if (unreadableFiles > 0) '$unreadableFiles unreadable skipped',
      ];
      buf.write('\n... [${notes.join(', ')}]');
    }
    return buf.toString();
  }
}
