import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../models/chat_models.dart';
import '../api_validator.dart';
import '../app_http.dart';
import '../llm_service.dart';
import '../native_bridge.dart';
import '../preferences_service.dart';
import '../privacy_filter.dart';
import '../tool_result_images.dart';
import 'tool_registry.dart';
import 'tool_result_formatter.dart';
import 'untrusted_data_policy.dart';

typedef RootfsDirProvider = Future<String> Function();

Future<String> _defaultRootfsDirProvider() async {
  final filesDir = await NativeBridge.getFilesDir();
  return '$filesDir/rootfs/alpine';
}

/// Shared credential resolution, multi-model fallback queue, workspace path
/// safety, and HTTP helpers for ClawChat's multimodal media tools.
class _MediaToolSupport {
  static const String workspaceRoot = '/root/workspace';
  static const String generatedDir = '/root/workspace/generated';
  static const int maxImageDownloadBytes = 20 * 1024 * 1024;
  static const int maxAudioUploadBytes = 25 * 1024 * 1024;
  static const int maxAudioDownloadBytes = 30 * 1024 * 1024;
  static const int maxVideoDownloadBytes = 100 * 1024 * 1024;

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
        final value = await attempt(model);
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

  static Future<http.Response> sendJson({
    required http.Client client,
    required String method,
    required Uri uri,
    required String apiKey,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final request = http.Request(method, uri);
    request.headers['Authorization'] = 'Bearer $apiKey';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final streamed = await client.send(request).timeout(timeout);
    return http.Response.fromStream(streamed).timeout(timeout);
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
  }) async {
    final uri = ApiValidator.validateBearerUrl(
      rawUrl,
      context: 'Media download URL',
    );
    final request = http.Request('GET', uri);
    if (uri.host.toLowerCase() == apiBaseUri.host.toLowerCase() &&
        uri.port == apiBaseUri.port &&
        apiKey.isNotEmpty) {
      request.headers['Authorization'] = 'Bearer $apiKey';
    }
    final streamed = await client.send(request).timeout(timeout);
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      final errBody = await streamed.stream.bytesToString();
      throw Exception(
        '下载媒体文件失败（HTTP ${streamed.statusCode}）：${truncateError(errBody, apiKey)}',
      );
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in streamed.stream.timeout(timeout)) {
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw Exception(
          '媒体文件超过大小限制（最大 ${(maxBytes / (1024 * 1024)).round()} MB）。',
        );
      }
    }
    return builder.takeBytes();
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
class ImageGenTool extends Tool {
  ImageGenTool(
    this._prefs, {
    http.Client? httpClient,
    RootfsDirProvider? rootfsDirProvider,
  })  : _httpClient = httpClient,
        _rootfsDirProvider = rootfsDirProvider ?? _defaultRootfsDirProvider;

  final PreferencesService _prefs;
  final http.Client? _httpClient;
  final RootfsDirProvider _rootfsDirProvider;

  @override
  String get name => 'generate_image';

  @override
  String get description =>
      'Generate an image from a text prompt using the configured multimodal '
      'image model (e.g. GPT Image, Gemini Image, Nano Banana, Qwen Image, '
      'Seedream, MAI Image). Saves the resulting image to '
      '/root/workspace/generated/ and displays it inline in chat.'
      '${_MediaToolSupport.formatCandidatesHint(_prefs.imageGenModels)}';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'prompt': {
            'type': 'string',
            'description':
                'Detailed visual description of the image to generate.',
          },
          'size': {
            'type': 'string',
            'description':
                'Optional image size (e.g. "1024x1024", "1536x1024", "1024x1536", "auto").',
          },
          'aspect_ratio': {
            'type': 'string',
            'description':
                'Optional aspect ratio hint (e.g. "1:1", "16:9", "9:16", "4:3").',
          },
          'quality': {
            'type': 'string',
            'description':
                'Optional quality setting (e.g. "low", "medium", "high", "auto").',
          },
          'model': {
            'type': 'string',
            'description':
                'Optional model ID override. Omit to use the default model.'
                '${_prefs.imageGenModels.isNotEmpty ? ' Enabled: ${_prefs.imageGenModels.join(', ')}.' : ''}',
          },
          'output_path': {
            'type': 'string',
            'description':
                'Optional custom output path under /root/workspace/ (default: /root/workspace/generated/img_<timestamp>.<ext>).',
          },
        },
        'required': ['prompt'],
      };

  static bool _prefersChatCompletions(String model) {
    final lower = model.toLowerCase();
    return lower.contains('gemini') || lower.contains('nano-banana');
  }

  @override
  Future<String> execute(Map<String, dynamic> input) =>
      _executeWithCancellation(input, null);

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    cancellationSignal.throwIfCancellationRequested();
    final output = await _executeWithCancellation(input, cancellationSignal);
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
      isError: output.startsWith('Error:'),
    );
  }

  Future<String> _executeWithCancellation(
    Map<String, dynamic> input,
    ToolCancellationSignal? cancellationSignal,
  ) async {
    final prompt = (input['prompt']?.toString() ?? '').trim();
    if (prompt.isEmpty) {
      return 'Error: prompt is required for generate_image.';
    }
    final size = input['size']?.toString().trim();
    final aspectRatio = input['aspect_ratio']?.toString().trim();
    final quality = input['quality']?.toString().trim();
    final overrideModel = input['model']?.toString();
    final customOutput = input['output_path']?.toString().trim();

    if (customOutput != null &&
        customOutput.isNotEmpty &&
        _MediaToolSupport.normalizeWorkspacePath(customOutput) == null) {
      return 'Error: 路径不合法：文件必须位于 /root/workspace/ 目录下且不能包含路径穿越。';
    }

    final ({String baseUrl, String apiKey, List<String> candidates}) cfg;
    try {
      cfg = _MediaToolSupport.resolveConfig(
        prefs: _prefs,
        configuredModels: _prefs.imageGenModels,
        overrideModel: overrideModel,
        settingLabel: '图像生成',
      );
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    }

    final client = _httpClient ?? AppHttpClientRegistry.instance.client;
    final apiBaseUri = ApiValidator.validateBearerUrl(
      cfg.baseUrl,
      context: 'Image API base URL',
    );

    try {
      final outcome = await _MediaToolSupport.runWithFallback<_ExtractedImage>(
        candidates: cfg.candidates,
        apiKey: cfg.apiKey,
        cancellationSignal: cancellationSignal,
        attempt: (model) => _generateForSingleModel(
          client: client,
          baseUrl: cfg.baseUrl,
          apiBaseUri: apiBaseUri,
          apiKey: cfg.apiKey,
          model: model,
          prompt: prompt,
          size: size,
          aspectRatio: aspectRatio,
          quality: quality,
        ),
      );

      final extracted = outcome.value;
      final detectedMime = ToolResultImageResolver.detectMediaType(
        extracted.bytes,
      );
      final ext = switch (detectedMime) {
        'image/jpeg' => 'jpg',
        'image/webp' => 'webp',
        _ => 'png',
      };
      final targetGuestPath = (customOutput != null && customOutput.isNotEmpty)
          ? customOutput
          : '${_MediaToolSupport.generatedDir}/img_${_MediaToolSupport.timestampSlug()}.$ext';

      final target = await _MediaToolSupport.resolveWorkspaceFile(
        rootfsDirProvider: _rootfsDirProvider,
        guestPath: targetGuestPath,
        createParents: true,
      );
      await target.hostFile.writeAsBytes(extracted.bytes, flush: true);

      final kb = (extracted.bytes.length / 1024).toStringAsFixed(1);
      final buf = StringBuffer()
        ..writeln('图像已生成并保存至： ${target.guestPath}')
        ..writeln('模型：${outcome.usedModel} | 大小：$kb KB');
      if (outcome.fallbackNotes.isNotEmpty) {
        buf.writeln('自动回退记录：${outcome.fallbackNotes.join('；')}');
      }
      if (extracted.revisedPrompt != null &&
          extracted.revisedPrompt!.trim().isNotEmpty) {
        buf.writeln('说明：${extracted.revisedPrompt!.trim()}');
      }
      return buf.toString().trim();
    } on ToolExecutionCancelledException {
      rethrow;
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaNonRetryableException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaAllCandidatesFailedException catch (e) {
      return 'Error: 图像生成失败（${e.failures.join('；')}）';
    } catch (e) {
      return 'Error: 图像生成异常：${_MediaToolSupport.redact(e.toString(), cfg.apiKey)}';
    }
  }

  Future<_ExtractedImage> _generateForSingleModel({
    required http.Client client,
    required String baseUrl,
    required Uri apiBaseUri,
    required String apiKey,
    required String model,
    required String prompt,
    String? size,
    String? aspectRatio,
    String? quality,
  }) async {
    String? primaryError;

    Future<_ExtractedImage?> runImagesApi() async {
      final url = LlmService.joinEndpointUrl(baseUrl, '/v1/images/generations');
      final uri = ApiValidator.validateBearerUrl(
        url,
        context: 'Image generation endpoint',
      );
      final body = <String, dynamic>{
        'model': model,
        'prompt': prompt,
        'n': 1,
        if (size != null && size.isNotEmpty) 'size': size,
        if (quality != null && quality.isNotEmpty) 'quality': quality,
      };
      final response = await _MediaToolSupport.sendJson(
        client: client,
        method: 'POST',
        uri: uri,
        apiKey: apiKey,
        body: body,
        timeout: const Duration(seconds: 120),
      );
      _MediaToolSupport.throwIfAuthFailure(
        response.statusCode,
        response.body,
        apiKey,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        primaryError =
            'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, apiKey)}';
        return null;
      }
      return _extractFromResponseBody(
        response.body,
        client: client,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
      );
    }

    Future<_ExtractedImage?> runChatApi() async {
      final url = LlmService.joinEndpointUrl(baseUrl, '/v1/chat/completions');
      final uri = ApiValidator.validateBearerUrl(
        url,
        context: 'Image chat completions endpoint',
      );
      final effectivePrompt = (aspectRatio != null && aspectRatio.isNotEmpty)
          ? '$prompt\n(Aspect ratio: $aspectRatio)'
          : (size != null && size.isNotEmpty)
              ? '$prompt\n(Target size: $size)'
              : prompt;
      final body = <String, dynamic>{
        'model': model,
        'messages': [
          {'role': 'user', 'content': effectivePrompt},
        ],
        'modalities': ['image', 'text'],
      };
      final response = await _MediaToolSupport.sendJson(
        client: client,
        method: 'POST',
        uri: uri,
        apiKey: apiKey,
        body: body,
        timeout: const Duration(seconds: 120),
      );
      _MediaToolSupport.throwIfAuthFailure(
        response.statusCode,
        response.body,
        apiKey,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        primaryError =
            'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, apiKey)}';
        return null;
      }
      return _extractFromResponseBody(
        response.body,
        client: client,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
      );
    }

    final preferChat = _prefersChatCompletions(model);
    _ExtractedImage? extracted;
    if (preferChat) {
      extracted = await runChatApi();
      if (extracted == null) {
        final firstErr = primaryError;
        primaryError = null;
        extracted = await runImagesApi();
        if (extracted == null) {
          throw Exception(firstErr ?? primaryError ?? '响应中未包含图像数据');
        }
      }
    } else {
      extracted = await runImagesApi();
      if (extracted == null) {
        final firstErr = primaryError;
        primaryError = null;
        extracted = await runChatApi();
        if (extracted == null) {
          throw Exception(firstErr ?? primaryError ?? '响应中未包含图像数据');
        }
      }
    }
    return extracted;
  }

  static Future<_ExtractedImage?> _extractFromResponseBody(
    String rawBody, {
    required http.Client client,
    required Uri apiBaseUri,
    required String apiKey,
  }) async {
    final decoded = jsonDecode(rawBody);
    if (decoded is! Map<String, dynamic>) return null;

    // 1. Standard OpenAI Images API: { data: [{ b64_json | url, revised_prompt }] }
    final data = decoded['data'];
    if (data is List && data.isNotEmpty && data.first is Map) {
      final first = Map<String, dynamic>.from(data.first as Map);
      final revised = first['revised_prompt']?.toString();
      final b64 = first['b64_json']?.toString();
      if (b64 != null && b64.isNotEmpty) {
        return _ExtractedImage(
          bytes: base64Decode(b64),
          revisedPrompt: revised,
        );
      }
      final url = first['url']?.toString();
      if (url != null && url.isNotEmpty) {
        final bytes = await _resolveImageSource(
          url,
          client: client,
          apiBaseUri: apiBaseUri,
          apiKey: apiKey,
        );
        if (bytes != null) {
          return _ExtractedImage(bytes: bytes, revisedPrompt: revised);
        }
      }
    }

    // 2. Multimodal Chat Completions API (Gemini / OpenRouter / LiteLLM):
    final choices = decoded['choices'];
    if (choices is List && choices.isNotEmpty && choices.first is Map) {
      final firstChoice = Map<String, dynamic>.from(choices.first as Map);
      final message = firstChoice['message'];
      if (message is Map) {
        final msg = Map<String, dynamic>.from(message);
        String? noteText;

        final images = msg['images'];
        if (images is List) {
          for (final item in images) {
            final bytes = await _extractImageFromPart(
              item,
              client: client,
              apiBaseUri: apiBaseUri,
              apiKey: apiKey,
            );
            if (bytes != null) {
              if (msg['content'] is String &&
                  (msg['content'] as String).trim().isNotEmpty) {
                noteText = (msg['content'] as String).trim();
              }
              return _ExtractedImage(bytes: bytes, revisedPrompt: noteText);
            }
          }
        }

        final content = msg['content'];
        if (content is List) {
          Uint8List? foundBytes;
          final notes = <String>[];
          for (final part in content) {
            if (part is Map && part['type'] == 'text') {
              final t = part['text']?.toString().trim();
              if (t != null && t.isNotEmpty) notes.add(t);
            }
            foundBytes ??= await _extractImageFromPart(
              part,
              client: client,
              apiBaseUri: apiBaseUri,
              apiKey: apiKey,
            );
          }
          if (foundBytes != null) {
            return _ExtractedImage(
              bytes: foundBytes,
              revisedPrompt: notes.isEmpty ? null : notes.join('\n'),
            );
          }
        }

        if (content is String && content.isNotEmpty) {
          final dataMatch = RegExp(
            r'data:image/(?:png|jpe?g|webp|gif);base64,([A-Za-z0-9+/=\s]+)',
            caseSensitive: false,
          ).firstMatch(content);
          if (dataMatch != null) {
            final cleanB64 = dataMatch.group(1)!.replaceAll(RegExp(r'\s+'), '');
            return _ExtractedImage(bytes: base64Decode(cleanB64));
          }
          final mdUrlMatch = RegExp(
            r'!\[[^\]]*\]\((https?://[^)\s]+)\)',
          ).firstMatch(content);
          if (mdUrlMatch != null) {
            final bytes = await _resolveImageSource(
              mdUrlMatch.group(1)!,
              client: client,
              apiBaseUri: apiBaseUri,
              apiKey: apiKey,
            );
            if (bytes != null) {
              return _ExtractedImage(bytes: bytes);
            }
          }
        }
      }
    }

    return null;
  }

  static Future<Uint8List?> _extractImageFromPart(
    Object? part, {
    required http.Client client,
    required Uri apiBaseUri,
    required String apiKey,
  }) async {
    if (part is! Map) return null;
    final map = Map<String, dynamic>.from(part);
    final imageUrl = map['image_url'];
    if (imageUrl is Map && imageUrl['url'] is String) {
      return _resolveImageSource(
        imageUrl['url'] as String,
        client: client,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
      );
    }
    if (imageUrl is String) {
      return _resolveImageSource(
        imageUrl,
        client: client,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
      );
    }
    final inlineData = map['inline_data'] ?? map['inlineData'];
    if (inlineData is Map && inlineData['data'] is String) {
      return base64Decode(inlineData['data'] as String);
    }
    final b64 = map['b64_json']?.toString();
    if (b64 != null && b64.isNotEmpty) {
      return base64Decode(b64);
    }
    final url = map['url']?.toString();
    if (url != null && url.isNotEmpty) {
      return _resolveImageSource(
        url,
        client: client,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
      );
    }
    return null;
  }

  static Future<Uint8List?> _resolveImageSource(
    String source, {
    required http.Client client,
    required Uri apiBaseUri,
    required String apiKey,
  }) async {
    final trimmed = source.trim();
    if (trimmed.isEmpty) return null;
    final dataMatch = RegExp(
      r'^data:image/[a-z0-9.+-]+;base64,(.+)$',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(trimmed);
    if (dataMatch != null) {
      final clean = dataMatch.group(1)!.replaceAll(RegExp(r'\s+'), '');
      return base64Decode(clean);
    }
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return _MediaToolSupport.downloadBytes(
        client: client,
        rawUrl: trimmed,
        apiBaseUri: apiBaseUri,
        apiKey: apiKey,
        maxBytes: _MediaToolSupport.maxImageDownloadBytes,
      );
    }
    return null;
  }
}

class _ExtractedImage {
  final Uint8List bytes;
  final String? revisedPrompt;
  const _ExtractedImage({required this.bytes, this.revisedPrompt});
}

/// Synthesizes speech from text via OpenAI-compatible `/v1/audio/speech`
/// with automatic ordered fallback across configured TTS models.
class TextToSpeechTool extends Tool {
  TextToSpeechTool(
    this._prefs, {
    http.Client? httpClient,
    RootfsDirProvider? rootfsDirProvider,
  })  : _httpClient = httpClient,
        _rootfsDirProvider = rootfsDirProvider ?? _defaultRootfsDirProvider;

  final PreferencesService _prefs;
  final http.Client? _httpClient;
  final RootfsDirProvider _rootfsDirProvider;

  @override
  String get name => 'text_to_speech';

  @override
  String get description =>
      'Convert text into an audio speech file using the configured TTS model '
      '(e.g. Qwen Audio TTS, ElevenLabs, OpenAI TTS). Saves the audio file '
      'under /root/workspace/generated/.'
      '${_MediaToolSupport.formatCandidatesHint(_prefs.ttsModels)}';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'text': {
            'type': 'string',
            'description': 'Text content to synthesize into speech.',
          },
          'voice': {
            'type': 'string',
            'description': 'Optional voice name or ID (default: "alloy").',
          },
          'response_format': {
            'type': 'string',
            'enum': ['mp3', 'wav', 'opus', 'aac', 'flac'],
            'description': 'Output audio format (default: "mp3").',
          },
          'speed': {
            'type': 'number',
            'description': 'Optional playback speed multiplier (0.25 to 4.0).',
          },
          'model': {
            'type': 'string',
            'description':
                'Optional TTS model ID override. Omit to use default.'
                '${_prefs.ttsModels.isNotEmpty ? ' Enabled: ${_prefs.ttsModels.join(', ')}.' : ''}',
          },
          'output_path': {
            'type': 'string',
            'description': 'Optional output path under /root/workspace/.',
          },
        },
        'required': ['text'],
      };

  @override
  Future<String> execute(Map<String, dynamic> input) =>
      _executeWithCancellation(input, null);

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    cancellationSignal.throwIfCancellationRequested();
    final output = await _executeWithCancellation(input, cancellationSignal);
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
      isError: output.startsWith('Error:'),
    );
  }

  Future<String> _executeWithCancellation(
    Map<String, dynamic> input,
    ToolCancellationSignal? cancellationSignal,
  ) async {
    final text = (input['text']?.toString() ?? '').trim();
    if (text.isEmpty) {
      return 'Error: text is required for text_to_speech.';
    }
    final voice = (input['voice']?.toString().trim().isNotEmpty == true)
        ? input['voice'].toString().trim()
        : 'alloy';
    final rawFormat =
        (input['response_format']?.toString().trim().toLowerCase() ?? 'mp3');
    const allowedFormats = {'mp3', 'wav', 'opus', 'aac', 'flac'};
    final format = allowedFormats.contains(rawFormat) ? rawFormat : 'mp3';
    final speedRaw = input['speed'];
    final speed = speedRaw is num ? speedRaw.toDouble().clamp(0.25, 4.0) : null;
    final overrideModel = input['model']?.toString();
    final customOutput = input['output_path']?.toString().trim();

    if (customOutput != null &&
        customOutput.isNotEmpty &&
        _MediaToolSupport.normalizeWorkspacePath(customOutput) == null) {
      return 'Error: 路径不合法：文件必须位于 /root/workspace/ 目录下且不能包含路径穿越。';
    }

    final ({String baseUrl, String apiKey, List<String> candidates}) cfg;
    try {
      cfg = _MediaToolSupport.resolveConfig(
        prefs: _prefs,
        configuredModels: _prefs.ttsModels,
        overrideModel: overrideModel,
        settingLabel: '语音合成（TTS）',
      );
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    }

    final client = _httpClient ?? AppHttpClientRegistry.instance.client;
    final apiBaseUri = ApiValidator.validateBearerUrl(
      cfg.baseUrl,
      context: 'TTS API base URL',
    );
    final url = LlmService.joinEndpointUrl(cfg.baseUrl, '/v1/audio/speech');
    final uri = ApiValidator.validateBearerUrl(url, context: 'TTS endpoint');

    try {
      final outcome = await _MediaToolSupport.runWithFallback<Uint8List>(
        candidates: cfg.candidates,
        apiKey: cfg.apiKey,
        cancellationSignal: cancellationSignal,
        attempt: (model) async {
          final body = <String, dynamic>{
            'model': model,
            'input': text,
            'voice': voice,
            'response_format': format,
            if (speed != null) 'speed': speed,
          };
          final response = await _MediaToolSupport.sendJson(
            client: client,
            method: 'POST',
            uri: uri,
            apiKey: cfg.apiKey,
            body: body,
            timeout: const Duration(seconds: 90),
          );
          _MediaToolSupport.throwIfAuthFailure(
            response.statusCode,
            response.body,
            cfg.apiKey,
          );
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw Exception(
              'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, cfg.apiKey)}',
            );
          }

          Uint8List audioBytes;
          final contentType =
              (response.headers['content-type'] ?? '').toLowerCase();
          if (contentType.contains('application/json')) {
            final decoded = jsonDecode(response.body);
            if (decoded is! Map<String, dynamic>) {
              throw Exception('语音合成返回了无效的 JSON 响应');
            }
            final b64 = decoded['audio_base64']?.toString() ??
                decoded['audio']?.toString() ??
                decoded['data']?.toString();
            final audioUrl = decoded['url']?.toString() ??
                decoded['audio_url']?.toString();
            if (b64 != null && b64.isNotEmpty) {
              audioBytes = base64Decode(b64);
            } else if (audioUrl != null && audioUrl.isNotEmpty) {
              audioBytes = await _MediaToolSupport.downloadBytes(
                client: client,
                rawUrl: audioUrl,
                apiBaseUri: apiBaseUri,
                apiKey: cfg.apiKey,
                maxBytes: _MediaToolSupport.maxAudioDownloadBytes,
              );
            } else {
              throw Exception('语音合成响应中未找到音频数据');
            }
          } else {
            audioBytes = response.bodyBytes;
          }

          if (audioBytes.isEmpty) {
            throw Exception('语音合成返回了空音频文件');
          }
          return audioBytes;
        },
      );

      final targetGuestPath = (customOutput != null && customOutput.isNotEmpty)
          ? customOutput
          : '${_MediaToolSupport.generatedDir}/tts_${_MediaToolSupport.timestampSlug()}.$format';
      final target = await _MediaToolSupport.resolveWorkspaceFile(
        rootfsDirProvider: _rootfsDirProvider,
        guestPath: targetGuestPath,
        createParents: true,
      );
      await target.hostFile.writeAsBytes(outcome.value, flush: true);

      final kb = (outcome.value.length / 1024).toStringAsFixed(1);
      final buf = StringBuffer()
        ..writeln('语音已合成并保存至： ${target.guestPath}')
        ..writeln('模型：${outcome.usedModel} | 音色：$voice | 大小：$kb KB');
      if (outcome.fallbackNotes.isNotEmpty) {
        buf.writeln('自动回退记录：${outcome.fallbackNotes.join('；')}');
      }
      return buf.toString().trim();
    } on ToolExecutionCancelledException {
      rethrow;
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaNonRetryableException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaAllCandidatesFailedException catch (e) {
      return 'Error: 语音合成失败（${e.failures.join('；')}）';
    } catch (e) {
      return 'Error: 语音合成异常：${_MediaToolSupport.redact(e.toString(), cfg.apiKey)}';
    }
  }
}

/// Transcribes a workspace audio file to text via OpenAI-compatible
/// `/v1/audio/transcriptions` with automatic fallback across configured STT models.
class TranscribeAudioTool extends Tool {
  TranscribeAudioTool(
    this._prefs, {
    http.Client? httpClient,
    RootfsDirProvider? rootfsDirProvider,
  })  : _httpClient = httpClient,
        _rootfsDirProvider = rootfsDirProvider ?? _defaultRootfsDirProvider;

  final PreferencesService _prefs;
  final http.Client? _httpClient;
  final RootfsDirProvider _rootfsDirProvider;

  /// Transcribes a local host audio file (e.g. from Android voice recorder
  /// cache) directly via configured STT models with automatic fallback.
  static Future<({String text, String usedModel})> transcribeHostAudioFile({
    required PreferencesService prefs,
    required File hostFile,
    String? language,
    http.Client? httpClient,
  }) async {
    final cfg = _MediaToolSupport.resolveConfig(
      prefs: prefs,
      configuredModels: prefs.sttModels,
      settingLabel: '语音转写（STT）',
    );
    if (!hostFile.existsSync()) {
      throw const _MediaConfigException('未找到录音文件，请重试。');
    }
    final length = await hostFile.length();
    if (length == 0) {
      throw const _MediaConfigException('录音内容为空，请按住稍长一点再说话。');
    }
    if (length > _MediaToolSupport.maxAudioUploadBytes) {
      throw const _MediaConfigException('录音文件超过 25 MB 限制。');
    }
    final bytes = await hostFile.readAsBytes();
    final filename = hostFile.path.split(Platform.pathSeparator).last;
    final url = LlmService.joinEndpointUrl(
      cfg.baseUrl,
      '/v1/audio/transcriptions',
    );
    final uri = ApiValidator.validateBearerUrl(url, context: 'STT endpoint');
    final client = httpClient ?? AppHttpClientRegistry.instance.client;

    final outcome = await _MediaToolSupport.runWithFallback<String>(
      candidates: cfg.candidates,
      apiKey: cfg.apiKey,
      attempt: (model) async {
        final request = http.MultipartRequest('POST', uri)
          ..headers['Authorization'] = 'Bearer ${cfg.apiKey}'
          ..fields['model'] = model;
        if (language != null && language.isNotEmpty) {
          request.fields['language'] = language;
        }
        request.files.add(
          http.MultipartFile.fromBytes('file', bytes, filename: filename),
        );
        final streamed =
            await client.send(request).timeout(const Duration(seconds: 90));
        final response = await http.Response.fromStream(streamed)
            .timeout(const Duration(seconds: 90));
        _MediaToolSupport.throwIfAuthFailure(
          response.statusCode,
          response.body,
          cfg.apiKey,
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw Exception(
            'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, cfg.apiKey)}',
          );
        }
        try {
          final decoded = jsonDecode(response.body);
          if (decoded is Map && decoded['text'] != null) {
            return decoded['text'].toString().trim();
          }
        } catch (_) {}
        return response.body.trim();
      },
    );
    return (text: outcome.value, usedModel: outcome.usedModel);
  }

  @override
  String get name => 'transcribe_audio';

  @override
  String get description =>
      'Transcribe an audio file located under /root/workspace/ into text '
      'using the configured speech-to-text model (e.g. ElevenLabs Scribe v2, '
      'Whisper).'
      '${_MediaToolSupport.formatCandidatesHint(_prefs.sttModels)}';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'file_path': {
            'type': 'string',
            'description':
                'Absolute guest path to the audio file under /root/workspace/ (e.g. /root/workspace/recording.mp3).',
          },
          'language': {
            'type': 'string',
            'description':
                'Optional ISO-639-1 language code hint (e.g. "zh", "en").',
          },
          'prompt': {
            'type': 'string',
            'description':
                'Optional context prompt to improve transcription accuracy.',
          },
          'model': {
            'type': 'string',
            'description':
                'Optional STT model ID override. Omit to use default.'
                '${_prefs.sttModels.isNotEmpty ? ' Enabled: ${_prefs.sttModels.join(', ')}.' : ''}',
          },
        },
        'required': ['file_path'],
      };

  @override
  Future<String> execute(Map<String, dynamic> input) =>
      _executeWithCancellation(input, null);

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    cancellationSignal.throwIfCancellationRequested();
    final output = await _executeWithCancellation(input, cancellationSignal);
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
      isError: output.startsWith('Error:'),
    );
  }

  Future<String> _executeWithCancellation(
    Map<String, dynamic> input,
    ToolCancellationSignal? cancellationSignal,
  ) async {
    final filePath = (input['file_path']?.toString() ?? '').trim();
    if (filePath.isEmpty) {
      return 'Error: file_path is required for transcribe_audio.';
    }
    final language = input['language']?.toString().trim();
    final prompt = input['prompt']?.toString().trim();
    final overrideModel = input['model']?.toString();

    final ({String baseUrl, String apiKey, List<String> candidates}) cfg;
    try {
      cfg = _MediaToolSupport.resolveConfig(
        prefs: _prefs,
        configuredModels: _prefs.sttModels,
        overrideModel: overrideModel,
        settingLabel: '语音转写（STT）',
      );
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    }

    try {
      final resolved = await _MediaToolSupport.resolveWorkspaceFile(
        rootfsDirProvider: _rootfsDirProvider,
        guestPath: filePath,
        createParents: false,
      );
      if (!resolved.hostFile.existsSync()) {
        return 'Error: 找不到音频文件：${resolved.guestPath}';
      }
      final length = await resolved.hostFile.length();
      if (length == 0) {
        return 'Error: 音频文件为空：${resolved.guestPath}';
      }
      if (length > _MediaToolSupport.maxAudioUploadBytes) {
        return 'Error: 音频文件超过 25 MB 限制。';
      }
      final bytes = await resolved.hostFile.readAsBytes();
      final filename = resolved.guestPath.split('/').last;

      final url = LlmService.joinEndpointUrl(
        cfg.baseUrl,
        '/v1/audio/transcriptions',
      );
      final uri = ApiValidator.validateBearerUrl(url, context: 'STT endpoint');
      final client = _httpClient ?? AppHttpClientRegistry.instance.client;

      final outcome = await _MediaToolSupport.runWithFallback<String>(
        candidates: cfg.candidates,
        apiKey: cfg.apiKey,
        cancellationSignal: cancellationSignal,
        attempt: (model) async {
          final request = http.MultipartRequest('POST', uri)
            ..headers['Authorization'] = 'Bearer ${cfg.apiKey}'
            ..fields['model'] = model;
          if (language != null && language.isNotEmpty) {
            request.fields['language'] = language;
          }
          if (prompt != null && prompt.isNotEmpty) {
            request.fields['prompt'] = prompt;
          }
          request.files.add(
            http.MultipartFile.fromBytes('file', bytes, filename: filename),
          );

          final streamed =
              await client.send(request).timeout(const Duration(seconds: 120));
          final response = await http.Response.fromStream(streamed)
              .timeout(const Duration(seconds: 120));
          _MediaToolSupport.throwIfAuthFailure(
            response.statusCode,
            response.body,
            cfg.apiKey,
          );
          if (response.statusCode < 200 || response.statusCode >= 300) {
            throw Exception(
              'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, cfg.apiKey)}',
            );
          }
          try {
            final decoded = jsonDecode(response.body);
            if (decoded is Map && decoded['text'] != null) {
              return decoded['text'].toString();
            }
          } catch (_) {}
          return response.body.trim();
        },
      );

      final buf = StringBuffer()
        ..writeln('转写结果（${outcome.usedModel}）：')
        ..write(outcome.value);
      if (outcome.fallbackNotes.isNotEmpty) {
        buf
          ..writeln()
          ..write('自动回退记录：${outcome.fallbackNotes.join('；')}');
      }
      return buf.toString();
    } on ToolExecutionCancelledException {
      rethrow;
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaNonRetryableException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaAllCandidatesFailedException catch (e) {
      return 'Error: 语音转写失败（${e.failures.join('；')}）';
    } catch (e) {
      return 'Error: 语音转写异常：${_MediaToolSupport.redact(e.toString(), cfg.apiKey)}';
    }
  }
}

/// Generates videos via OpenAI-compatible Videos API (`POST /v1/videos` with
/// fallback to `POST /v1/video/generations`), supports ordered multi-model
/// fallback on submission failure, async polling with cancellation, and saves
/// finished MP4 files under `/root/workspace/generated/`.
class VideoGenTool extends Tool {
  VideoGenTool(
    this._prefs, {
    http.Client? httpClient,
    RootfsDirProvider? rootfsDirProvider,
    Duration pollInterval = const Duration(seconds: 4),
  })  : _httpClient = httpClient,
        _rootfsDirProvider = rootfsDirProvider ?? _defaultRootfsDirProvider,
        _pollInterval = pollInterval;

  final PreferencesService _prefs;
  final http.Client? _httpClient;
  final RootfsDirProvider _rootfsDirProvider;
  final Duration _pollInterval;

  @override
  String get name => 'generate_video';

  @override
  String get description =>
      'Generate a short video from a text prompt using the configured video '
      'model (e.g. Seedance, MiniMax H3, Wan 3.0) via OpenAI-compatible '
      '/v1/videos API. Supports polling an existing task_id and saves the '
      'resulting video under /root/workspace/generated/.'
      '${_MediaToolSupport.formatCandidatesHint(_prefs.videoGenModels)}';

  @override
  Map<String, dynamic> get inputSchema => {
        'type': 'object',
        'properties': {
          'prompt': {
            'type': 'string',
            'description':
                'Detailed scene description for video generation. Required unless checking an existing task_id.',
          },
          'seconds': {
            'type': 'integer',
            'description': 'Optional video duration in seconds (e.g. 4, 5, 8).',
          },
          'size': {
            'type': 'string',
            'description':
                'Optional resolution or aspect ratio (e.g. "1280x720", "720x1280", "16:9").',
          },
          'model': {
            'type': 'string',
            'description':
                'Optional video model ID override. Omit to use default.'
                '${_prefs.videoGenModels.isNotEmpty ? ' Enabled: ${_prefs.videoGenModels.join(', ')}.' : ''}',
          },
          'task_id': {
            'type': 'string',
            'description':
                'Optional existing video task ID to check status and download once completed.',
          },
          'wait_seconds': {
            'type': 'integer',
            'description':
                'Maximum seconds to poll for completion (default: 120, range: 0-300).',
          },
          'output_path': {
            'type': 'string',
            'description': 'Optional output path under /root/workspace/.',
          },
        },
      };

  @override
  Future<String> execute(Map<String, dynamic> input) {
    return _executeWithCancellation(input, null);
  }

  @override
  Future<ToolResultPayload> executeResultWithOperationAndCancellation(
    Map<String, dynamic> input, {
    String? sessionId,
    required String operationId,
    required ToolCancellationSignal cancellationSignal,
    RunTaintSet? runTaintSet,
  }) async {
    cancellationSignal.throwIfCancellationRequested();
    final output = await _executeWithCancellation(input, cancellationSignal);
    return ToolResultFormatter.format(
      toolName: name,
      input: input,
      output: output,
      isError: output.startsWith('Error:'),
    );
  }

  Future<String> _executeWithCancellation(
    Map<String, dynamic> input,
    ToolCancellationSignal? cancellationSignal,
  ) async {
    final prompt = (input['prompt']?.toString() ?? '').trim();
    final initialTaskId = (input['task_id']?.toString() ?? '').trim();
    if (prompt.isEmpty && initialTaskId.isEmpty) {
      return 'Error: prompt or task_id is required for generate_video.';
    }
    final secondsRaw = input['seconds'];
    final seconds = secondsRaw is num
        ? secondsRaw.round()
        : int.tryParse(secondsRaw?.toString() ?? '');
    final size = input['size']?.toString().trim();
    final overrideModel = input['model']?.toString();
    final customOutput = input['output_path']?.toString().trim();
    final waitRaw = input['wait_seconds'];
    final waitSeconds = (waitRaw is num
            ? waitRaw.round()
            : int.tryParse(waitRaw?.toString() ?? '') ?? 120)
        .clamp(0, 300);

    if (customOutput != null &&
        customOutput.isNotEmpty &&
        _MediaToolSupport.normalizeWorkspacePath(customOutput) == null) {
      return 'Error: 路径不合法：文件必须位于 /root/workspace/ 目录下且不能包含路径穿越。';
    }

    final ({String baseUrl, String apiKey, List<String> candidates}) cfg;
    try {
      cfg = _MediaToolSupport.resolveConfig(
        prefs: _prefs,
        configuredModels: _prefs.videoGenModels,
        overrideModel: overrideModel,
        settingLabel: '视频生成',
      );
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    }

    final client = _httpClient ?? AppHttpClientRegistry.instance.client;
    final apiBaseUri = ApiValidator.validateBearerUrl(
      cfg.baseUrl,
      context: 'Video API base URL',
    );

    final effectiveCandidates = initialTaskId.isNotEmpty
        ? [cfg.candidates.first]
        : cfg.candidates;

    try {
      final outcome = await _MediaToolSupport.runWithFallback<String>(
        candidates: effectiveCandidates,
        apiKey: cfg.apiKey,
        cancellationSignal: cancellationSignal,
        attempt: (model) => _runSingleVideoAttempt(
          client: client,
          baseUrl: cfg.baseUrl,
          apiBaseUri: apiBaseUri,
          apiKey: cfg.apiKey,
          model: model,
          prompt: prompt,
          initialTaskId: initialTaskId,
          seconds: seconds,
          size: size,
          waitSeconds: waitSeconds,
          customOutput: customOutput,
          cancellationSignal: cancellationSignal,
        ),
      );
      if (outcome.fallbackNotes.isNotEmpty) {
        return '${outcome.value}\n自动回退记录：${outcome.fallbackNotes.join('；')}';
      }
      return outcome.value;
    } on ToolExecutionCancelledException {
      rethrow;
    } on _MediaConfigException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaNonRetryableException catch (e) {
      return 'Error: ${e.message}';
    } on _MediaAllCandidatesFailedException catch (e) {
      return 'Error: 视频生成失败（${e.failures.join('；')}）';
    } catch (e) {
      return 'Error: 视频生成异常：${_MediaToolSupport.redact(e.toString(), cfg.apiKey)}';
    }
  }

  Future<String> _runSingleVideoAttempt({
    required http.Client client,
    required String baseUrl,
    required Uri apiBaseUri,
    required String apiKey,
    required String model,
    required String prompt,
    required String initialTaskId,
    int? seconds,
    String? size,
    required int waitSeconds,
    String? customOutput,
    ToolCancellationSignal? cancellationSignal,
  }) async {
    var taskId = initialTaskId;
    var endpointBase = '/v1/videos';
    Map<String, dynamic>? lastData;

    if (taskId.isEmpty) {
      final createBody = <String, dynamic>{
        'model': model,
        'prompt': prompt,
        if (seconds != null && seconds > 0) 'seconds': seconds.toString(),
        if (size != null && size.isNotEmpty) 'size': size,
      };
      var createUrl = LlmService.joinEndpointUrl(baseUrl, endpointBase);
      var response = await _MediaToolSupport.sendJson(
        client: client,
        method: 'POST',
        uri: ApiValidator.validateBearerUrl(
          createUrl,
          context: 'Video generation endpoint',
        ),
        apiKey: apiKey,
        body: createBody,
        timeout: const Duration(seconds: 90),
      );
      _MediaToolSupport.throwIfAuthFailure(
        response.statusCode,
        response.body,
        apiKey,
      );
      if (response.statusCode == 404 || response.statusCode == 405) {
        endpointBase = '/v1/video/generations';
        createUrl = LlmService.joinEndpointUrl(baseUrl, endpointBase);
        response = await _MediaToolSupport.sendJson(
          client: client,
          method: 'POST',
          uri: ApiValidator.validateBearerUrl(
            createUrl,
            context: 'Video generation endpoint',
          ),
          apiKey: apiKey,
          body: createBody,
          timeout: const Duration(seconds: 90),
        );
        _MediaToolSupport.throwIfAuthFailure(
          response.statusCode,
          response.body,
          apiKey,
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception(
          'HTTP ${response.statusCode}: ${_MediaToolSupport.truncateError(response.body, apiKey)}',
        );
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw Exception('视频生成返回了无法解析的响应');
      }
      lastData = decoded;
      taskId = decoded['id']?.toString().trim() ??
          decoded['task_id']?.toString().trim() ??
          '';
    }

    final deadline = DateTime.now().add(Duration(seconds: waitSeconds));
    while (true) {
      cancellationSignal?.throwIfCancellationRequested(
        sideEffectsPrevented: false,
      );

      if (lastData == null && taskId.isNotEmpty) {
        final statusUrl = LlmService.joinEndpointUrl(
          baseUrl,
          '$endpointBase/${Uri.encodeComponent(taskId)}',
        );
        final pollResp = await _MediaToolSupport.sendJson(
          client: client,
          method: 'GET',
          uri: ApiValidator.validateBearerUrl(
            statusUrl,
            context: 'Video status endpoint',
          ),
          apiKey: apiKey,
          timeout: const Duration(seconds: 30),
        );
        _MediaToolSupport.throwIfAuthFailure(
          pollResp.statusCode,
          pollResp.body,
          apiKey,
        );
        if (pollResp.statusCode < 200 || pollResp.statusCode >= 300) {
          throw Exception(
            '查询任务 $taskId 失败（HTTP ${pollResp.statusCode}）：${_MediaToolSupport.truncateError(pollResp.body, apiKey)}',
          );
        }
        final decoded = jsonDecode(pollResp.body);
        if (decoded is! Map<String, dynamic>) {
          throw Exception('视频状态返回了无效 JSON');
        }
        lastData = decoded;
      }

      final data = lastData ?? const <String, dynamic>{};
      final directUrl = _extractVideoUrl(data);
      final status = (data['status']?.toString() ?? '').toLowerCase();

      if (status == 'failed' || status == 'error' || status == 'cancelled') {
        final errDetail = data['error']?.toString() ?? '任务失败';
        throw Exception(
          '$status：${_MediaToolSupport.redact(errDetail, apiKey)}',
        );
      }

      final isCompleted = status == 'completed' ||
          status == 'succeeded' ||
          status == 'done' ||
          (directUrl != null &&
              status != 'queued' &&
              status != 'in_progress' &&
              status != 'processing' &&
              status != 'pending');

      if (isCompleted) {
        final downloadUrl = directUrl ??
            (taskId.isNotEmpty
                ? LlmService.joinEndpointUrl(
                    baseUrl,
                    '$endpointBase/${Uri.encodeComponent(taskId)}/content',
                  )
                : null);
        if (downloadUrl == null) {
          return '视频生成已完成（模型：$model | task_id: $taskId），但响应未提供下载地址。';
        }
        final bytes = await _MediaToolSupport.downloadBytes(
          client: client,
          rawUrl: downloadUrl,
          apiBaseUri: apiBaseUri,
          apiKey: apiKey,
          maxBytes: _MediaToolSupport.maxVideoDownloadBytes,
          timeout: const Duration(seconds: 120),
        );
        final targetGuestPath =
            (customOutput != null && customOutput.isNotEmpty)
                ? customOutput
                : '${_MediaToolSupport.generatedDir}/video_${_MediaToolSupport.timestampSlug()}.mp4';
        final target = await _MediaToolSupport.resolveWorkspaceFile(
          rootfsDirProvider: _rootfsDirProvider,
          guestPath: targetGuestPath,
          createParents: true,
        );
        await target.hostFile.writeAsBytes(bytes, flush: true);
        final mb = (bytes.length / (1024 * 1024)).toStringAsFixed(2);
        return '视频已生成并保存至： ${target.guestPath}\n'
            '模型：$model | 大小：$mb MB'
            '${taskId.isNotEmpty ? ' | task_id: $taskId' : ''}';
      }

      if (taskId.isEmpty || DateTime.now().isAfter(deadline)) {
        final progress = data['progress'];
        final progressText = progress != null ? '（进度：$progress%）' : '';
        return '视频正在后台生成中$progressText。\n'
            '模型：$model | 状态：${status.isEmpty ? 'processing' : status} | task_id: $taskId\n'
            '稍后可再次调用 generate_video 并传入 task_id="$taskId" 查询进度并下载。';
      }

      if (cancellationSignal != null) {
        await Future.any<void>([
          Future<void>.delayed(_pollInterval),
          cancellationSignal.whenCancelled,
        ]);
        cancellationSignal.throwIfCancellationRequested(
          sideEffectsPrevented: false,
        );
      } else {
        await Future<void>.delayed(_pollInterval);
      }
      lastData = null;
    }
  }

  static String? _extractVideoUrl(Map<String, dynamic> data) {
    for (final key in const ['video_url', 'url', 'download_url']) {
      final v = data[key]?.toString().trim();
      if (v != null && (v.startsWith('http://') || v.startsWith('https://'))) {
        return v;
      }
    }
    final output = data['output'];
    if (output is Map) {
      final v = output['video_url']?.toString().trim() ??
          output['url']?.toString().trim();
      if (v != null && (v.startsWith('http://') || v.startsWith('https://'))) {
        return v;
      }
    }
    final items = data['data'];
    if (items is List && items.isNotEmpty && items.first is Map) {
      final first = items.first as Map;
      final v = first['url']?.toString().trim() ??
          first['video_url']?.toString().trim();
      if (v != null && (v.startsWith('http://') || v.startsWith('https://'))) {
        return v;
      }
    }
    return null;
  }
}
