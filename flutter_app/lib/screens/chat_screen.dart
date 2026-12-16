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
import '../services/engine_handoff_service.dart';
import '../services/file_attachment_service.dart';
import '../services/haptics_service.dart';
import '../services/llm_service.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import '../services/tools/todo_write_tool.dart';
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
import '../widgets/chat/composer_context_ring.dart';
import '../widgets/chat/engine_handoff_sheet.dart';
import '../widgets/chat/fullscreen_composer_sheet.dart';
import '../widgets/chat/phone_takeover_banner.dart';
import '../widgets/chat/tool_approval_banner.dart';

part '../widgets/chat/chat_screen_actions.dart';
part '../widgets/chat/chat_model_picker_sheet.dart';
part '../widgets/chat/chat_body_sections.dart';
part '../widgets/chat/chat_composer_bar.dart';
part '../widgets/chat/message_bubble.dart';
part '../widgets/chat/tool_step_group.dart';
part '../widgets/chat/context_breakdown_card.dart';
part '../widgets/chat/message_outline_sheet.dart';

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

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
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
  Timer? _draftSaveDebounce;
  String? _pendingDraftSessionId;
  String? _pendingDraftText;
  void Function(String sessionId, String text)? _pendingDraftSaver;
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
    WidgetsBinding.instance.addObserver(this);
    _inputController.addListener(_onInputChanged);
    _inputFocus.addListener(_onInputChanged);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _flushPendingDraftSave();
    }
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
    _flushPendingDraftSave();
    WidgetsBinding.instance.removeObserver(this);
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


  void _updateState(VoidCallback fn) => setState(fn);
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
                    if (value == 'engine_handoff') {
                      unawaited(_openEngineHandoff(provider, session));
                    } else if (value == 'outline') {
                      _openMessageOutlineSheet(provider, session);
                    } else if (value == 'export_md') {
                      _exportSessionMarkdown(provider, session);
                    }
                  },
                  itemBuilder: (_) => [
                    SmoothPopupMenuItem<String>(
                      key: const ValueKey('chat-menu-engine-handoff'),
                      value: 'engine_handoff',
                      enabled: !provider.isRunning && session != null,
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.swap_horiz_rounded, size: 18),
                          SizedBox(width: 10),
                          Flexible(
                            child: Text(
                              '换引擎接着做',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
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
              if (provider.pendingPhoneTakeover != null)
                PhoneTakeoverBanner(
                  prompt: provider.pendingPhoneTakeover!,
                  onDone: () => provider.resolvePhoneTakeover('done'),
                  onSkip: () => provider.resolvePhoneTakeover('skipped'),
                ),
              if (provider.pendingApproval != null)
                ToolApprovalBanner(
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

}
