import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:uuid/uuid.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'native_bridge.dart';

/// Abstraction over the live browser surface so [BrowserService] and
/// [BrowserTool] can be thoroughly tested on the host VM without a real
/// Android WebView implementation.
abstract class BrowserBackend {
  Future<void> loadUrl(String url, {Duration timeout});
  Future<Object?> runJavaScriptReturningResult(String javaScript);
  Future<void> goBack();
  Future<void> goForward();
  Future<void> reload();
  Future<String?> currentUrl();
  Future<String?> title();
  Future<Uint8List?> captureScreenshot();
  void dispose();
}

/// Default WebView-backed implementation using `webview_flutter`.
class WebViewBrowserBackend implements BrowserBackend {
  WebViewBrowserBackend({
    required this.onStateChanged,
    required this.repaintBoundaryKey,
  });

  final void Function({
    String? url,
    String? title,
    bool? loading,
    String? error,
  }) onStateChanged;
  final GlobalKey repaintBoundaryKey;

  WebViewController? _controller;
  Completer<void>? _loadCompleter;
  bool _disposed = false;

  WebViewController get controller {
    final existing = _controller;
    if (existing != null) return existing;
    final ctrl = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            onStateChanged(url: url, loading: true, error: null);
          },
          onPageFinished: (url) async {
            String? pageTitle;
            try {
              pageTitle = await _controller?.getTitle();
            } catch (_) {}
            onStateChanged(url: url, title: pageTitle, loading: false);
            _completeLoad();
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true) {
              onStateChanged(loading: false, error: error.description);
              _completeLoad(
                StateError('Page load failed: ${error.description}'),
              );
            }
          },
        ),
      );
    _controller = ctrl;
    return ctrl;
  }

  void _completeLoad([Object? error]) {
    final completer = _loadCompleter;
    _loadCompleter = null;
    if (completer == null || completer.isCompleted) return;
    if (error != null) {
      completer.completeError(error);
    } else {
      completer.complete();
    }
  }

  @override
  Future<void> loadUrl(
    String url, {
    Duration timeout = const Duration(seconds: 25),
  }) async {
    if (_disposed) throw StateError('Browser backend disposed');
    // Cancel any previous pending load waiter cleanly.
    _completeLoad();
    final completer = Completer<void>();
    _loadCompleter = completer;

    final ctrl = controller;
    onStateChanged(url: url, loading: true, error: null);
    await ctrl.loadRequest(Uri.parse(url));

    try {
      await completer.future.timeout(timeout);
    } on TimeoutException {
      // Partial page load is still usable for inspection; clear loading state.
      if (identical(_loadCompleter, completer)) {
        _loadCompleter = null;
      }
      onStateChanged(loading: false);
    }
  }

  /// Loads inline HTML directly inside the sandboxed WebView without exposing
  /// host file paths or app-private data.
  Future<void> loadHtmlContent(
    String html, {
    required String displayUrl,
    String? title,
  }) async {
    if (_disposed) throw StateError('Browser backend disposed');
    _completeLoad();
    final ctrl = controller;
    onStateChanged(
      url: displayUrl,
      title: title ?? '本地 HTML 预览',
      loading: true,
      error: null,
    );
    await ctrl.loadHtmlString(html);
    onStateChanged(
      url: displayUrl,
      title: title ?? '本地 HTML 预览',
      loading: false,
      error: null,
    );
  }

  @override
  Future<Object?> runJavaScriptReturningResult(String javaScript) async {
    if (_disposed) throw StateError('Browser backend disposed');
    return controller.runJavaScriptReturningResult(javaScript);
  }

  @override
  Future<void> goBack() async {
    if (_disposed) return;
    if (await controller.canGoBack()) {
      await controller.goBack();
    }
  }

  @override
  Future<void> goForward() async {
    if (_disposed) return;
    if (await controller.canGoForward()) {
      await controller.goForward();
    }
  }

  @override
  Future<void> reload() async {
    if (_disposed) return;
    await controller.reload();
  }

  @override
  Future<String?> currentUrl() async {
    if (_disposed || _controller == null) return null;
    return _controller!.currentUrl();
  }

  @override
  Future<String?> title() async {
    if (_disposed || _controller == null) return null;
    return _controller!.getTitle();
  }

  @override
  Future<Uint8List?> captureScreenshot() async {
    final ctx = repaintBoundaryKey.currentContext;
    if (ctx == null) return null;
    final boundary = ctx.findRenderObject();
    if (boundary is! RenderRepaintBoundary) return null;
    final image = await boundary.toImage(pixelRatio: 1.5);
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _completeLoad(StateError('Browser disposed'));
    _controller = null;
  }
}

/// Pending human handoff request from [BrowserTool] when a page requires
/// manual login, QR scan, captcha, or confirmation.
class BrowserHandoffRequest {
  BrowserHandoffRequest({
    required this.reason,
    required this.completer,
    required this.requestId,
    this.sessionId,
    this.runId,
    DateTime? requestedAt,
  }) : requestedAt = requestedAt ?? DateTime.now();

  final String requestId;
  final String? sessionId;
  final String? runId;
  final String reason;
  final Completer<bool> completer;
  final DateTime requestedAt;

  bool matchesScope({
    String? sessionId,
    String? runId,
    String? requestId,
  }) {
    if (requestId != null && this.requestId != requestId) return false;
    if (sessionId != null && this.sessionId != sessionId) return false;
    if (runId != null && this.runId != runId) return false;
    return true;
  }
}

/// Shared live WebView browser service used by both [BrowserTool] and the
/// interactive [BrowserScreen] so the user can watch or take over at any time.
class BrowserService extends ChangeNotifier {
  static final BrowserService instance = BrowserService();
  static const Uuid _uuid = Uuid();
  static const Object _handoffScopeZoneKey = #clawchatBrowserHandoffScope;

  /// Runs [action] inside a Dart Zone tagged with [sessionId] and [runId] so
  /// any [requestHumanHandoff] invoked by [BrowserTool] automatically inherits
  /// ownership metadata without changing tool signatures.
  static Future<T> runWithHandoffScope<T>({
    String? sessionId,
    String? runId,
    required Future<T> Function() action,
  }) {
    return runZoned(
      action,
      zoneValues: {
        _handoffScopeZoneKey: (sessionId: sessionId, runId: runId),
      },
    );
  }

  BrowserService({BrowserBackend? backend}) : _injectedBackend = backend;

  final BrowserBackend? _injectedBackend;
  WebViewBrowserBackend? _webViewBackend;
  final GlobalKey repaintBoundaryKey = GlobalKey();

  String _currentUrl = '';
  String _pageTitle = '';
  bool _isLoading = false;
  String? _lastError;
  String _lastAction = '';
  bool _hasSession = false;
  BrowserHandoffRequest? _pendingHandoff;

  String get currentUrl => _currentUrl;
  String get pageTitle => _pageTitle;
  bool get isLoading => _isLoading;
  String? get lastError => _lastError;
  String get lastAction => _lastAction;
  bool get hasSession => _hasSession;
  bool get isAwaitingHumanHandoff =>
      _pendingHandoff != null && !_pendingHandoff!.completer.isCompleted;
  String? get handoffReason =>
      isAwaitingHumanHandoff ? _pendingHandoff!.reason : null;
  String? get handoffRequestId =>
      isAwaitingHumanHandoff ? _pendingHandoff!.requestId : null;
  String? get handoffSessionId =>
      isAwaitingHumanHandoff ? _pendingHandoff!.sessionId : null;
  String? get handoffRunId =>
      isAwaitingHumanHandoff ? _pendingHandoff!.runId : null;

  /// Pauses browser automation without reloading the current WebView so the
  /// user can sign in, scan a QR code, or complete verification manually, then
  /// tap "交还给 Agent" (`true`) or "取消" (`false`).
  Future<bool> requestHumanHandoff({
    String reason = '请手动完成登录或验证后交还给 Agent',
    String? sessionId,
    String? runId,
    String? requestId,
  }) {
    final zoneScope =
        Zone.current[_handoffScopeZoneKey] as ({String? sessionId, String? runId})?;
    final effectiveSessionId = sessionId ?? zoneScope?.sessionId;
    final effectiveRunId = runId ?? zoneScope?.runId;
    final effectiveRequestId =
        (requestId != null && requestId.trim().isNotEmpty)
            ? requestId.trim()
            : _uuid.v4();

    final prev = _pendingHandoff;
    if (prev != null && !prev.completer.isCompleted) {
      prev.completer.complete(false);
    }
    final cleanReason =
        reason.trim().isEmpty ? '请手动完成登录或验证后交还给 Agent' : reason.trim();
    final completer = Completer<bool>();
    _pendingHandoff = BrowserHandoffRequest(
      requestId: effectiveRequestId,
      sessionId: effectiveSessionId,
      runId: effectiveRunId,
      reason: cleanReason,
      completer: completer,
    );
    _hasSession = true;
    _lastAction = 'handoff ($cleanReason)';
    notifyListeners();
    return completer.future;
  }

  /// Cancels an active human handoff only when it belongs to the specified
  /// [sessionId], [runId], and/or [requestId]. Returns `true` if a matching
  /// handoff was cancelled.
  bool cancelHumanHandoff({
    String? sessionId,
    String? runId,
    String? requestId,
  }) {
    final pending = _pendingHandoff;
    if (pending == null || pending.completer.isCompleted) return false;
    if (!pending.matchesScope(
      sessionId: sessionId,
      runId: runId,
      requestId: requestId,
    )) {
      return false;
    }
    _pendingHandoff = null;
    pending.completer.complete(false);
    _lastAction = 'handoff cancelled';
    notifyListeners();
    return true;
  }

  /// Resolves an active human handoff request. Never reloads the WebView so
  /// cookies and sign-in state created by the user remain intact.
  void completeHumanHandoff({
    required bool handedBack,
    String? sessionId,
    String? runId,
    String? requestId,
  }) {
    final pending = _pendingHandoff;
    if (pending != null &&
        !pending.matchesScope(
          sessionId: sessionId,
          runId: runId,
          requestId: requestId,
        )) {
      return;
    }
    _pendingHandoff = null;
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(handedBack);
    }
    _lastAction = handedBack ? 'user handed back control' : 'handoff cancelled';
    notifyListeners();
  }

  BrowserBackend get _backend {
    if (_injectedBackend != null) return _injectedBackend;
    return _webViewBackend ??= WebViewBrowserBackend(
      repaintBoundaryKey: repaintBoundaryKey,
      onStateChanged: _handleStateUpdate,
    );
  }

  /// Exposes the underlying [WebViewController] for rendering inside
  /// [BrowserScreen] or a hidden offstage host in [ChatScreen].
  WebViewController get webViewController {
    final backend = _backend;
    if (backend is WebViewBrowserBackend) {
      return backend.controller;
    }
    throw StateError('WebViewController unavailable on injected test backend');
  }

  void _handleStateUpdate({
    String? url,
    String? title,
    bool? loading,
    String? error,
  }) {
    if (url != null) _currentUrl = url;
    if (title != null) _pageTitle = title;
    if (loading != null) _isLoading = loading;
    _lastError = error;
    notifyListeners();
  }

  static String? validateUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return 'URL is empty.';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) {
      return 'Invalid URL: include https:// or http:// scheme.';
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return 'Blocked URL scheme "$scheme": only http:// and https:// are allowed.';
    }
    if (uri.host.isEmpty) {
      return 'Invalid URL: missing host.';
    }
    return null;
  }

  Future<Map<String, dynamic>> open(String rawUrl) async {
    final err = validateUrl(rawUrl);
    if (err != null) {
      return {'ok': false, 'error': err};
    }
    final url = rawUrl.trim();
    _hasSession = true;
    _lastAction = 'open $url';
    notifyListeners();

    await _backend.loadUrl(url);
    _currentUrl = await _backend.currentUrl() ?? url;
    _pageTitle = await _backend.title() ?? _pageTitle;
    notifyListeners();

    return {
      'ok': true,
      'url': _currentUrl,
      'title': _pageTitle,
    };
  }

  /// Safely previews a workspace-local `.html`/`.htm` file inside the built-in
  /// sandboxed WebView. Strictly restricted to `/root/workspace/` paths with
  /// no traversal segments.
  Future<Map<String, dynamic>> openWorkspaceHtml(String guestPath) async {
    final trimmed = guestPath.trim();
    if (!trimmed.startsWith('/root/workspace/') ||
        trimmed.contains('..') ||
        trimmed.contains('\x00')) {
      return {'ok': false, 'error': '仅允许预览工作区（/root/workspace/）内的 HTML 文件。'};
    }
    final lower = trimmed.toLowerCase();
    if (!lower.endsWith('.html') && !lower.endsWith('.htm')) {
      return {'ok': false, 'error': '仅支持预览 .html / .htm 文件。'};
    }
    final rootfsRel = trimmed.substring(1); // strip leading '/'
    String? html;
    try {
      html = await NativeBridge.readRootfsFile(rootfsRel);
    } catch (e) {
      return {'ok': false, 'error': '读取 HTML 文件失败：$e'};
    }
    if (html == null || html.trim().isEmpty) {
      return {'ok': false, 'error': '找不到或无法读取文件：$trimmed'};
    }
    if (html.length > 4 * 1024 * 1024) {
      return {'ok': false, 'error': 'HTML 文件超过 4 MB 预览上限。'};
    }
    final fileName = trimmed.split('/').last;
    final displayUrl = 'workspace://$trimmed';
    _hasSession = true;
    _lastAction = 'preview $fileName';
    _currentUrl = displayUrl;
    _pageTitle = fileName;
    notifyListeners();

    final backend = _backend;
    if (backend is WebViewBrowserBackend) {
      await backend.loadHtmlContent(
        html,
        displayUrl: displayUrl,
        title: fileName,
      );
    }
    notifyListeners();
    return {'ok': true, 'url': displayUrl, 'title': fileName};
  }

  /// Extracts page metadata, visible text excerpt, and numbered interactive
  /// elements `[1..60]` tagged with `data-claw-ref` for reliable click/type.
  Future<Map<String, dynamic>> snapshot({int maxTextChars = 6000}) async {
    if (!_hasSession) {
      return {
        'ok': false,
        'error': 'No page loaded yet. Call browser with action="open" first.',
      };
    }
    _lastAction = 'snapshot';
    notifyListeners();

    final boundedText = maxTextChars.clamp(500, 12000);
    final js = '''
(function() {
  try {
    var selector = 'a[href], button, input, textarea, select, [role="button"], [role="link"], [contenteditable="true"]';
    var nodes = Array.prototype.slice.call(document.querySelectorAll(selector));
    var elements = [];
    var idx = 0;
    for (var i = 0; i < nodes.length && elements.length < 60; i++) {
      var el = nodes[i];
      var rect = el.getBoundingClientRect();
      var style = window.getComputedStyle(el);
      if (!rect || rect.width < 2 || rect.height < 2) continue;
      if (style.visibility === 'hidden' || style.display === 'none' || style.opacity === '0') continue;
      idx++;
      el.setAttribute('data-claw-ref', String(idx));
      var tag = el.tagName.toLowerCase();
      var type = el.getAttribute('type') || '';
      var label = (el.innerText || el.value || el.getAttribute('aria-label') || el.getAttribute('placeholder') || el.getAttribute('title') || '').replace(/\\s+/g, ' ').trim();
      if (label.length > 80) label = label.slice(0, 80) + '...';
      var href = tag === 'a' ? (el.href || '') : '';
      if (href.length > 120) href = href.slice(0, 120) + '...';
      elements.push({
        ref: idx,
        tag: tag,
        type: type,
        label: label,
        href: href
      });
    }
    var bodyText = (document.body && document.body.innerText ? document.body.innerText : '').replace(/\\n{3,}/g, '\\n\\n').trim();
    if (bodyText.length > $boundedText) {
      bodyText = bodyText.slice(0, $boundedText) + '\\n... [truncated]';
    }
    return JSON.stringify({
      ok: true,
      url: location.href,
      title: document.title || '',
      scrollY: Math.round(window.scrollY || 0),
      scrollHeight: Math.round((document.documentElement && document.documentElement.scrollHeight) || 0),
      elements: elements,
      text: bodyText
    });
  } catch (e) {
    return JSON.stringify({ ok: false, error: String(e) });
  }
})();
''';
    final decoded = await _evalJson(js);
    if (decoded['url'] is String) _currentUrl = decoded['url'] as String;
    if (decoded['title'] is String) _pageTitle = decoded['title'] as String;
    notifyListeners();
    return decoded;
  }

  Future<Map<String, dynamic>> click({int? ref, String? selector}) async {
    if (!_hasSession) {
      return {'ok': false, 'error': 'No page loaded yet.'};
    }
    if (ref == null && (selector == null || selector.trim().isEmpty)) {
      return {'ok': false, 'error': 'Provide either "ref" or "selector".'};
    }
    _lastAction = ref != null ? 'click [$ref]' : 'click $selector';
    notifyListeners();

    final targetExpr = ref != null
        ? 'document.querySelector(\'[data-claw-ref="$ref"]\')'
        : 'document.querySelector(${jsonEncode(selector!.trim())})';

    final js = '''
(function() {
  try {
    var el = $targetExpr;
    if (!el) return JSON.stringify({ ok: false, error: 'Element not found.' });
    el.scrollIntoView({ behavior: 'instant', block: 'center' });
    el.focus && el.focus();
    el.click();
    return JSON.stringify({
      ok: true,
      tag: el.tagName.toLowerCase(),
      text: (el.innerText || el.value || el.getAttribute('aria-label') || '').trim().slice(0, 80),
      url: location.href
    });
  } catch (e) {
    return JSON.stringify({ ok: false, error: String(e) });
  }
})();
''';
    final res = await _evalJson(js);
    // Give SPA/navigation a brief settle window.
    await Future<void>.delayed(const Duration(milliseconds: 350));
    _currentUrl = await _backend.currentUrl() ?? _currentUrl;
    _pageTitle = await _backend.title() ?? _pageTitle;
    notifyListeners();
    return res;
  }

  Future<Map<String, dynamic>> typeText({
    required String text,
    int? ref,
    String? selector,
    bool submit = false,
  }) async {
    if (!_hasSession) {
      return {'ok': false, 'error': 'No page loaded yet.'};
    }
    if (ref == null && (selector == null || selector.trim().isEmpty)) {
      return {'ok': false, 'error': 'Provide either "ref" or "selector".'};
    }
    _lastAction = ref != null ? 'type into [$ref]' : 'type into $selector';
    notifyListeners();

    final targetExpr = ref != null
        ? 'document.querySelector(\'[data-claw-ref="$ref"]\')'
        : 'document.querySelector(${jsonEncode(selector!.trim())})';
    final encodedText = jsonEncode(text);

    final js = '''
(function() {
  try {
    var el = $targetExpr;
    if (!el) return JSON.stringify({ ok: false, error: 'Input element not found.' });
    var inputType = ((el.getAttribute && el.getAttribute('type')) || el.type || '').toLowerCase();
    if (el.tagName && el.tagName.toLowerCase() === 'input' && inputType === 'password') {
      return JSON.stringify({
        ok: false,
        error: 'Refused to type into a password field. Use action="handoff" so the user can sign in manually.'
      });
    }
    el.scrollIntoView({ behavior: 'instant', block: 'center' });
    el.focus();
    var value = $encodedText;
    if (el.isContentEditable) {
      el.innerText = value;
    } else {
      var proto = el.tagName === 'TEXTAREA'
          ? window.HTMLTextAreaElement.prototype
          : window.HTMLInputElement.prototype;
      var setter = Object.getOwnPropertyDescriptor(proto, 'value');
      if (setter && setter.set) {
        setter.set.call(el, value);
      } else {
        el.value = value;
      }
    }
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    if (${submit ? 'true' : 'false'}) {
      var ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true });
      el.dispatchEvent(ev);
      if (el.form && el.form.requestSubmit) {
        el.form.requestSubmit();
      } else if (el.form && el.form.submit) {
        el.form.submit();
      }
    }
    return JSON.stringify({ ok: true, length: value.length, submitted: ${submit ? 'true' : 'false'} });
  } catch (e) {
    return JSON.stringify({ ok: false, error: String(e) });
  }
})();
''';
    return _evalJson(js);
  }

  Future<Map<String, dynamic>> scroll({
    String direction = 'down',
    int amount = 600,
  }) async {
    if (!_hasSession) {
      return {'ok': false, 'error': 'No page loaded yet.'};
    }
    final px = amount.clamp(100, 4000);
    _lastAction = 'scroll $direction';
    notifyListeners();

    final String scrollStmt;
    switch (direction.toLowerCase()) {
      case 'up':
        scrollStmt = 'window.scrollBy(0, -$px);';
      case 'top':
        scrollStmt = 'window.scrollTo(0, 0);';
      case 'bottom':
        scrollStmt = 'window.scrollTo(0, document.documentElement.scrollHeight);';
      default:
        scrollStmt = 'window.scrollBy(0, $px);';
    }

    final js = '''
(function() {
  $scrollStmt
  return JSON.stringify({
    ok: true,
    scrollY: Math.round(window.scrollY || 0),
    scrollHeight: Math.round((document.documentElement && document.documentElement.scrollHeight) || 0)
  });
})();
''';
    return _evalJson(js);
  }

  Future<Map<String, dynamic>> navigate(String direction) async {
    if (!_hasSession) {
      return {'ok': false, 'error': 'No page loaded yet.'};
    }
    _lastAction = direction;
    notifyListeners();
    switch (direction) {
      case 'back':
        await _backend.goBack();
      case 'forward':
        await _backend.goForward();
      case 'reload':
        await _backend.reload();
    }
    await Future<void>.delayed(const Duration(milliseconds: 350));
    _currentUrl = await _backend.currentUrl() ?? _currentUrl;
    _pageTitle = await _backend.title() ?? _pageTitle;
    notifyListeners();
    return {'ok': true, 'url': _currentUrl, 'title': _pageTitle};
  }

  Future<Map<String, dynamic>> evalJs(String script) async {
    if (!_hasSession) {
      return {'ok': false, 'error': 'No page loaded yet.'};
    }
    final trimmed = script.trim();
    if (trimmed.isEmpty) {
      return {'ok': false, 'error': 'script is empty.'};
    }
    _lastAction = 'eval_js';
    notifyListeners();

    final js = '''
(function() {
  try {
    var result = (function() { $trimmed })();
    var str = typeof result === 'string' ? result : JSON.stringify(result);
    if (str && str.length > 4000) str = str.slice(0, 4000) + '... [truncated]';
    return JSON.stringify({ ok: true, result: str === undefined ? 'undefined' : str });
  } catch (e) {
    return JSON.stringify({ ok: false, error: String(e) });
  }
})();
''';
    return _evalJson(js);
  }

  Future<Uint8List?> screenshot() async {
    if (!_hasSession) return null;
    _lastAction = 'screenshot';
    notifyListeners();
    return _backend.captureScreenshot();
  }

  Future<Map<String, dynamic>> _evalJson(String js) async {
    final raw = await _backend.runJavaScriptReturningResult(js);
    if (raw == null) {
      return {'ok': false, 'error': 'Empty JS evaluation result.'};
    }
    String str = raw.toString();
    // Android WebView wraps string results in JSON quotes.
    if (str.startsWith('"') && str.endsWith('"')) {
      try {
        final unwrapped = jsonDecode(str);
        if (unwrapped is String) str = unwrapped;
      } catch (_) {}
    }
    try {
      final decoded = jsonDecode(str);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return {'ok': true, 'result': decoded};
    } catch (_) {
      return {'ok': true, 'result': str};
    }
  }

  @override
  void dispose() {
    final pending = _pendingHandoff;
    _pendingHandoff = null;
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(false);
    }
    _webViewBackend?.dispose();
    super.dispose();
  }
}
