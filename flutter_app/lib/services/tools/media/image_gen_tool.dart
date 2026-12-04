part of '../media_tools.dart';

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
  bool get isMutating => true;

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
