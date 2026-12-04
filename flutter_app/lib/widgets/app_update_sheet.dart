import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app.dart';
import '../services/app_update_service.dart';

enum _UpdateSheetPhase {
  checking,
  error,
  upToDate,
  updateAvailable,
  downloading,
  needsPermission,
  readyToInstall,
}

/// Modal bottom sheet for checking, downloading (with background/lock-screen
/// resume support via [AppUpdateDownloadManager]), and installing in-app APK
/// updates from GitHub Releases.
class AppUpdateSheet extends StatefulWidget {
  const AppUpdateSheet({
    super.key,
    required this.service,
    required this.onChecked,
    this.downloadManager,
  });

  final AppUpdateService service;
  final ValueChanged<AppUpdateCheckResult> onChecked;
  final AppUpdateDownloadManager? downloadManager;

  @override
  State<AppUpdateSheet> createState() => _AppUpdateSheetState();
}

class _AppUpdateSheetState extends State<AppUpdateSheet>
    with WidgetsBindingObserver {
  _UpdateSheetPhase _phase = _UpdateSheetPhase.checking;
  AppUpdateCheckResult? _result;
  DownloadedUpdateApk? _downloaded;
  String? _errorMessage;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String _statusMessage = '';
  bool _installing = false;
  bool _handlingDownloadReady = false;

  AppUpdateDownloadManager get _manager =>
      widget.downloadManager ?? AppUpdateDownloadManager.instance;

  bool _isAppResumed() {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _manager.attachSheet();
    _manager.addListener(_onManagerChanged);

    if (_manager.isDownloading && _manager.checkResult != null) {
      _result = _manager.checkResult;
      _receivedBytes = _manager.receivedBytes;
      _totalBytes = _manager.totalBytes;
      _statusMessage = _manager.statusMessage;
      _phase = _UpdateSheetPhase.downloading;
    } else if (_manager.downloaded != null &&
        _manager.checkResult != null &&
        File(_manager.downloaded!.path).existsSync()) {
      _result = _manager.checkResult;
      _downloaded = _manager.downloaded;
      _phase = _UpdateSheetPhase.readyToInstall;
      unawaited(
        _handleDownloadReady(
          autoInstallIfForeground: _manager.pendingInstallOnResume,
        ),
      );
    } else {
      _check();
    }
  }

  @override
  void dispose() {
    // Deliberately do NOT cancel active downloads when dismissing the sheet:
    // AppUpdateDownloadManager owns the download lifecycle so background and
    // lock-screen downloads keep running safely.
    _manager.removeListener(_onManagerChanged);
    _manager.detachSheet();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (_phase == _UpdateSheetPhase.needsPermission && _downloaded != null) {
      _recheckInstallPermission();
    } else if (_phase == _UpdateSheetPhase.readyToInstall &&
        _downloaded != null &&
        _manager.pendingInstallOnResume) {
      _manager.consumePendingInstallOnResume();
      unawaited(_triggerInstall());
    }
  }

  void _onManagerChanged() {
    if (!mounted) return;
    if (_manager.isDownloading) {
      setState(() {
        _result ??= _manager.checkResult;
        _phase = _UpdateSheetPhase.downloading;
        _receivedBytes = _manager.receivedBytes;
        _totalBytes = _manager.totalBytes;
        _statusMessage = _manager.statusMessage;
        _errorMessage = null;
      });
      return;
    }

    if (_phase == _UpdateSheetPhase.downloading) {
      if (_manager.downloaded != null) {
        _downloaded = _manager.downloaded;
        _statusMessage = '';
        unawaited(_handleDownloadReady(autoInstallIfForeground: true));
      } else if (_manager.errorMessage != null) {
        setState(() {
          _errorMessage = _manager.errorMessage;
          _statusMessage = '';
          _phase = _UpdateSheetPhase.error;
        });
      } else {
        setState(() {
          _errorMessage = null;
          _statusMessage = '';
          _phase = _result != null
              ? _UpdateSheetPhase.updateAvailable
              : _UpdateSheetPhase.checking;
        });
      }
    }
  }

  Future<void> _handleDownloadReady({
    required bool autoInstallIfForeground,
  }) async {
    if (_handlingDownloadReady) return;
    final apk = _downloaded;
    if (apk == null || !mounted) return;
    _handlingDownloadReady = true;
    try {
      final allowed = await widget.service.canRequestPackageInstalls();
      if (!mounted) return;
      if (!allowed) {
        setState(() => _phase = _UpdateSheetPhase.needsPermission);
        return;
      }
      setState(() => _phase = _UpdateSheetPhase.readyToInstall);
      if (autoInstallIfForeground && _isAppResumed()) {
        _manager.consumePendingInstallOnResume();
        await _triggerInstall();
      }
    } finally {
      _handlingDownloadReady = false;
    }
  }

  Future<void> _recheckInstallPermission() async {
    final allowed = await widget.service.canRequestPackageInstalls();
    if (!mounted) return;
    if (allowed && _downloaded != null) {
      setState(() => _phase = _UpdateSheetPhase.readyToInstall);
    }
  }

  Future<void> _check() async {
    _manager.clearError();
    setState(() {
      _phase = _UpdateSheetPhase.checking;
      _errorMessage = null;
    });
    try {
      final result = await widget.service.checkForUpdate();
      if (!mounted) return;
      widget.onChecked(result);
      setState(() {
        _result = result;
        _phase = result.hasUpdate
            ? _UpdateSheetPhase.updateAvailable
            : _UpdateSheetPhase.upToDate;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = e.toString();
        _phase = _UpdateSheetPhase.error;
      });
    }
  }

  void _startDownload() {
    final result = _result;
    if (result == null) return;
    _manager.clearError();
    setState(() {
      _phase = _UpdateSheetPhase.downloading;
      _errorMessage = null;
      _statusMessage = '';
      _receivedBytes = 0;
      _totalBytes = result.asset?.size ?? 0;
    });
    unawaited(
      _manager.startDownload(
        widget.service,
        result,
        isAppResumed: _isAppResumed,
      ),
    );
  }

  Future<void> _triggerInstall() async {
    final apk = _downloaded;
    if (apk == null || _installing) return;
    setState(() {
      _installing = true;
      _errorMessage = null;
    });
    try {
      final allowed = await widget.service.canRequestPackageInstalls();
      if (!mounted) return;
      if (!allowed) {
        setState(() {
          _installing = false;
          _phase = _UpdateSheetPhase.needsPermission;
        });
        return;
      }
      await widget.service.installDownloadedApk(apk);
      if (!mounted) return;
      setState(() {
        _installing = false;
        _phase = _UpdateSheetPhase.readyToInstall;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _installing = false;
        _errorMessage = '调起安装器失败：$e';
        _phase = _UpdateSheetPhase.error;
      });
    }
  }

  Future<void> _openBrowserUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final result = _result;
    final asset = result?.asset;
    final releaseUrl = result?.releaseUrl ?? AppUpdateService.releasesPageUrl;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        4,
        20,
        MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.system_update_rounded, color: cs.primary, size: 22),
                const SizedBox(width: 10),
                const Expanded(
                  child: Text(
                    '应用更新',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_phase == _UpdateSheetPhase.checking) ...[
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Row(
                  children: [
                    SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    ),
                    SizedBox(width: 12),
                    Expanded(
                      child: Text('正在连接 GitHub 检查最新版本...'),
                    ),
                  ],
                ),
              ),
            ] else if (_phase == _UpdateSheetPhase.error) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline_rounded, color: cs.error, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _errorMessage ?? '检查更新失败',
                        style: TextStyle(color: cs.onSurface, fontSize: 13.5),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-retry-button'),
                    onPressed: _downloaded != null
                        ? _triggerInstall
                        : (_result?.hasUpdate ?? false)
                            ? _startDownload
                            : _check,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重试'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _openBrowserUrl(releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('浏览器打开发布页'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.upToDate &&
                result != null) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusGreen.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.check_circle_rounded,
                      color: AppColors.statusGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '当前已是最新版本',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '已安装 v${result.currentVersion} · GitHub 最新 v${result.latestVersion}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: _check,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: const Text('重新检查'),
                  ),
                  TextButton.icon(
                    onPressed: () => _openBrowserUrl(result.releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('查看 GitHub Release'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.updateAvailable &&
                result != null) ...[
              Text(
                '发现新版本 v${result.latestVersion}',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                  color: cs.primary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                asset != null
                    ? (asset.size > 0
                        ? '当前 v${result.currentVersion} → v${result.latestVersion} · ${asset.abiLabel} · ${AppUpdateService.formatBytes(asset.size)}'
                        : '当前 v${result.currentVersion} → v${result.latestVersion} · ${asset.abiLabel}')
                    : '当前 v${result.currentVersion} → v${result.latestVersion}',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.mutedText,
                ),
              ),
              if (result.releaseNotes.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  constraints: const BoxConstraints(maxHeight: 190),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(AppRadii.s),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      result.releaseNotes,
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (asset != null)
                    FilledButton.icon(
                      key: const ValueKey('update-download-button'),
                      onPressed: _startDownload,
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('下载并安装'),
                    )
                  else
                    FilledButton.icon(
                      onPressed: () => _openBrowserUrl(result.releaseUrl),
                      icon: const Icon(Icons.open_in_new_rounded, size: 18),
                      label: const Text('前往 GitHub 下载'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () => _openBrowserUrl(result.releaseUrl),
                    icon: const Icon(Icons.open_in_new_rounded, size: 17),
                    label: const Text('浏览器下载'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.downloading) ...[
              Text(
                '正在下载 ${asset?.name ?? '安装包'}...',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              LinearProgressIndicator(
                value: _totalBytes > 0
                    ? (_receivedBytes / _totalBytes).clamp(0.0, 1.0)
                    : null,
              ),
              const SizedBox(height: 8),
              Text(
                _totalBytes > 0
                    ? '${AppUpdateService.formatBytes(_receivedBytes)} / ${AppUpdateService.formatBytes(_totalBytes)} (${((_receivedBytes / _totalBytes).clamp(0.0, 1.0) * 100).round()}%)'
                    : '已下载 ${AppUpdateService.formatBytes(_receivedBytes)}',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppColors.mutedText,
                ),
              ),
              if (_statusMessage.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  _statusMessage,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.primary,
                  ),
                ),
              ],
              const SizedBox(height: 4),
              const Text(
                '支持切后台与锁屏继续下载（自动断点续传）',
                style: TextStyle(
                  fontSize: 12,
                  color: AppColors.mutedText,
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('update-cancel-download-button'),
                    onPressed: _manager.cancelActive,
                    icon: const Icon(Icons.close_rounded, size: 18),
                    label: const Text('取消下载'),
                  ),
                  TextButton.icon(
                    key: const ValueKey('update-background-download-button'),
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.arrow_downward_rounded, size: 17),
                    label: const Text('后台下载'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.needsPermission) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusAmber.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: const Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.security_rounded,
                      color: AppColors.statusAmber,
                      size: 20,
                    ),
                    SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '安装包已下载并校验完成。首次应用内更新需要在系统设置中允许 ClawChat「安装未知应用」，开启后返回点「立即安装」即可直接覆盖安装（保留所有数据，无需重新下载）。',
                        style: TextStyle(fontSize: 13, height: 1.45),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-open-install-permission-button'),
                    onPressed: () =>
                        widget.service.openUnknownAppSourcesSettings(),
                    icon: const Icon(Icons.settings_rounded, size: 18),
                    label: const Text('前往开启安装权限'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('update-install-now-button'),
                    onPressed: _installing ? null : _triggerInstall,
                    icon: const Icon(Icons.install_mobile_rounded, size: 18),
                    label: const Text('我已开启，立即安装'),
                  ),
                ],
              ),
            ] else if (_phase == _UpdateSheetPhase.readyToInstall) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.statusGreen.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.verified_rounded,
                      color: AppColors.statusGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            (_downloaded?.checksumVerified ?? false)
                                ? '安装包已就绪（SHA-256 校验通过）'
                                : '安装包已下载就绪',
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_downloaded?.fileName ?? ''} · ${AppUpdateService.formatBytes(_downloaded?.size ?? 0)}',
                            style: const TextStyle(
                              fontSize: 12.5,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('update-install-now-button'),
                    onPressed: _installing ? null : _triggerInstall,
                    icon: const Icon(Icons.install_mobile_rounded, size: 18),
                    label: Text(_installing ? '正在调起安装器...' : '立即安装'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
