part of 'chat_provider.dart';

String _stripMarkdownForSpeech(String raw) {
  var text = raw.replaceAll(RegExp(r'```[\s\S]*?```'), '（代码略）');
  text = text.replaceAllMapped(
    RegExp(r'\[([^\]]+)\]\([^)]+\)'),
    (m) => m.group(1) ?? '',
  );
  text = text.replaceAll(RegExp(r'https?://\S+'), '');
  text = text.replaceAll(RegExp(r'`([^`]+)`'), r'$1');
  text = text.replaceAll(RegExp(r'^[#>\-\*\+\s]+', multiLine: true), '');
  text = text.replaceAll(RegExp(r'[\*_~]+'), '');
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.length > 1800) {
    return '${text.substring(0, 1800)}。后续内容略。';
  }
  return text;
}

List<String> _parseFollowUpSuggestions(String raw) {
  var trimmed = raw.trim();
  if (trimmed.isEmpty) return const [];
  // Unwrap accidental Markdown code fences (e.g. ```json ["..."] ```).
  final fenceMatch =
      RegExp(r'^```[a-zA-Z0-9_-]*\s*\n?([\s\S]*?)\n?```$').firstMatch(trimmed);
  if (fenceMatch != null) {
    trimmed = (fenceMatch.group(1) ?? '').trim();
  }
  if (trimmed.isEmpty) return const [];

  final seen = <String>{};
  final out = <String>[];

  // Also tolerate JSON string arrays like ["继续处理下一条"].
  Iterable<String> candidates;
  if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        candidates = decoded.map((e) => e.toString());
      } else {
        candidates = trimmed.split('\n');
      }
    } catch (_) {
      candidates = trimmed.split('\n');
    }
  } else {
    candidates = trimmed.split('\n');
  }

  for (final line in candidates) {
    var cleaned = line
        .replaceAll(RegExp(r'^[\s\-*•·✦✨\d.)、]+'), '')
        .replaceFirst(
          RegExp(r'^(?:建议回复|回复建议|建议|追问|下一步)\s*[:：]\s*'),
          '',
        )
        .replaceAll(RegExp(r'^["「『《`]+|["」』》`]+$'), '')
        .replaceAll(RegExp(r'[。！？.!?;；]+$'), '')
        .trim();
    if (cleaned.length < 2 || cleaned.length > 36) continue;
    if (cleaned.toLowerCase() == 'none' ||
        cleaned.toLowerCase() == 'null' ||
        cleaned == '无' ||
        cleaned == '暂无') {
      continue;
    }
    if (seen.add(cleaned)) {
      out.add(cleaned);
      if (out.length >= 2) break;
    }
  }
  return out;
}

/// Zero-cost contextual fallback when an auxiliary HTTP suggestion call is
/// unavailable or returns empty (e.g. offline/OAuth-only Codex CLI or
/// non-chat proxy). Stays quietly empty on trivial greetings rather than
/// emitting generic canned filler.
List<String> _extractHeuristicFollowUpSuggestions({
  required String lastUserText,
  required String lastAssistantText,
}) {
  final reply = lastAssistantText.trim();
  if (reply.isEmpty) return const [];

  // 1) Explicit confirmation/approval request or proactive offer from assistant.
  if (RegExp(
    r'(?:请确认|是否继续|是否执行|需要我.*吗|要我.*吗|确认后|可以开始吗|是否要|确认一下|如果你想|需要的话我可以|如需要我可以)',
  ).hasMatch(reply)) {
    return const ['确认，继续执行'];
  }

  final tail = reply.length > 480 ? reply.substring(reply.length - 480) : reply;

  // 2) Assistant asks user to pick among listed items.
  if (RegExp(r'(?:哪一个|哪些|哪项|想先看哪|告诉我.*查哪)').hasMatch(tail)) {
    return const ['先看第一个的详情'];
  }

  // 3) Extract a concrete short numbered/bulleted next step if listed near the end.
  if (RegExp(r'(?:接下来|下一步|你可以|建议|还可以|可选)').hasMatch(tail)) {
    final optionMatches = RegExp(
      r'^(?:[-*•]|\d+[.)、])\s*\*{0,2}([^\n：:（(]{3,18})',
      multiLine: true,
    ).allMatches(tail);
    for (final m in optionMatches) {
      final item = (m.group(1) ?? '')
          .replaceAll(RegExp(r'[*`]+'), '')
          .replaceAll(RegExp(r'[。！？.!?;；]+$'), '')
          .trim();
      if (item.length >= 3 && item.length <= 18) {
        return [item];
      }
    }
  }

  // 4) Failure / error diagnosis follow-up.
  if (RegExp(r'(?:失败|报错|出错|Exception|Error:|failed)').hasMatch(tail)) {
    return const ['帮我定位并修复这个问题'];
  }

  // 5) Substantial code or multi-item list reply -> concise contextual next action.
  if (reply.length >= 80 && reply.contains('```')) {
    return const ['解释关键改动并帮我验证'];
  }
  final listItemCount = RegExp(
    r'^\s*(?:[-*•]|\d+[.)、])\s+\S',
    multiLine: true,
  ).allMatches(reply).length;
  if (reply.length >= 90 && listItemCount >= 3) {
    return const ['帮我按重点整理成精简摘要'];
  }

  return const [];
}


mixin _ChatProviderAuxMixin on _ChatProviderBase {
  /// Speaks assistant reply prose aloud via Android's built-in offline TTS.
  @override
  Future<bool> speakAssistantText(String markdown) async {
    final cleaned = _stripMarkdownForSpeech(markdown);
    if (cleaned.isEmpty || _disposed) return false;
    _speakingTimer?.cancel();
    _speakingTimer = null;
    _isSpeaking = true;
    _safeNotify();

    var started = false;
    try {
      started = await NativeBridge.speakText(cleaned);
    } catch (_) {
      started = false;
    }
    if (_disposed) return false;
    if (!started) {
      _isSpeaking = false;
      _safeNotify();
      return false;
    }
    final estimatedMs = (cleaned.length * 165 + 2200).clamp(3000, 90000);
    _speakingTimer = Timer(Duration(milliseconds: estimatedMs), () {
      if (_disposed) return;
      _isSpeaking = false;
      _speakingTimer = null;
      _safeNotify();
    });
    return true;
  }

  /// Stops active offline TTS playback immediately.
  @override
  Future<void> stopSpeaking() async {
    _speakingTimer?.cancel();
    _speakingTimer = null;
    final wasSpeaking = _isSpeaking;
    _isSpeaking = false;
    if (wasSpeaking) _safeNotify();
    try {
      await NativeBridge.stopSpeaking();
    } catch (_) {}
  }



  // ── Context Breakdown & Native Offline TTS ──────────────────────

  /// Computes an estimated context composition breakdown plus actual last-turn
  /// token & Prompt Cache usage for [session] (or [currentSession]).
  ContextBreakdown estimateContextBreakdown([ChatSession? session]) {
    final target = session ?? currentSession;
    final systemPrompt = (target?.systemPrompt?.trim().isNotEmpty == true)
        ? target!.systemPrompt!
        : (_prefs.systemPrompt?.trim().isNotEmpty == true
            ? _prefs.systemPrompt!
            : AppConstants.defaultSystemPrompt);
    final systemPromptTokens = _tokenEstimator.estimateText(systemPrompt);

    final skillsCatalog = _skillService.buildSkillCatalogPrompt();
    final skillsCatalogTokens = skillsCatalog.isEmpty
        ? 0
        : _tokenEstimator.estimateText(skillsCatalog);

    final tools = ToolRegistry.withDefaults(
      prefs: _prefs,
      skillService: _skillService,
      browserService: _browserService,
    );
    final toolDefsJson = jsonEncode(
      tools
          .getToolDefinitions()
          .map((t) => {
                'name': t.name,
                'description': t.description,
                'input_schema': t.inputSchema,
              })
          .toList(),
    );
    final toolDefinitionsTokens = _tokenEstimator.estimateText(toolDefsJson);

    var conversationTokens = 0;
    var toolResultsTokens = 0;
    int? lastInputTokens;
    int? lastOutputTokens;
    int? lastCacheReadTokens;
    int? lastCacheCreationTokens;

    if (target != null) {
      final summaryText = target.contextSummary?.text ?? '';
      if (summaryText.trim().isNotEmpty) {
        conversationTokens += _tokenEstimator.estimateText(summaryText);
      }
      for (final msg in target.messages) {
        if (msg.isSystemNotice || msg.hasAssistantError) continue;
        if (msg.role == 'assistant' &&
            (msg.inputTokens != null ||
                msg.outputTokens != null ||
                msg.cacheReadInputTokens != null)) {
          lastInputTokens = msg.inputTokens;
          lastOutputTokens = msg.outputTokens;
          lastCacheReadTokens = msg.cacheReadInputTokens;
          lastCacheCreationTokens = msg.cacheCreationInputTokens;
        }
        for (final block in msg.content) {
          if (block is TextContent) {
            conversationTokens += _tokenEstimator.estimateText(block.text);
            if (block.reasoningContent != null &&
                block.reasoningContent!.isNotEmpty) {
              conversationTokens +=
                  _tokenEstimator.estimateText(block.reasoningContent!);
            }
          } else if (block is ToolUseContent) {
            conversationTokens += _tokenEstimator.estimateText(
              '${block.name} ${jsonEncode(block.input)}',
            );
          } else if (block is ToolResultContent) {
            toolResultsTokens += _tokenEstimator.estimateText(block.output);
          } else if (block is ImageContent) {
            conversationTokens += 256;
          }
        }
      }
    }

    return ContextBreakdown(
      systemPromptTokens: systemPromptTokens,
      skillsCatalogTokens: skillsCatalogTokens,
      toolDefinitionsTokens: toolDefinitionsTokens,
      conversationTokens: conversationTokens,
      toolResultsTokens: toolResultsTokens,
      budgetTokens: _prefs.contextTokenBudget,
      lastInputTokens: lastInputTokens,
      lastOutputTokens: lastOutputTokens,
      lastCacheReadTokens: lastCacheReadTokens,
      lastCacheCreationTokens: lastCacheCreationTokens,
    );
  }

  /// Strips Markdown formatting and fenced code blocks so offline Android TTS
  /// reads natural prose cleanly without spelling out syntax tokens.
  // ── Drafts & Attachments ────────────────────────────────────────

  String draftForSession(String? sessionId) =>
      sessionId == null ? '' : (_drafts[sessionId] ?? '');

  @override
  Future<void> saveDraft(String sessionId, String text) async {
    if (text.trim().isEmpty) {
      _drafts.remove(sessionId);
      await _draftStore.remove(sessionId);
    } else {
      _drafts[sessionId] = text;
      await _draftStore.save(sessionId, text);
    }
  }

  /// Appends external text (such as a workspace file reference or Android share
  /// intent payload) to the session's draft and bumps [composerDraftRevision]
  /// so an active [ChatScreen] immediately reflects the change in its input.
  @override
  Future<void> appendToCurrentDraft(
    String text, {
    String? sessionId,
  }) async {
    final trimmed = text.trim();
    final sid = sessionId ?? currentSession?.id;
    if (trimmed.isEmpty || sid == null) return;
    final existing = draftForSession(sid);
    final combined = existing.trim().isEmpty ? trimmed : '$existing\n$trimmed';
    await saveDraft(sid, combined);
    _composerDraftRevision++;
    _safeNotify();
  }

  Future<void> clearAllDrafts() async {
    _drafts.clear();
    await _draftStore.clear();
    _composerDraftRevision++;
    _safeNotify();
  }

  @override
  void addAttachments(
    List<PreparedAttachment> attachments, {
    String? sessionId,
  }) {
    if (attachments.isEmpty) return;
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    final existing = _pendingAttachmentsBySession[sid] ?? const [];
    _pendingAttachmentsBySession[sid] = [...existing, ...attachments];
    _safeNotify();
  }

  void removeAttachmentAt(int index, {String? sessionId}) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    final existing = _pendingAttachmentsBySession[sid];
    if (existing == null || index < 0 || index >= existing.length) return;
    final next = List<PreparedAttachment>.from(existing)..removeAt(index);
    if (next.isEmpty) {
      _pendingAttachmentsBySession.remove(sid);
    } else {
      _pendingAttachmentsBySession[sid] = next;
    }
    _safeNotify();
  }

  void clearAttachments({String? sessionId}) {
    final sid = sessionId ?? _currentSessionId;
    if (sid == null) return;
    if (_pendingAttachmentsBySession.remove(sid) != null) {
      _safeNotify();
    }
  }


  @override
  Future<void> _maybeGenerateAuxTitle(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
  }) async {
    if (_disposed || session.userRenamed) return;
    final auxModel = _prefs.auxModel?.trim();
    if (auxModel == null || auxModel.isEmpty) return;
    final isCodex = profile.apiFormat == ProviderProfile.codexCliFormat;
    if (isCodex && baseUrl.trim().isEmpty) return;
    if (profile.apiKey.trim().isEmpty) return;

    final userMessages = session.messages
        .where((m) =>
            m.role == 'user' && !m.content.any((c) => c is ToolResultContent))
        .toList();
    if (userMessages.length != 1) return;
    final firstUser = userMessages.first.textContent.trim();
    if (firstUser.isEmpty) return;

    String firstAssistant = '';
    for (final m in session.messages.reversed) {
      if (m.role == 'assistant' && !m.isSystemNotice) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) {
          firstAssistant = t;
          break;
        }
      }
    }
    if (firstAssistant.isEmpty) return;

    final clippedUser =
        firstUser.length > 260 ? firstUser.substring(0, 260) : firstUser;
    final clippedReply = firstAssistant.length > 260
        ? firstAssistant.substring(0, 260)
        : firstAssistant;

    final effectiveFormat = isCodex ? ApiFormat.openai : apiFormat;
    final auxMaxTokens =
        CapabilityRegistry.isReasoningModelId(auxModel) ? 1024 : 256;
    final auxLlm = _llmFactory(LlmConfig(
      apiKey: profile.apiKey,
      baseUrl: baseUrl,
      model: auxModel,
      format: effectiveFormat,
      maxTokens: auxMaxTokens,
      thinkingBudget: 0,
    ));
    try {
      final response = await auxLlm.chat(
        system:
            '请根据下面的问答生成一个简短准确的会话标题：不超过14个字，只返回标题本身，不要加引号、书名号、标点或前缀。',
        messages: [
          {
            'role': 'user',
            'content': '用户：$clippedUser\n助手：$clippedReply',
          },
        ],
        tools: const [],
      );
      if (_disposed || session.userRenamed) return;
      final rawTitle = response.content
          .where((b) => b.type == 'text' && b.text != null)
          .map((b) => b.text!)
          .join(' ')
          .trim();
      final cleaned = rawTitle
          .replaceAll(RegExp(r'[\r\n]+'), ' ')
          .replaceAll(RegExp(r'^["「『《\s]+|["」』》\s。！？.!?:：]+$'), '')
          .trim();
      if (cleaned.isEmpty) return;
      session.title =
          cleaned.length > 24 ? '${cleaned.substring(0, 23)}…' : cleaned;
      session.updatedAt = DateTime.now();
      await _storage.saveSession(session);
      _safeNotify();
    } catch (_) {
      // Auxiliary titling is strictly best-effort and must never interrupt chat.
    } finally {
      auxLlm.dispose();
    }
  }

  /// Cleans LLM output into at most 2 concise, concrete next-turn suggestions.
  @override
  Future<void> _maybeGenerateFollowUpSuggestions(
    ChatSession session, {
    required ProviderProfile profile,
    required String baseUrl,
    required ApiFormat apiFormat,
    required String activeModel,
    required int runToken,
  }) async {
    if (_disposed) return;

    // Extract latest user + assistant turn for concise contextual prediction.
    String lastUser = '';
    String lastAssistant = '';
    for (final m in session.messages.reversed) {
      if (lastAssistant.isEmpty && m.role == 'assistant' && !m.isSystemNotice) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) lastAssistant = t;
      } else if (lastUser.isEmpty &&
          m.role == 'user' &&
          !m.content.any((c) => c is ToolResultContent)) {
        final t = m.textContent.trim();
        if (t.isNotEmpty) lastUser = t;
      }
      if (lastUser.isNotEmpty && lastAssistant.isNotEmpty) break;
    }
    if (lastAssistant.isEmpty) return;

    List<String> suggestions = const [];
    final factory = _suggestionLlmFactory;
    final auxModel = _prefs.auxModel?.trim();
    final targetModel =
        (auxModel != null && auxModel.isNotEmpty) ? auxModel : activeModel;
    final isCodex = profile.apiFormat == ProviderProfile.codexCliFormat;
    final canCallHttp = factory != null &&
        profile.apiKey.trim().isNotEmpty &&
        targetModel.trim().isNotEmpty &&
        (!isCodex || baseUrl.trim().isNotEmpty);

    if (canCallHttp) {
      final clippedUser = lastUser.length > 260
          ? lastUser.substring(0, 260)
          : lastUser;
      final clippedReply = lastAssistant.length > 600
          ? lastAssistant.substring(lastAssistant.length - 600)
          : lastAssistant;
      final effectiveFormat = isCodex ? ApiFormat.openai : apiFormat;
      // Omit `temperature` and give generous `maxTokens` so reasoning models
      // (gpt-5 / o3 / o4-mini / proxy-prefixed gateways) neither HTTP-400 on
      // temperature nor starve visible output under internal reasoning tokens.
      final suggestionLlm = factory(LlmConfig(
        apiKey: profile.apiKey,
        baseUrl: baseUrl,
        model: targetModel,
        format: effectiveFormat,
        maxTokens: 512,
        thinkingBudget: 0,
      ));
      try {
        final response = await suggestionLlm
            .chat(
              system:
                  '你是用户的快捷输入建议助手。根据最近一轮对话，预测用户下一步最可能直接发给助手的 1 条最贴合场景的简短指令（最多 2 条）。要求：1) 必须紧扣上下文具体内容（如待确认动作、继续下一项任务、筛选/追问某项或验证结果），禁止空泛套话；2) 每条 4~20 个字，与用户语言一致；3) 每行一条，不要编号、引号、前缀、代码块或解释；4) 仅在纯寒暄无后续时留空。',
              messages: [
                {
                  'role': 'user',
                  'content': '用户：$clippedUser\n助手：$clippedReply',
                },
              ],
              tools: const [],
            )
            .timeout(const Duration(seconds: 18));
        final rawText = response.content
            .where((b) => b.type == 'text' && b.text != null)
            .map((b) => b.text!)
            .join('\n');
        suggestions = _parseFollowUpSuggestions(rawText);
        if (suggestions.isEmpty) {
          NativeBridge.logDiagnostic(
            'followup_suggest_empty model=$targetModel rawLen=${rawText.length}',
          );
        }
      } catch (e) {
        final safeErr = _redactNotificationText(
          e.toString(),
          _secretValuesForRedaction(),
          maxLength: 180,
        );
        NativeBridge.logDiagnostic(
          'followup_suggest_err model=$targetModel err=$safeErr',
        );
      } finally {
        suggestionLlm.dispose();
      }
    }

    if (suggestions.isEmpty) {
      suggestions = _extractHeuristicFollowUpSuggestions(
        lastUserText: lastUser,
        lastAssistantText: lastAssistant,
      );
    }

    if (_disposed) return;
    final run = _existingRunState(session.id);
    if (run == null || run.runToken != runToken || run.isRunning) return;
    if (suggestions.isEmpty) return;

    _followUpSuggestions[session.id] = suggestions;
    _safeNotify();
  }

}
