import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'native_bridge.dart';

/// Status of the guest DNS resolver file (`/etc/resolv.conf`).
enum MachineDnsStatus {
  /// A readable `resolv.conf` with at least one usable `nameserver`.
  ready,

  /// No readable `resolv.conf`, or one without a usable `nameserver`.
  missing,

  /// The local check itself could not run.
  unknown,
}

/// Disk usage for the Alpine machine.
///
/// The agent workspace lives inside the rootfs (`<rootfs>/root/workspace`), so
/// [usedBytes] is the rootfs total, which already includes the workspace. The
/// workspace is reported separately only for the detail line.
final class MachineDiskUsage {
  const MachineDiskUsage({
    this.rootfsBytes,
    this.workspaceBytes,
    this.freeBytes,
    this.truncated = false,
  });

  const MachineDiskUsage.unknown()
      : rootfsBytes = null,
        workspaceBytes = null,
        freeBytes = null,
        truncated = false;

  final int? rootfsBytes;
  final int? workspaceBytes;
  final int? freeBytes;

  /// True when the walk hit [MachineHealthProbe.maxWalkEntries] and the number
  /// is incomplete. An incomplete number is reported as unknown, not guessed.
  final bool truncated;

  bool get known => rootfsBytes != null && !truncated;

  int? get usedBytes => known ? rootfsBytes : null;
}

/// Local, read-only probe behind the System Health machine tiles.
///
/// It runs no shell command, starts no proot process, and never binds shared
/// storage. Everything it reads lives in app-private storage.
final class MachineHealthProbe {
  MachineHealthProbe({
    Future<String> Function()? filesDir,
    Future<Map<String, dynamic>> Function()? bootstrapStatus,
  })  : _usesDefaultProviders = filesDir == null && bootstrapStatus == null,
        _filesDir = filesDir ?? NativeBridge.getFilesDir,
        _bootstrapStatus = bootstrapStatus ?? NativeBridge.getBootstrapStatus;

  final Future<String> Function() _filesDir;
  final Future<Map<String, dynamic>> Function() _bootstrapStatus;
  final bool _usesDefaultProviders;

  /// Hard cap so a damaged or huge rootfs cannot jank the shell thread.
  static const int maxWalkEntries = 20000;

  /// Free-space warning threshold: below this the machine cannot install a
  /// package comfortably, so the tile asks the user to act.
  static const int lowFreeSpaceBytes = 64 * 1024 * 1024;

  static const Duration _cacheTtl = Duration(seconds: 60);
  static MachineDiskUsage? _cachedDiskUsage;
  static MachineDnsStatus? _cachedDnsStatus;
  static DateTime? _cachedDiskAt;
  static DateTime? _cachedDnsAt;

  static MachineDiskUsage? get cachedDiskUsage => _cachedDiskUsage;
  static MachineDnsStatus? get cachedDnsStatus => _cachedDnsStatus;

  @visibleForTesting
  static void clearCacheForTesting() {
    _cachedDiskUsage = null;
    _cachedDnsStatus = null;
    _cachedDiskAt = null;
    _cachedDnsAt = null;
  }

  Future<MachineDiskUsage> diskUsage({bool force = false}) async {
    if (!force &&
        _usesDefaultProviders &&
        _cachedDiskUsage != null &&
        _cachedDiskAt != null &&
        DateTime.now().difference(_cachedDiskAt!) < _cacheTtl) {
      return _cachedDiskUsage!;
    }

    String rootfsPath;
    int? freeBytes;
    try {
      final status = await _bootstrapStatus();
      final rawRootfs = status['rootfsPath'];
      rootfsPath = rawRootfs is String && rawRootfs.isNotEmpty
          ? rawRootfs
          : '${await _filesDir()}/rootfs/alpine';
      final rawFree = status['availableBytes'];
      freeBytes = rawFree is int && rawFree >= 0 ? rawFree : null;
    } catch (_) {
      try {
        rootfsPath = '${await _filesDir()}/rootfs/alpine';
      } catch (_) {
        return const MachineDiskUsage.unknown();
      }
    }

    try {
      // Offload recursive filesystem traversal to a worker isolate so opening
      // Settings never blocks the Flutter UI thread or drops transition frames.
      final measured = await Isolate.run(
        () => _measureRootfsAndWorkspace(rootfsPath),
      );
      final usage = measured.rootfsTruncated
          ? MachineDiskUsage(
              rootfsBytes: null,
              workspaceBytes: null,
              freeBytes: freeBytes,
              truncated: true,
            )
          : MachineDiskUsage(
              rootfsBytes: measured.rootfsBytes,
              workspaceBytes: measured.workspaceBytes,
              freeBytes: freeBytes,
            );
      if (_usesDefaultProviders) {
        _cachedDiskUsage = usage;
        _cachedDiskAt = DateTime.now();
      }
      return usage;
    } catch (_) {
      return MachineDiskUsage(truncated: false, freeBytes: freeBytes);
    }
  }

  Future<MachineDnsStatus> dnsStatus({bool force = false}) async {
    if (!force &&
        _usesDefaultProviders &&
        _cachedDnsStatus != null &&
        _cachedDnsAt != null &&
        DateTime.now().difference(_cachedDnsAt!) < _cacheTtl) {
      return _cachedDnsStatus!;
    }

    try {
      final base = await _filesDir();
      final candidates = <String>[
        '$base/config/resolv.conf',
        '$base/rootfs/alpine/etc/resolv.conf',
      ];
      MachineDnsStatus result = MachineDnsStatus.missing;
      for (final path in candidates) {
        final file = File(path);
        if (!await file.exists()) continue;
        if (_hasUsableNameserver(await file.readAsString())) {
          result = MachineDnsStatus.ready;
          break;
        }
      }
      if (_usesDefaultProviders) {
        _cachedDnsStatus = result;
        _cachedDnsAt = DateTime.now();
      }
      return result;
    } catch (_) {
      return MachineDnsStatus.unknown;
    }
  }

  static ({int rootfsBytes, int workspaceBytes, bool rootfsTruncated})
      _measureRootfsAndWorkspace(String rootfsPath) {
    final rootfs = _measureDirectory(rootfsPath);
    if (rootfs.truncated) {
      return (rootfsBytes: 0, workspaceBytes: 0, rootfsTruncated: true);
    }
    final workspace = _measureDirectory('$rootfsPath/root/workspace');
    return (
      rootfsBytes: rootfs.bytes,
      workspaceBytes: workspace.bytes,
      rootfsTruncated: false,
    );
  }

  static ({int bytes, bool truncated}) _measureDirectory(String path) {
    final directory = Directory(path);
    if (!directory.existsSync()) return (bytes: 0, truncated: false);
    var bytes = 0;
    var count = 0;
    try {
      for (final entity in directory.listSync(
        recursive: true,
        followLinks: false,
      )) {
        count += 1;
        if (count > maxWalkEntries) return (bytes: bytes, truncated: true);
        if (entity is! File) continue;
        try {
          bytes += entity.lengthSync();
        } catch (_) {
          // A file that vanished mid-walk contributes 0, never a crash.
        }
      }
    } catch (_) {
      return (bytes: bytes, truncated: true);
    }
    return (bytes: bytes, truncated: false);
  }

  /// Accepts only a real nameserver line; comments and placeholders do not
  /// count as working DNS.
  static bool _hasUsableNameserver(String text) {
    for (final line in text.split('\n')) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('nameserver')) continue;
      final parts = trimmed.split(RegExp(r'\s+'));
      if (parts.length < 2) continue;
      final address = parts[1];
      if (address == '0.0.0.0' || address == '::') continue;
      if (!RegExp(r'^[0-9a-fA-F:.]+$').hasMatch(address)) continue;
      return true;
    }
    return false;
  }
}

/// Human-readable byte count for the health tiles. Keeps the value honest by
/// rounding down and never showing a fake precise number.
String formatHealthBytes(int bytes) {
  if (bytes < 0) return '未知';
  const kb = 1024;
  const mb = kb * 1024;
  const gb = mb * 1024;
  if (bytes >= gb) {
    final whole = bytes ~/ gb;
    final tenth = (bytes % gb) * 10 ~/ gb;
    return '$whole.$tenth GB';
  }
  if (bytes >= mb) {
    final whole = bytes ~/ mb;
    final tenth = (bytes % mb) * 10 ~/ mb;
    return '$whole.$tenth MB';
  }
  if (bytes >= kb) return '${bytes ~/ kb} KB';
  return '$bytes B';
}
