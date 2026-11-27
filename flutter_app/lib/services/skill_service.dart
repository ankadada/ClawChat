import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

import 'native_bridge.dart';
import 'preferences_service.dart';

enum SkillSource { bundled, user, workspace }

/// Lightweight SKILL.md descriptor (OpenMinis / Claude Code compatible).
class SkillInfo {
  final String id;
  final String name;
  final String description;
  final SkillSource source;
  final bool enabled;
  final String? filePath;
  final String? guestPath;
  final String content;

  const SkillInfo({
    required this.id,
    required this.name,
    required this.description,
    required this.source,
    required this.enabled,
    required this.content,
    this.filePath,
    this.guestPath,
  });

  SkillInfo copyWith({bool? enabled}) => SkillInfo(
        id: id,
        name: name,
        description: description,
        source: source,
        enabled: enabled ?? this.enabled,
        filePath: filePath,
        guestPath: guestPath,
        content: content,
      );
}

/// Minimal on-demand SKILL.md registry.
///
/// Discovers bundled asset skills and local `SKILL.md` folders across app
/// storage and Alpine workspace/CLI directories (`/root/workspace/skills`,
/// `/root/workspace/.agents/skills`, `/root/workspace/.skills`,
/// `/root/.agents/skills`, `/root/.clawchat/skills`, `/root/.codex/skills`).
/// Only skill metadata is injected into the system prompt; full markdown bodies
/// are loaded on demand via `load_skill`.
class SkillService {
  static const List<String> bundledSkillAssets = [
    'assets/skills/web-search/SKILL.md',
    'assets/skills/file-manager/SKILL.md',
    'assets/skills/system-info/SKILL.md',
    'assets/skills/gws-calendar/SKILL.md',
    'assets/skills/gws-gmail/SKILL.md',
    'assets/skills/gws-drive/SKILL.md',
  ];

  static final RegExp _validIdPattern =
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$');
  static const int maxSkillBytes = 256 * 1024;
  static const int _maxScanDepth = 3;
  static const Set<String> _ignoredDirNames = {
    '.system',
    '.git',
    'node_modules',
    '.skill-import-staging',
    '.skill-update-backups',
    '.skill-update-failures',
  };

  final PreferencesService _prefs;
  final Future<Directory> Function()? _userSkillsDirProvider;
  final Future<List<Directory>> Function()? _extraScanDirsProvider;
  final Future<String> Function(String assetPath)? _assetLoader;

  List<SkillInfo> _skills = const [];
  bool _loaded = false;

  SkillService({
    PreferencesService? prefs,
    Future<Directory> Function()? userSkillsDirProvider,
    Future<List<Directory>> Function()? extraScanDirsProvider,
    Future<String> Function(String assetPath)? assetLoader,
  })  : _prefs = prefs ?? PreferencesService(),
        _userSkillsDirProvider = userSkillsDirProvider,
        _extraScanDirsProvider = extraScanDirsProvider,
        _assetLoader = assetLoader;

  List<SkillInfo> get skills => List.unmodifiable(_skills);

  List<SkillInfo> get enabledSkills =>
      _skills.where((s) => s.enabled).toList(growable: false);

  bool get isLoaded => _loaded;

  Future<List<SkillInfo>> loadSkills({bool forceReload = false}) async {
    if (_loaded && !forceReload) return skills;
    final disabled = _prefs.disabledSkills;
    final byId = <String, SkillInfo>{};

    // 1. Bundled SKILL.md assets.
    for (final assetPath in bundledSkillAssets) {
      try {
        final raw = await (_assetLoader ?? rootBundle.loadString)(assetPath);
        final fallbackId = _idFromAssetPath(assetPath);
        final parsed = parseSkillMarkdown(
          raw,
          fallbackId: fallbackId,
          source: SkillSource.bundled,
          enabled: !disabled.contains(fallbackId),
        );
        byId[parsed.id] = parsed.copyWith(enabled: !disabled.contains(parsed.id));
      } catch (e) {
        debugPrint('SkillService: skip bundled $assetPath ($e)');
      }
    }

    // 2. App-private user skills directory.
    try {
      final userDir = await _resolveUserSkillsDir();
      await _scanDirectory(
        userDir,
        source: SkillSource.user,
        disabled: disabled,
        into: byId,
      );
    } catch (e) {
      debugPrint('SkillService: skip user dir ($e)');
    }

    // 3. Alpine workspace, legacy v2.x, xd-skill CLI, and Codex skills dirs.
    final rootfsPath = await _resolveRootfsPath();
    for (final dir in await _resolveExtraScanDirs(rootfsPath: rootfsPath)) {
      try {
        await _scanDirectory(
          dir,
          source: SkillSource.workspace,
          disabled: disabled,
          into: byId,
          rootfsPath: rootfsPath,
        );
      } catch (_) {}
    }

    _skills = byId.values.toList()
      ..sort((a, b) => a.id.toLowerCase().compareTo(b.id.toLowerCase()));
    _loaded = true;
    return skills;
  }

  Future<void> setSkillEnabled(String id, bool enabled) async {
    final disabled = Set<String>.from(_prefs.disabledSkills);
    if (enabled) {
      disabled.remove(id);
    } else {
      disabled.add(id);
    }
    _prefs.disabledSkills = disabled;
    _skills = _skills
        .map((s) => s.id == id ? s.copyWith(enabled: enabled) : s)
        .toList(growable: false);
  }

  /// Imports a `SKILL.md` into the user skills directory and reloads.
  Future<SkillInfo> importSkill({
    required String id,
    required String markdownContent,
  }) async {
    final cleanId = sanitizeId(id);
    if (cleanId == null) {
      throw ArgumentError('Invalid skill ID: use letters, digits, - or _.');
    }
    final trimmed = markdownContent.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('SKILL.md content is empty.');
    }
    if (trimmed.length > maxSkillBytes) {
      throw ArgumentError('SKILL.md exceeds ${maxSkillBytes ~/ 1024} KB limit.');
    }

    final userDir = await _resolveUserSkillsDir();
    final skillDir = Directory('${userDir.path}/$cleanId');
    await skillDir.create(recursive: true);
    final file = File('${skillDir.path}/SKILL.md');
    await file.writeAsString('$trimmed\n', flush: true);

    await loadSkills(forceReload: true);
    return _skills.firstWhere((s) => s.id == cleanId);
  }

  Future<bool> deleteUserSkill(String id) async {
    final cleanId = sanitizeId(id);
    if (cleanId == null) return false;
    final userDir = await _resolveUserSkillsDir();
    final skillDir = Directory('${userDir.path}/$cleanId');
    if (await skillDir.exists()) {
      await skillDir.delete(recursive: true);
      final disabled = Set<String>.from(_prefs.disabledSkills)..remove(cleanId);
      _prefs.disabledSkills = disabled;
      await loadSkills(forceReload: true);
      return true;
    }
    return false;
  }

  /// Returns full markdown body for an enabled skill, or null if not found/disabled.
  Future<String?> loadSkillContent(String id) async {
    if (!_loaded) await loadSkills();
    final needle = id.trim().toLowerCase();
    for (final s in _skills) {
      if (s.id.toLowerCase() == needle || s.name.toLowerCase() == needle) {
        if (!s.enabled) return null;
        final guest = s.guestPath;
        if (guest != null && guest.endsWith('/SKILL.md')) {
          final dir = guest.substring(0, guest.length - '/SKILL.md'.length);
          return 'Skill directory: $dir\n\n${s.content}';
        }
        return s.content;
      }
    }
    return null;
  }

  /// Compact metadata-only catalog injected into the system prompt.
  String buildSkillCatalogPrompt() {
    final active = enabledSkills;
    if (active.isEmpty) return '';
    final buf = StringBuffer(
      '\n\n## Available Local Skills\n'
      'Call `load_skill` with a skill `id` only when the user task matches:\n',
    );
    for (final s in active) {
      buf.writeln('- `${s.id}`: ${s.description}');
    }
    return buf.toString();
  }

  static String? sanitizeId(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'\s+'), '-');
    if (cleaned.contains('..')) return null;
    return _validIdPattern.hasMatch(cleaned) ? cleaned : null;
  }

  static SkillInfo parseSkillMarkdown(
    String raw, {
    required String fallbackId,
    required SkillSource source,
    required bool enabled,
    String? filePath,
    String? guestPath,
  }) {
    String? fmName;
    String? fmDesc;
    final normalized = raw.replaceAll('\r\n', '\n').trim();
    if (normalized.startsWith('---\n')) {
      final endIdx = normalized.indexOf('\n---', 4);
      if (endIdx > 4) {
        final header = normalized.substring(4, endIdx);
        for (final line in header.split('\n')) {
          final colon = line.indexOf(':');
          if (colon <= 0) continue;
          final key = line.substring(0, colon).trim().toLowerCase();
          var val = line.substring(colon + 1).trim();
          if ((val.startsWith('"') && val.endsWith('"')) ||
              (val.startsWith("'") && val.endsWith("'"))) {
            if (val.length >= 2) val = val.substring(1, val.length - 1);
          }
          if (key == 'name' && val.isNotEmpty) fmName = val;
          if (key == 'description' && val.isNotEmpty) fmDesc = val;
        }
      }
    }

    final id = sanitizeId(fallbackId) ?? fallbackId;
    final name = fmName ?? id;
    final desc = fmDesc ?? _firstMeaningfulLine(normalized) ?? name;
    return SkillInfo(
      id: id,
      name: name,
      description: desc,
      source: source,
      enabled: enabled,
      filePath: filePath,
      guestPath: guestPath,
      content: normalized,
    );
  }

  static String? _firstMeaningfulLine(String markdown) {
    var body = markdown;
    if (body.startsWith('---\n')) {
      final endIdx = body.indexOf('\n---', 4);
      if (endIdx > 4) body = body.substring(endIdx + 4);
    }
    for (final line in body.split('\n')) {
      final trimmed = line.trim().replaceFirst(RegExp(r'^#+\s*'), '');
      if (trimmed.isNotEmpty) {
        return trimmed.length > 140 ? '${trimmed.substring(0, 140)}...' : trimmed;
      }
    }
    return null;
  }

  static String _idFromAssetPath(String assetPath) {
    final parts = assetPath.split('/');
    return parts.length >= 2 ? parts[parts.length - 2] : assetPath;
  }

  Future<Directory> _resolveUserSkillsDir() async {
    if (_userSkillsDirProvider != null) {
      return _userSkillsDirProvider();
    }
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/skills');
  }

  Future<String?> _resolveRootfsPath() async {
    if (_extraScanDirsProvider != null) return null;
    try {
      final status = await NativeBridge.getBootstrapStatus();
      final raw = status['rootfsPath'];
      if (raw is String && raw.isNotEmpty) {
        return raw.endsWith('/') ? raw.substring(0, raw.length - 1) : raw;
      }
    } catch (_) {}
    try {
      final filesDir = await NativeBridge.getFilesDir();
      final cleaned =
          filesDir.endsWith('/') ? filesDir.substring(0, filesDir.length - 1) : filesDir;
      return '$cleaned/rootfs/alpine';
    } catch (_) {
      return null;
    }
  }

  /// Standard Alpine rootfs skill directories covering v2.x installed skills
  /// (`/root/workspace/skills`, `/root/workspace/.agents/skills`), v3.x
  /// workspace skills (`/root/workspace/.skills`), user home skills, and Codex
  /// skills, plus any additional workspaces under `/root/workspaces/`.
  @visibleForTesting
  static List<Directory> defaultRootfsSkillDirs(String rootfsPath) {
    final base = rootfsPath.endsWith('/')
        ? rootfsPath.substring(0, rootfsPath.length - 1)
        : rootfsPath;
    return [
      Directory('$base/root/workspace/skills'),
      Directory('$base/root/workspace/.agents/skills'),
      Directory('$base/root/workspace/.skills'),
      Directory('$base/root/.agents/skills'),
      Directory('$base/root/.clawchat/skills'),
      Directory('$base/root/.codex/skills'),
      Directory('$base/root/.clawchat/codex_home/skills'),
    ];
  }

  Future<List<Directory>> _resolveExtraScanDirs({String? rootfsPath}) async {
    if (_extraScanDirsProvider != null) {
      return _extraScanDirsProvider();
    }
    if (rootfsPath == null || rootfsPath.isEmpty) return const [];
    final dirs = <Directory>[...defaultRootfsSkillDirs(rootfsPath)];

    // Also discover skills stored in secondary workspaces under /root/workspaces/<id>/.
    final workspacesRoot = Directory('$rootfsPath/root/workspaces');
    try {
      if (await workspacesRoot.exists()) {
        await for (final ws in workspacesRoot.list(followLinks: false)) {
          if (ws is! Directory) continue;
          dirs.add(Directory('${ws.path}/skills'));
          dirs.add(Directory('${ws.path}/.agents/skills'));
          dirs.add(Directory('${ws.path}/.skills'));
        }
      }
    } catch (_) {}

    return dirs;
  }

  Future<void> _scanDirectory(
    Directory root, {
    required SkillSource source,
    required Set<String> disabled,
    required Map<String, SkillInfo> into,
    String? rootfsPath,
  }) async {
    if (!await root.exists()) return;
    String? canonicalBoundary;
    try {
      canonicalBoundary = rootfsPath != null && rootfsPath.isNotEmpty
          ? await Directory(rootfsPath).resolveSymbolicLinks()
          : await root.resolveSymbolicLinks();
    } catch (_) {
      canonicalBoundary = rootfsPath ?? root.path;
    }
    final visited = <String>{};
    await _scanDirRecursive(
      root,
      depth: 0,
      source: source,
      disabled: disabled,
      into: into,
      rootfsPath: rootfsPath,
      canonicalBoundary: canonicalBoundary,
      visited: visited,
    );
  }

  Future<void> _scanDirRecursive(
    Directory dir, {
    required int depth,
    required SkillSource source,
    required Set<String> disabled,
    required Map<String, SkillInfo> into,
    required String? rootfsPath,
    required String canonicalBoundary,
    required Set<String> visited,
    String? overrideId,
  }) async {
    if (depth > _maxScanDepth) return;
    String canonicalDir;
    try {
      canonicalDir = await dir.resolveSymbolicLinks();
    } catch (_) {
      return;
    }
    if (!visited.add(canonicalDir)) return;

    // If this directory itself (depth >= 1) contains SKILL.md, register it.
    if (depth >= 1) {
      final skillFile = File('${dir.path}/SKILL.md');
      if (await skillFile.exists()) {
        try {
          final stat = await skillFile.stat();
          if (stat.size <= maxSkillBytes) {
            final dirName =
                overrideId ?? dir.path.split(Platform.pathSeparator).last;
            final id = sanitizeId(dirName);
            if (id != null) {
              final raw = await skillFile.readAsString();
              final guestPath = _toGuestPath(skillFile.path, rootfsPath);
              into[id] = parseSkillMarkdown(
                raw,
                fallbackId: id,
                source: source,
                enabled: !disabled.contains(id),
                filePath: skillFile.path,
                guestPath: guestPath,
              );
              return;
            }
          }
        } catch (_) {
          return;
        }
      }
    }

    if (depth >= _maxScanDepth) return;
    await for (final entity in dir.list(followLinks: false)) {
      final entryName = entity.path.split(Platform.pathSeparator).last;
      if (entryName.isEmpty ||
          _ignoredDirNames.contains(entryName) ||
          entryName.startsWith('.')) {
        continue;
      }

      if (entity is Directory) {
        await _scanDirRecursive(
          entity,
          depth: depth + 1,
          source: source,
          disabled: disabled,
          into: into,
          rootfsPath: rootfsPath,
          canonicalBoundary: canonicalBoundary,
          visited: visited,
        );
      } else if (entity is Link) {
        // Handle both relative symlinks and PRoot guest-absolute symlinks
        // (e.g. /root/workspace/.xd-skills/foo created inside Linux).
        try {
          final target = await entity.target();
          Directory? resolvedDir;
          if (target.startsWith('/root/') &&
              rootfsPath != null &&
              rootfsPath.isNotEmpty) {
            resolvedDir = Directory('$rootfsPath$target');
          } else if (!target.startsWith('/')) {
            resolvedDir = Directory('${entity.parent.path}/$target');
          }
          if (resolvedDir != null && await resolvedDir.exists()) {
            final canonicalTarget = await resolvedDir.resolveSymbolicLinks();
            if (_isWithinBoundary(canonicalTarget, canonicalBoundary)) {
              await _scanDirRecursive(
                resolvedDir,
                depth: depth + 1,
                source: source,
                disabled: disabled,
                into: into,
                rootfsPath: rootfsPath,
                canonicalBoundary: canonicalBoundary,
                visited: visited,
                overrideId: entryName,
              );
            }
          }
        } catch (_) {}
      }
    }
  }

  static bool _isWithinBoundary(String candidate, String boundary) {
    final normBoundary = boundary.endsWith('/')
        ? boundary.substring(0, boundary.length - 1)
        : boundary;
    return candidate == normBoundary || candidate.startsWith('$normBoundary/');
  }

  static String? _toGuestPath(String hostPath, String? rootfsPath) {
    if (rootfsPath == null || rootfsPath.isEmpty) return null;
    final prefix = rootfsPath.endsWith('/')
        ? rootfsPath.substring(0, rootfsPath.length - 1)
        : rootfsPath;
    if (hostPath.startsWith('$prefix/')) {
      return hostPath.substring(prefix.length);
    }
    return null;
  }
}
