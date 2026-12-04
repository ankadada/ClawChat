part of '../media_tools.dart';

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
