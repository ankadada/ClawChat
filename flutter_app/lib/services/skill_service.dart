import 'dart:convert';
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
    'assets/skills/phone-control/SKILL.md',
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
    Set<String> disabled;
    try {
      disabled = _prefs.disabledSkills;
    } catch (e) {
      debugPrint('SkillService: disabledSkills read failed ($e)');
      disabled = const <String>{};
    }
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
    final homeDirPath = await _resolveHomeDirPath();
    final extraDirs = await _resolveExtraScanDirs(
      rootfsPath: rootfsPath,
      homeDirPath: homeDirPath,
    );
    final hitDirs = <String>[];
    for (final dir in extraDirs) {
      try {
        final beforeCount = byId.length;
        final existed = await _scanDirectory(
          dir,
          source: SkillSource.workspace,
          disabled: disabled,
          into: byId,
          rootfsPath: rootfsPath,
          homeDirPath: homeDirPath,
        );
        if (existed) {
          final added = byId.length - beforeCount;
          final label = _toGuestPath(dir.path, rootfsPath) ?? dir.path.split('/').last;
          hitDirs.add('$label(+$added)');
        }
      } catch (e) {
        debugPrint('SkillService: skip ${dir.path} ($e)');
      }
    }

    // Sort user & workspace skills ahead of bundled presets so installed skills
    // are immediately visible at the top of Settings.
    _skills = byId.values.toList()
      ..sort((a, b) {
        final aBundled = a.source == SkillSource.bundled ? 1 : 0;
        final bBundled = b.source == SkillSource.bundled ? 1 : 0;
        if (aBundled != bBundled) return aBundled.compareTo(bBundled);
        return a.id.toLowerCase().compareTo(b.id.toLowerCase());
      });
    _loaded = true;

    if (_extraScanDirsProvider == null) {
      final wsCount =
          _skills.where((s) => s.source == SkillSource.workspace).length;
      final usrCount =
          _skills.where((s) => s.source == SkillSource.user).length;
      final bndCount =
          _skills.where((s) => s.source == SkillSource.bundled).length;
      NativeBridge.logDiagnostic(
        'skill_scan total=${_skills.length} ws=$wsCount user=$usrCount '
        'bundled=$bndCount rootfs=${rootfsPath != null} '
        'dirs=[${hitDirs.join(',')}]',
      );
    }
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
  ///
  /// When [id] is blank, attempts to infer a valid ID from the YAML frontmatter
  /// `name:` field before rejecting.
  Future<SkillInfo> importSkill({
    required String id,
    required String markdownContent,
  }) async {
    final trimmed = markdownContent.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('SKILL.md 内容不能为空。');
    }
    if (trimmed.length > maxSkillBytes) {
      throw ArgumentError('SKILL.md 超过 ${maxSkillBytes ~/ 1024} KB 大小限制。');
    }
    final rawId =
        id.trim().isNotEmpty ? id : (inferIdFromMarkdown(trimmed) ?? '');
    final cleanId = sanitizeId(rawId);
    if (cleanId == null) {
      throw ArgumentError(
        '请填写有效的 Skill ID（仅支持字母、数字、-、_、.），或在 SKILL.md 头部填写英文 name。',
      );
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

  /// Extracts a valid skill ID from YAML frontmatter `name:` when present.
  static String? inferIdFromMarkdown(String raw) {
    final normalized = raw.replaceAll('\r\n', '\n').trim();
    if (!normalized.startsWith('---\n')) return null;
    final endIdx = normalized.indexOf('\n---', 4);
    if (endIdx <= 4) return null;
    final header = normalized.substring(4, endIdx);
    for (final line in header.split('\n')) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final key = line.substring(0, colon).trim().toLowerCase();
      if (key != 'name') continue;
      var val = line.substring(colon + 1).trim();
      if ((val.startsWith('"') && val.endsWith('"')) ||
          (val.startsWith("'") && val.endsWith("'"))) {
        if (val.length >= 2) val = val.substring(1, val.length - 1);
      }
      return sanitizeId(val);
    }
    return null;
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

  Future<String?> _resolveHomeDirPath() async {
    if (_extraScanDirsProvider != null) return null;
    try {
      final filesDir = await NativeBridge.getFilesDir();
      final cleaned =
          filesDir.endsWith('/') ? filesDir.substring(0, filesDir.length - 1) : filesDir;
      return '$cleaned/home';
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
      Directory('$base/root/.clawchat-codex/skills'),
    ];
  }

  Future<List<Directory>> _resolveExtraScanDirs({
    String? rootfsPath,
    String? homeDirPath,
  }) async {
    if (_extraScanDirsProvider != null) {
      return _extraScanDirsProvider();
    }
    final dirs = <Directory>[];
    if (rootfsPath != null && rootfsPath.isNotEmpty) {
      dirs.addAll(defaultRootfsSkillDirs(rootfsPath));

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
    }
    if (homeDirPath != null && homeDirPath.isNotEmpty) {
      dirs.add(Directory('$homeDirPath/skills'));
      dirs.add(Directory('$homeDirPath/.agents/skills'));
    }
    return dirs;
  }

  Future<bool> _scanDirectory(
    Directory root, {
    required SkillSource source,
    required Set<String> disabled,
    required Map<String, SkillInfo> into,
    String? rootfsPath,
    String? homeDirPath,
  }) async {
    final boundaries = <String>{
      if (rootfsPath != null && rootfsPath.isNotEmpty) ...[
        _normalizePosixPath(rootfsPath),
        await _safeCanonicalPath(rootfsPath),
      ],
      if (homeDirPath != null && homeDirPath.isNotEmpty) ...[
        _normalizePosixPath(homeDirPath),
        await _safeCanonicalPath(homeDirPath),
      ],
      _normalizePosixPath(root.path),
      await _safeCanonicalPath(root.path),
    }.toList(growable: false);

    final resolvedRootPath = await _resolveGuestPath(
      root.path,
      rootfsPath: rootfsPath,
      homeDirPath: homeDirPath,
      boundaries: boundaries,
    );
    if (resolvedRootPath == null) return false;
    final resolvedRoot = Directory(resolvedRootPath);
    if (!await resolvedRoot.exists()) return false;

    final visited = <String>{};
    await _scanDirRecursive(
      resolvedRoot,
      depth: 0,
      source: source,
      disabled: disabled,
      into: into,
      rootfsPath: rootfsPath,
      homeDirPath: homeDirPath,
      boundaries: boundaries,
      visited: visited,
    );
    return true;
  }

  Future<void> _scanDirRecursive(
    Directory dir, {
    required int depth,
    required SkillSource source,
    required Set<String> disabled,
    required Map<String, SkillInfo> into,
    required String? rootfsPath,
    required String? homeDirPath,
    required List<String> boundaries,
    required Set<String> visited,
    String? overrideId,
    String? originalGuestDirPath,
  }) async {
    if (depth > _maxScanDepth) return;
    // IMPORTANT: On Android SELinux (e.g. Honor MagicOS), resolveSymbolicLinks()
    // can fail with EACCES when lstat'ing /data or /data/user. Always fall back
    // to lexical path normalization instead of aborting the scan!
    final canonicalDir = await _safeCanonicalPath(dir.path);
    if (!visited.add(canonicalDir)) return;

    // If this directory itself (depth >= 1) contains SKILL.md (or skill.md),
    // including symlinked SKILL.md files, register it.
    if (depth >= 1) {
      final skillFilePath = await _findSkillMarkdownFile(
        dir.path,
        rootfsPath: rootfsPath,
        homeDirPath: homeDirPath,
        boundaries: boundaries,
      );
      if (skillFilePath != null) {
        try {
          final skillFile = File(skillFilePath);
          final stat = await skillFile.stat();
          if (stat.size <= maxSkillBytes) {
            final dirName =
                overrideId ?? dir.path.split(Platform.pathSeparator).last;
            final id = sanitizeId(dirName);
            if (id != null) {
              final bytes = await skillFile.readAsBytes();
              final raw = utf8.decode(bytes, allowMalformed: true);
              final guestPath = originalGuestDirPath != null
                  ? '$originalGuestDirPath/SKILL.md'
                  : _toGuestPath(skillFile.path, rootfsPath);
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
        } catch (e) {
          debugPrint('SkillService: failed reading $skillFilePath ($e)');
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
          homeDirPath: homeDirPath,
          boundaries: boundaries,
          visited: visited,
        );
      } else if (entity is Link) {
        final resolvedPath = await _resolveGuestPath(
          entity.path,
          rootfsPath: rootfsPath,
          homeDirPath: homeDirPath,
          boundaries: boundaries,
        );
        if (resolvedPath != null) {
          final resolvedDir = Directory(resolvedPath);
          if (await resolvedDir.exists()) {
            await _scanDirRecursive(
              resolvedDir,
              depth: depth + 1,
              source: source,
              disabled: disabled,
              into: into,
              rootfsPath: rootfsPath,
              homeDirPath: homeDirPath,
              boundaries: boundaries,
              visited: visited,
              overrideId: entryName,
              originalGuestDirPath: _toGuestPath(entity.path, rootfsPath),
            );
          }
        }
      }
    }
  }

  Future<String?> _findSkillMarkdownFile(
    String dirPath, {
    required String? rootfsPath,
    required String? homeDirPath,
    required List<String> boundaries,
  }) async {
    for (final fileName in const ['SKILL.md', 'skill.md']) {
      final candidate = '$dirPath/$fileName';
      final resolved = await _resolveGuestPath(
        candidate,
        rootfsPath: rootfsPath,
        homeDirPath: homeDirPath,
        boundaries: boundaries,
      );
      if (resolved != null && await File(resolved).exists()) {
        return resolved;
      }
    }
    return null;
  }

  /// Resolves regular paths, relative symlinks, and PRoot guest-absolute
  /// symlinks (`/root/...`, `/usr/...`, `/root/home/...`) up to 8 hops while
  /// enforcing that every resolved path stays inside [boundaries].
  Future<String?> _resolveGuestPath(
    String initialPath, {
    required String? rootfsPath,
    required String? homeDirPath,
    required List<String> boundaries,
  }) async {
    var current = _normalizePosixPath(initialPath);
    for (var hop = 0; hop < 8; hop++) {
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) return null;
      if (type != FileSystemEntityType.link) {
        final canonical = await _safeCanonicalPath(current);
        return _isWithinAnyBoundary(canonical, boundaries) ? current : null;
      }
      String target;
      try {
        target = await Link(current).target();
      } catch (_) {
        return null;
      }
      if (target.isEmpty) return null;
      if (target.startsWith('/')) {
        if (homeDirPath != null &&
            homeDirPath.isNotEmpty &&
            (target == '/root/home' || target.startsWith('/root/home/'))) {
          final suffix = target.substring('/root/home'.length);
          current = _normalizePosixPath('$homeDirPath$suffix');
        } else if (rootfsPath != null && rootfsPath.isNotEmpty) {
          // If the symlink target is already a host path inside rootfsPath,
          // keep it; otherwise treat it as a PRoot guest-absolute path.
          if (target.startsWith('$rootfsPath/') || target == rootfsPath) {
            current = _normalizePosixPath(target);
          } else {
            current = _normalizePosixPath('$rootfsPath$target');
          }
        } else {
          current = _normalizePosixPath(target);
        }
      } else {
        final parent = File(current).parent.path;
        current = _normalizePosixPath('$parent/$target');
      }
    }
    return null;
  }

  static Future<String> _safeCanonicalPath(String path) async {
    try {
      final entityType = await FileSystemEntity.type(path, followLinks: false);
      if (entityType == FileSystemEntityType.directory) {
        return _normalizePosixPath(await Directory(path).resolveSymbolicLinks());
      }
      if (entityType == FileSystemEntityType.file) {
        return _normalizePosixPath(await File(path).resolveSymbolicLinks());
      }
    } catch (_) {
      // Android SELinux can block lstat on ancestor dirs like /data; fall back
      // to deterministic lexical normalization.
    }
    return _normalizePosixPath(path);
  }

  static String _normalizePosixPath(String raw) {
    final isAbs = raw.startsWith('/');
    final stack = <String>[];
    for (final part in raw.split('/')) {
      if (part.isEmpty || part == '.') continue;
      if (part == '..') {
        if (stack.isNotEmpty) stack.removeLast();
      } else {
        stack.add(part);
      }
    }
    final joined = stack.join('/');
    return isAbs ? '/$joined' : joined;
  }

  static bool _isWithinAnyBoundary(String candidate, List<String> boundaries) {
    for (final b in boundaries) {
      if (_isWithinBoundary(candidate, b)) return true;
    }
    return false;
  }

  static bool _isWithinBoundary(String candidate, String boundary) {
    final normCandidate = _normalizePosixPath(candidate);
    final normBoundary = _normalizePosixPath(boundary);
    return normCandidate == normBoundary ||
        normCandidate.startsWith('$normBoundary/');
  }

  static String? _toGuestPath(String hostPath, String? rootfsPath) {
    if (rootfsPath == null || rootfsPath.isEmpty) return null;
    final normHost = _normalizePosixPath(hostPath);
    final normRootfs = _normalizePosixPath(rootfsPath);
    if (normHost.startsWith('$normRootfs/')) {
      return normHost.substring(normRootfs.length);
    }
    return null;
  }
}
