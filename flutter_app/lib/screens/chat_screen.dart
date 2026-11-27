import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../models/chat_models.dart';
import '../providers/chat_provider.dart';
import '../services/browser_service.dart';
import '../services/file_attachment_service.dart';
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
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();
  final _inputFocus = FocusNode();
  String? _loadedDraftSessionId;

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    _inputFocus.dispose();
    super.dispose();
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
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLowest,
          border: Border(top: BorderSide(color: cs.outlineVariant)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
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
                  icon: const Icon(Icons.attach_file_rounded),
                  onPressed:
                      provider.isRunning ? null : () => _pickAttachment(provider),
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
                        hintText: '给 Agent 下达任务...',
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
                const SizedBox(width: 8),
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
    final isDark = theme.brightness == Brightness.dark;
    final isUser = message.role == 'user';

    if (isUser) {
      final bubbleBg =
          isDark ? AppColors.darkUserBubble : AppColors.lightUserBubble;
      final bubbleBorder = isDark
          ? AppColors.darkUserBubbleBorder
          : AppColors.lightUserBubbleBorder;
      final bubbleText =
          isDark ? AppColors.darkUserBubbleText : AppColors.lightUserBubbleText;
      final selectionColor =
          isDark ? AppColors.darkSelection : AppColors.lightSelection;
      final handleColor =
          isDark ? const Color(0xFF38BDF8) : AppColors.accent;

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
                color: bubbleBg,
                border: Border.all(color: bubbleBorder),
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
                    cursorColor: handleColor,
                    selectionColor: selectionColor,
                    selectionHandleColor: handleColor,
                  ),
                ),
                child: SelectableText(
                  message.textContent,
                  style: TextStyle(color: bubbleText, height: 1.45),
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
