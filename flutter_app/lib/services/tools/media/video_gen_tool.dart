part of '../media_tools.dart';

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
  bool get isMutating => true;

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
