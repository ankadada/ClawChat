import 'dart:async';

import '../models/provider_profile.dart';
import 'agent_service.dart';
import 'codex_cli_service.dart';
import 'codex_run_guard.dart';
import 'floating_assist_prompts.dart';
import 'llm_service.dart';
import 'tools/tool_policy.dart';

export 'floating_assist_prompts.dart';

typedef FloatingLlmFactory = LlmService Function(LlmConfig config);
typedef FloatingCodexFactory = CodexCliRunner Function();
typedef FloatingEventPusher = Future<bool> Function({
  required String requestId,
  required String type,
  required String text,
  String? modelLabel,
});

/// Coordinates streaming LLM execution for the native Android floating ball,
/// batching delta updates (~45ms) so IPC stays light and cancelling promptly on
/// user stop or superseding requests.
class FloatingAssistCoordinator {
  FloatingAssistCoordinator({
    required this.profileProvider,
    required this.baseUrlResolver,
    required this.modelResolver,
    required this.apiFormatResolver,
    required this.envVarsProvider,
    required this.workspaceRootProvider,
    required this.llmFactory,
    required this.codexFactory,
    required this.pushEvent,
    this.agentModeProvider,
    this.flushInterval = const Duration(milliseconds: 45),
  });

  final ProviderProfile Function() profileProvider;
  final String Function(ProviderProfile profile) baseUrlResolver;
  final String Function(ProviderProfile profile) modelResolver;
  final ApiFormat Function(ProviderProfile profile) apiFormatResolver;
  final Map<String, String> Function() envVarsProvider;
  final String Function() workspaceRootProvider;
  final FloatingLlmFactory llmFactory;
  final FloatingCodexFactory codexFactory;
  final FloatingEventPusher pushEvent;
  final AgentMode Function()? agentModeProvider;
  final Duration flushInterval;

  String? _activeRequestId;
  LlmService? _activeLlm;
  CodexCliRunner? _activeCodexRunner;
  StreamSubscription<dynamic>? _activeSubscription;
  Completer<void>? _activeCompleter;
  Timer? _flushTimer;
  String _buffer = '';
  String _lastPushed = '';
  bool _disposed = false;

  String? get activeRequestId => _activeRequestId;

  /// Resolves an effective API base URL, falling back to the official Anthropic
  /// or OpenAI endpoint when the user left the optional Base URL field blank.
  static String resolveEffectiveBaseUrl(ProviderProfile profile) {
    final trimmed = profile.baseUrl.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return switch (profile.apiFormat) {
      ProviderProfile.anthropicFormat => 'https://api.anthropic.com',
      ProviderProfile.openaiFormat => 'https://api.openai.com',
      _ => '',
    };
  }

  Future<void> handleRequest(FloatingAssistRequest request) async {
    if (_disposed || request.requestId.isEmpty) return;
    await cancelActive();

    final reqId = request.requestId;
    _activeRequestId = reqId;
    _buffer = '';
    _lastPushed = '';

    final messages = FloatingAssistPromptBuilder.buildMessages(request);
    if (messages.isEmpty) {
      await _finishWithError(reqId, '未提供有效提问或屏幕内容');
      return;
    }

    final profile = profileProvider();
    final activeModel = modelResolver(profile).trim();
    final configuredBaseUrl = baseUrlResolver(profile).trim();
    final isCodex = profile.apiFormat == ProviderProfile.codexCliFormat;
    final hasApiKey = profile.apiKey.trim().isNotEmpty;
    final needsApiKey = !isCodex || configuredBaseUrl.isNotEmpty;

    if (needsApiKey && !hasApiKey) {
      await _finishWithError(
        reqId,
        '尚未配置 API Key，请先在 ClawChat「设置 → 模型与 API」完成配置',
        modelLabel: activeModel,
      );
      return;
    }

    final system = FloatingAssistPromptBuilder.systemPrompt(request.mode);

    final requiresVision = request.hasScreenImage &&
        (request.mode == FloatingAssistMode.vision ||
            request.screenText.trim().length <
                FloatingAssistPromptBuilder.minMeaningfulScreenTextChars);

    // Route all Codex CLI profiles (both ChatGPT OAuth and BYOK Responses-API
    // proxies) through CodexCliRunner with an isolated CODEX_HOME so custom
    // Responses-only endpoints work reliably without clobbering active chat
    // sessions' config.toml or AGENTS.md.
    if (isCodex) {
      if (requiresVision) {
        await _finishWithError(
          reqId,
          '当前使用 Codex CLI 引擎，视觉截屏识屏请切换至支持图片的多模态模型（如 Claude / GPT-4o / Gemini / Qwen-VL）',
          modelLabel: activeModel,
        );
        return;
      }
      final textMessages = FloatingAssistPromptBuilder.buildMessages(
        request,
        includeImage: false,
      );
      await _runViaCodexCli(
        reqId: reqId,
        profile: profile,
        activeModel: activeModel,
        baseUrl: configuredBaseUrl,
        system: system,
        messages: textMessages,
      );
      return;
    }

    final effectiveBaseUrl = configuredBaseUrl.isNotEmpty
        ? configuredBaseUrl
        : resolveEffectiveBaseUrl(profile);
    final format = apiFormatResolver(profile);
    final llm = llmFactory(
      LlmConfig(
        apiKey: profile.apiKey,
        baseUrl: effectiveBaseUrl,
        model: activeModel,
        format: format,
        maxTokens: profile.maxTokens.clamp(
          request.isLongContext ? 1536 : 1024,
          4096,
        ),
        thinkingBudget: 0,
        temperature: profile.temperature,
      ),
    );
    if (requiresVision && !llm.resolvedModelProfile.capabilities.supportsImages) {
      try {
        llm.dispose();
      } catch (_) {}
      await _finishWithError(
        reqId,
        '当前页面无法通过无障碍提取文字，已截取屏幕画面，但当前模型（$activeModel）不支持视觉识图。请切换为支持图片的多模态模型（如 Claude / GPT-4o / Gemini / Qwen-VL）后重试。',
        modelLabel: activeModel,
      );
      return;
    }
    _activeLlm = llm;

    void cleanupLlm() {
      if (identical(_activeLlm, llm)) {
        _activeLlm = null;
      }
      try {
        llm.dispose();
      } catch (_) {}
    }

    final completer = Completer<void>();
    _activeCompleter = completer;
    _activeSubscription = llm
        .chatStream(
          system: system,
          messages: messages,
          tools: const [],
        )
        .listen(
      (event) {
        if (_disposed || _activeRequestId != reqId) return;
        if (event is StreamReset) {
          _buffer = '';
          _lastPushed = '';
        } else if (event is TextDelta && event.text.isNotEmpty) {
          _buffer += event.text;
          _scheduleDeltaFlush(reqId, activeModel);
        } else if (event is StreamError) {
          _flushTimer?.cancel();
          _flushTimer = null;
          _activeRequestId = null;
          _activeSubscription = null;
          cleanupLlm();
          unawaited(
            pushEvent(
              requestId: reqId,
              type: 'error',
              text: event.message,
              modelLabel: activeModel,
            ).catchError((_) => false),
          );
          if (!completer.isCompleted) completer.complete();
        }
      },
      onError: (Object err) {
        cleanupLlm();
        if (_disposed || _activeRequestId != reqId) {
          if (!completer.isCompleted) completer.complete();
          return;
        }
        unawaited(_finishWithError(reqId, '$err', modelLabel: activeModel));
        if (!completer.isCompleted) completer.complete();
      },
      onDone: () {
        cleanupLlm();
        if (_disposed || _activeRequestId != reqId) {
          if (!completer.isCompleted) completer.complete();
          return;
        }
        _flushTimer?.cancel();
        _flushTimer = null;
        final finalText = _buffer.trim();
        _activeRequestId = null;
        _activeSubscription = null;
        unawaited(
          pushEvent(
            requestId: reqId,
            type: 'done',
            text: finalText,
            modelLabel: activeModel,
          ).catchError((_) => false),
        );
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );

    await completer.future;
  }

  Future<void> _runViaCodexCli({
    required String reqId,
    required ProviderProfile profile,
    required String activeModel,
    required String baseUrl,
    required String system,
    required List<Map<String, dynamic>> messages,
  }) async {
    final activeMode = agentModeProvider?.call() ?? AgentMode.action;
    final runner = codexFactory();
    runner.agentMode = activeMode;
    if (activeMode == AgentMode.plan && !runner.supportsReadOnlyPlanMode) {
      await _finishWithError(
        reqId,
        CodexPlanModeGuard.unsupportedMessage,
        modelLabel: activeModel,
      );
      return;
    }
    _activeCodexRunner = runner;
    void cleanupRunner() {
      if (identical(_activeCodexRunner, runner)) {
        _activeCodexRunner = null;
      }
    }

    final combinedPrompt = FloatingAssistPromptBuilder.formatMessagesForCli(
      system: system,
      messages: messages,
    );
    final completer = Completer<void>();
    _activeCompleter = completer;
    _activeSubscription = runner
        .run(
          prompt: combinedPrompt,
          model: activeModel,
          apiKey: profile.apiKey,
          baseUrl: baseUrl,
          thinkingBudget: 0,
          cwd: workspaceRootProvider(),
          envVars: envVarsProvider(),
          codexHomeGuest: CodexCliService.floatingCodexHomeGuest,
        )
        .listen(
      (event) {
        if (_disposed || _activeRequestId != reqId) return;
        if (event is AgentStreamReset) {
          _buffer = '';
          _lastPushed = '';
        } else if (event is AgentTextDelta && event.text.isNotEmpty) {
          _buffer += event.text;
          _scheduleDeltaFlush(reqId, activeModel);
        } else if (event is AgentError && event.message.isNotEmpty) {
          _flushTimer?.cancel();
          _flushTimer = null;
          _activeRequestId = null;
          _activeSubscription = null;
          cleanupRunner();
          unawaited(
            pushEvent(
              requestId: reqId,
              type: 'error',
              text: event.message,
              modelLabel: activeModel,
            ).catchError((_) => false),
          );
          if (!completer.isCompleted) completer.complete();
        }
      },
      onError: (Object err) {
        cleanupRunner();
        if (_disposed || _activeRequestId != reqId) {
          if (!completer.isCompleted) completer.complete();
          return;
        }
        unawaited(_finishWithError(reqId, '$err', modelLabel: activeModel));
        if (!completer.isCompleted) completer.complete();
      },
      onDone: () {
        cleanupRunner();
        if (_disposed || _activeRequestId != reqId) {
          if (!completer.isCompleted) completer.complete();
          return;
        }
        _flushTimer?.cancel();
        _flushTimer = null;
        final finalText = _buffer.trim();
        _activeRequestId = null;
        _activeSubscription = null;
        unawaited(
          pushEvent(
            requestId: reqId,
            type: 'done',
            text: finalText,
            modelLabel: activeModel,
          ).catchError((_) => false),
        );
        if (!completer.isCompleted) completer.complete();
      },
      cancelOnError: true,
    );
    await completer.future;
  }

  void _scheduleDeltaFlush(String reqId, String modelLabel) {
    if (_flushTimer != null) return;
    if (_lastPushed.isEmpty) {
      // Flush first visible token immediately for zero perceived latency!
      _flushNow(reqId, modelLabel);
      return;
    }
    _flushTimer = Timer(flushInterval, () {
      _flushTimer = null;
      _flushNow(reqId, modelLabel);
    });
  }

  void _flushNow(String reqId, String modelLabel) {
    if (_disposed || _activeRequestId != reqId) return;
    if (_buffer == _lastPushed) return;
    _lastPushed = _buffer;
    unawaited(
      pushEvent(
        requestId: reqId,
        type: 'delta',
        text: _buffer,
        modelLabel: modelLabel,
      ).catchError((_) => false),
    );
  }

  Future<void> _finishWithError(
    String reqId,
    String message, {
    String? modelLabel,
  }) async {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_activeRequestId == reqId) {
      _activeRequestId = null;
      _activeSubscription = null;
    }
    await pushEvent(
      requestId: reqId,
      type: 'error',
      text: message,
      modelLabel: modelLabel,
    ).catchError((_) => false);
  }

  Future<void> cancelRequest(String requestId) async {
    if (_activeRequestId != requestId) return;
    await cancelActive();
  }

  Future<void> cancelActive() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _activeRequestId = null;
    final llm = _activeLlm;
    _activeLlm = null;
    final codex = _activeCodexRunner;
    _activeCodexRunner = null;
    final sub = _activeSubscription;
    _activeSubscription = null;
    final completer = _activeCompleter;
    _activeCompleter = null;
    if (llm != null) {
      try {
        llm.dispose();
      } catch (_) {}
    }
    if (codex != null) {
      try {
        codex.cancel();
      } catch (_) {}
    }
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await cancelActive();
  }
}
