import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../app.dart';
import '../services/browser_service.dart';

/// Interactive live WebView surface shared with [BrowserTool].
///
/// Users can watch the agent browse in real time, manually sign in or complete
/// verification flows, and return directly to Chat with the session intact.
/// Automatically pauses WebView media playback and `requestAnimationFrame`
/// loops when the screen is hidden behind another route, popped, or
/// backgrounded.
class BrowserScreen extends StatefulWidget {
  const BrowserScreen({
    super.key,
    this.initialUrl,
    this.initialWorkspaceHtmlPath,
    @visibleForTesting this.onWebViewPauseStateChanged,
  });

  final String? initialUrl;
  final String? initialWorkspaceHtmlPath;

  /// Optional test observer notified whenever the screen toggles WebView
  /// pause/resume state due to app lifecycle or route visibility changes.
  final void Function(bool paused)? onWebViewPauseStateChanged;

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen>
    with WidgetsBindingObserver {
  static const String _pauseWebViewJs = '''
(function(){
  try {
    window.__clawchatPaused = true;
    var media = document.querySelectorAll('video,audio');
    for (var i = 0; i < media.length; i++) {
      var m = media[i];
      if (!m.paused) {
        m.dataset.clawchatWasPlaying = '1';
        m.pause();
      }
    }
    if (!window.__clawchatOrigRaf && typeof window.requestAnimationFrame === 'function') {
      window.__clawchatOrigRaf = window.requestAnimationFrame.bind(window);
      window.__clawchatDeferredRaf = [];
      window.requestAnimationFrame = function(cb) {
        if (window.__clawchatPaused) {
          if (window.__clawchatDeferredRaf.length < 64) {
            window.__clawchatDeferredRaf.push(cb);
          }
          return 0;
        }
        return window.__clawchatOrigRaf(cb);
      };
    }
  } catch (_) {}
})();
''';

  static const String _resumeWebViewJs = '''
(function(){
  try {
    window.__clawchatPaused = false;
    var media = document.querySelectorAll('video,audio');
    for (var i = 0; i < media.length; i++) {
      var m = media[i];
      if (m.dataset && m.dataset.clawchatWasPlaying === '1') {
        delete m.dataset.clawchatWasPlaying;
        var p = m.play();
        if (p && typeof p.catch === 'function') p.catch(function(){});
      }
    }
    if (window.__clawchatOrigRaf && Array.isArray(window.__clawchatDeferredRaf)) {
      var q = window.__clawchatDeferredRaf.splice(0);
      for (var j = 0; j < q.length; j++) {
        window.__clawchatOrigRaf(q[j]);
      }
    }
  } catch (_) {}
})();
''';

  late final TextEditingController _urlController;
  BrowserService? _browser;
  bool _editingUrl = false;
  bool _appBackgrounded = false;
  bool _routeVisible = true;
  bool? _webViewPaused;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final initialState = WidgetsBinding.instance.lifecycleState;
    _appBackgrounded = initialState == AppLifecycleState.paused ||
        initialState == AppLifecycleState.hidden ||
        initialState == AppLifecycleState.detached;
    final browser = context.read<BrowserService>();
    _browser = browser;
    final initialDisplay = widget.initialWorkspaceHtmlPath != null
        ? 'workspace://${widget.initialWorkspaceHtmlPath}'
        : (widget.initialUrl ?? browser.currentUrl);
    _urlController = TextEditingController(text: initialDisplay);
    if (widget.initialWorkspaceHtmlPath != null &&
        widget.initialWorkspaceHtmlPath!.isNotEmpty) {
      browser.openWorkspaceHtml(widget.initialWorkspaceHtmlPath!).then((res) {
        if (!mounted || res['ok'] == true) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(res['error']?.toString() ?? '无法预览 HTML 文件')),
        );
      });
    } else if (widget.initialUrl != null &&
        widget.initialUrl!.isNotEmpty &&
        browser.currentUrl != widget.initialUrl) {
      browser.open(widget.initialUrl!);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _browser = context.read<BrowserService>();
    final tickerEnabled = TickerMode.of(context);
    final routeIsCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    _routeVisible = tickerEnabled && routeIsCurrent;
    _syncWebViewPauseState();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _appBackgrounded = false;
        break;
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _appBackgrounded = true;
        break;
      case AppLifecycleState.inactive:
        return;
    }
    _syncWebViewPauseState();
  }

  @override
  void deactivate() {
    _routeVisible = false;
    _syncWebViewPauseState();
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _routeVisible = false;
    _syncWebViewPauseState();
    _urlController.dispose();
    super.dispose();
  }

  void _syncWebViewPauseState() {
    final shouldPause = _appBackgrounded || !_routeVisible;
    if (_webViewPaused == shouldPause) return;
    _webViewPaused = shouldPause;
    widget.onWebViewPauseStateChanged?.call(shouldPause);
    final browser = _browser;
    if (browser == null || !browser.hasSession) return;
    _runPauseResumeScript(browser, paused: shouldPause);
  }

  void _runPauseResumeScript(BrowserService browser, {required bool paused}) {
    try {
      final controller = browser.webViewController;
      unawaited(
        controller
            .runJavaScript(paused ? _pauseWebViewJs : _resumeWebViewJs)
            .catchError((Object _) {}),
      );
    } catch (_) {
      // Safe no-op on host tests or injected non-WebView backends.
    }
  }

  Future<void> _navigateToInput() async {
    var raw = _urlController.text.trim();
    if (raw.isEmpty) return;
    if (!raw.contains('://')) {
      if (raw.contains('.') && !raw.contains(' ')) {
        raw = 'https://$raw';
      } else {
        raw = 'https://duckduckgo.com/?q=${Uri.encodeQueryComponent(raw)}';
      }
    }
    setState(() => _editingUrl = false);
    FocusScope.of(context).unfocus();
    final res = await context.read<BrowserService>().open(raw);
    if (!mounted) return;
    if (res['ok'] != true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(res['error']?.toString() ?? '无法打开链接')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<BrowserService>(
      builder: (context, browser, _) {
        if (!_editingUrl &&
            browser.currentUrl.isNotEmpty &&
            _urlController.text != browser.currentUrl) {
          _urlController.text = browser.currentUrl;
        }

        return Scaffold(
          appBar: AppBar(
            titleSpacing: 4,
            title: SizedBox(
              height: 40,
              child: TextField(
                controller: _urlController,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                style: const TextStyle(fontSize: 13.5),
                onTap: () => setState(() => _editingUrl = true),
                onSubmitted: (_) => _navigateToInput(),
                decoration: InputDecoration(
                  hintText: '输入网址或搜索...',
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  prefixIcon: Icon(
                    browser.currentUrl.startsWith('https://')
                        ? Icons.lock_outline_rounded
                        : Icons.public_rounded,
                    size: 16,
                  ),
                  suffixIcon: browser.isLoading
                      ? const Padding(
                          padding: EdgeInsets.all(10),
                          child: SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : IconButton(
                          icon: const Icon(Icons.arrow_forward_rounded, size: 18),
                          onPressed: _navigateToInput,
                        ),
                ),
              ),
            ),
            actions: [
              IconButton(
                tooltip: '后退',
                icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18),
                onPressed: () => browser.navigate('back'),
              ),
              IconButton(
                tooltip: '刷新',
                icon: const Icon(Icons.refresh_rounded, size: 20),
                onPressed: () => browser.navigate('reload'),
              ),
            ],
          ),
          body: Column(
            children: [
              if (browser.lastAction.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.08),
                    border: Border(
                      bottom: BorderSide(color: cs.outlineVariant),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.auto_awesome_rounded,
                        size: 14,
                        color: cs.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Agent 最近动作：${browser.lastAction} · 你可以随时手动接管登录或操作',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurface.withValues(alpha: 0.8),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (browser.isAwaitingHumanHandoff)
                Container(
                  key: const ValueKey('browser-handoff-banner'),
                  width: double.infinity,
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                  decoration: BoxDecoration(
                    color: AppColors.statusAmber.withValues(alpha: 0.14),
                    border: Border(
                      bottom: BorderSide(
                        color: AppColors.statusAmber.withValues(alpha: 0.45),
                      ),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.pan_tool_alt_outlined,
                            size: 16,
                            color: AppColors.statusAmber,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '已交由你接管：${browser.handoffReason ?? '请手动完成操作'}',
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          FilledButton.icon(
                            key: const ValueKey('browser-handoff-return-button'),
                            onPressed: () =>
                                browser.completeHumanHandoff(handedBack: true),
                            icon: const Icon(Icons.check_rounded, size: 16),
                            label: const Text('已完成，交还给 Agent'),
                            style: FilledButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                          ),
                          OutlinedButton(
                            key: const ValueKey('browser-handoff-cancel-button'),
                            onPressed: () =>
                                browser.completeHumanHandoff(handedBack: false),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                            ),
                            child: const Text('取消接管'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              if (browser.lastError != null && browser.lastError!.isNotEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  color: AppColors.statusRed.withValues(alpha: 0.12),
                  child: Text(
                    browser.lastError!,
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.statusRed,
                    ),
                  ),
                ),
              Expanded(
                child: browser.hasSession
                    ? RepaintBoundary(
                        key: browser.repaintBoundaryKey,
                        child: WebViewWidget(
                          controller: browser.webViewController,
                        ),
                      )
                    : Center(
                        child: Padding(
                          padding: const EdgeInsets.all(28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.travel_explore_rounded,
                                size: 48,
                                color: cs.primary.withValues(alpha: 0.7),
                              ),
                              const SizedBox(height: 14),
                              Text(
                                '内置 Agent 浏览器',
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '在聊天里让 Agent 打开网页、填表或抓信息，或直接在上方地址栏输入网址。\n需要登录或验证时可随时在此手动操作。',
                                textAlign: TextAlign.center,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(color: AppColors.mutedText),
                              ),
                              const SizedBox(height: 16),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  ActionChip(
                                    label: const Text('DuckDuckGo'),
                                    onPressed: () =>
                                        browser.open('https://duckduckgo.com'),
                                  ),
                                  ActionChip(
                                    label: const Text('Hacker News'),
                                    onPressed: () => browser.open(
                                      'https://news.ycombinator.com',
                                    ),
                                  ),
                                  ActionChip(
                                    label: const Text('GitHub'),
                                    onPressed: () =>
                                        browser.open('https://github.com'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
