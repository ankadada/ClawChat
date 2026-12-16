part of '../media_tools.dart';

typedef RootfsDirProvider = Future<String> Function();

Future<String> _defaultRootfsDirProvider() async {
  final filesDir = await NativeBridge.getFilesDir();
  return '$filesDir/rootfs/alpine';
}

/// Shared credential resolution, multi-model fallback queue, workspace path
/// safety, and HTTP helpers for ClawChat's multimodal media tools.
class _MediaToolSupport {
  static const Object _cancellationSignalZoneKey = #clawchatMediaCancelSignal;
  static const String workspaceRoot = '/root/workspace';
  static const String generatedDir = '/root/workspace/generated';
  static const int maxImageDownloadBytes = 20 * 1024 * 1024;
  static const int maxAudioUploadBytes = 25 * 1024 * 1024;
  static const int maxAudioDownloadBytes = 30 * 1024 * 1024;
  static const int maxVideoDownloadBytes = 100 * 1024 * 1024;
  static const int maxJsonResponseBytes = 32 * 1024 * 1024;
  static const int maxErrorBodyBytes = 64 * 1024;

  static String formatCandidatesHint(List<String> models) {
    if (models.isEmpty) return '';
    if (models.length == 1) {
      return ' Configured default model: ${models.first}.';
    }
    return ' Default model: ${models.first}. Enabled candidate models '
        '(pass exact ID via `model` when user requests a specific one; '
        'auto-falls back in order on failure): ${models.join(', ')}.';
  }

  /// Resolves an optional caller-supplied [overrideModel] against the user's
  /// enabled [configuredModels] (exact -> case-insensitive -> suffix -> unique
  /// substring match) so shorthand requests like "seedream-5-5" resolve cleanly
  /// to "bytedance-seed/seedream-5-5".
  static String matchConfiguredModel(
    String rawOverride,
    List<String> configuredModels,
  ) {
    final trimmed = rawOverride.trim();
    if (trimmed.isEmpty || configuredModels.isEmpty) return trimmed;
    if (configuredModels.contains(trimmed)) return trimmed;

    final lower = trimmed.toLowerCase();
    for (final m in configuredModels) {
      if (m.toLowerCase() == lower) return m;
    }
    for (final m in configuredModels) {
      if (m.toLowerCase().endsWith('/$lower')) return m;
    }
    final substringMatches = configuredModels
        .where((m) => m.toLowerCase().contains(lower))
        .toList(growable: false);
    if (substringMatches.length == 1) {
      return substringMatches.first;
    }
    return trimmed;
  }

  static ({String baseUrl, String apiKey, List<String> candidates})
      resolveConfig({
    required PreferencesService prefs,
    required List<String> configuredModels,
    String? overrideModel,
    required String settingLabel,
  }) {
    final override = (overrideModel ?? '').trim();
    final candidates = <String>[];
    if (override.isNotEmpty) {
      final matched = matchConfiguredModel(override, configuredModels);
      candidates.add(matched);
      for (final m in configuredModels) {
        if (m != matched && !candidates.contains(m)) {
          candidates.add(m);
        }
      }
    } else {
      for (final m in configuredModels) {
        final trimmed = m.trim();
        if (trimmed.isNotEmpty && !candidates.contains(trimmed)) {
          candidates.add(trimmed);
        }
      }
    }

    if (candidates.isEmpty) {
      throw _MediaConfigException(
        '尚未配置$settingLabel模型。请前往「设置 → 模型与 API → 多模态模型」选择对应模型后重试。',
      );
    }
    final profile = prefs.resolveMediaProfile();
    final apiKey = profile?.apiKey.trim() ?? '';
    if (profile == null || apiKey.isEmpty) {
      throw const _MediaConfigException(
        '未找到可用的 API 代理配置（缺少 API Key）。请先在「设置 → 模型与 API」配置代理档案。',
      );
    }
    final rawBaseUrl = profile.baseUrl.trim();
    if (!profile.supportsOpenAiCompatibleApis) {
      throw _MediaConfigException(
        profile.apiFormat == ProviderProfile.anthropicFormat
            ? '当前多模态代理为官方或无效地址的 Anthropic 档案，无法直接路由至 OpenAI 兼容多模态接口。请在「设置 → 模型与 API → 多模态模型」切换至 OpenAI 兼容代理或填写有效的 https://（或本地 http://localhost）聚合网关地址。'
            : '当前多模态代理的 Base URL 格式无效（请留空使用官方地址，或填写 https:// 或本地 http://localhost 地址）。',
      );
    }
    final baseUrl = rawBaseUrl.isNotEmpty
        ? rawBaseUrl
        : 'https://api.openai.com/v1';
    return (baseUrl: baseUrl, apiKey: apiKey, candidates: candidates);
  }

  /// Runs [attempt] sequentially across [candidates], stopping immediately on
  /// cancellation, local config/path errors, or 401/403 auth errors, and
  /// automatically falling back to the next candidate on model/upstream errors.
  static Future<({T value, String usedModel, List<String> fallbackNotes})>
      runWithFallback<T>({
    required List<String> candidates,
    required String apiKey,
    ToolCancellationSignal? cancellationSignal,
    required Future<T> Function(String model) attempt,
  }) async {
    final failures = <String>[];
    for (var i = 0; i < candidates.length; i++) {
      cancellationSignal?.throwIfCancellationRequested(
        sideEffectsPrevented: i == 0,
      );
      final model = candidates[i];
      try {
        final value = await runZoned(
          () => attempt(model),
          zoneValues: cancellationSignal != null
              ? {_cancellationSignalZoneKey: cancellationSignal}
              : null,
        );
        return (
          value: value,
          usedModel: model,
          fallbackNotes: failures,
        );
      } on ToolExecutionCancelledException {
        rethrow;
      } on _MediaConfigException {
        rethrow;
      } on _MediaNonRetryableException {
        rethrow;
      } catch (e) {
        final msg = redact(
          e.toString().replaceFirst(RegExp(r'^Exception:\s*'), ''),
          apiKey,
        );
        failures.add('$model 失败（$msg）');
        if (i == candidates.length - 1) {
          throw _MediaAllCandidatesFailedException(failures);
        }
      }
    }
    throw _MediaAllCandidatesFailedException(failures);
  }

  static void throwIfAuthFailure(int statusCode, String body, String apiKey) {
    if (statusCode == 401 || statusCode == 403) {
      throw _MediaNonRetryableException(
        '认证失败（HTTP $statusCode）：${truncateError(body, apiKey)}',
      );
    }
  }

  static String redact(String text, String apiKey) {
    if (apiKey.isEmpty) return text;
    return PrivacyFilter.maskEnvVarValues(text, {'_media_api_key': apiKey});
  }

  static String truncateError(String body, String apiKey) {
    final clean = redact(body.trim(), apiKey);
    if (clean.length <= 400) return clean;
    return '${clean.substring(0, 400)}...';
  }

  /// Normalizes a guest path and ensures it stays strictly under
  /// `/root/workspace/`.
  static String? normalizeWorkspacePath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty || trimmed.contains('\x00')) return null;
    final segments = trimmed.split('/').where((s) => s.isNotEmpty).toList();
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
    if (!normalized.startsWith('$workspaceRoot/')) return null;
    return normalized;
  }

  static Future<({File hostFile, String guestPath})> resolveWorkspaceFile({
    required RootfsDirProvider rootfsDirProvider,
    required String guestPath,
    required bool createParents,
  }) async {
    final normalized = normalizeWorkspacePath(guestPath);
    if (normalized == null) {
      throw const _MediaConfigException(
        '路径不合法：文件必须位于 /root/workspace/ 目录下且不能包含路径穿越。',
      );
    }
    final rootfsDir = await rootfsDirProvider();
    final workspaceHostDir = Directory('$rootfsDir$workspaceRoot');
    if (createParents && !workspaceHostDir.existsSync()) {
      workspaceHostDir.createSync(recursive: true);
    }
    final hostFile = File('$rootfsDir$normalized');
    if (createParents && !hostFile.parent.existsSync()) {
      hostFile.parent.createSync(recursive: true);
    }

    // Verify canonical parent does not escape workspace root via symlink.
    if (workspaceHostDir.existsSync() && hostFile.parent.existsSync()) {
      final canonicalRoot = workspaceHostDir.resolveSymbolicLinksSync();
      final canonicalParent = hostFile.parent.resolveSymbolicLinksSync();
      if (canonicalParent != canonicalRoot &&
          !canonicalParent
              .startsWith('$canonicalRoot${Platform.pathSeparator}')) {
        throw const _MediaConfigException(
          '路径安全校验失败：目标目录超出 /root/workspace 范围。',
        );
      }
    }
    return (hostFile: hostFile, guestPath: normalized);
  }

  static ToolCancellationSignal? _resolveSignal(
    ToolCancellationSignal? explicit,
  ) =>
      explicit ??
      Zone.current[_cancellationSignalZoneKey] as ToolCancellationSignal?;

  static Future<Uint8List> _readBoundedStream(
    Stream<List<int>> stream, {
    required int maxBytes,
    required Duration timeout,
    required String limitLabel,
    ToolCancellationSignal? signal,
    bool truncateOnLimit = false,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream.timeout(timeout)) {
      signal?.throwIfCancellationRequested(sideEffectsPrevented: false);
      if (builder.length + chunk.length > maxBytes) {
        if (truncateOnLimit) {
          final remaining = maxBytes - builder.length;
          if (remaining > 0) {
            builder.add(chunk.sublist(0, remaining));
          }
          break;
        }
        throw Exception(limitLabel);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static Future<http.Response> sendJson({
    required http.Client client,
    required String method,
    required Uri uri,
    required String apiKey,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 90),
    ToolCancellationSignal? cancellationSignal,
    int maxResponseBytes = maxJsonResponseBytes,
  }) async {
    final signal = _resolveSignal(cancellationSignal);
    signal?.throwIfCancellationRequested(sideEffectsPrevented: true);

    final abort = Completer<void>();
    final timer = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    if (signal != null) {
      unawaited(signal.whenCancelled.then((_) {
        if (!abort.isCompleted) abort.complete();
      }));
    }

    final request = http.AbortableRequest(
      method,
      uri,
      abortTrigger: abort.future,
    );
    request.headers['Authorization'] = 'Bearer $apiKey';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }

    try {
      final streamed = await client.send(request).timeout(timeout);
      signal?.throwIfCancellationRequested(sideEffectsPrevented: false);
      final isErrorStatus = streamed.statusCode < 200 || streamed.statusCode >= 300;
      final isAudioBinary =
          (streamed.headers['content-type'] ?? '').toLowerCase().startsWith('audio/');
      final limit = isErrorStatus
          ? maxErrorBodyBytes
          : (isAudioBinary ? maxAudioDownloadBytes : maxResponseBytes);
      final bytes = await _readBoundedStream(
        streamed.stream,
        maxBytes: limit,
        timeout: timeout,
        signal: signal,
        truncateOnLimit: isErrorStatus,
        limitLabel:
            '媒体接口响应超过大小限制（最大 ${(limit / (1024 * 1024)).round()} MB）。',
      );
      signal?.throwIfCancellationRequested(sideEffectsPrevented: false);
      return http.Response.bytes(
        bytes,
        streamed.statusCode,
        request: streamed.request,
        headers: streamed.headers,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    } on ToolExecutionCancelledException {
      rethrow;
    } catch (_) {
      if (signal?.isCancellationRequested == true) {
        throw const ToolExecutionCancelledException(
          sideEffectsPrevented: false,
        );
      }
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  /// Downloads media bytes from [rawUrl]. Only forwards [apiKey] if the
  /// target host matches [apiBaseUri.host] so credentials never leak to CDNs.
  static Future<Uint8List> downloadBytes({
    required http.Client client,
    required String rawUrl,
    required Uri apiBaseUri,
    required String apiKey,
    required int maxBytes,
    Duration timeout = const Duration(seconds: 90),
    ToolCancellationSignal? cancellationSignal,
  }) async {
    final signal = _resolveSignal(cancellationSignal);
    signal?.throwIfCancellationRequested(sideEffectsPrevented: false);

    final uri = ApiValidator.validateBearerUrl(
      rawUrl,
      context: 'Media download URL',
    );
    final abort = Completer<void>();
    final timer = Timer(timeout, () {
      if (!abort.isCompleted) abort.complete();
    });
    if (signal != null) {
      unawaited(signal.whenCancelled.then((_) {
        if (!abort.isCompleted) abort.complete();
      }));
    }

    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: abort.future,
    );
    if (uri.host.toLowerCase() == apiBaseUri.host.toLowerCase() &&
        uri.port == apiBaseUri.port &&
        apiKey.isNotEmpty) {
      request.headers['Authorization'] = 'Bearer $apiKey';
    }

    try {
      final streamed = await client.send(request).timeout(timeout);
      signal?.throwIfCancellationRequested(sideEffectsPrevented: false);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final errBytes = await _readBoundedStream(
          streamed.stream,
          maxBytes: maxErrorBodyBytes,
          timeout: timeout,
          signal: signal,
          truncateOnLimit: true,
          limitLabel: '错误响应过大',
        );
        final errBody = utf8.decode(errBytes, allowMalformed: true);
        throw Exception(
          '下载媒体文件失败（HTTP ${streamed.statusCode}）：${truncateError(errBody, apiKey)}',
        );
      }
      return await _readBoundedStream(
        streamed.stream,
        maxBytes: maxBytes,
        timeout: timeout,
        signal: signal,
        limitLabel:
            '媒体文件超过大小限制（最大 ${(maxBytes / (1024 * 1024)).round()} MB）。',
      );
    } on ToolExecutionCancelledException {
      rethrow;
    } catch (_) {
      if (signal?.isCancellationRequested == true) {
        throw const ToolExecutionCancelledException(
          sideEffectsPrevented: false,
        );
      }
      rethrow;
    } finally {
      timer.cancel();
    }
  }

  static String timestampSlug() {
    final now = DateTime.now();
    String p2(int n) => n.toString().padLeft(2, '0');
    String p3(int n) => n.toString().padLeft(3, '0');
    return '${now.year}${p2(now.month)}${p2(now.day)}_'
        '${p2(now.hour)}${p2(now.minute)}${p2(now.second)}_${p3(now.millisecond)}';
  }
}

class _MediaConfigException implements Exception {
  final String message;
  const _MediaConfigException(this.message);
  @override
  String toString() => message;
}

class _MediaNonRetryableException implements Exception {
  final String message;
  const _MediaNonRetryableException(this.message);
  @override
  String toString() => message;
}

class _MediaAllCandidatesFailedException implements Exception {
  final List<String> failures;
  const _MediaAllCandidatesFailedException(this.failures);
  @override
  String toString() => failures.join('；');
}

/// Generates images via OpenAI-compatible `/v1/images/generations` or
/// multimodal `/v1/chat/completions` (for Gemini / Nano Banana image models),
/// supports multi-model fallback in priority order, saves outputs under
/// `/root/workspace/generated/`, and displays them inline in chat.
