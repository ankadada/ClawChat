import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// JavaScriptChannel name injected into sandboxed HTML previews to capture
/// runtime errors (`window.onerror`, `unhandledrejection`, `console.error`).
const String kHtmlPreviewErrorChannelName = 'ClawHtmlPreviewBridge';

/// Strict navigation allowlist for sandboxed inline/fullscreen HTML previews.
///
/// Blocks ALL external or privileged schemes (`http://`, `https://`, `file://`,
/// `intent://`, `content://`, `javascript:`, `data:`, `blob:`, `tel:`,
/// `mailto:`, etc.) so untrusted HTML cannot escape the sandbox or read local
/// files. Only the synthetic initial `about:blank` / `about:srcdoc` load used
/// by `WebViewController.loadHtmlString` is permitted.
bool isAllowedHtmlPreviewNavigation(String url) {
  final normalized = url.trim().toLowerCase();
  if (normalized.isEmpty) return false;
  return normalized == 'about:blank' ||
      normalized.startsWith('about:blank#') ||
      normalized == 'about:srcdoc';
}

/// Captured JS runtime error reported from the sandboxed HTML preview WebView.
class HtmlPreviewRuntimeError {
  final String kind;
  final String message;
  final int? line;
  final int? column;
  final DateTime timestamp;

  HtmlPreviewRuntimeError({
    required this.kind,
    required this.message,
    this.line,
    this.column,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  String get formattedLine {
    final loc = line != null
        ? ' (line $line${column != null ? ':$column' : ''})'
        : '';
    return '[$kind] $message$loc';
  }

  static HtmlPreviewRuntimeError? tryParseBridgeMessage(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final kind = decoded['kind']?.toString().trim();
        final msg = decoded['message']?.toString().trim() ?? '';
        if (msg.isEmpty) return null;
        final safeMsg = msg.length > 500 ? '${msg.substring(0, 497)}...' : msg;
        final rawLine = decoded['line'];
        final rawCol = decoded['column'];
        return HtmlPreviewRuntimeError(
          kind: (kind != null && kind.isNotEmpty) ? kind : 'onerror',
          message: safeMsg,
          line: rawLine is num && rawLine > 0 ? rawLine.round() : null,
          column: rawCol is num && rawCol > 0 ? rawCol.round() : null,
        );
      }
    } catch (_) {
      // Fallback to plain string error payload.
    }
    final safe =
        trimmed.length > 500 ? '${trimmed.substring(0, 497)}...' : trimmed;
    return HtmlPreviewRuntimeError(kind: 'runtime', message: safe);
  }
}

/// Formats captured runtime errors into a deduplicated, bounded summary string
/// suitable for sending to the AI model for one-tap fixing.
String formatHtmlPreviewErrorSummary(List<HtmlPreviewRuntimeError> errors) {
  if (errors.isEmpty) return '';
  final seen = <String>{};
  final lines = <String>[];
  for (final error in errors) {
    final line = error.formattedLine;
    if (seen.add(line)) {
      lines.add(line);
      if (lines.length >= 8) break;
    }
  }
  return lines.join('\n');
}

/// Wraps [rawHtml] with a strict sandbox CSP and an early-injected JavaScript
/// error bridge capturing `window.onerror`, `unhandledrejection`, and
/// `console.error`.
String buildSandboxedHtmlPreviewDocument(String rawHtml) {
  const cspMeta = '<meta http-equiv="Content-Security-Policy" '
      'content="default-src \'none\'; '
      'script-src \'unsafe-inline\'; '
      'style-src \'unsafe-inline\'; '
      'img-src data: blob:; '
      'font-src data:; '
      'connect-src \'none\'; '
      'frame-src \'none\'; '
      'object-src \'none\'; '
      'base-uri \'none\'; '
      'form-action \'none\';">';

  const errorBridgeScript = '''
<script>
(function () {
  var sent = 0;
  function post(kind, message, line, column) {
    if (sent >= 20) return;
    sent++;
    try {
      var bridge = window.$kHtmlPreviewErrorChannelName;
      if (bridge && typeof bridge.postMessage === 'function') {
        bridge.postMessage(JSON.stringify({
          kind: String(kind || 'onerror'),
          message: String(message || 'Unknown error').slice(0, 500),
          line: typeof line === 'number' ? line : null,
          column: typeof column === 'number' ? column : null
        }));
      }
    } catch (_) {}
  }
  var prevOnError = window.onerror;
  window.onerror = function (msg, src, line, col, err) {
    var detail = (err && err.message) ? err.message : msg;
    post('onerror', detail, line, col);
    if (typeof prevOnError === 'function') {
      return prevOnError.apply(this, arguments);
    }
    return false;
  };
  window.addEventListener('unhandledrejection', function (event) {
    var reason = event && event.reason;
    var detail = (reason && reason.message) ? reason.message : String(reason);
    post('unhandledrejection', detail, null, null);
  });
  if (typeof console !== 'undefined' && typeof console.error === 'function') {
    var origError = console.error;
    console.error = function () {
      try {
        var parts = [];
        for (var i = 0; i < arguments.length; i++) {
          var a = arguments[i];
          if (a && a.message) parts.push(a.message);
          else if (typeof a === 'object') {
            try { parts.push(JSON.stringify(a)); } catch (_) { parts.push(String(a)); }
          } else {
            parts.push(String(a));
          }
        }
        post('console.error', parts.join(' '), null, null);
      } catch (_) {}
      return origError.apply(this, arguments);
    };
  }
})();
</script>''';

  const injectedHead = '$cspMeta\n$errorBridgeScript';
  // Match `<head>` ONLY in the document prologue (after optional BOM/whitespace,
  // `<!doctype ...>`, HTML comments, and `<html ...>`) so untrusted markup like
  // `<!-- <head> -->` or `<script>...</script><head>` can never bypass CSP or
  // run before the error bridge.
  final prologueHeadRegex = RegExp(
    r'^[\uFEFF\s]*(?:<!doctype[^>]*>[\s]*)?(?:<!--[\s\S]*?-->[\s]*)*(?:<html\b[^>]*>[\s]*)?(?:<!--[\s\S]*?-->[\s]*)*<head\b[^>]*>',
    caseSensitive: false,
  );
  if (prologueHeadRegex.hasMatch(rawHtml)) {
    return rawHtml.replaceFirstMapped(
      prologueHeadRegex,
      (m) => '${m.group(0)}\n$injectedHead\n',
    );
  }
  return '<!doctype html><html><head>'
      '<meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '$injectedHead'
      '</head><body>$rawHtml</body></html>';
}

/// Releases WebView callbacks and halts active sandbox scripts/timers when a
/// preview card or screen is collapsed/popped.
void disposeHtmlPreviewController(WebViewController? controller) {
  if (controller == null) return;
  unawaited(
    controller
        .removeJavaScriptChannel(kHtmlPreviewErrorChannelName)
        .catchError((Object _) {}),
  );
  unawaited(
    controller
        .setNavigationDelegate(NavigationDelegate())
        .catchError((Object _) {}),
  );
  unawaited(
    controller
        .loadHtmlString('<!doctype html><html><body></body></html>')
        .catchError((Object _) {}),
  );
}

/// Reusable crisp runtime-error banner with a 1-tap 「一键让 AI 修复」 CTA.
class HtmlPreviewErrorBanner extends StatelessWidget {
  final List<HtmlPreviewRuntimeError> errors;
  final VoidCallback? onClear;
  final VoidCallback? onRequestAiFix;

  const HtmlPreviewErrorBanner({
    super.key,
    required this.errors,
    this.onClear,
    this.onRequestAiFix,
  });

  @override
  Widget build(BuildContext context) {
    if (errors.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final latest = errors.last;

    return Container(
      key: const ValueKey('html-preview-error-banner'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
      decoration: BoxDecoration(
        color: cs.errorContainer.withValues(alpha: 0.72),
        border: Border(
          top: BorderSide(color: cs.error.withValues(alpha: 0.35)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.bug_report_outlined, size: 16, color: cs.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '检测到 ${errors.length} 条运行错误',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cs.onErrorContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (onClear != null)
                IconButton(
                  tooltip: '清除错误',
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: cs.onErrorContainer,
                  ),
                  onPressed: onClear,
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            latest.formattedLine,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              fontSize: 11.5,
              color: cs.onErrorContainer,
            ),
          ),
          if (onRequestAiFix != null) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                key: const ValueKey('html-preview-ai-fix-button'),
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  backgroundColor: cs.error,
                  foregroundColor: cs.onError,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 32),
                ),
                onPressed: onRequestAiFix,
                icon: const Icon(Icons.auto_fix_high_rounded, size: 15),
                label: const Text('一键让 AI 修复'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

typedef HtmlPreviewTestViewBuilder = Widget Function(
  BuildContext context,
  void Function(HtmlPreviewRuntimeError error) reportError,
);

/// Inline sandboxed HTML preview card backed by `webview_flutter`.
class HtmlCodePreviewCard extends StatefulWidget {
  final String htmlCode;
  final void Function(String htmlCode, String errorSummary)? onRequestAiFix;
  final VoidCallback? onOpenFullScreen;
  final double height;

  @visibleForTesting
  final HtmlPreviewTestViewBuilder? webViewBuilderForTesting;

  @visibleForTesting
  final List<HtmlPreviewRuntimeError> initialErrorsForTesting;

  const HtmlCodePreviewCard({
    super.key,
    required this.htmlCode,
    this.onRequestAiFix,
    this.onOpenFullScreen,
    this.height = 320,
    this.webViewBuilderForTesting,
    this.initialErrorsForTesting = const [],
  });

  @override
  State<HtmlCodePreviewCard> createState() => _HtmlCodePreviewCardState();
}

class _HtmlCodePreviewCardState extends State<HtmlCodePreviewCard> {
  static const int _maxCapturedErrors = 20;

  WebViewController? _controller;
  bool _isLoading = true;
  final List<HtmlPreviewRuntimeError> _errors = [];

  @override
  void initState() {
    super.initState();
    _errors.addAll(widget.initialErrorsForTesting);
    if (widget.webViewBuilderForTesting != null) {
      _isLoading = false;
      return;
    }
    _initController();
  }

  void _initController() {
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..enableZoom(true)
      ..addJavaScriptChannel(
        kHtmlPreviewErrorChannelName,
        onMessageReceived: (message) {
          final parsed =
              HtmlPreviewRuntimeError.tryParseBridgeMessage(message.message);
          if (parsed != null) _recordError(parsed);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (mounted) setState(() => _isLoading = true);
          },
          onPageFinished: (_) {
            if (mounted) setState(() => _isLoading = false);
          },
          onWebResourceError: (error) {
            if (!mounted) return;
            setState(() => _isLoading = false);
            if (error.description.trim().isNotEmpty) {
              _recordError(
                HtmlPreviewRuntimeError(
                  kind: 'resource',
                  message: error.description.trim(),
                ),
              );
            }
          },
          onNavigationRequest: (request) {
            return isAllowedHtmlPreviewNavigation(request.url)
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
        ),
      );
    _controller = controller;
    unawaited(_loadHtml());
  }

  @override
  void didUpdateWidget(covariant HtmlCodePreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.htmlCode != widget.htmlCode) {
      setState(() => _errors.clear());
      if (_controller != null) {
        unawaited(_loadHtml());
      }
    }
  }

  @override
  void dispose() {
    final controller = _controller;
    _controller = null;
    disposeHtmlPreviewController(controller);
    super.dispose();
  }

  Future<void> _loadHtml() async {
    final controller = _controller;
    if (controller == null) return;
    if (mounted) {
      setState(() {
        _isLoading = true;
        _errors.clear();
      });
    }
    try {
      await controller.loadHtmlString(
        buildSandboxedHtmlPreviewDocument(widget.htmlCode),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      _recordError(
        HtmlPreviewRuntimeError(
          kind: 'webview',
          message: '沙盒预览加载失败，请重试',
        ),
      );
    }
  }

  void _recordError(HtmlPreviewRuntimeError error) {
    if (!mounted || _errors.length >= _maxCapturedErrors) return;
    setState(() => _errors.add(error));
  }

  void _triggerAiFix() {
    final summary = formatHtmlPreviewErrorSummary(_errors);
    if (summary.isEmpty) return;
    widget.onRequestAiFix?.call(widget.htmlCode, summary);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Container(
      key: const ValueKey('html-code-preview-card'),
      width: double.infinity,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outline.withAlpha(55)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHigh,
              border: Border(
                bottom: BorderSide(color: cs.outline.withAlpha(35)),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.web_outlined, size: 15, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '沙盒实时预览（已阻止外链与本地访问）',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_controller != null)
                  IconButton(
                    tooltip: '重新加载',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    onPressed: _loadHtml,
                  ),
                if (widget.onOpenFullScreen != null)
                  IconButton(
                    tooltip: '全屏预览',
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 30, minHeight: 30),
                    icon: const Icon(Icons.open_in_full_rounded, size: 16),
                    onPressed: widget.onOpenFullScreen,
                  ),
              ],
            ),
          ),
          SizedBox(
            height: widget.height,
            width: double.infinity,
            child: Stack(
              children: [
                Positioned.fill(
                  child: widget.webViewBuilderForTesting != null
                      ? widget.webViewBuilderForTesting!(context, _recordError)
                      : WebViewWidget(controller: _controller!),
                ),
                if (_isLoading)
                  const Positioned.fill(
                    child: ColoredBox(
                      color: Color(0x22000000),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  ),
              ],
            ),
          ),
          HtmlPreviewErrorBanner(
            errors: _errors,
            onClear: () => setState(() => _errors.clear()),
            onRequestAiFix:
                widget.onRequestAiFix != null ? _triggerAiFix : null,
          ),
        ],
      ),
    );
  }
}
