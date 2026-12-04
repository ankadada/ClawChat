part of '../media_tools.dart';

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
  bool get isMutating => true;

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
