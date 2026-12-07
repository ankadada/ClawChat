part of 'chat_provider.dart';

List<Map<String, dynamic>> _buildCrossEngineApiMessages(
  List<ChatMessage> messages,
) {
  final codexToolIds = <String>{};
  final toolOutputs = <String, String>{};
  for (final m in messages) {
    if (m.isSystemNotice || m.hasAssistantError) continue;
    for (final block in m.content) {
      if (block is ToolUseContent && block.name.startsWith('codex_')) {
        codexToolIds.add(block.id);
      } else if (block is ToolResultContent) {
        toolOutputs[block.toolUseId] = block.output;
      }
    }
  }

  if (codexToolIds.isEmpty) {
    return messages
        .where((m) => !m.isSystemNotice && !m.hasAssistantError)
        .map((m) => m.toApiJson())
        .where((m) =>
            m['content'] != null &&
            !(m['content'] is List && (m['content'] as List).isEmpty))
        .toList();
  }

  final raw = <Map<String, dynamic>>[];
  for (final m in messages) {
    if (m.isSystemNotice || m.hasAssistantError) continue;
    final convertedBlocks = <Map<String, dynamic>>[];
    for (final block in m.content) {
      if (block is ToolUseContent && codexToolIds.contains(block.id)) {
        final out = (toolOutputs[block.id] ?? '').trim();
        final clippedOut =
            out.length > 600 ? '${out.substring(0, 600)}...' : out;
        final summary = clippedOut.isEmpty
            ? '[Codex ${block.name}: ${block.input}]'
            : '[Codex ${block.name}: ${block.input} -> $clippedOut]';
        convertedBlocks.add({'type': 'text', 'text': summary});
      } else if (block is ToolResultContent &&
          codexToolIds.contains(block.toolUseId)) {
        // Already folded into the preceding assistant note.
        continue;
      } else {
        convertedBlocks.add(block.toApiJson());
      }
    }
    if (convertedBlocks.isEmpty) continue;
    raw.add({'role': m.role, 'content': convertedBlocks});
  }

  // Merge consecutive messages of the same role so strict providers
  // (Anthropic / DeepSeek) always receive valid alternating turns.
  final merged = <Map<String, dynamic>>[];
  for (final msg in raw) {
    final role = msg['role'] as String;
    final blocks = List<Map<String, dynamic>>.from(msg['content'] as List);
    if (merged.isNotEmpty && merged.last['role'] == role) {
      final prevBlocks =
          List<Map<String, dynamic>>.from(merged.last['content'] as List);
      prevBlocks.addAll(blocks);
      merged[merged.length - 1] = {'role': role, 'content': prevBlocks};
    } else {
      merged.add({'role': role, 'content': blocks});
    }
  }
  return merged;
}


mixin _ChatProviderRunnerMixin on _ChatProviderBase {
  @override
  Future<void> _runAgentForSession(ChatSession session) async {
    _followUpSuggestions.remove(session.id);
    final run = _runStateFor(session.id);
    final runToken = ++run.runToken;
    final runAttemptId = _uuid.v4();
    run.status = AgentStatus.thinking;
    run.errorMessage = null;
    run.streamingText = '';
    run.streamingReasoning = '';
    run.activeToolName = null;
    run.cancelLongToolTimer();
    run.lastNotificationStatusKey = null;
    run.lastNotificationProgressAt = null;

    final now = DateTime.now();
    session.inFlightAgentRun = AgentRunRecoveryMarker(
      runAttemptId: runAttemptId,
      startedAt: now,
      updatedAt: now,
      phase: AgentRunRecoveryPhase.modelPending,
    );
    await _storage.saveSession(session);
    _safeNotify();

    // Start Android ForegroundService to keep streaming & tools alive in background.
    try {
      await NativeBridge.startAgentService(
        sessionId: session.id,
        sessionTitle: session.title,
      );
    } catch (_) {}

    final profile = _prefs.activeProfile;
    final formatStr = session.apiFormatOverride ?? profile.apiFormat;
    final isCodexCli = formatStr == ProviderProfile.codexCliFormat;
    final apiFormat = formatStr == 'openai'
        ? ApiFormat.openai
        : ApiFormat.anthropic;
    final baseUrl = (session.baseUrlOverride?.isNotEmpty == true)
        ? session.baseUrlOverride!
        : profile.baseUrl;
    final primaryModel = (session.modelOverride?.isNotEmpty == true)
        ? session.modelOverride!
        : profile.model;

    final workspaceRoot = workspaceForSession(session).rootPath;
    final tools = ToolRegistry.withDefaults(
      prefs: _prefs,
      skillService: _skillService,
      browserService: _browserService,
      workspaceRoot: workspaceRoot,
      onEscalateConfirmation: (req) => _requestToolApproval(
        req,
        sessionId: session.id,
        sessionTitle: session.title,
      ),
      onTakeoverStateChanged: _setPhoneTakeoverPrompt,
    );

    final policy = ToolPolicy(
      approvalRequiredFor: switch (_prefs.toolApprovalPolicy) {
        PreferencesService.toolApprovalAlways => const {
            ToolRisk.moderate,
            ToolRisk.dangerous,
          },
        PreferencesService.toolApprovalAuto => const {ToolRisk.dangerous},
        PreferencesService.toolApprovalSandboxAuto => const {
            ToolRisk.dangerous,
          },
        _ => const {ToolRisk.moderate, ToolRisk.dangerous},
      },
      onApprovalRequired: (request) => _requestToolApproval(
        request,
        sessionId: session.id,
        sessionTitle: session.title,
      ),
      deniedToolNames: _prefs.deniedToolNames,
      bashCommandDenyPatterns: _prefs.bashCommandDenyPatterns,
      bashCommandAllowPrefixes: _prefs.bashCommandAllowPrefixes,
      agentMode: _prefs.agentMode,
    );

    final modelCandidates = isCodexCli
        ? <String>[primaryModel]
        : _resolveModelCandidates(primaryModel, _prefs.fallbackModels);

    CodexToolBridge? codexBridge;
    var completedNormally = false;
    var hadError = false;
    String? completedAssistantText;

    try {
      for (var candidateIdx = 0;
          candidateIdx < modelCandidates.length;
          candidateIdx++) {
        if (_disposed || runToken != run.runToken) break;
        final activeModel = modelCandidates[candidateIdx];
        final hasNextFallback =
            !isCodexCli && candidateIdx + 1 < modelCandidates.length;

        Stream<AgentEvent> eventStream;
        String? activeAssemblyId;
        if (isCodexCli) {
          final runner = _codexRunnerFactory != null
              ? _codexRunnerFactory()
              : CodexCliRunner(mountStorage: _prefs.mountSharedStorage);
          run.activeCodexRunner = runner;
          final prompt = _buildCodexPrompt(session);
          try {
            codexBridge = await CodexToolBridge.start(
              tools: tools,
              policy: policy,
              sessionId: session.id,
              runAttemptId: runAttemptId,
              userPromptText: prompt,
              secretValues: {
                ..._prefs.envVars,
                if (profile.apiKey.trim().isNotEmpty)
                  '_codex_api_key': profile.apiKey.trim(),
              },
            );
            NativeBridge.logDiagnostic(
              'bridge_start ok port=${codexBridge.port} '
              'tools=[${codexBridge.exposedToolNames.join(',')}]',
              reset: true,
            );
          } catch (e) {
            NativeBridge.logDiagnostic('bridge_start FAILED: $e', reset: true);
            debugPrint('Failed to start CodexToolBridge: $e');
          }
          eventStream = runner.run(
            prompt: prompt,
            model: activeModel,
            apiKey: profile.apiKey,
            baseUrl: baseUrl,
            thinkingBudget: profile.thinkingBudget,
            cwd: workspaceRoot,
            threadId: session.codexThreadId,
            envVars: _prefs.envVars,
            toolBridge: codexBridge,
            onThreadId: (tid) {
              if (_disposed || runToken != run.runToken) return;
              session.codexThreadId = tid;
              unawaited(_storage.saveSession(session).catchError((_) {}));
            },
          );
        } else {
          final llmConfig = LlmConfig(
            apiKey: profile.apiKey,
            baseUrl: baseUrl,
            model: activeModel,
            format: apiFormat,
            maxTokens: profile.maxTokens,
            thinkingBudget: profile.thinkingBudget,
            temperature: profile.temperature,
          );

          final llm = _llmFactory(llmConfig);
          final agent = AgentService(
            llm: llm,
            tools: tools,
            policy: policy,
            skillService: _skillService,
          );
          run.activeLlm = llm;
          run.activeAgent = agent;

          final baseSystemPrompt = (session.systemPrompt?.trim().isNotEmpty ==
                  true)
              ? session.systemPrompt!
              : (_prefs.systemPrompt?.trim().isNotEmpty == true
                  ? _prefs.systemPrompt!
                  : AppConstants.defaultSystemPrompt);

          final fullApiMessages = _buildCrossEngineApiMessages(session.messages);
          final toolDefs = tools.getToolDefinitions(
            sessionId: session.id,
            agentMode: _prefs.agentMode,
            excludedToolNames: _prefs.deniedToolNames,
          );
          final toolDefMaps = toolDefs
              .map((t) => apiFormat == ApiFormat.anthropic
                  ? t.toAnthropicJson()
                  : t.toOpenAIJson())
              .toList(growable: false);

          final assembly = await _contextManager.assembleForSend(
            ContextSendRequest(
              sessionId: session.id,
              fullApiMessages: fullApiMessages,
              existingSummary: session.contextSummary,
              llmConfig: llmConfig,
              systemPrompt: baseSystemPrompt,
              capabilities: llm.resolvedModelProfile.capabilities,
              toolDefinitions: toolDefMaps,
              contextTokenBudget: _prefs.contextTokenBudget,
              autoCompact: _prefs.autoCompact,
              activeProfileId: profile.id,
            ),
          );
          activeAssemblyId = assembly.assemblyId;

          if (assembly.patch.hasSummaryUpdate) {
            session.contextSummary = assembly.patch.nextSummary;
          }
          var addedContextNotice = false;
          var emittedSummaryNotice = false;
          for (final notice in assembly.patch.notices) {
            final noticeText = switch (notice.type) {
              ContextNoticeType.summaryCompacted =>
                '已自动压缩早期上下文（覆盖 ${notice.coveredMessageCount} 条历史消息）',
              ContextNoticeType.truncated =>
                '已自动裁剪 ${notice.droppedMessageCount} 条早期消息以适配上下文预算',
              ContextNoticeType.summaryFailed => null,
            };
            if (noticeText != null) {
              if (notice.type == ContextNoticeType.summaryCompacted) {
                emittedSummaryNotice = true;
              }
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [TextContent(noticeText)],
                isSystemNotice: true,
              ));
              addedContextNotice = true;
            }
          }
          if (!emittedSummaryNotice &&
              assembly.patch.hasSummaryUpdate &&
              assembly.patch.nextSummary != null) {
            session.messages.add(ChatMessage(
              role: 'assistant',
              content: [
                TextContent(
                  '已自动压缩早期上下文（覆盖 ${assembly.patch.nextSummary!.coveredMessageCount} 条历史消息）',
                ),
              ],
              isSystemNotice: true,
            ));
            addedContextNotice = true;
          }
          if (assembly.patch.hasSummaryUpdate || addedContextNotice) {
            session.updatedAt = DateTime.now();
            await _storage.saveSession(session);
            _safeNotify();
          }

          eventStream = agent.run(
            messages: assembly.messages,
            systemPrompt: assembly.systemPrompt,
            maxIterations: _prefs.agentMaxIterations,
            sessionId: session.id,
            runAttemptId: runAttemptId,
            envVars: _prefs.envVars,
            memoryEnabled: _prefs.memoryEnabled,
            historyMessages: session.messages,
            workspaceRoot: workspaceRoot,
            contextTokenBudget: _prefs.contextTokenBudget,
            autoCompact: _prefs.autoCompact,
          );
        }

        // Track per-iteration assistant/tool messages cleanly.
        final currentTurnText = StringBuffer();
        final currentTurnReasoning = StringBuffer();
        final currentTurnToolUses = <ToolUseContent>[];
        final currentTurnToolResults = <ToolResultContent>[];
        var producedOutputInAttempt = false;
        var shouldFallbackNext = false;

        Future<void> flushAssistantAndTools() async {
          if (currentTurnText.isNotEmpty ||
              currentTurnReasoning.isNotEmpty ||
              currentTurnToolUses.isNotEmpty) {
            final blocks = <MessageContent>[
              if (currentTurnText.isNotEmpty || currentTurnReasoning.isNotEmpty)
                TextContent(
                  currentTurnText.toString(),
                  reasoningContent: currentTurnReasoning.isEmpty
                      ? null
                      : currentTurnReasoning.toString(),
                ),
              ...currentTurnToolUses,
            ];
            session.messages.add(ChatMessage(role: 'assistant', content: blocks));
            currentTurnText.clear();
            currentTurnReasoning.clear();
            currentTurnToolUses.clear();
          }
          if (currentTurnToolResults.isNotEmpty) {
            session.messages.add(ChatMessage(
              role: 'user',
              content: List<MessageContent>.from(currentTurnToolResults),
            ));
            currentTurnToolResults.clear();
          }
          session.updatedAt = DateTime.now();
          await _storage.saveSession(session);
        }

        void syncStreamingBuffers({bool notifyFull = false}) {
          if (_disposed || runToken != run.runToken) return;
          run.streamingText = currentTurnText.toString();
          run.streamingReasoning = currentTurnReasoning.toString();
          if (notifyFull) {
            _safeNotify();
            _notifyStreamingTick();
          } else if (session.id == _currentSessionId) {
            _notifyStreamingTick();
          }
        }

        try {
          await for (final event in eventStream) {
            if (_disposed || runToken != run.runToken) break;

            if (event is AgentThinking) {
              run.streamFlusher.cancel();
              run.status = AgentStatus.thinking;
              run.activeToolName = null;
              run.cancelLongToolTimer();
              _pushAgentNotificationProgress(
                session,
                run: run,
                runToken: runToken,
                status: 'thinking',
                previewText: '正在思考…',
              );
              if (run.phoneAutomationOverlayActive) {
                _updatePhoneAutomationOverlay(
                  session.id,
                  visible: true,
                  text: '正在分析当前界面…',
                );
              }
              _safeNotify();
            } else if (event is AgentStreamReset) {
              run.streamFlusher.cancel();
              currentTurnText.clear();
              currentTurnReasoning.clear();
              run.streamingText = '';
              run.streamingReasoning = '';
              _safeNotify();
              _notifyStreamingTick();
            } else if (event is AgentReasoningDelta) {
              final wasHidden = run.status != AgentStatus.streaming ||
                  (run.streamingText.isEmpty && run.streamingReasoning.isEmpty);
              currentTurnReasoning.write(event.text);
              run.status = AgentStatus.streaming;
              if (wasHidden) {
                run.streamFlusher.flushNow(
                  () => syncStreamingBuffers(notifyFull: true),
                );
              } else {
                run.streamFlusher.schedule(
                  delta: event.text,
                  flushOnBoundary: false,
                  flush: syncStreamingBuffers,
                );
              }
            } else if (event is AgentTextDelta) {
              producedOutputInAttempt = true;
              final wasHidden = run.status != AgentStatus.streaming ||
                  (run.streamingText.isEmpty && run.streamingReasoning.isEmpty);
              currentTurnText.write(event.text);
              run.status = AgentStatus.streaming;
              if (wasHidden) {
                run.streamFlusher.flushNow(
                  () => syncStreamingBuffers(notifyFull: true),
                );
                _pushAgentNotificationProgress(
                  session,
                  run: run,
                  runToken: runToken,
                  status: 'streaming',
                  previewText: run.streamingText,
                  throttle: true,
                );
              } else {
                run.streamFlusher.schedule(
                  delta: event.text,
                  flush: () {
                    syncStreamingBuffers();
                    _pushAgentNotificationProgress(
                      session,
                      run: run,
                      runToken: runToken,
                      status: 'streaming',
                      previewText: run.streamingText,
                      throttle: true,
                    );
                  },
                );
              }
            } else if (event is AgentToolStart) {
              run.streamFlusher.cancel();
              if (currentTurnText.isNotEmpty || currentTurnReasoning.isNotEmpty) {
                run.streamingText = currentTurnText.toString();
                run.streamingReasoning = currentTurnReasoning.toString();
              }
              producedOutputInAttempt = true;
              run.status = AgentStatus.tooling;
              run.activeToolName = event.toolName;
              run.cancelLongToolTimer();
              final nowToolStart = DateTime.now();
              run.activeToolStartedAt = nowToolStart;
              run.toolStartedAt[event.toolUseId] = nowToolStart;
              run.longToolTimer = Timer(_longCommandThreshold, () {
                if (_disposed || run.runToken != runToken) return;
                run.activeToolBackgrounded = true;
                _pushAgentNotificationProgress(
                  session,
                  run: run,
                  runToken: runToken,
                  status: 'tooling',
                  toolName: event.toolName,
                  previewText: '长任务后台持续运行：${event.toolName}',
                );
                _safeNotify();
              });
              currentTurnToolUses.add(ToolUseContent(
                id: event.toolUseId,
                name: event.toolName,
                input: event.input,
              ));
              final startTime =
                  session.inFlightAgentRun?.startedAt ?? DateTime.now();
              session.inFlightAgentRun = AgentRunRecoveryMarker(
                runAttemptId: runAttemptId,
                startedAt: startTime,
                updatedAt: DateTime.now(),
                phase: AgentRunRecoveryPhase.toolInFlight,
              );
              _pushAgentNotificationProgress(
                session,
                run: run,
                runToken: runToken,
                status: 'tooling',
                toolName: event.toolName,
                previewText:
                    _formatToolProgressPreview(event.toolName, event.input),
              );
              final overlayStep = _formatPhoneControlOverlayStep(
                event.toolName,
                event.input,
              );
              if (overlayStep != null && _prefs.allowAccessibilityUi) {
                run.phoneAutomationOverlayActive = true;
                _updatePhoneAutomationOverlay(
                  session.id,
                  visible: true,
                  text: overlayStep,
                );
              }
              _safeNotify();
            } else if (event is AgentToolDone) {
              run.cancelLongToolTimer();
              final startedAt = run.toolStartedAt.remove(event.toolUseId);
              final durationMs = event.durationMs ??
                  (startedAt != null
                      ? DateTime.now().difference(startedAt).inMilliseconds
                      : null);
              currentTurnToolResults.add(ToolResultContent(
                toolUseId: event.toolUseId,
                output: event.output,
                isError: event.isError,
                trust: event.metadata['trust']?.toString() ??
                    ToolResultTrust.trusted,
                durationMs: durationMs,
              ));
              run.activeToolName = null;
              _safeNotify();
            } else if (event is AgentIterationDone) {
              run.streamFlusher.cancel();
              await flushAssistantAndTools();
              run.streamingText = '';
              run.streamingReasoning = '';
              _safeNotify();
            } else if (event is AgentComplete) {
              run.streamFlusher.cancel();
              producedOutputInAttempt = true;
              run.cancelLongToolTimer();
              if (activeAssemblyId != null) {
                _contextManager.recordCompletion(
                  assemblyId: activeAssemblyId,
                  usage: event.usage,
                  hadToolCalls: event.hadToolCalls,
                );
                activeAssemblyId = null;
              }
              await flushAssistantAndTools();
              if (session.messages.isNotEmpty &&
                  session.messages.last.role == 'assistant') {
                final last = session.messages.last;
                completedAssistantText = last.textContent;
                session.messages[session.messages.length - 1] = ChatMessage(
                  role: last.role,
                  content: last.content,
                  timestamp: last.timestamp,
                  inputTokens: event.inputTokens,
                  outputTokens: event.outputTokens,
                  cacheReadInputTokens: event.usage?.cacheReadInputTokens,
                  cacheCreationInputTokens:
                      event.usage?.cacheCreationInputTokens,
                );
              }
              if (event.reachedMaxIterations) {
                session.messages.add(ChatMessage(
                  role: 'assistant',
                  content: [
                    TextContent(
                      '已达到单次最大工具执行轮数上限（${_prefs.agentMaxIterations} 轮），回复「继续」可接着执行，或在「设置 → 模型与 API」调高上限。',
                    ),
                  ],
                  isSystemNotice: true,
                ));
                session.updatedAt = DateTime.now();
                await _storage.saveSession(session);
              }
              run.status = AgentStatus.idle;
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              completedNormally = true;
              _safeNotify();
            } else if (event is AgentError) {
              run.streamFlusher.cancel();
              run.cancelLongToolTimer();
              var classified = ProviderErrorClassifier.classify(
                event.cause ?? event.message,
              );
              if (classified.kind == ProviderErrorKind.unknown &&
                  event.cause != null) {
                classified = ProviderErrorClassifier.classify(event.message);
              }
              if (hasNextFallback &&
                  !producedOutputInAttempt &&
                  _isFallbackEligibleError(classified.kind)) {
                final nextModel = modelCandidates[candidateIdx + 1];
                session.messages.add(ChatMessage(
                  role: 'assistant',
                  content: [
                    TextContent(
                      '主模型 $activeModel 暂不可用（${classified.message}），已自动切换备用模型 $nextModel 继续',
                    ),
                  ],
                  isSystemNotice: true,
                ));
                session.updatedAt = DateTime.now();
                await _storage.saveSession(session);
                run.streamingText = '';
                run.streamingReasoning = '';
                run.activeToolName = null;
                run.status = AgentStatus.thinking;
                _safeNotify();
                shouldFallbackNext = true;
                break;
              }

              await flushAssistantAndTools();
              if (isCodexCli && session.codexThreadId != null) {
                final lower = event.message.toLowerCase();
                if (lower.contains('not found') ||
                    lower.contains('no rollout') ||
                    lower.contains('invalid thread')) {
                  session.codexThreadId = null;
                }
              }
              final hint = classified.retryHint;
              final friendly = classified.kind == ProviderErrorKind.unknown
                  ? event.message
                  : (hint != null && hint.isNotEmpty
                      ? '${classified.message}（$hint）'
                      : classified.message);
              run.errorMessage = friendly;
              run.status = AgentStatus.error;
              hadError = true;
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [TextContent('⚠️ $friendly')],
                isSystemNotice: true,
              ));
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              _safeNotify();
            }
          }
        } catch (e) {
          if (!_disposed && runToken == run.runToken) {
            final classified = ProviderErrorClassifier.classify(e);
            if (hasNextFallback &&
                !producedOutputInAttempt &&
                _isFallbackEligibleError(classified.kind)) {
              final nextModel = modelCandidates[candidateIdx + 1];
              session.messages.add(ChatMessage(
                role: 'assistant',
                content: [
                  TextContent(
                    '主模型 $activeModel 暂不可用（${classified.message}），已自动切换备用模型 $nextModel 继续',
                  ),
                ],
                isSystemNotice: true,
              ));
              session.updatedAt = DateTime.now();
              await _storage.saveSession(session);
              run.streamingText = '';
              run.streamingReasoning = '';
              run.activeToolName = null;
              run.status = AgentStatus.thinking;
              _safeNotify();
              shouldFallbackNext = true;
            } else {
              final hint = classified.retryHint;
              run.errorMessage = hint != null && hint.isNotEmpty
                  ? '${classified.message}（$hint）'
                  : classified.message;
              run.status = AgentStatus.error;
              hadError = true;
              _safeNotify();
            }
          }
        } finally {
          if (activeAssemblyId != null) {
            _contextManager.discardCompletion(activeAssemblyId);
            activeAssemblyId = null;
          }
          run.activeLlm?.dispose();
          run.activeLlm = null;
          run.activeAgent = null;
        }

        if (!shouldFallbackNext) {
          break;
        }
      }
    } finally {
      run.streamFlusher.cancel();
      run.cancelLongToolTimer();
      final isCurrentRun = runToken == run.runToken;
      if (isCurrentRun) {
        session.inFlightAgentRun = null;
        await _storage.saveSession(session);
        run.activeAgent = null;
        run.activeLlm = null;
        run.activeCodexRunner = null;
        run.lastNotificationStatusKey = null;
        run.lastNotificationProgressAt = null;
        if (run.status != AgentStatus.error) {
          run.status = AgentStatus.idle;
        }
        _safeNotify();
      }
      try {
        await NativeBridge.stopAgentServiceForSession(session.id);
      } catch (_) {}
      await codexBridge?.close();
      await tools.dispose();

      final willRunQueuedFollowUp = completedNormally &&
          !_disposed &&
          isCurrentRun &&
          ((_queuedMessages[session.id]?.trim().isNotEmpty ?? false) ||
              (_queuedAttachments[session.id]?.isNotEmpty ?? false));

      if (completedNormally && !_disposed && isCurrentRun) {
        unawaited(_maybeGenerateAuxTitle(
          session,
          profile: profile,
          baseUrl: baseUrl,
          apiFormat: apiFormat,
        ));
        if (!willRunQueuedFollowUp) {
          unawaited(_maybeGenerateFollowUpSuggestions(
            session,
            profile: profile,
            baseUrl: baseUrl,
            apiFormat: apiFormat,
            activeModel: primaryModel,
            runToken: runToken,
          ));
        }
        final spokenText = completedAssistantText;
        if (voiceConversationMode &&
            !_isAppInBackground &&
            _currentSessionId == session.id &&
            spokenText != null &&
            spokenText.trim().isNotEmpty) {
          unawaited(speakAssistantText(spokenText));
        }
      }

      if (run.phoneAutomationOverlayActive) {
        run.phoneAutomationOverlayActive = false;
        _updatePhoneAutomationOverlay(session.id, visible: false);
      }
      if (!willRunQueuedFollowUp &&
          !_disposed &&
          isCurrentRun &&
          (completedNormally || hadError)) {
        final preview = hadError
            ? '任务出错：${run.errorMessage ?? '请打开应用查看详情'}'
            : _latestAssistantCompletionPreview(session);
        await _notifyBackgroundTaskFinished(
          session,
          preview: preview,
          isError: hadError,
        );
      }
      if (willRunQueuedFollowUp) {
        final nextQueued = _queuedMessages.remove(session.id);
        final nextAttachments = _queuedAttachments.remove(session.id);
        if ((nextQueued != null && nextQueued.trim().isNotEmpty) ||
            (nextAttachments != null && nextAttachments.isNotEmpty)) {
          unawaited(sendMessage(
            nextQueued ?? '',
            attachments: nextAttachments,
            sessionId: session.id,
          ));
        }
      }
    }
  }

  /// Builds API messages safe for switching mid-session between Codex CLI and
  /// direct HTTP providers (DeepSeek / OpenAI / Anthropic).
  ///
  /// Codex-only synthetic tool calls (`codex_*`) are not declared in standard
  /// provider tool schemas and can trigger HTTP 400 errors on strict gateways;
  /// here they are folded into compact assistant text notes while preserving
  /// the original UI tool cards intact in [ChatSession.messages].
  String _buildCodexPrompt(ChatSession session) {
    final textMessages = session.messages
        .where((m) =>
            !m.isSystemNotice &&
            !m.hasAssistantError &&
            m.textContent.trim().isNotEmpty)
        .toList();
    if (textMessages.isEmpty) return '';
    final latest = textMessages.last.textContent.trim();
    // When resuming an existing Codex thread, or on the very first turn, pass
    // the latest user prompt directly without duplicating history.
    if (session.codexThreadId != null || textMessages.length <= 1) {
      return latest;
    }
    // Switching from another model into Codex CLI mid-session: include recent
    // turns as compact context so the new Codex thread has continuity.
    final prior = textMessages.sublist(0, textMessages.length - 1);
    final recent =
        prior.length > 8 ? prior.sublist(prior.length - 8) : prior;
    final buf = StringBuffer('[Previous conversation context]\n');
    for (final m in recent) {
      final role = m.role == 'user' ? 'User' : 'Assistant';
      buf.writeln('$role: ${m.textContent.trim()}');
    }
    buf
      ..writeln()
      ..writeln('[Current user request]')
      ..write(latest);
    return buf.toString();
  }

}
