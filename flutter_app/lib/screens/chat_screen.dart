import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../app.dart';
import '../models/chat_models.dart';
import '../providers/chat_provider.dart';
import '../services/browser_service.dart';
import '../services/file_attachment_service.dart';
import '../services/native_bridge.dart';
import '../services/tools/tool_policy.dart';
import '../widgets/agent_status_bar.dart';
import '../widgets/claw_brand_mark.dart';
import '../widgets/pasted_text_blocks.dart';
import '../widgets/reasoning_text_panel.dart';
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
  });

  final bool showDrawerButton;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  static const _uuid = Uuid();
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();
  final _inputFocus = FocusNode();
  String? _loadedDraftSessionId;
  bool _recordingVoice = false;
  bool _transcribingVoice = false;
  bool _listeningSystemSpeech = false;
  String? _voiceOperationId;

  @override
  void initState() {
    super.initState();
    _inputController.addListener(_onInputChanged);
  }

  void _onInputChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _inputController.removeListener(_onInputChanged);
    final activeVoiceOp = _voiceOperationId;
    if (activeVoiceOp != null) {
      NativeBridge.stopRecording(activeVoiceOp).catchError((_) => null);
    }
    if (_listeningSystemSpeech) {
      NativeBridge.cancelSpeechRecognition().catchError((_) => false);
    }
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
    _inputFocus.requestFocus();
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
    if (sid == null || sid == _loadedDraftSessionId) return;
    _loadedDraftSessionId = sid;
    final draft = provider.draftForSession(sid);
    if (_inputController.text != draft) {
      _inputController.text = draft;
      _inputController.selection =
          TextSelection.collapsed(offset: draft.length);
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _send(ChatProvider provider, [String? presetText]) async {
    final text = presetText ?? _inputController.text;
    if (text.trim().isEmpty && provider.pendingAttachments.isEmpty) return;
    if (presetText == null) {
      _inputController.clear();
    }
    _scrollToBottom();
    await provider.sendMessage(text);
    _scrollToBottom();
  }

  Future<void> _pickAttachment(ChatProvider provider) async {
    try {
      final files = await FileAttachmentService.pickFiles();
      if (files.isEmpty) return;
      final prepared = <PreparedAttachment>[];
      for (final file in files) {
        prepared.add(await FileAttachmentService.prepareForMessage(file));
      }
      provider.addAttachments(prepared);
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
        final cs = Theme.of(ctx).colorScheme;
        final maxSheetHeight = MediaQuery.of(ctx).size.height * 0.72;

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
                      Text(
                        '切换模型',
                        style: Theme.of(ctx)
                            .textTheme
                            .titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const ModelApiSettingsScreen(),
                            ),
                          ).then((_) => provider.notifyProfilesChanged());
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
                        for (var idx = 0; idx < profiles.length; idx++) ...[
                          if (idx > 0) const SizedBox(height: 10),
                          Builder(builder: (_) {
                            final p = profiles[idx];
                            final models = p.selectableModels;
                            final missingKey = p.apiKey.trim().isEmpty;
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
        final session = provider.currentSession;
        final messages = session?.messages ?? const <ChatMessage>[];

        return Scaffold(
          drawer: widget.showDrawerButton
              ? ChatSessionsScreen(
                  embedded: false,
                  onSessionSelected: () => Navigator.of(context).pop(),
                )
              : null,
          appBar: AppBar(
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
              if (browser.hasSession)
                IconButton(
                  tooltip: browser.isLoading ? '浏览器加载中' : '查看内置浏览器',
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
              IconButton(
                tooltip: '新对话',
                icon: const Icon(Icons.edit_square, size: 20),
                onPressed: () => provider.createNewSession(),
              ),
              IconButton(
                tooltip: '设置',
                icon: const Icon(Icons.tune_rounded, size: 20),
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const SettingsScreen()),
                  );
                },
              ),
            ],
          ),
          body: Column(
            children: [
              const AgentStatusBar(),
              Expanded(
                child: messages.isEmpty && !provider.isRunning
                    ? _buildEmptyState(context, provider, cs)
                    : _buildMessageList(context, provider, messages),
              ),
              if (provider.pendingApproval != null)
                _ToolApprovalBanner(
                  approval: provider.pendingApproval!,
                  onRespond: provider.respondToToolApproval,
                ),
              _buildComposer(context, provider, cs),
            ],
          ),
        );
      },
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

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540),
          child: Column(
            children: [
              const ClawBrandMark(size: 62),
              const SizedBox(height: 16),
              Text(
                '口袋本地 Agent',
                style: Theme.of(context)
                    .textTheme
                    .headlineSmall
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                '嵌入式 Alpine Linux · 内置 WebView 浏览器 · Android 原生与无障碍自动化',
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: AppColors.mutedText),
              ),
              if (!provider.hasConfiguredApiKey) ...[
                const SizedBox(height: 18),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const ModelApiSettingsScreen(),
                      ),
                    );
                  },
                  icon: const Icon(Icons.key_rounded, size: 18),
                  label: const Text('先配置模型 API Key'),
                ),
              ],
              const SizedBox(height: 22),
              LayoutBuilder(
                builder: (context, constraints) {
                  final twoCols = constraints.maxWidth >= 380;
                  final cardWidth = twoCols
                      ? (constraints.maxWidth - 10) / 2
                      : constraints.maxWidth;
                  return Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final item in starters)
                        SizedBox(
                          width: cardWidth,
                          child: InkWell(
                            onTap: () => _send(provider, item.$3),
                            borderRadius: BorderRadius.circular(AppRadii.m),
                            child: Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerLow,
                                borderRadius: BorderRadius.circular(AppRadii.m),
                                border: Border.all(color: cs.outlineVariant),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Icon(item.$1, size: 18, color: cs.primary),
                                  const SizedBox(width: 10),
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
                                        const SizedBox(height: 3),
                                        Text(
                                          item.$3,
                                          maxLines: 2,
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
              const SizedBox(height: 20),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const BrowserScreen(),
                        ),
                      );
                    },
                    icon: const Icon(Icons.public_rounded, size: 16),
                    label: const Text('内置浏览器'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => WorkspaceBrowserScreen(
                            workspace: provider.activeWorkspace,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.folder_outlined, size: 16),
                    label: const Text('工作区'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => const TerminalScreen(),
                        ),
                      );
                    },
                    icon: const Icon(Icons.terminal_rounded, size: 16),
                    label: const Text('Linux 终端'),
                  ),
                ],
              ),
            ],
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
    // Map tool_use_id -> output for pairing inline ToolCallCards.
    final toolOutputs = <String, String>{};
    for (final msg in messages) {
      for (final block in msg.content) {
        if (block is ToolResultContent) {
          toolOutputs[block.toolUseId] = block.output;
        }
      }
    }

    // Filter out pure tool_result user carrier messages (already shown on ToolCallCard).
    final visible = messages.where((m) {
      if (m.role == 'user' &&
          m.content.isNotEmpty &&
          m.content.every((c) => c is ToolResultContent)) {
        return false;
      }
      return true;
    }).toList();

    final showStreamingBubble = provider.isRunning &&
        (provider.streamingText.isNotEmpty ||
            provider.streamingReasoning.isNotEmpty ||
            provider.activeToolName != null);

    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 18),
      itemCount: visible.length + (showStreamingBubble ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == visible.length) {
          return _buildStreamingBubble(context, provider);
        }
        final msg = visible[index];
        final isLastAssistant =
            msg.role == 'assistant' && index == visible.length - 1;
        return _MessageBubble(
          message: msg,
          toolOutputs: toolOutputs,
          showRegenerate: isLastAssistant && !provider.isRunning,
          onRegenerate: provider.regenerateLastResponse,
          onOpenBrowser: () {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const BrowserScreen()),
            );
          },
        );
      },
    );
  }

  Widget _buildStreamingBubble(BuildContext context, ChatProvider provider) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (provider.streamingReasoning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ReasoningTextPanel(
                text: provider.streamingReasoning,
                isStreaming: true,
              ),
            ),
          if (provider.streamingText.isNotEmpty)
            StreamingText(
              text: provider.streamingText,
              isStreaming: true,
            ),
          if (provider.activeToolName != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: cs.primary.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(AppRadii.s),
                  border: Border.all(color: cs.primary.withValues(alpha: 0.25)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '正在调用 ${provider.activeToolName}...',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.primary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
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
    final showSlashHints = trimmedInput.startsWith('/') &&
        !trimmedInput.contains(' ') &&
        (provider.prefs.imageGenModel.isNotEmpty ||
            provider.prefs.videoGenModel.isNotEmpty);
    final hasStt = provider.prefs.sttModel.isNotEmpty;

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLowest,
          border: Border(top: BorderSide(color: cs.outlineVariant)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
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
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: '添加附件',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  icon: const Icon(Icons.attach_file_rounded),
                  onPressed:
                      provider.isRunning ? null : () => _pickAttachment(provider),
                ),
                IconButton(
                  key: const ValueKey('composer-voice-button'),
                  tooltip: _recordingVoice
                      ? '停止录音并转写'
                      : (_listeningSystemSpeech
                          ? '结束系统语音识别'
                          : (_transcribingVoice
                              ? '正在转写...'
                              : (hasStt ? '语音输入（STT 模型转写）' : '语音输入'))),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                  icon: _transcribingVoice
                      ? SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.primary,
                          ),
                        )
                      : Icon(
                          (_recordingVoice || _listeningSystemSpeech)
                              ? Icons.stop_circle_rounded
                              : Icons.mic_none_rounded,
                          color: (_recordingVoice || _listeningSystemSpeech)
                              ? AppColors.statusRed
                              : null,
                        ),
                  onPressed: _transcribingVoice
                      ? null
                      : () => _toggleVoiceInput(provider),
                ),
                Expanded(
                  child: ComposerFieldMarker(
                    child: TextField(
                      controller: _inputController,
                      focusNode: _inputFocus,
                      minLines: 1,
                      maxLines: 5,
                      textInputAction: TextInputAction.newline,
                      onChanged: (value) {
                        final sid = provider.currentSessionId;
                        if (sid != null) {
                          provider.saveDraft(sid, value);
                        }
                      },
                      decoration: InputDecoration(
                        hintText: _recordingVoice
                            ? '正在录音，点击麦克风停止并转写...'
                            : (_listeningSystemSpeech
                                ? '请说话，正在系统语音识别...'
                                : (provider.isRunning
                                    ? '生成中，可输入下一条排队或插话...'
                                    : '给 Agent 下达任务（/image 直出生图）...')),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(22),
                          borderSide: BorderSide(color: cs.outlineVariant),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(22),
                          borderSide: BorderSide(color: cs.outlineVariant),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (provider.isRunning && trimmedInput.isNotEmpty) ...[
                  IconButton.filledTonal(
                    key: const ValueKey('composer-queue-send-button'),
                    tooltip: '排队发送',
                    icon: const Icon(Icons.schedule_send_rounded, size: 20),
                    onPressed: () => _send(provider),
                  ),
                  const SizedBox(width: 6),
                ],
                provider.isRunning
                    ? IconButton.filled(
                        tooltip: '停止',
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.statusRed,
                          foregroundColor: Colors.white,
                        ),
                        icon: const Icon(Icons.stop_rounded),
                        onPressed: provider.cancelAgent,
                      )
                    : IconButton.filled(
                        tooltip: '发送',
                        icon: const Icon(Icons.arrow_upward_rounded),
                        onPressed: () => _send(provider),
                      ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.toolOutputs,
    required this.showRegenerate,
    required this.onRegenerate,
    required this.onOpenBrowser,
  });

  final ChatMessage message;
  final Map<String, String> toolOutputs;
  final bool showRegenerate;
  final VoidCallback onRegenerate;
  final VoidCallback onOpenBrowser;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isUser = message.role == 'user';

    if (isUser) {
      final bubblePalette = AppBubblePalette.of(context);

      return LayoutBuilder(
        builder: (context, constraints) {
          final maxBubble = constraints.maxWidth.isFinite
              ? constraints.maxWidth * 0.82
              : MediaQuery.of(context).size.width * 0.82;
          return Align(
            alignment: Alignment.centerRight,
            child: Container(
              key: const ValueKey('user-message-bubble'),
              constraints: BoxConstraints(maxWidth: maxBubble),
              margin: const EdgeInsets.symmetric(vertical: 6),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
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
              child: Theme(
                data: theme.copyWith(
                  textSelectionTheme: TextSelectionThemeData(
                    cursorColor: bubblePalette.selectionHandleColor,
                    selectionColor: bubblePalette.selectionColor,
                    selectionHandleColor: bubblePalette.selectionHandleColor,
                  ),
                ),
                child: SelectableText(
                  message.textContent,
                  style: TextStyle(
                    color: bubblePalette.userBubbleText,
                    height: 1.45,
                  ),
                ),
              ),
            ),
          );
        },
      );
    }

    final textBlocks = message.content.whereType<TextContent>().toList();
    final toolBlocks = message.content.whereType<ToolUseContent>().toList();
    final reasoning = textBlocks
        .map((t) => t.reasoningContent ?? '')
        .where((s) => s.isNotEmpty)
        .join('\n\n');
    final bodyText = textBlocks.map((t) => t.text).join('\n\n').trim();
    final collapseTools = toolBlocks.length >= 2 &&
        toolBlocks.every((t) => toolOutputs.containsKey(t.id));

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (reasoning.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ReasoningTextPanel(text: reasoning),
            ),
          if (collapseTools)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _ToolStepGroup(
                toolBlocks: toolBlocks,
                toolOutputs: toolOutputs,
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
          if (bodyText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  IconButton(
                    tooltip: '复制',
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    visualDensity: VisualDensity.compact,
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
                  if (showRegenerate)
                    IconButton(
                      tooltip: '重新生成',
                      icon: const Icon(Icons.refresh_rounded, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: onRegenerate,
                    ),
                  if (message.outputTokens != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Text(
                        '${message.inputTokens ?? 0}↑ ${message.outputTokens}↓ tok',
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
    required this.onOpenBrowser,
  });

  final List<ToolUseContent> toolBlocks;
  final Map<String, String> toolOutputs;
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
                      '已完成 ${widget.toolBlocks.length} 步操作 · $summaryTools',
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
    required this.onRespond,
  });

  final PendingToolApproval approval;
  final void Function(bool approved, {bool allowForSession}) onRespond;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDanger = approval.risk == ToolRisk.dangerous;
    final badgeColor = isDanger ? AppColors.statusRed : AppColors.statusAmber;
    final prettyArgs = const JsonEncoder.withIndent('  ')
        .convert(approval.arguments);
    final allowSessionOption = approval.toolName != 'phone_send';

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
              FilledButton(
                onPressed: () => onRespond(true),
                child: const Text('仅本次允许'),
              ),
              if (allowSessionOption)
                FilledButton.tonal(
                  onPressed: () => onRespond(true, allowForSession: true),
                  child: const Text('本会话允许'),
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
