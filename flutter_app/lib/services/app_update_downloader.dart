part of 'app_update_service.dart';

/// Parsed HTTP `Content-Range` response header (`bytes <start>-<end>/<total|*>`)
/// used to validate `206 Partial Content` resumes before appending to `.tmp`.
class AppUpdateContentRange {
  const AppUpdateContentRange({
    required this.start,
    required this.end,
    this.total,
  });

  final int start;
  final int end;
  final int? total;

  static final RegExp _re = RegExp(
    r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    caseSensitive: false,
  );

  static AppUpdateContentRange? parse(String? raw) {
    if (raw == null) return null;
    final match = _re.firstMatch(raw.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    final totalRaw = match.group(3)!;
    final total = totalRaw == '*' ? null : int.tryParse(totalRaw);
    if (start == null || end == null || start < 0 || end < start) return null;
    if (total != null && total <= end) return null;
    return AppUpdateContentRange(start: start, end: end, total: total);
  }
}

/// Foreground keep-alive contract held while an in-app APK update downloads so
/// Android Doze / lock-screen / OEM app freezers do not suspend the socket or
/// Dart event loop.
abstract class AppUpdateKeepAlive {
  Future<void> start(String title, String text);
  Future<void> updateProgress(
    String title,
    int received,
    int total, {
    String? statusNote,
  });
  Future<void> stop();
  Future<void> notifyReady(String title, String preview);
}

class _NativeAppUpdateKeepAlive implements AppUpdateKeepAlive {
  DateTime _lastNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _started = false;

  @override
  Future<void> start(String title, String text) async {
    _started = true;
    _lastNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await NativeBridge.startAgentService(
        sessionId: AppUpdateService.updateKeepAliveSessionId,
        sessionTitle: title,
        text: text,
      );
    } catch (_) {
      // Safe on host tests or when Android foreground service is unavailable.
    }
  }

  @override
  Future<void> updateProgress(
    String title,
    int received,
    int total, {
    String? statusNote,
  }) async {
    if (!_started) return;
    final now = DateTime.now();
    final isFinal = total > 0 && received >= total;
    if (!isFinal &&
        statusNote == null &&
        now.difference(_lastNotifyAt).inMilliseconds < 800) {
      return;
    }
    _lastNotifyAt = now;
    final progressText = total > 0
        ? '${AppUpdateService.formatBytes(received)} / ${AppUpdateService.formatBytes(total)} (${((received / total).clamp(0.0, 1.0) * 100).round()}%)'
        : '已下载 ${AppUpdateService.formatBytes(received)}';
    final preview = statusNote != null && statusNote.isNotEmpty
        ? '$statusNote · $progressText'
        : '正在下载 $progressText';
    try {
      await NativeBridge.updateAgentNotification(
        sessionId: AppUpdateService.updateKeepAliveSessionId,
        sessionTitle: title,
        status: 'downloading',
        previewText: preview,
      );
    } catch (_) {}
  }

  @override
  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    try {
      await NativeBridge.stopAgentServiceForSession(
        AppUpdateService.updateKeepAliveSessionId,
      );
    } catch (_) {}
  }

  @override
  Future<void> notifyReady(String title, String preview) async {
    try {
      await NativeBridge.showAgentCompleteNotification(
        sessionId: AppUpdateService.updateKeepAliveSessionId,
        sessionTitle: title,
        preview: preview,
      );
    } catch (_) {}
  }
}

extension _AppUpdateResumableDownloader on AppUpdateService {
  static bool _isRetryableDownloadError(Object error) {
    return error is TimeoutException ||
        error is SocketException ||
        error is HttpException ||
        error is http.ClientException ||
        error is IOException;
  }

  Duration _retryBackoffFor(int stallAttempt) {
    const seconds = [1, 2, 4, 6];
    final idx = (stallAttempt - 1).clamp(0, seconds.length - 1);
    final standard = Duration(seconds: seconds[idx]);
    // Keep fast host unit tests (e.g. streamIdleTimeout: 60ms) snappy.
    if (_streamIdleTimeout < const Duration(seconds: 1)) {
      return _streamIdleTimeout;
    }
    return standard;
  }

  Future<void> _waitRetryDelay(
    Duration delay,
    AppUpdateCancellationToken? token,
  ) async {
    if (delay <= Duration.zero) return;
    if (token == null) {
      await Future<void>.delayed(delay);
      return;
    }
    if (token.isCancelled) return;
    await Future.any<void>([
      Future<void>.delayed(delay),
      token.whenCancelled,
    ]);
  }

  AppUpdateException _formatTerminalDownloadError(Object error) {
    if (error is AppUpdateException) return error;
    if (error is TimeoutException) {
      return const AppUpdateException('下载连接超时，请检查网络或使用浏览器下载');
    }
    if (error is SocketException) {
      return const AppUpdateException('网络连接中断，请检查网络后重试');
    }
    return AppUpdateException('下载中断：$error');
  }

  Future<void> _consumeStreamWithIdleTimeout(
    Stream<List<int>> stream, {
    required Duration idleTimeout,
    required void Function(List<int> chunk) onData,
    AppUpdateCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancelled ?? false) {
      throw const AppUpdateException('已取消下载');
    }
    final completer = Completer<void>();
    Timer? idleTimer;
    StreamSubscription<List<int>>? sub;

    void finishError(Object error, [StackTrace? stackTrace]) {
      if (completer.isCompleted) return;
      idleTimer?.cancel();
      final activeSub = sub;
      if (activeSub != null) {
        unawaited(activeSub.cancel().catchError((_) {}));
      }
      completer.completeError(error, stackTrace);
    }

    void resetIdleTimer() {
      idleTimer?.cancel();
      idleTimer = Timer(idleTimeout, () {
        finishError(
          TimeoutException('Download stream stalled', idleTimeout),
        );
      });
    }

    // Listen directly so synchronous listen() errors (e.g. single-subscription
    // stream reuse in tests) propagate synchronously instead of leaking through
    // Stream.timeout's guarded onListen callback as uncaught zone errors.
    sub = stream.listen(
      (chunk) {
        if (completer.isCompleted) return;
        if (cancellationToken?.isCancelled ?? false) {
          finishError(const AppUpdateException('已取消下载'));
          return;
        }
        resetIdleTimer();
        try {
          onData(chunk);
        } catch (e, st) {
          finishError(e, st);
        }
      },
      onError: (Object e, StackTrace st) => finishError(e, st),
      onDone: () {
        idleTimer?.cancel();
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );

    resetIdleTimer();
    if (cancellationToken != null) {
      unawaited(
        cancellationToken.whenCancelled.then((_) {
          finishError(const AppUpdateException('已取消下载'));
        }),
      );
    }

    try {
      await completer.future;
    } finally {
      idleTimer?.cancel();
    }
  }

  Future<DownloadedUpdateApk> _downloadApkResumable(
    AppUpdateCheckResult update, {
    void Function(int received, int total)? onProgress,
    void Function(String status)? onStatus,
    AppUpdateCancellationToken? cancellationToken,
  }) async {
    final asset = update.asset;
    if (asset == null) {
      throw const AppUpdateException('当前 Release 未找到适配该机型的 APK 安装包');
    }
    final downloadUri = Uri.tryParse(asset.downloadUrl);
    if (downloadUri == null || !AppUpdateService.isTrustedGitHubUrl(downloadUri)) {
      throw const AppUpdateException('安装包下载地址不受信任，已取消下载');
    }

    final expectedSha256 = await _fetchExpectedSha256(update);
    if (cancellationToken?.isCancelled ?? false) {
      throw const AppUpdateException('已取消下载');
    }

    final cacheDir = await _resolveUpdateCacheDir();
    final safeName = AppUpdateService._sanitizeApkFileName(asset.name);
    final finalFile = File('${cacheDir.path}/$safeName');

    // Reuse an already-downloaded verified APK (e.g. after returning from
    // Android's "Install unknown apps" permission settings).
    if (finalFile.existsSync() &&
        !FileSystemEntity.isLinkSync(finalFile.path)) {
      final cachedSize = finalFile.lengthSync();
      final sizeMatches =
          asset.size <= 0 ? cachedSize > 0 : cachedSize == asset.size;
      if (sizeMatches) {
        final cachedHash = await _computeFileSha256(finalFile);
        if (expectedSha256 == null || cachedHash == expectedSha256) {
          onProgress?.call(cachedSize, cachedSize);
          return DownloadedUpdateApk(
            path: finalFile.path,
            fileName: safeName,
            size: cachedSize,
            sha256: cachedHash,
            checksumVerified: expectedSha256 != null,
          );
        }
      }
      try {
        finalFile.deleteSync();
      } catch (_) {}
    }

    // Remove stale previous APKs / temp files from the updates cache directory.
    final tmpFile = File('${cacheDir.path}/$safeName.tmp');
    try {
      for (final entity in cacheDir.listSync()) {
        if (entity is File && entity.path != finalFile.path) {
          try {
            entity.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {}

    final keepAlive = _keepAlive ?? _NativeAppUpdateKeepAlive();
    final keepAliveTitle = 'ClawChat v${update.latestVersion} 更新';
    await keepAlive.start(
      keepAliveTitle,
      '正在后台下载 ${asset.name}...',
    );

    var totalBytes = asset.size;
    var received = 0;
    var totalAttempts = 0;
    var consecutiveStalls = 0;
    Object? lastTransientError;

    void deleteTmpQuietly() {
      try {
        if (tmpFile.existsSync()) tmpFile.deleteSync();
      } catch (_) {}
    }

    try {
      while (true) {
        if (cancellationToken?.isCancelled ?? false) {
          throw const AppUpdateException('已取消下载');
        }
        totalAttempts++;

        var existingBytes = 0;
        if (tmpFile.existsSync()) {
          existingBytes = tmpFile.lengthSync();
          if (asset.size > 0 && existingBytes > asset.size) {
            deleteTmpQuietly();
            existingBytes = 0;
          }
        }
        received = existingBytes;

        final requestHeaders = existingBytes > 0
            ? <String, String>{'Range': 'bytes=$existingBytes-'}
            : const <String, String>{};

        http.StreamedResponse response;
        try {
          response = await _sendWithSafeRedirects(
            downloadUri,
            headers: requestHeaders,
            timeout: const Duration(seconds: 30),
          );
        } on AppUpdateException {
          rethrow;
        } catch (e) {
          if (_isRetryableDownloadError(e) &&
              consecutiveStalls < _maxConsecutiveStalls &&
              totalAttempts < _maxTotalAttempts) {
            lastTransientError = e;
            consecutiveStalls++;
            onStatus?.call('网络波动，正在自动重连 ($consecutiveStalls/$_maxConsecutiveStalls)...');
            await keepAlive.updateProgress(
              keepAliveTitle,
              received,
              totalBytes,
              statusNote: '网络波动，正在断点续传',
            );
            await _waitRetryDelay(
              _retryBackoffFor(consecutiveStalls),
              cancellationToken,
            );
            continue;
          }
          throw _formatTerminalDownloadError(e);
        }

        final code = response.statusCode;
        if (code == 416 && existingBytes > 0) {
          unawaited(response.stream.drain<void>().catchError((_) {}));
          deleteTmpQuietly();
          received = 0;
          if (totalAttempts < _maxTotalAttempts) continue;
          throw const AppUpdateException('下载断点失效，请重试');
        }

        var appendMode = false;
        if (code == 206 && existingBytes > 0) {
          final parsedRange =
              AppUpdateContentRange.parse(response.headers['content-range']);
          final rangeValid = parsedRange != null &&
              parsedRange.start == existingBytes &&
              (asset.size <= 0 ||
                  parsedRange.total == null ||
                  parsedRange.total == asset.size);
          if (!rangeValid) {
            unawaited(response.stream.drain<void>().catchError((_) {}));
            deleteTmpQuietly();
            received = 0;
            if (totalAttempts < _maxTotalAttempts) continue;
            throw const AppUpdateException('服务器返回了异常的分段范围，请重试');
          }
          appendMode = true;
          if (totalBytes <= 0 && parsedRange.total != null) {
            totalBytes = parsedRange.total!;
          }
        } else if (code == 200) {
          appendMode = false;
          received = 0;
          if (totalBytes <= 0 && (response.contentLength ?? 0) > 0) {
            totalBytes = response.contentLength!;
          }
        } else {
          unawaited(response.stream.drain<void>().catchError((_) {}));
          if (code >= 500 &&
              consecutiveStalls < _maxConsecutiveStalls &&
              totalAttempts < _maxTotalAttempts) {
            consecutiveStalls++;
            onStatus?.call('服务器暂时繁忙 ($code)，正在自动重试...');
            await _waitRetryDelay(
              _retryBackoffFor(consecutiveStalls),
              cancellationToken,
            );
            continue;
          }
          throw AppUpdateException('下载失败，服务器返回 $code');
        }

        if (totalBytes > AppUpdateService._maxApkBytes) {
          unawaited(response.stream.drain<void>().catchError((_) {}));
          throw const AppUpdateException('安装包体积超出安全限制');
        }

        final fileSink = tmpFile.openWrite(
          mode: appendMode ? FileMode.append : FileMode.write,
        );
        var bytesThisAttempt = 0;
        Object? streamError;
        try {
          if (appendMode && received > 0) {
            onStatus?.call('已从 ${AppUpdateService.formatBytes(received)} 处断点续传');
            onProgress?.call(received, totalBytes);
          } else {
            onStatus?.call('');
          }
          await _consumeStreamWithIdleTimeout(
            response.stream,
            idleTimeout: _streamIdleTimeout,
            cancellationToken: cancellationToken,
            onData: (chunk) {
              received += chunk.length;
              bytesThisAttempt += chunk.length;
              if (received > AppUpdateService._maxApkBytes) {
                throw const AppUpdateException('安装包体积超出安全限制');
              }
              fileSink.add(chunk);
              onProgress?.call(received, totalBytes);
              unawaited(
                keepAlive.updateProgress(keepAliveTitle, received, totalBytes),
              );
            },
          );
          await fileSink.flush();
          await fileSink.close();
        } catch (e) {
          try {
            await fileSink.flush();
          } catch (_) {}
          try {
            await fileSink.close();
          } catch (_) {}
          streamError = e;
        }

        if (streamError != null) {
          if (streamError is AppUpdateException) {
            throw streamError;
          }
          if (streamError is StateError && lastTransientError != null) {
            throw _formatTerminalDownloadError(lastTransientError);
          }
          if (_isRetryableDownloadError(streamError)) {
            lastTransientError = streamError;
            if (bytesThisAttempt > 0) {
              consecutiveStalls = 0;
            } else {
              consecutiveStalls++;
            }
            if (consecutiveStalls < _maxConsecutiveStalls &&
                totalAttempts < _maxTotalAttempts &&
                !(cancellationToken?.isCancelled ?? false)) {
              onStatus?.call('网络波动，正在从 ${AppUpdateService.formatBytes(received)} 处断点续传...');
              await keepAlive.updateProgress(
                keepAliveTitle,
                received,
                totalBytes,
                statusNote: '网络波动，正在断点续传',
              );
              await _waitRetryDelay(
                _retryBackoffFor(consecutiveStalls == 0 ? 1 : consecutiveStalls),
                cancellationToken,
              );
              continue;
            }
            throw _formatTerminalDownloadError(streamError);
          }
          throw AppUpdateException('下载中断：$streamError');
        }

        // Stream ended cleanly: if we know the expected size and got cut short
        // prematurely (e.g. proxy/lock-screen EOF without exception), resume!
        if (asset.size > 0 && received < asset.size) {
          if (bytesThisAttempt > 0) {
            consecutiveStalls = 0;
          } else {
            consecutiveStalls++;
          }
          if (consecutiveStalls < _maxConsecutiveStalls &&
              totalAttempts < _maxTotalAttempts) {
            onStatus?.call('连接意外断开，正在从 ${AppUpdateService.formatBytes(received)} 处续传...');
            await _waitRetryDelay(
              _retryBackoffFor(consecutiveStalls == 0 ? 1 : consecutiveStalls),
              cancellationToken,
            );
            continue;
          }
        }
        break;
      }

      if (received <= 0 || !tmpFile.existsSync()) {
        deleteTmpQuietly();
        throw const AppUpdateException('下载的安装包为空');
      }
      final diskSize = tmpFile.lengthSync();
      if (asset.size > 0 && diskSize != asset.size) {
        deleteTmpQuietly();
        throw AppUpdateException(
          '安装包大小校验失败（期望 ${AppUpdateService.formatBytes(asset.size)}，实际 ${AppUpdateService.formatBytes(diskSize)}）',
        );
      }

      onStatus?.call('正在校验安装包完整性 (SHA-256)...');
      final actualSha256 = await _computeFileSha256(tmpFile);
      if (expectedSha256 != null && actualSha256 != expectedSha256) {
        deleteTmpQuietly();
        throw const AppUpdateException('安装包 SHA-256 校验未通过，已自动删除');
      }

      final saved = await tmpFile.rename(finalFile.path);
      onStatus?.call('');
      onProgress?.call(diskSize, diskSize);
      return DownloadedUpdateApk(
        path: saved.path,
        fileName: safeName,
        size: diskSize,
        sha256: actualSha256,
        checksumVerified: expectedSha256 != null,
      );
    } catch (_) {
      deleteTmpQuietly();
      rethrow;
    } finally {
      await keepAlive.stop();
    }
  }
}

/// Decouples in-app APK download lifecycle from modal bottom sheet widgets so
/// dismissing the update sheet, switching apps, or locking the screen never
/// cancels an active download, and background completion safely defers
/// PackageInstaller handoff until the app returns to foreground.
class AppUpdateDownloadManager extends ChangeNotifier {
  static final AppUpdateDownloadManager instance = AppUpdateDownloadManager();

  AppUpdateCheckResult? _checkResult;
  DownloadedUpdateApk? _downloaded;
  AppUpdateCancellationToken? _cancelToken;
  bool _isDownloading = false;
  bool _pendingInstallOnResume = false;
  int _attachedSheets = 0;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String _statusMessage = '';
  String? _errorMessage;
  DateTime _lastUiNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);

  AppUpdateCheckResult? get checkResult => _checkResult;
  DownloadedUpdateApk? get downloaded => _downloaded;
  bool get isDownloading => _isDownloading;
  bool get pendingInstallOnResume => _pendingInstallOnResume;
  int get receivedBytes => _receivedBytes;
  int get totalBytes => _totalBytes;
  String get statusMessage => _statusMessage;
  String? get errorMessage => _errorMessage;

  Future<DownloadedUpdateApk?> startDownload(
    AppUpdateService service,
    AppUpdateCheckResult check, {
    bool Function()? isAppResumed,
  }) async {
    if (_isDownloading) return null;

    final token = AppUpdateCancellationToken();
    _checkResult = check;
    _downloaded = null;
    _cancelToken = token;
    _isDownloading = true;
    _pendingInstallOnResume = false;
    _receivedBytes = 0;
    _totalBytes = check.asset?.size ?? 0;
    _statusMessage = '';
    _errorMessage = null;
    _lastUiNotifyAt = DateTime.fromMillisecondsSinceEpoch(0);
    notifyListeners();

    try {
      final apk = await service.downloadUpdate(
        check,
        cancellationToken: token,
        onStatus: (status) {
          if (_statusMessage == status) return;
          _statusMessage = status;
          notifyListeners();
        },
        onProgress: (received, total) {
          _receivedBytes = received;
          _totalBytes = total;
          final now = DateTime.now();
          if (received == total ||
              now.difference(_lastUiNotifyAt).inMilliseconds >= 80) {
            _lastUiNotifyAt = now;
            notifyListeners();
          }
        },
      );
      _downloaded = apk;
      _isDownloading = false;
      _statusMessage = '';
      _errorMessage = null;

      final resumed = isAppResumed?.call() ?? true;
      if (!resumed || _attachedSheets == 0) {
        _pendingInstallOnResume = true;
        await service.notifyBackgroundDownloadReady(check);
      }
      notifyListeners();
      return apk;
    } catch (e) {
      _isDownloading = false;
      _statusMessage = '';
      if (token.isCancelled) {
        _errorMessage = null;
      } else {
        _errorMessage = e.toString();
      }
      notifyListeners();
      return null;
    } finally {
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
    }
  }

  void attachSheet() => _attachedSheets++;

  void detachSheet() {
    if (_attachedSheets > 0) _attachedSheets--;
  }

  void cancelActive() {
    _cancelToken?.cancel();
  }

  void consumePendingInstallOnResume() {
    if (!_pendingInstallOnResume) return;
    _pendingInstallOnResume = false;
    notifyListeners();
  }

  void clearError() {
    if (_errorMessage == null) return;
    _errorMessage = null;
    notifyListeners();
  }

  void resetForTesting() {
    _cancelToken?.cancel();
    _cancelToken = null;
    _checkResult = null;
    _downloaded = null;
    _isDownloading = false;
    _pendingInstallOnResume = false;
    _attachedSheets = 0;
    _receivedBytes = 0;
    _totalBytes = 0;
    _statusMessage = '';
    _errorMessage = null;
  }
}
