import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../app.dart';
import '../models/chat_models.dart';
import '../providers/chat_provider.dart';
import '../services/browser_service.dart';
import '../services/chat_export_service.dart';
import '../services/codex_cli_service.dart';
import '../services/file_attachment_service.dart';
import '../services/llm_service.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/tools/tool_policy.dart';
import '../widgets/agent_status_bar.dart';
import '../widgets/claw_brand_mark.dart';
import '../widgets/pasted_text_blocks.dart';
import '../widgets/reasoning_text_panel.dart';
import '../widgets/smooth_popup_menu.dart';
import '../widgets/streaming_text.dart';
import '../widgets/tool_call_card.dart';
import 'browser_screen.dart';
import 'chat_sessions_screen.dart';
import 'full_response_screen.dart';
import 'model_api_settings_screen.dart';
import 'settings_screen.dart';
import 'terminal_screen.dart';
import 'workspace_browser_screen.dart';

/// Minimalist pocket-agent Chat screen inspired by OpenMinis.
class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    this.showDrawerButton = true,
    this.isSidebarCollapsed = false,
    this.onToggleSidebar,
  });

  final bool showDrawerButton;
  final bool isSidebarCollapsed;
  final VoidCallback? onToggleSidebar;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  static const _uuid = Uuid();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  bool _closingDrawerForDualPane = false;
  bool _resettingHiddenDrawer = false;
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();
  final _inputFocus = FocusNode();
  final _composerTick = ValueNotifier<int>(0);
  String? _loadedDraftSessionId;
  int _loadedDraftRevision = -1;
  bool _syncingInputController = false;
  bool _recordingVoice = false;
  bool _transcribingVoice = false;
  bool _listeningSystemSpeech = false;
  bool _checkedQuarantine = false;
  String? _voiceOperationId;
  final Map<int, GlobalKey> _messageKeys = {};
  String? _messageKeysSessionId;
  bool _userScrolledUp = false;
  bool _showScrollToBottomButton = false;
  bool _streamingScrollScheduled = false;

  @override
  void initState() {
    super.initState();
    _inputController.addListener(_onInputChanged);
    _inputFocus.addListener(_onInputChanged);
  }

  @override
  void didUpdateWidget(covariant ChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showDrawerButton && !widget.showDrawerButton) {
      if (_scaffoldKey.currentState?.isDrawerOpen ?? false) {
        _closingDrawerForDualPane = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _scaffoldKey.currentState?.closeDrawer();
          if (_closingDrawerForDualPane) {
            setState(() => _closingDrawerForDualPane = false);
          }
        });
      }
    } else if (!oldWidget.showDrawerButton && widget.showDrawerButton) {
      _closingDrawerForDualPane = false;
    }
  }

  /// Closes and resets the drawer offstage after an opaque pushed route has
  /// finished animating in, avoiding both a mid-push flash of [ChatScreen] and
  /// a frozen reverse-fling animation under Flutter's offstage [TickerMode].
  void _dismissDrawerSilently() {
    if (!mounted) return;
    final scaffold = _scaffoldKey.currentState;
    if (scaffold == null || !scaffold.isDrawerOpen) return;
    scaffold.closeDrawer();
    setState(() => _resettingHiddenDrawer = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_resettingHiddenDrawer) return;
      setState(() => _resettingHiddenDrawer = false);
    });
  }

  void _onInputChanged() {
    if (_syncingInputController) return;
    if (mounted) _composerTick.value++;
  }

  @override
  void dispose() {
    _inputController.removeListener(_onInputChanged);
    _inputFocus.removeListener(_onInputChanged);
    final activeVoiceOp = _voiceOperationId;
    if (activeVoiceOp != null) {
      NativeBridge.stopRecording(activeVoiceOp).catchError((_) => null);
    }
    if (_listeningSystemSpeech) {
      NativeBridge.cancelSpeechRecognition().catchError((_) => false);
    }
    _composerTick.dispose();
    _inputController.dispose();
    _scrollController.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _appendVoiceText(ChatProvider provider, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final existing = _inputController.text;
    final next = existing.trim().isEmpty ? trimmed : '$existing $trimmed';
    _inputController.text = next;
    _inputController.selection = TextSelection.collapsed(offset: next.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, next);
    }
    if (provider.voiceConversationMode && !provider.isRunning) {
      unawaited(_send(provider));
      return;
    }
    _inputFocus.requestFocus();
  }

  void _openPreviewTarget(ReplyPreviewTarget target) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => target.isLocalHtml
            ? BrowserScreen(initialWorkspaceHtmlPath: target.target)
            : BrowserScreen(initialUrl: target.target),
      ),
    );
  }

  void _openInAppUrl(String url) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => BrowserScreen(initialUrl: url)),
    );
  }

  GlobalKey _messageKeyFor(String? sessionId, int originalIndex) {
    if (_messageKeysSessionId != sessionId) {
      _messageKeys.clear();
      _messageKeysSessionId = sessionId;
    }
    return _messageKeys.putIfAbsent(originalIndex, GlobalKey.new);
  }

  void _jumpToMessageIndex(ChatSession session, int originalIndex) {
    final key = _messageKeys[originalIndex];
    final existingCtx = key?.currentContext;
    if (existingCtx != null) {
      Scrollable.ensureVisible(
        existingCtx,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
        alignment: 0.1,
      );
      return;
    }
    if (!_scrollController.hasClients) return;
    final visibleIndices = <int>[];
    for (var i = 0; i < session.messages.length; i++) {
      final m = session.messages[i];
      if (m.role == 'user' &&
          m.content.isNotEmpty &&
          m.content.every((c) => c is ToolResultContent)) {
        continue;
      }
      visibleIndices.add(i);
    }
    final pos = visibleIndices.indexOf(originalIndex);
    if (pos < 0 || visibleIndices.isEmpty) return;
    final ratio = pos / math.max(1, visibleIndices.length - 1);
    final targetOffset =
        (_scrollController.position.maxScrollExtent * ratio).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController
        .animateTo(
          targetOffset,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        )
        .then((_) {
      if (!mounted) return;
      final ctx = _messageKeys[originalIndex]?.currentContext;
      if (ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          alignment: 0.1,
        );
      }
    });
  }

  Future<void> _openMessageOutlineSheet(
    ChatProvider provider,
    ChatSession session,
  ) async {
    final selectedIndex = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _MessageOutlineSheet(session: session),
    );
    if (selectedIndex == null || !mounted) return;
    _jumpToMessageIndex(session, selectedIndex);
  }

  Future<void> _exportSessionMarkdown(
    ChatProvider provider,
    ChatSession session,
  ) async {
    final workspace = provider.workspaceForSession(session);
    final markdown = ChatExportService.formatSessionMarkdown(
      session,
      workspaceName: workspace.name,
    );
    await Clipboard.setData(ClipboardData(text: markdown));
    String? savedPath;
    try {
      savedPath = await ChatExportService.saveSessionMarkdownToWorkspace(
        session,
        workspaceRootPath: workspace.rootPath,
        workspaceName: workspace.name,
      );
    } catch (_) {
      // Clipboard export still succeeded even if rootfs write is unavailable.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          savedPath != null
              ? '已导出 Markdown 并复制到剪贴板：$savedPath'
              : '已复制对话 Markdown 到剪贴板',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// Fills a contextual AI follow-up suggestion into the composer so the user
  /// can send immediately or tweak a word before sending.
  void _applyFollowUpSuggestion(ChatProvider provider, String suggestion) {
    final trimmed = suggestion.trim();
    if (trimmed.isEmpty) return;
    _inputController.text = trimmed;
    _inputController.selection = TextSelection.collapsed(offset: trimmed.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, trimmed);
    }
    provider.dismissFollowUpSuggestion();
    _inputFocus.requestFocus();
  }

  Future<void> _forkFromMessage(
    ChatProvider provider,
    String sessionId,
    int messageIndex,
  ) async {
    final forked = await provider.forkSessionFromMessage(
      sessionId,
      messageIndex,
    );
    if (!mounted || forked == null) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已创建分支「${forked.title}」，原会话保持不变'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _showSttSetupHint(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: '去配置',
          onPressed: () {
            if (!mounted) return;
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const ModelApiSettingsScreen(),
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _toggleVoiceInput(ChatProvider provider) async {
    if (_transcribingVoice) return;
    if (_listeningSystemSpeech) {
      await NativeBridge.stopSpeechRecognition();
      return;
    }
    if (_recordingVoice) {
      final opId = _voiceOperationId;
      _voiceOperationId = null;
      setState(() {
        _recordingVoice = false;
        _transcribingVoice = true;
      });
      try {
        final path = opId == null ? null : await NativeBridge.stopRecording(opId);
        if (path == null || path.isEmpty) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('未获取到有效录音，请重试')),
            );
          }
          return;
        }
        final result = await provider.transcribeRecordedAudioFile(path);
        if (!mounted) return;
        final text = result.text.trim();
        if (text.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('未识别到语音内容')),
          );
          return;
        }
        _appendVoiceText(provider, text);
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('语音转写失败：$e')),
        );
      } finally {
        if (mounted) setState(() => _transcribingVoice = false);
      }
      return;
    }

    // 1) Configured STT model -> high-accuracy recording + API transcription.
    if (provider.prefs.sttModel.isNotEmpty) {
      final granted = await NativeBridge.hasAudioPermission();
      if (!granted) {
        await NativeBridge.requestAudioPermission();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请允许麦克风权限后再次点击开始录音')),
        );
        return;
      }
      final opId = _uuid.v4();
      try {
        await NativeBridge.startRecording(opId);
        if (!mounted) return;
        setState(() {
          _recordingVoice = true;
          _voiceOperationId = opId;
        });
      } catch (e) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('无法启动录音：$e')),
        );
      }
      return;
    }

    // 2) No STT model configured -> fall back to Android system speech recognition.
    setState(() => _listeningSystemSpeech = true);
    try {
      final recognized =
          (await NativeBridge.startSpeechRecognition(language: 'zh-CN') ?? '')
              .trim();
      if (!mounted) return;
      if (recognized.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未识别到语音内容')),
        );
        return;
      }
      _appendVoiceText(provider, recognized);
    } on PlatformException catch (e) {
      if (!mounted) return;
      if (e.code == 'AUDIO_PERMISSION_REQUIRED') {
        await NativeBridge.requestAudioPermission();
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('请允许麦克风权限后再次点击语音输入')),
        );
      } else if (e.code == 'SPEECH_UNAVAILABLE') {
        _showSttSetupHint(
          '当前系统未提供语音识别服务，可在「模型与 API」配置语音转写模型（如 whisper-1）',
        );
      } else if (e.code != 'SPEECH_BUSY') {
        _showSttSetupHint(
          '系统语音识别失败（${e.message ?? e.code}），可改用语音转写模型',
        );
      }
    } catch (e) {
      if (!mounted) return;
      _showSttSetupHint('系统语音识别不可用，可在「模型与 API」配置语音转写模型');
    } finally {
      if (mounted) setState(() => _listeningSystemSpeech = false);
    }
  }

  void _syncDraftForSession(ChatProvider provider) {
    final sid = provider.currentSessionId;
    if (sid == null) return;
    final rev = provider.composerDraftRevision;
    final sessionChanged = sid != _loadedDraftSessionId;
    final revisionChanged = rev != _loadedDraftRevision;
    if (!sessionChanged && !revisionChanged) return;
    _loadedDraftSessionId = sid;
    _loadedDraftRevision = rev;
    if (sessionChanged) {
      _userScrolledUp = false;
      _showScrollToBottomButton = false;
    }
    final draft = provider.draftForSession(sid);
    if (_inputController.text != draft) {
      _syncingInputController = true;
      try {
        _inputController.value = TextEditingValue(
          text: draft,
          selection: TextSelection.collapsed(offset: draft.length),
        );
      } finally {
        _syncingInputController = false;
      }
    }
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final distanceFromBottom =
        notification.metrics.maxScrollExtent - notification.metrics.pixels;
    if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      if (distanceFromBottom > 48) {
        _userScrolledUp = true;
      } else if (distanceFromBottom <= 24) {
        _userScrolledUp = false;
      }
    } else if (notification is ScrollEndNotification) {
      if (distanceFromBottom <= 24) {
        _userScrolledUp = false;
      }
    }
    final shouldShowBtn = _userScrolledUp && distanceFromBottom > 120;
    if (shouldShowBtn != _showScrollToBottomButton && mounted) {
      setState(() => _showScrollToBottomButton = shouldShowBtn);
    }
    return false;
  }

  void _followStreamingBottom() {
    if (_userScrolledUp || _streamingScrollScheduled || !mounted) return;
    _streamingScrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _streamingScrollScheduled = false;
      if (!mounted || _userScrolledUp || !_scrollController.hasClients) return;
      final pos = _scrollController.position;
      if (pos.maxScrollExtent > pos.pixels) {
        _scrollController.jumpTo(pos.maxScrollExtent);
      }
    });
  }

  void _scrollToBottom({bool resetUserScroll = true}) {
    if (resetUserScroll) {
      _userScrolledUp = false;
      if (_showScrollToBottomButton && mounted) {
        setState(() => _showScrollToBottomButton = false);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _userScrolledUp || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  void _editUserMessage(ChatProvider provider, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _inputController.text = trimmed;
    _inputController.selection =
        TextSelection.collapsed(offset: trimmed.length);
    final sid = provider.currentSessionId;
    if (sid != null) {
      provider.saveDraft(sid, trimmed);
    }
    _inputFocus.requestFocus();
  }

  Future<void> _send(ChatProvider provider, [String? presetText]) async {
    final text = presetText ?? _inputController.text;
    if (text.trim().isEmpty && provider.pendingAttachments.isEmpty) return;
    if (presetText == null) {
      _inputController.clear();
    }
    _scrollToBottom(resetUserScroll: true);
    await provider.sendMessage(text);
    if (!_userScrolledUp) {
      _followStreamingBottom();
    }
  }

  Future<void> _pickAttachment(ChatProvider provider) async {
    try {
      final files = await FileAttachmentService.pickFiles(allowMultiple: true);
      if (files.isEmpty) return;
      final prepared = <PreparedAttachment>[];
      final failures = <String>[];
      var workspaceFallbackCount = 0;
      for (final file in files) {
        try {
          final result = await FileAttachmentService
              .prepareForMessageWithWorkspaceFallback(file);
          prepared.add(result.attachment);
          if (result.importedToWorkspaceFallback) {
            workspaceFallbackCount++;
          }
        } catch (e) {
          failures.add('${file.name}：$e');
        }
      }
      if (prepared.isNotEmpty) {
        provider.addAttachments(prepared);
      }
      if (!mounted) return;
      if (failures.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('部分附件读取失败：${failures.join('；')}')),
        );
      } else if (workspaceFallbackCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              workspaceFallbackCount == 1
                  ? '文本文件较大或非 UTF-8，已自动导入工作区供 Agent 读取分析'
                  : '$workspaceFallbackCount 个较大或非 UTF-8 文本文件已自动导入工作区供 Agent 读取分析',
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('附件读取失败：$e')),
      );
    }
  }

  void _openModelPicker(ChatProvider provider) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final profiles = provider.profiles;
        final activeProfileId = provider.activeProfile.id;
        final activeModel = provider.currentModelLabel.trim();
        final breakdown = provider.estimateContextBreakdown();
        final cs = Theme.of(ctx).colorScheme;
        final maxSheetHeight = MediaQuery.of(ctx).size.height * 0.78;

        String formatTag(String format) => switch (format) {
              'codex_cli' => 'Codex CLI',
              'openai' => 'OpenAI',
              _ => 'Anthropic',
            };

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxSheetHeight),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '切换模型',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(ctx)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          Navigator.of(ctx)
                              .pushReplacement(
                                MaterialPageRoute<void>(
                                  builder: (_) =>
                                      const ModelApiSettingsScreen(),
                                ),
                              )
                              .then((_) => provider.notifyProfilesChanged());
                        },
                        icon: const Icon(Icons.settings_outlined, size: 16),
                        label: const Text('管理代理与模型'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        _ContextBreakdownCard(
                          key: const ValueKey('model-picker-context-breakdown'),
                          breakdown: breakdown,
                          auxModel: provider.prefs.auxModel,
                          fallbackModels: provider.prefs.fallbackModels,
                        ),
                        const SizedBox(height: 10),
                        StatefulBuilder(
                          builder: (sheetCtx, setSheetState) {
                            final currentBudget = provider.activeThinkingBudget;
                            final apiFmt = provider.activeProfile.apiFormat;
                            const options = <(int, String)>[
                              (0, '关闭'),
                              (4096, '低'),
                              (10000, '中'),
                              (20000, '高'),
                              (32000, '极高'),
                            ];
                            final detail = currentBudget <= 0
                                ? '默认策略'
                                : (apiFmt == 'codex_cli'
                                    ? 'effort: ${CodexCliService.reasoningEffortForBudget(currentBudget)}'
                                    : (apiFmt == 'anthropic'
                                        ? 'budget: ${currentBudget ~/ 1000}K'
                                        : 'effort: ${LlmService.openAIReasoningEffortForBudget(currentBudget)}'));
                            return Container(
                              key: const ValueKey('model-picker-thinking-card'),
                              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerLowest,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: cs.outlineVariant.withValues(alpha: 0.7),
                                  width: 0.8,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Icon(
                                        Icons.psychology_outlined,
                                        size: 16,
                                        color: cs.primary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        '思考强度',
                                        style: Theme.of(sheetCtx)
                                            .textTheme
                                            .labelMedium
                                            ?.copyWith(fontWeight: FontWeight.w600),
                                      ),
                                      const Spacer(),
                                      Text(
                                        detail,
                                        style: Theme.of(sheetCtx)
                                            .textTheme
                                            .labelSmall
                                            ?.copyWith(
                                              color: cs.onSurfaceVariant,
                                            ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final (budget, label) in options)
                                        ChoiceChip(
                                          key: ValueKey(
                                            'model-picker-thinking-$budget',
                                          ),
                                          visualDensity: VisualDensity.compact,
                                          materialTapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          label: Text(
                                            label,
                                            style: const TextStyle(fontSize: 12),
                                          ),
                                          selected: currentBudget == budget ||
                                              (!PreferencesService
                                                      .validThinkingBudgets
                                                      .contains(currentBudget) &&
                                                  budget == 0),
                                          onSelected: (_) async {
                                            HapticFeedback.selectionClick();
                                            await provider
                                                .setActiveThinkingBudget(budget);
                                            if (sheetCtx.mounted) {
                                              setSheetState(() {});
                                            }
                                          },
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 12),
                        for (var idx = 0; idx < profiles.length; idx++) ...[
                          if (idx > 0) const SizedBox(height: 10),
                          Builder(builder: (_) {
                            final p = profiles[idx];
                            final models = p.selectableModels;
                            final missingKey = !p.hasUsableCredentials;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(4, 4, 4, 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          p.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(ctx)
                                              .textTheme
                                              .labelLarge
                                              ?.copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: AppColors.mutedText,
                                              ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: cs.primary
                                              .withValues(alpha: 0.10),
                                          borderRadius:
                                              BorderRadius.circular(999),
                                        ),
                                        child: Text(
                                          formatTag(p.apiFormat),
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                            color: cs.primary,
                                          ),
                                        ),
                                      ),
                                      if (missingKey) ...[
                                        const SizedBox(width: 6),
                                        const Text(
                                          '未填 Key',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: AppColors.statusAmber,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                for (final modelId in models)
                                  Builder(builder: (_) {
                                    final isSelected = p.id == activeProfileId &&
                                        modelId == activeModel;
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 1.5,
                                      ),
                                      child: ListTile(
                                        dense: true,
                                        selected: isSelected,
                                        selectedTileColor:
                                            cs.primary.withValues(alpha: 0.10),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            AppRadii.s,
                                          ),
                                        ),
                                        leading: Icon(
                                          isSelected
                                              ? Icons.check_circle_rounded
                                              : Icons.radio_button_unchecked,
                                          size: 19,
                                          color: isSelected
                                              ? cs.primary
                                              : AppColors.mutedText,
                                        ),
                                        title: Text(
                                          modelId,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: isSelected
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                        ),
                                        onTap: () async {
                                          Navigator.pop(ctx);
                                          await provider.selectProfileAndModel(
                                            p.id,
                                            modelId,
                                          );
                                        },
                                      ),
                                    );
                                  }),
                              ],
                            );
                          }),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer2<ChatProvider, BrowserService>(
      builder: (context, provider, browser, _) {
        _syncDraftForSession(provider);
        if (provider.isInitialized && !_checkedQuarantine) {
          _checkedQuarantine = true;
          final quarantined = provider.consumeQuarantinedFiles();
          if (quarantined.isNotEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    '已自动隔离 ${quarantined.length} 个损坏的本地数据文件并安全恢复',
                  ),
                  duration: const Duration(seconds: 4),
                ),
              );
            });
          }
        }
        final session = provider.currentSession;
        final messages = session?.messages ?? const <ChatMessage>[];
        final otherAttention = provider.otherSessionsNeedingAttentionCount;
        final otherRunning = provider.otherRunningSessionCount;

        return Scaffold(
          key: _scaffoldKey,
          drawerEnableOpenDragGesture: widget.showDrawerButton,
          drawer: ((widget.showDrawerButton || _closingDrawerForDualPane) &&
                  !_resettingHiddenDrawer)
              ? ChatSessionsScreen(
                  embedded: false,
                  onSessionSelected: () =>
                      _scaffoldKey.currentState?.closeDrawer(),
                  onDismissDrawerSilently: _dismissDrawerSilently,
                )
              : null,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            leading: widget.showDrawerButton
                ? Builder(
                    builder: (ctx) {
                      final badgeCount =
                          otherAttention > 0 ? otherAttention : otherRunning;
                      final badgeColor = otherAttention > 0
                          ? AppColors.statusAmber
                          : cs.primary;
                      return IconButton(
                        tooltip: '会话列表',
                        onPressed: () {
                          _inputFocus.unfocus();
                          Scaffold.of(ctx).openDrawer();
                        },
                        icon: badgeCount > 0
                            ? Badge.count(
                                key: const ValueKey('chat-drawer-status-badge'),
                                count: badgeCount,
                                backgroundColor: badgeColor,
                                child: const Icon(Icons.menu_rounded),
                              )
                            : const Icon(Icons.menu_rounded),
                      );
                    },
                  )
                : widget.onToggleSidebar != null
                    ? Builder(
                        builder: (ctx) {
                          final badgeCount = otherAttention > 0
                              ? otherAttention
                              : otherRunning;
                          final badgeColor = otherAttention > 0
                              ? AppColors.statusAmber
                              : cs.primary;
                          final showBadge =
                              widget.isSidebarCollapsed && badgeCount > 0;
                          final baseIcon = Icon(
                            widget.isSidebarCollapsed
                                ? Icons.menu_rounded
                                : Icons.menu_open_rounded,
                          );
                          return IconButton(
                            key: const ValueKey('chat-sidebar-toggle-button'),
                            tooltip: widget.isSidebarCollapsed
                                ? '展开会话列表'
                                : '收起会话列表',
                            onPressed: widget.onToggleSidebar,
                            icon: showBadge
                                ? Badge.count(
                                    key: const ValueKey(
                                      'chat-drawer-status-badge',
                                    ),
                                    count: badgeCount,
                                    backgroundColor: badgeColor,
                                    child: baseIcon,
                                  )
                                : baseIcon,
                          );
                        },
                      )
                    : null,
            titleSpacing: 4,
            title: InkWell(
              onTap: () => _openModelPicker(provider),
              borderRadius: BorderRadius.circular(AppRadii.s),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      session?.title ?? 'ClawChat',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            provider.currentModelLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.primary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 15,
                          color: cs.primary,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              if (provider.voiceConversationMode)
                SizedBox(
                  width: 38,
                  height: 40,
                  child: IconButton(
                    key: const ValueKey('chat-voice-active-indicator'),
                    tooltip: '关闭语音对话模式',
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 38, height: 40),
                    onPressed: () {
                      provider.setVoiceConversationMode(false);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已关闭语音对话模式'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                    icon: Icon(
                      Icons.record_voice_over_rounded,
                      size: 20,
                      color: cs.primary,
                    ),
                  ),
                ),
              if (browser.hasSession)
                SizedBox(
                  width: 38,
                  height: 40,
                  child: IconButton(
                    tooltip: browser.isLoading ? '浏览器加载中' : '查看内置浏览器',
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints.tightFor(width: 38, height: 40),
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(builder: (_) => const BrowserScreen()),
                      );
                    },
                    icon: Badge(
                      smallSize: 8,
                      backgroundColor: browser.isLoading
                          ? AppColors.statusAmber
                          : cs.primary,
                      child: Icon(
                        Icons.public_rounded,
                        size: 20,
                        color: cs.primary,
                      ),
                    ),
                  ),
                ),
              SizedBox(
                width: 38,
                height: 40,
                child: IconButton(
                  tooltip: '新对话',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 38, height: 40),
                  icon: const Icon(Icons.edit_square, size: 20),
                  onPressed: () => provider.createNewSession(),
                ),
              ),
              SizedBox(
                width: 38,
                height: 40,
                child: IconButton(
                  tooltip: '设置',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(width: 38, height: 40),
                  icon: const Icon(Icons.tune_rounded, size: 20),
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => const SettingsScreen()),
                    );
                  },
                ),
              ),
              SizedBox(
                width: 38,
                height: 40,
                child: SmoothPopupMenuButton<String>(
                  key: const ValueKey('chat-more-menu'),
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert_rounded, size: 20),
                  iconSize: 20,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 38, minHeight: 40),
                  onSelected: (value) {
                    if (value == 'voice_mode') {
                      final next = !provider.voiceConversationMode;
                      provider.setVoiceConversationMode(next);
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            next
                                ? '已开启语音对话模式：语音自动发送，回复离线朗读'
                                : '已关闭语音对话模式',
                          ),
                          duration: const Duration(seconds: 2),
                        ),
                      );
                      return;
                    }
                    if (session == null) return;
                    if (value == 'outline') {
                      _openMessageOutlineSheet(provider, session);
                    } else if (value == 'export_md') {
                      _exportSessionMarkdown(provider, session);
                    }
                  },
                  itemBuilder: (_) => [
                    SmoothPopupMenuItem<String>(
                      key: const ValueKey('chat-voice-conversation-toggle'),
                      value: 'voice_mode',
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            provider.voiceConversationMode
                                ? Icons.record_voice_over_rounded
                                : Icons.record_voice_over_outlined,
                            size: 18,
                            color: provider.voiceConversationMode
                                ? cs.primary
                                : null,
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              provider.voiceConversationMode
                                  ? '关闭语音对话模式'
                                  : '开启语音对话模式',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    SmoothPopupMenuItem<String>(
                      key: const ValueKey('chat-menu-outline'),
                      value: 'outline',
                      enabled: messages.isNotEmpty,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.format_list_bulleted_rounded, size: 18),
                          SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              '消息目录（楼层速跳）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    SmoothPopupMenuItem<String>(
                      key: const ValueKey('chat-menu-export-md'),
                      value: 'export_md',
                      enabled: messages.isNotEmpty,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.download_outlined, size: 18),
                          SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              '导出对话 (.md)',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: Column(
            children: [
              const AgentStatusBar(),
              if (browser.isAwaitingHumanHandoff)
                Container(
                  key: const ValueKey('chat-browser-handoff-banner'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  color: AppColors.statusAmber.withValues(alpha: 0.14),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.pan_tool_alt_outlined,
                        size: 17,
                        color: AppColors.statusAmber,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          browser.handoffReason ?? '浏览器等待你手动登录或完成验证',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        key: const ValueKey('chat-browser-handoff-open-button'),
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const BrowserScreen(),
                            ),
                          );
                        },
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: const Text('去浏览器接管'),
                      ),
                    ],
                  ),
                ),
              if (provider.isSpeaking)
                Container(
                  key: const ValueKey('chat-stop-speaking-pill'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  color: cs.primary.withValues(alpha: 0.10),
                  child: Row(
                    children: [
                      Icon(
                        Icons.volume_up_rounded,
                        size: 16,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '正在离线朗读回复…',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.primary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: provider.stopSpeaking,
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        child: const Text('停止朗读'),
                      ),
                    ],
                  ),
                ),
              if (provider.inAppCompletionNotice != null)
                _buildBackgroundCompleteBanner(
                  context,
                  provider,
                  provider.inAppCompletionNotice!,
                  cs,
                ),
              Expanded(
                child: messages.isEmpty && !provider.isRunning
                    ? _buildEmptyState(context, provider, cs)
                    : _buildMessageList(context, provider, messages),
              ),
              if (provider.pendingApproval != null)
                _ToolApprovalBanner(
                  approval: provider.pendingApproval!,
                  policyMode: provider.toolApprovalPolicy,
                  onChangePolicy: provider.setToolApprovalPolicy,
                  onRespond: (
                    approved, {
                    bool allowForSession = false,
                    bool allowBashPrefix = false,
                  }) {
                    provider.respondToToolApproval(
                      approved,
                      allowForSession: allowForSession,
                      allowBashPrefix: allowBashPrefix,
                    );
                  },
                ),
              ValueListenableBuilder<int>(
                valueListenable: _composerTick,
                builder: (ctx, _, __) => _buildComposer(ctx, provider, cs),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBackgroundCompleteBanner(
    BuildContext context,
    ChatProvider provider,
    BackgroundSessionNotice notice,
    ColorScheme cs,
  ) {
    final accent = notice.isError ? cs.error : cs.primary;
    final bg = notice.isError
        ? cs.errorContainer.withValues(alpha: 0.55)
        : cs.primaryContainer.withValues(alpha: 0.45);
    return Container(
      key: const ValueKey('chat-background-complete-banner'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accent.withValues(alpha: 0.28),
          width: 0.8,
        ),
      ),
      child: Row(
        children: [
          Icon(
            notice.isError
                ? Icons.error_outline_rounded
                : Icons.check_circle_outline_rounded,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '「${notice.sessionTitle}」${notice.isError ? '任务出错' : '回复已完成'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                if (notice.preview.isNotEmpty)
                  Text(
                    notice.preview,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          TextButton(
            key: const ValueKey('chat-background-complete-open'),
            onPressed: () => provider.selectSession(notice.sessionId),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 32),
            ),
            child: const Text('查看'),
          ),
          IconButton(
            key: const ValueKey('chat-background-complete-dismiss'),
            tooltip: '关闭提醒',
            onPressed: provider.dismissInAppCompletionNotice,
            icon: Icon(
              Icons.close_rounded,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    ChatProvider provider,
    ColorScheme cs,
  ) {
    final starters = [
      (
        Icons.public_rounded,
        '浏览器自动化',
        '用内置浏览器打开 Hacker News 首页，总结今天最热的 5 条技术话题',
      ),
      (
        Icons.terminal_rounded,
        'Linux 沙箱',
        '检查一下当前 Alpine Linux 环境和 /root/workspace 里的文件',
      ),
      (
        Icons.calendar_today_rounded,
        '手机原生能力',
        '查一下我今天和明天的手机日历日程，以及当前设备电量信息',
      ),
      (
        Icons.touch_app_rounded,
        '无障碍自动化',
        '检查当前 Android 无障碍 UI 自动化是否已开启，如果未开启告诉我如何启用',
      ),
    ];

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => _inputFocus.unfocus(),
      child: Center(
        child: SingleChildScrollView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 540),
            child: Column(
              children: [
                const ClawBrandMark(size: 50),
                const SizedBox(height: 10),
                Text(
                  '口袋本地 Agent',
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  'Alpine Linux · 内置浏览器 · Android 原生自动化',
                  textAlign: TextAlign.center,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: AppColors.mutedText),
                ),
                if (!provider.hasConfiguredApiKey) ...[
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const ModelApiSettingsScreen(),
                        ),
                      );
                    },
                    icon: const Icon(Icons.key_rounded, size: 17),
                    label: const Text('先配置模型 API Key'),
                  ),
                ],
                const SizedBox(height: 14),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final twoCols = constraints.maxWidth >= 380;
                    final cardWidth = twoCols
                        ? (constraints.maxWidth - 8) / 2
                        : constraints.maxWidth;
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final item in starters)
                          SizedBox(
                            width: cardWidth,
                            child: InkWell(
                              onTap: () => _send(provider, item.$3),
                              borderRadius: BorderRadius.circular(AppRadii.m),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.surfaceContainerLow,
                                  borderRadius:
                                      BorderRadius.circular(AppRadii.m),
                                  border: Border.all(color: cs.outlineVariant),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: const EdgeInsets.only(top: 1),
                                      child: Icon(
                                        item.$1,
                                        size: 17,
                                        color: cs.primary,
                                      ),
                                    ),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            item.$2,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.w600,
                                              fontSize: 13,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            item.$3,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              color: AppColors.mutedText,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const BrowserScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.public_rounded, size: 15),
                      label: const Text('内置浏览器'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () async {
                        final reference = await Navigator.push<String>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => WorkspaceBrowserScreen(
                              workspace: provider.activeWorkspace,
                            ),
                          ),
                        );
                        if (reference != null && reference.trim().isNotEmpty) {
                          await provider.appendToCurrentDraft(reference);
                          if (mounted) {
                            _inputFocus.requestFocus();
                          }
                        }
                      },
                      icon: const Icon(Icons.folder_outlined, size: 15),
                      label: const Text('工作区'),
                    ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const TerminalScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.terminal_rounded, size: 15),
                      label: const Text('Linux 终端'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageList(
    BuildContext context,
    ChatProvider provider,
    List<ChatMessage> messages,
  ) {
    // Map tool_use_id -> output & duration for pairing inline ToolCallCards.
    final toolOutputs = <String, String>{};
    final toolDurations = <String, int>{};
    for (final msg in messages) {
      for (final block in msg.content) {
        if (block is ToolResultContent) {
          toolOutputs[block.toolUseId] = block.output;
          if (block.durationMs != null) {
            toolDurations[block.toolUseId] = block.durationMs!;
          }
        }
      }
    }

    // Filter out pure tool_result user carrier messages (already shown on
    // ToolCallCard) and coalesce consecutive completed tool-only assistant
    // steps into the following assistant reply so multi-iteration tool runs
    // fold cleanly into one quiet summary row.
    final visible = <({
      ChatMessage message,
      int originalIndex,
      List<ToolUseContent> leadingTools,
      List<String> leadingReasonings,
    })>[];
    final pendingCompletedTools = <ToolUseContent>[];
    final pendingLeadingReasonings = <String>[];
    int? pendingToolsFirstIndex;
    ChatMessage? pendingToolsAnchor;

    void flushPendingToolsStandalone() {
      if (pendingCompletedTools.isEmpty || pendingToolsAnchor == null) return;
      visible.add((
        message: ChatMessage(
          role: 'assistant',
          content: List<MessageContent>.from(pendingCompletedTools),
          timestamp: pendingToolsAnchor!.timestamp,
        ),
        originalIndex: pendingToolsFirstIndex ?? 0,
        leadingTools: const [],
        leadingReasonings: List<String>.from(pendingLeadingReasonings),
      ));
      pendingCompletedTools.clear();
      pendingLeadingReasonings.clear();
      pendingToolsFirstIndex = null;
      pendingToolsAnchor = null;
    }

    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      if (m.role == 'user' &&
          m.content.isNotEmpty &&
          m.content.every((c) => c is ToolResultContent)) {
        continue;
      }

      if (m.role == 'assistant' && !m.isSystemNotice) {
        final hasVisibleText = m.content
            .whereType<TextContent>()
            .any((t) => t.text.trim().isNotEmpty);
        final tools = m.content.whereType<ToolUseContent>().toList();
        final allToolsDone = tools.isNotEmpty &&
            tools.every((t) => toolOutputs.containsKey(t.id));

        if (!hasVisibleText && allToolsDone) {
          pendingToolsFirstIndex ??= i;
          pendingToolsAnchor ??= m;
          pendingCompletedTools.addAll(tools);
          for (final block in m.content.whereType<TextContent>()) {
            final r = (block.reasoningContent ?? '').trim();
            if (r.isNotEmpty) pendingLeadingReasonings.add(r);
          }
          continue;
        }

        visible.add((
          message: m,
          originalIndex: i,
          leadingTools: List<ToolUseContent>.from(pendingCompletedTools),
          leadingReasonings: List<String>.from(pendingLeadingReasonings),
        ));
        pendingCompletedTools.clear();
        pendingLeadingReasonings.clear();
        pendingToolsFirstIndex = null;
        pendingToolsAnchor = null;
        continue;
      }

      flushPendingToolsStandalone();
      visible.add((
        message: m,
        originalIndex: i,
        leadingTools: const [],
        leadingReasonings: const [],
      ));
    }
    flushPendingToolsStandalone();

    // AgentStatusBar already displays active tool execution cleanly, so only
    // render the live streaming bubble when text or reasoning is streaming.
    final showStreamingBubble = provider.isRunning &&
        (provider.streamingText.isNotEmpty ||
            provider.streamingReasoning.isNotEmpty);
    final sessionId = provider.currentSessionId;
    final cs = Theme.of(context).colorScheme;

    return Stack(
      children: [
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () => _inputFocus.unfocus(),
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: ListView.builder(
              controller: _scrollController,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 18),
              itemCount: visible.length + (showStreamingBubble ? 1 : 0),
              itemBuilder: (context, index) {
                if (index == visible.length) {
                  return _LiveStreamingBubble(
                    provider: provider,
                    onOpenInAppUrl: _openInAppUrl,
                    onContentUpdated: _followStreamingBottom,
                  );
                }
                final entry = visible[index];
                final msg = entry.message;
                final isLastAssistant =
                    msg.role == 'assistant' && index == visible.length - 1;
                return RepaintBoundary(
                  child: KeyedSubtree(
                    key: _messageKeyFor(sessionId, entry.originalIndex),
                    child: _MessageBubble(
                      message: msg,
                      originalIndex: entry.originalIndex,
                      leadingTools: entry.leadingTools,
                      leadingReasonings: entry.leadingReasonings,
                      toolOutputs: toolOutputs,
                      toolDurations: toolDurations,
                      showRegenerate: isLastAssistant && !provider.isRunning,
                      onRegenerate: provider.regenerateLastResponse,
                      onEditUser: (msg.role == 'user' && !provider.isRunning)
                          ? (text) => _editUserMessage(provider, text)
                          : null,
                      onFork: (sessionId != null &&
                              !msg.isSystemNotice &&
                              !provider.isRunning)
                          ? () => _forkFromMessage(
                                provider,
                                sessionId,
                                entry.originalIndex,
                              )
                          : null,
                      onSpeak: (msg.role == 'assistant' && !msg.isSystemNotice)
                          ? (text) => provider.speakAssistantText(text)
                          : null,
                      onOpenPreviewTarget: _openPreviewTarget,
                      onOpenInAppUrl: _openInAppUrl,
                      onOpenBrowser: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => const BrowserScreen(),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        Positioned(
          right: 14,
          bottom: 12,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 160),
            transitionBuilder: (child, anim) => ScaleTransition(
              scale: anim,
              child: FadeTransition(opacity: anim, child: child),
            ),
            child: _showScrollToBottomButton
                ? Material(
                    key: const ValueKey('chat-scroll-to-bottom-button'),
                    elevation: 2,
                    color: cs.surfaceContainerHigh,
                    shape: CircleBorder(
                      side: BorderSide(
                        color: cs.outlineVariant.withValues(alpha: 0.8),
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: IconButton(
                      tooltip: '回到底部',
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints.tightFor(width: 38, height: 38),
                      icon: Icon(
                        Icons.arrow_downward_rounded,
                        size: 19,
                        color: cs.onSurface,
                      ),
                      onPressed: () => _scrollToBottom(resetUserScroll: true),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }

  Widget _buildComposer(
    BuildContext context,
    ChatProvider provider,
    ColorScheme cs,
  ) {
    final attachments = provider.pendingAttachments;
    final queuedText = provider.currentQueuedMessage;
    final currentText = _inputController.text;
    final trimmedInput = currentText.trim();
    final hasMessages = provider.currentSession?.messages.isNotEmpty == true;
    final suggestions = provider.currentFollowUpSuggestions;
    final showSuggestions = !provider.isRunning &&
        suggestions.isNotEmpty &&
        trimmedInput.isEmpty &&
        attachments.isEmpty &&
        (queuedText == null || queuedText.isEmpty) &&
        !_recordingVoice &&
        !_listeningSystemSpeech &&
        !_transcribingVoice;
    final showSlashHints = trimmedInput.startsWith('/') &&
        !trimmedInput.contains(' ') &&
        (provider.prefs.imageGenModel.isNotEmpty ||
            provider.prefs.videoGenModel.isNotEmpty);
    final hasStt = provider.prefs.sttModel.isNotEmpty;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isVoiceActive =
        _recordingVoice || _listeningSystemSpeech || _transcribingVoice;
    final canSendIdle = trimmedInput.isNotEmpty || attachments.isNotEmpty;
    final isMultiLine = currentText.contains('\n');

    final capsuleBg = isDark
        ? cs.surfaceContainerHigh
        : cs.surfaceContainerHigh.withValues(alpha: 0.72);
    final capsuleBorder = _inputFocus.hasFocus
        ? cs.primary.withValues(alpha: 0.7)
        : cs.outlineVariant.withValues(alpha: 0.85);
    final innerBtnBg =
        isDark ? cs.surfaceContainerHighest : cs.surface;

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLowest,
          border: Border(
            top: BorderSide(
              color: cs.outlineVariant.withValues(alpha: 0.55),
            ),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AnimatedSize(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.bottomCenter,
              child: showSuggestions
                  ? Padding(
                      key: const ValueKey('composer-followup-suggestions'),
                      padding: const EdgeInsets.only(bottom: 8),
                      child: suggestions.length == 1
                          ? _buildFollowUpPill(
                              context,
                              provider: provider,
                              cs: cs,
                              isDark: isDark,
                              text: suggestions.first,
                              index: 0,
                              fullWidth: true,
                            )
                          : SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (var i = 0; i < suggestions.length; i++)
                                    Padding(
                                      padding: EdgeInsets.only(
                                        right:
                                            i == suggestions.length - 1 ? 0 : 8,
                                      ),
                                      child: _buildFollowUpPill(
                                        context,
                                        provider: provider,
                                        cs: cs,
                                        isDark: isDark,
                                        text: suggestions[i],
                                        index: i,
                                        fullWidth: false,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                    )
                  : const SizedBox.shrink(),
            ),
            if (queuedText != null && queuedText.isNotEmpty)
              Container(
                key: const ValueKey('queued-message-banner'),
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                decoration: BoxDecoration(
                  color: cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(AppRadii.s),
                  border: Border.all(color: cs.outlineVariant),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.schedule_rounded,
                      size: 15,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '排队中：$queuedText',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('queued-steer-button'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 30),
                      ),
                      onPressed: () => provider.steerWithQueuedMessage(),
                      child: const Text('立即插话'),
                    ),
                    IconButton(
                      tooltip: '取消排队',
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 30, minHeight: 30),
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () => provider.clearQueuedMessage(),
                    ),
                  ],
                ),
              ),
            if (showSlashHints)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    if (provider.prefs.imageGenModel.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(Icons.image_outlined, size: 15),
                        label: const Text('/image 直出图片'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          _inputController.text = '/image ';
                          _inputController.selection =
                              const TextSelection.collapsed(offset: 7);
                          _inputFocus.requestFocus();
                        },
                      ),
                    if (provider.prefs.videoGenModel.isNotEmpty)
                      ActionChip(
                        avatar: const Icon(
                          Icons.movie_creation_outlined,
                          size: 15,
                        ),
                        label: const Text('/video 直出视频'),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          _inputController.text = '/video ';
                          _inputController.selection =
                              const TextSelection.collapsed(offset: 7);
                          _inputFocus.requestFocus();
                        },
                      ),
                  ],
                ),
              ),
            if (attachments.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (var i = 0; i < attachments.length; i++)
                      InputChip(
                        avatar: Icon(
                          attachments[i].content is ImageContent
                              ? Icons.image_outlined
                              : Icons.insert_drive_file_outlined,
                          size: 16,
                        ),
                        label: Text(
                          attachments[i].inputText.isNotEmpty
                              ? attachments[i].inputText.split('\n').first
                              : '附件 ${i + 1}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onDeleted: () => provider.removeAttachmentAt(i),
                      ),
                  ],
                ),
              ),
            AnimatedContainer(
              key: const ValueKey('composer-capsule'),
              duration: const Duration(milliseconds: 140),
              constraints: const BoxConstraints(minHeight: 50),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
              decoration: BoxDecoration(
                color: capsuleBg,
                borderRadius: BorderRadius.circular(28),
                border: Border.all(color: capsuleBorder, width: 1),
              ),
              child: Row(
                crossAxisAlignment: isMultiLine
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 38,
                    height: 38,
                    child: Material(
                      color: innerBtnBg,
                      shape: const CircleBorder(),
                      clipBehavior: Clip.antiAlias,
                      child: IconButton(
                        key: const ValueKey('composer-attach-button'),
                        tooltip: '添加附件',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        icon: Icon(
                          Icons.add_rounded,
                          size: 20,
                          color: provider.isRunning
                              ? cs.onSurface.withValues(alpha: 0.35)
                              : cs.onSurfaceVariant,
                        ),
                        onPressed: provider.isRunning
                            ? null
                            : () => _pickAttachment(provider),
                      ),
                    ),
                  ),
                  Expanded(
                    child: ComposerFieldMarker(
                      child: TextField(
                        controller: _inputController,
                        focusNode: _inputFocus,
                        minLines: 1,
                        maxLines: 5,
                        textAlignVertical: TextAlignVertical.center,
                        textInputAction: TextInputAction.newline,
                        strutStyle: const StrutStyle(
                          fontSize: 15,
                          height: 1.3,
                          forceStrutHeight: true,
                        ),
                        style: TextStyle(
                          fontSize: 15,
                          height: 1.3,
                          color: cs.onSurface,
                        ),
                        onChanged: (value) {
                          final sid = provider.currentSessionId;
                          if (sid != null) {
                            provider.saveDraft(sid, value);
                          }
                        },
                        decoration: InputDecoration(
                          isCollapsed: true,
                          filled: false,
                          hintText: _recordingVoice
                              ? '正在录音，点击停止...'
                              : (_listeningSystemSpeech
                                  ? '请说话，正在识别...'
                                  : (provider.isRunning
                                      ? '可输入下一条排队...'
                                      : (hasMessages
                                          ? '继续聊一聊...'
                                          : '给 Agent 下达任务...'))),
                          hintMaxLines: 1,
                          hintStyle: TextStyle(
                            fontSize: 15,
                            height: 1.3,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.78),
                            overflow: TextOverflow.ellipsis,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 9,
                          ),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                        ),
                      ),
                    ),
                  ),
                  if (provider.isRunning && trimmedInput.isNotEmpty) ...[
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filledTonal(
                        key: const ValueKey('composer-queue-send-button'),
                        tooltip: '排队发送',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        icon: const Icon(Icons.schedule_send_rounded, size: 18),
                        onPressed: () => _send(provider),
                      ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  if (isVoiceActive)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: Material(
                        color: (_recordingVoice || _listeningSystemSpeech)
                            ? AppColors.statusRed.withValues(alpha: 0.14)
                            : innerBtnBg,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: IconButton(
                          key: const ValueKey('composer-voice-button'),
                          tooltip: _recordingVoice
                              ? '停止录音并转写'
                              : (_listeningSystemSpeech
                                  ? '结束系统语音识别'
                                  : '正在转写...'),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: _transcribingVoice
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: cs.primary,
                                  ),
                                )
                              : const Icon(
                                  Icons.stop_circle_rounded,
                                  size: 20,
                                  color: AppColors.statusRed,
                                ),
                          onPressed: _transcribingVoice
                              ? null
                              : () => _toggleVoiceInput(provider),
                        ),
                      ),
                    )
                  else if (provider.isRunning)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filled(
                        tooltip: '停止',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.statusRed,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.stop_rounded, size: 19),
                        onPressed: provider.cancelAgent,
                      ),
                    )
                  else if (canSendIdle)
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: IconButton.filled(
                        key: const ValueKey('composer-send-button'),
                        tooltip: '发送',
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints.tightFor(width: 38, height: 38),
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                        onPressed: () => _send(provider),
                      ),
                    )
                  else
                    SizedBox(
                      width: 38,
                      height: 38,
                      child: Material(
                        color: innerBtnBg,
                        shape: const CircleBorder(),
                        clipBehavior: Clip.antiAlias,
                        child: IconButton(
                          key: const ValueKey('composer-voice-button'),
                          tooltip: hasStt ? '语音输入（STT 模型转写）' : '语音输入',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 38,
                            height: 38,
                          ),
                          icon: Icon(
                            Icons.mic_none_rounded,
                            size: 20,
                            color: cs.onSurfaceVariant,
                          ),
                          onPressed: () => _toggleVoiceInput(provider),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFollowUpPill(
    BuildContext context, {
    required ChatProvider provider,
    required ColorScheme cs,
    required bool isDark,
    required String text,
    required int index,
    required bool fullWidth,
  }) {
    final pillColor =
        isDark ? cs.surfaceContainerHigh : cs.surfaceContainerLowest;
    final content = InkWell(
      key: ValueKey('followup-suggestion-$index'),
      borderRadius: BorderRadius.circular(24),
      onTap: () => _applyFollowUpSuggestion(provider, text),
      child: Padding(
        padding: EdgeInsets.fromLTRB(14, 10, fullWidth ? 8 : 14, 10),
        child: Row(
          mainAxisSize: fullWidth ? MainAxisSize.max : MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            if (fullWidth)
              Expanded(
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 240),
                child: Text(
                  text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: cs.onSurface,
                  ),
                ),
              ),
            if (fullWidth) ...[
              const SizedBox(width: 4),
              InkResponse(
                key: const ValueKey('followup-suggestion-dismiss'),
                radius: 16,
                onTap: () => provider.dismissFollowUpSuggestion(text),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    return Material(
      color: pillColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.75)),
      ),
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }
}

class _LiveStreamingBubble extends StatelessWidget {
  const _LiveStreamingBubble({
    required this.provider,
    required this.onOpenInAppUrl,
    required this.onContentUpdated,
  });

  final ChatProvider provider;
  final ValueChanged<String> onOpenInAppUrl;
  final VoidCallback onContentUpdated;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: ValueListenableBuilder<int>(
        valueListenable: provider.streamingRevision,
        builder: (context, _, __) {
          onContentUpdated();
          final reasoning = provider.streamingReasoning;
          final text = provider.streamingText;
          if (reasoning.isEmpty && text.isEmpty) {
            return const SizedBox.shrink();
          }
          return Padding(
            key: const ValueKey('live-streaming-bubble'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (reasoning.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: ReasoningTextPanel(
                      text: reasoning,
                      isStreaming: true,
                    ),
                  ),
                if (text.isNotEmpty)
                  StreamingText(
                    text: text,
                    isStreaming: true,
                    onOpenInAppUrl: onOpenInAppUrl,
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.originalIndex,
    this.leadingTools = const [],
    this.leadingReasonings = const [],
    required this.toolOutputs,
    this.toolDurations = const {},
    required this.showRegenerate,
    required this.onRegenerate,
    required this.onOpenBrowser,
    this.onEditUser,
    this.onFork,
    this.onSpeak,
    this.onOpenPreviewTarget,
    this.onOpenInAppUrl,
  });

  final ChatMessage message;
  final int originalIndex;
  final List<ToolUseContent> leadingTools;
  final List<String> leadingReasonings;
  final Map<String, String> toolOutputs;
  final Map<String, int> toolDurations;
  final bool showRegenerate;
  final VoidCallback onRegenerate;
  final VoidCallback onOpenBrowser;
  final ValueChanged<String>? onEditUser;
  final VoidCallback? onFork;
  final ValueChanged<String>? onSpeak;
  final ValueChanged<ReplyPreviewTarget>? onOpenPreviewTarget;
  final ValueChanged<String>? onOpenInAppUrl;

  static String _formatCompactTokens(int count) {
    if (count >= 1000000) {
      return '${(count / 1000000).toStringAsFixed(1)}M';
    }
    if (count >= 1000) {
      return '${(count / 1000).toStringAsFixed(1)}k';
    }
    return '$count';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isUser = message.role == 'user';

    if (isUser) {
      final bubblePalette = AppBubblePalette.of(context);
      final imageBlocks = message.content.whereType<ImageContent>().toList();
      final userText = message.textContent.trim();

      return LayoutBuilder(
        builder: (context, constraints) {
          final maxBubble = constraints.maxWidth.isFinite
              ? constraints.maxWidth * 0.82
              : MediaQuery.of(context).size.width * 0.82;
          return Align(
            alignment: Alignment.centerRight,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  key: const ValueKey('user-message-bubble'),
                  constraints: BoxConstraints(maxWidth: maxBubble),
                  margin: const EdgeInsets.only(top: 6, bottom: 2),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: bubblePalette.userBubble,
                    border: Border.all(color: bubblePalette.userBubbleBorder),
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(18),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(4),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (imageBlocks.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(
                            bottom: userText.isNotEmpty ? 8 : 0,
                          ),
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (var i = 0; i < imageBlocks.length; i++)
                                _UserImageAttachmentThumb(
                                  key: ValueKey(
                                    'user-image-attachment-$originalIndex-$i',
                                  ),
                                  image: imageBlocks[i],
                                ),
                            ],
                          ),
                        ),
                      if (userText.isNotEmpty)
                        Theme(
                          data: theme.copyWith(
                            textSelectionTheme: TextSelectionThemeData(
                              cursorColor: bubblePalette.selectionHandleColor,
                              selectionColor: bubblePalette.selectionColor,
                              selectionHandleColor:
                                  bubblePalette.selectionHandleColor,
                            ),
                          ),
                          child: SelectableText(
                            userText,
                            style: TextStyle(
                              color: bubblePalette.userBubbleText,
                              height: 1.45,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (userText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          key: ValueKey('user-copy-$originalIndex'),
                          tooltip: '复制',
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 28,
                            height: 28,
                          ),
                          icon: Icon(
                            Icons.copy_rounded,
                            size: 14,
                            color: cs.onSurfaceVariant.withValues(alpha: 0.65),
                          ),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: userText));
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('已复制'),
                                duration: Duration(seconds: 1),
                              ),
                            );
                          },
                        ),
                        if (onEditUser != null)
                          IconButton(
                            key: ValueKey('user-edit-$originalIndex'),
                            tooltip: '编辑重发',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                              width: 28,
                              height: 28,
                            ),
                            icon: Icon(
                              Icons.edit_outlined,
                              size: 14,
                              color:
                                  cs.onSurfaceVariant.withValues(alpha: 0.65),
                            ),
                            onPressed: () => onEditUser!(userText),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          );
        },
      );
    }

    final textBlocks = message.content.whereType<TextContent>().toList();
    final bodyText = textBlocks.map((t) => t.text).join('\n\n').trim();

    if (message.isSystemNotice && bodyText.isNotEmpty) {
      final isErrorNotice =
          message.hasAssistantError || bodyText.startsWith('⚠️');
      if (isErrorNotice) {
        final displayText =
            bodyText.replaceFirst(RegExp(r'^⚠️\s*'), '').trim();
        return Container(
          key: const ValueKey('system-error-notice'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
          decoration: BoxDecoration(
            color: AppColors.statusRed.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(AppRadii.m),
            border: Border.all(
              color: AppColors.statusRed.withValues(alpha: 0.28),
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.error_outline_rounded,
                  size: 17,
                  color: AppColors.statusRed,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SelectableText(
                  displayText.isEmpty ? bodyText : displayText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurface,
                    height: 1.45,
                  ),
                ),
              ),
              if (showRegenerate) ...[
                const SizedBox(width: 6),
                TextButton(
                  key: const ValueKey('system-error-retry-button'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: onRegenerate,
                  child: const Text('重试'),
                ),
              ],
            ],
          ),
        );
      }
      return Center(
        child: Container(
          key: const ValueKey('system-info-notice'),
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 14,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  bodyText,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final toolBlocks = <ToolUseContent>[
      ...leadingTools,
      ...message.content.whereType<ToolUseContent>(),
    ];
    final reasoning = <String>[
      ...leadingReasonings.where((s) => s.trim().isNotEmpty),
      ...textBlocks
          .map((t) => (t.reasoningContent ?? '').trim())
          .where((s) => s.isNotEmpty),
    ].join('\n\n');
    final collapseTools =
        (toolBlocks.length >= 2 || (leadingTools.isNotEmpty && toolBlocks.isNotEmpty)) &&
            toolBlocks.every((t) => toolOutputs.containsKey(t.id));

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (reasoning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ReasoningTextPanel(
                text: reasoning,
                compactCollapsed: true,
              ),
            ),
          if (collapseTools)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _ToolStepGroup(
                toolBlocks: toolBlocks,
                toolOutputs: toolOutputs,
                toolDurations: toolDurations,
                onOpenBrowser: onOpenBrowser,
              ),
            )
          else
            for (final toolUse in toolBlocks)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ToolCallCard(
                      toolUse: toolUse,
                      toolOutput: toolOutputs[toolUse.id],
                      durationMs: toolDurations[toolUse.id],
                    ),
                    if (toolUse.name == 'browser')
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: onOpenBrowser,
                          icon: const Icon(Icons.open_in_new_rounded, size: 15),
                          label: const Text('查看实时浏览器'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          if (bodyText.isNotEmpty)
            SelectionArea(
              child: StreamingText(
                text: bodyText,
                onOpenInAppUrl: onOpenInAppUrl,
                onOpenFullResponse: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FullResponseScreen(text: bodyText),
                    ),
                  );
                },
              ),
            ),
          if (bodyText.isNotEmpty && onOpenPreviewTarget != null)
            Builder(builder: (_) {
              final targets = extractReplyPreviewTargets(bodyText);
              if (targets.isEmpty) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final target in targets)
                      ActionChip(
                        key: ValueKey('reply-preview-chip-${target.label}'),
                        visualDensity: VisualDensity.compact,
                        avatar: Icon(
                          target.isLocalHtml
                              ? Icons.preview_rounded
                              : Icons.open_in_browser_rounded,
                          size: 16,
                          color: theme.colorScheme.primary,
                        ),
                        label: Text(
                          target.isLocalHtml
                              ? '预览 ${target.label}'
                              : '打开 ${target.label}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        onPressed: () => onOpenPreviewTarget!(target),
                      ),
                  ],
                ),
              );
            }),
          if (bodyText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 2,
                runSpacing: 2,
                children: [
                  IconButton(
                    tooltip: '复制',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 32,
                      height: 32,
                    ),
                    icon: Icon(
                      Icons.copy_rounded,
                      size: 16,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: bodyText));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已复制'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                  ),
                  if (onSpeak != null)
                    IconButton(
                      key: ValueKey('speak-message-$originalIndex'),
                      tooltip: '离线朗读',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.volume_up_outlined,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () => onSpeak!(bodyText),
                    ),
                  if (onFork != null)
                    IconButton(
                      key: ValueKey('fork-message-$originalIndex'),
                      tooltip: '从此处分支',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.call_split_rounded,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: onFork,
                    ),
                  if (showRegenerate)
                    IconButton(
                      tooltip: '重新生成',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 32,
                        height: 32,
                      ),
                      icon: Icon(
                        Icons.refresh_rounded,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      onPressed: onRegenerate,
                    ),
                  if (message.outputTokens != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text(
                        '${_formatCompactTokens(message.inputTokens ?? 0)}↑ ${_formatCompactTokens(message.outputTokens!)}↓ tok',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.mutedText,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Auto-collapsed summary for completed multi-tool turns (>= 2 finished tools).
/// Keeps any generated images immediately visible even while collapsed.
class _ToolStepGroup extends StatefulWidget {
  const _ToolStepGroup({
    required this.toolBlocks,
    required this.toolOutputs,
    this.toolDurations = const {},
    required this.onOpenBrowser,
  });

  final List<ToolUseContent> toolBlocks;
  final Map<String, String> toolOutputs;
  final Map<String, int> toolDurations;
  final VoidCallback onOpenBrowser;

  @override
  State<_ToolStepGroup> createState() => _ToolStepGroupState();
}

class _ToolStepGroupState extends State<_ToolStepGroup> {
  bool _expanded = false;

  static String _shortToolName(String name) {
    return switch (name) {
      'codex_bash' => 'bash',
      'codex_file_change' => 'file_change',
      'codex_web_search' => 'web_search',
      _ => name,
    };
  }

  bool get _hasError {
    for (final tool in widget.toolBlocks) {
      final out = (widget.toolOutputs[tool.id] ?? '').trimLeft();
      if (out.startsWith('Error:') ||
          out.startsWith('error:') ||
          out.contains('"error":')) {
        return true;
      }
    }
    return false;
  }

  List<ToolResultImage> get _inlineGeneratedImages {
    final seen = <String>{};
    final result = <ToolResultImage>[];
    for (final tool in widget.toolBlocks) {
      if (tool.name != 'generate_image') continue;
      final out = widget.toolOutputs[tool.id];
      if (out == null || out.isEmpty) continue;
      for (final img in extractToolResultImages(out)) {
        if (seen.add(img.value)) {
          result.add(img);
        }
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final uniqueNames = <String>[];
    for (final tool in widget.toolBlocks) {
      final label = _shortToolName(tool.name);
      if (!uniqueNames.contains(label)) {
        uniqueNames.add(label);
      }
    }
    final summaryTools = uniqueNames.length <= 3
        ? uniqueNames.join(' · ')
        : '${uniqueNames.take(3).join(' · ')} 等';
    final hasError = _hasError;
    final inlineImages = _inlineGeneratedImages;
    var totalDurationMs = 0;
    var hasAnyDuration = false;
    for (final tool in widget.toolBlocks) {
      final ms = widget.toolDurations[tool.id];
      if (ms != null) {
        totalDurationMs += ms;
        hasAnyDuration = true;
      }
    }
    final durationSuffix =
        hasAnyDuration ? ' · ${formatToolDuration(totalDurationMs)}' : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Material(
          color: isDark
              ? theme.colorScheme.surfaceContainerHigh
              : theme.colorScheme.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const ValueKey('collapsed-tool-steps'),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    hasError
                        ? Icons.error_outline_rounded
                        : Icons.check_circle_outline_rounded,
                    size: 16,
                    color: hasError
                        ? theme.colorScheme.error
                        : AppColors.statusGreen,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已完成 ${widget.toolBlocks.length} 步操作 · $summaryTools$durationSuffix',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (!_expanded && inlineImages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final image in inlineImages)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: WorkspaceImagePreview(image: image),
                  ),
              ],
            ),
          ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final toolUse in widget.toolBlocks)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ToolCallCard(
                          toolUse: toolUse,
                          toolOutput: widget.toolOutputs[toolUse.id],
                          durationMs: widget.toolDurations[toolUse.id],
                        ),
                        if (toolUse.name == 'browser')
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: widget.onOpenBrowser,
                              icon: const Icon(
                                Icons.open_in_new_rounded,
                                size: 15,
                              ),
                              label: const Text('查看实时浏览器'),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _ToolApprovalBanner extends StatelessWidget {
  const _ToolApprovalBanner({
    required this.approval,
    required this.policyMode,
    required this.onChangePolicy,
    required this.onRespond,
  });

  final PendingToolApproval approval;
  final String policyMode;
  final ValueChanged<String> onChangePolicy;
  final void Function(
    bool approved, {
    bool allowForSession,
    bool allowBashPrefix,
  }) onRespond;

  static String _policyShortLabel(String mode) => switch (mode) {
        PreferencesService.toolApprovalAlways => '每次询问',
        PreferencesService.toolApprovalAuto => '仅高危',
        PreferencesService.toolApprovalSandboxAuto => '沙盒自动',
        _ => '会话首次',
      };

  Future<void> _showPolicyPicker(BuildContext context) async {
    const options = [
      (
        PreferencesService.toolApprovalSandboxAuto,
        '沙盒自动',
        '沙盒内读写与 bash 自动执行，仅外发与无障碍操作询问',
      ),
      (
        PreferencesService.toolApprovalAuto,
        '仅高危',
        '仅 bash / 无障碍首次询问，本会话允许后不再重复',
      ),
      (
        PreferencesService.toolApprovalSessionFirst,
        '会话首次',
        '写入、bash、手机工具在当前会话首次调用时询问',
      ),
      (
        PreferencesService.toolApprovalAlways,
        '每次询问',
        '除只读安全工具外，每次执行前都征求同意',
      ),
    ];
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '切换工具审批策略',
                style: Theme.of(ctx)
                    .textTheme
                    .titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              for (final (value, label, subtitle) in options)
                ListTile(
                  key: ValueKey('approval-policy-option-$value'),
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  dense: true,
                  leading: Icon(
                    policyMode == value
                        ? Icons.radio_button_checked_rounded
                        : Icons.radio_button_off_rounded,
                    size: 20,
                    color: policyMode == value ? cs.primary : cs.outline,
                  ),
                  title: Text(
                    label,
                    style: TextStyle(
                      fontWeight: policyMode == value
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                  subtitle: Text(
                    subtitle,
                    style: const TextStyle(fontSize: 12),
                  ),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    onChangePolicy(value);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDanger = approval.risk == ToolRisk.dangerous;
    final badgeColor = isDanger ? AppColors.statusRed : AppColors.statusAmber;
    final prettyArgs = const JsonEncoder.withIndent('  ')
        .convert(approval.arguments);
    final allowSessionOption = approval.toolName != 'phone_send';
    final preferSessionPrimary = allowSessionOption &&
        policyMode != PreferencesService.toolApprovalAlways;
    final safeBashPrefix = approval.toolName == 'bash'
        ? ToolPolicy.extractAllowableBashPrefix(
            approval.arguments['command']?.toString() ?? '',
          )
        : null;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: badgeColor.withValues(alpha: 0.6), width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.shield_outlined, size: 18, color: badgeColor),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '请求执行工具：${approval.toolName}',
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                  ),
                ),
              ),
              InkWell(
                key: const ValueKey('approval-policy-pill'),
                borderRadius: BorderRadius.circular(999),
                onTap: () => _showPolicyPicker(context),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _policyShortLabel(policyMode),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 14,
                        color: cs.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxHeight: 110),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: SingleChildScrollView(
              child: Text(
                prettyArgs,
                style: const TextStyle(
                  fontFamily: 'DejaVuSansMono',
                  fontSize: 11.5,
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (preferSessionPrimary) ...[
                FilledButton(
                  key: const ValueKey('approval-allow-session-button'),
                  onPressed: () => onRespond(true, allowForSession: true),
                  child: const Text('本会话允许'),
                ),
                FilledButton.tonal(
                  key: const ValueKey('approval-allow-once-button'),
                  onPressed: () => onRespond(true),
                  child: const Text('仅本次'),
                ),
              ] else ...[
                FilledButton(
                  key: const ValueKey('approval-allow-once-button'),
                  onPressed: () => onRespond(true),
                  child: const Text('仅本次允许'),
                ),
                if (allowSessionOption)
                  FilledButton.tonal(
                    key: const ValueKey('approval-allow-session-button'),
                    onPressed: () => onRespond(true, allowForSession: true),
                    child: const Text('本会话允许'),
                  ),
              ],
              if (safeBashPrefix != null)
                OutlinedButton.icon(
                  key: const ValueKey('approval-allow-prefix-button'),
                  onPressed: () => onRespond(true, allowBashPrefix: true),
                  icon: const Icon(Icons.bolt_rounded, size: 16),
                  label: Text('始终允许 $safeBashPrefix'),
                ),
              OutlinedButton(
                onPressed: () => onRespond(false),
                child: const Text('拒绝'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _UserImageAttachmentThumb extends StatefulWidget {
  const _UserImageAttachmentThumb({
    super.key,
    required this.image,
  });

  final ImageContent image;

  @override
  State<_UserImageAttachmentThumb> createState() =>
      _UserImageAttachmentThumbState();
}

class _UserImageAttachmentThumbState extends State<_UserImageAttachmentThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _decode();
  }

  @override
  void didUpdateWidget(_UserImageAttachmentThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.data != widget.image.data) {
      _decode();
    }
  }

  void _decode() {
    try {
      final raw = widget.image.data.trim();
      final payload = raw.contains(',') ? raw.split(',').last : raw;
      _bytes = base64Decode(payload);
    } catch (_) {
      _bytes = null;
    }
  }

  void _openFullPreview(BuildContext context, Uint8List bytes) {
    showDialog<void>(
      context: context,
      barrierColor: Colors.black87,
      builder: (ctx) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Stack(
          children: [
            Center(
              child: InteractiveViewer(
                minScale: 0.6,
                maxScale: 4.0,
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
            Positioned(
              top: 12,
              right: 12,
              child: SafeArea(
                child: IconButton.filled(
                  tooltip: '关闭',
                  style: IconButton.styleFrom(
                    backgroundColor: Colors.black54,
                    foregroundColor: Colors.white,
                  ),
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.pop(ctx),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    final cs = Theme.of(context).colorScheme;
    if (bytes == null || bytes.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.image_outlined, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                widget.image.filename?.isNotEmpty == true
                    ? widget.image.filename!
                    : '图片附件',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }

    return GestureDetector(
      onTap: () => _openFullPreview(context, bytes),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: 200,
            maxHeight: 160,
          ),
          child: Image.memory(
            bytes,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              color: cs.surfaceContainerHighest,
              child: const Icon(Icons.broken_image_outlined, size: 22),
            ),
          ),
        ),
      ),
    );
  }
}

class _ContextBreakdownCard extends StatelessWidget {
  const _ContextBreakdownCard({
    super.key,
    required this.breakdown,
    this.auxModel,
    this.fallbackModels = const [],
  });

  final ContextBreakdown breakdown;
  final String? auxModel;
  final List<String> fallbackModels;

  String _fmt(int tokens) {
    if (tokens >= 1000) {
      return '${(tokens / 1000).toStringAsFixed(tokens >= 10000 ? 0 : 1)}k';
    }
    return '$tokens';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final total = breakdown.estimatedTotalTokens;
    final segments = <(String, int, Color)>[
      ('系统', breakdown.systemPromptTokens, cs.primary),
      ('技能', breakdown.skillsCatalogTokens, Colors.teal),
      ('工具', breakdown.toolDefinitionsTokens, AppColors.statusAmber),
      ('对话', breakdown.conversationTokens, Colors.indigoAccent),
      ('结果', breakdown.toolResultsTokens, Colors.deepPurpleAccent),
    ];
    final cachePct = breakdown.cacheHitPercent;
    final hasAuxOrFallback =
        (auxModel != null && auxModel!.trim().isNotEmpty) ||
            fallbackModels.isNotEmpty;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.donut_large_rounded, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '当前会话上下文构成',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '约 ${_fmt(total)} / ${_fmt(breakdown.budgetTokens)} tok',
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.mutedText,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 7,
              color: cs.surfaceContainerHighest,
              child: total <= 0
                  ? null
                  : Row(
                      children: [
                        for (final seg in segments)
                          if (seg.$2 > 0)
                            Expanded(
                              flex: seg.$2,
                              child: Container(color: seg.$3),
                            ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: [
              for (final seg in segments)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: seg.$3,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${seg.$1} ${_fmt(seg.$2)}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.mutedText,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          if (cachePct != null) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.statusGreen.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                'Prompt Cache 命中 $cachePct%（上次输入 ${breakdown.lastInputTokens ?? 0} tok）',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: AppColors.statusGreen,
                ),
              ),
            ),
          ],
          if (hasAuxOrFallback) ...[
            const SizedBox(height: 6),
            Text(
              [
                if (auxModel != null && auxModel!.trim().isNotEmpty)
                  '辅助模型：${auxModel!.trim()}',
                if (fallbackModels.isNotEmpty)
                  '备用：${fallbackModels.join(' → ')}',
              ].join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.mutedText,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MessageOutlineSheet extends StatelessWidget {
  const _MessageOutlineSheet({required this.session});

  final ChatSession session;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final coveredCount = session.contextSummary?.coveredMessageCount ?? 0;

    final turns = <({int floor, int originalIndex, ChatMessage message})>[];
    var floor = 0;
    for (var i = 0; i < session.messages.length; i++) {
      final msg = session.messages[i];
      final isToolCarrier = msg.content.isNotEmpty &&
          msg.content.every((c) => c is ToolResultContent);
      if (msg.role == 'user' && !isToolCarrier) {
        floor++;
        turns.add((floor: floor, originalIndex: i, message: msg));
      }
    }

    // Build rows with an optional compaction boundary divider inserted right
    // after the last user turn that falls inside coveredMessageCount.
    final rows = <Widget>[];
    var insertedCompactionMarker = false;
    for (final turn in turns) {
      if (!insertedCompactionMarker &&
          coveredCount > 0 &&
          turn.originalIndex >= coveredCount) {
        insertedCompactionMarker = true;
        rows.add(_buildCompactionDivider(cs, coveredCount));
      }
      final preview = turn.message.textContent.trim().replaceAll('\n', ' ');
      final timeStr =
          '${turn.message.timestamp.hour.toString().padLeft(2, '0')}:'
          '${turn.message.timestamp.minute.toString().padLeft(2, '0')}';
      final isCompacted = coveredCount > 0 && turn.originalIndex < coveredCount;

      rows.add(
        ListTile(
          key: ValueKey('outline-turn-${turn.originalIndex}'),
          dense: true,
          leading: CircleAvatar(
            radius: 13,
            backgroundColor: isCompacted
                ? cs.surfaceContainerHighest
                : cs.primaryContainer,
            child: Text(
              '#${turn.floor}',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: isCompacted
                    ? cs.onSurfaceVariant
                    : cs.onPrimaryContainer,
              ),
            ),
          ),
          title: Text(
            preview.isEmpty ? '（附件消息）' : preview,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: isCompacted ? cs.onSurfaceVariant : null,
            ),
          ),
          trailing: Text(
            timeStr,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          onTap: () => Navigator.of(context).pop(turn.originalIndex),
        ),
      );
    }
    if (!insertedCompactionMarker && coveredCount > 0) {
      rows.add(_buildCompactionDivider(cs, coveredCount));
    }

    return SafeArea(
      child: ConstrainedBox(
        key: const ValueKey('chat-outline-sheet'),
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '消息目录（共 ${turns.length} 轮提问）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: Text('暂无可跳转的对话楼层')),
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  children: rows,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactionDivider(ColorScheme cs, int coveredCount) {
    return Container(
      key: const ValueKey('outline-compaction-marker'),
      margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.compress_rounded, size: 15, color: cs.onSecondaryContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '以上前 $coveredCount 条消息已压缩为上下文摘要',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: cs.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
