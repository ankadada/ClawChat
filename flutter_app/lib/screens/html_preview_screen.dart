import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../l10n/app_strings.dart';
import '../widgets/html_code_preview_card.dart';

/// Full-screen sandboxed HTML preview backed by `webview_flutter`.
///
/// Shares the exact same strict navigation delegate (blocking all external /
/// local file / intent URLs) and JS runtime error bridge as
/// [HtmlCodePreviewCard], plus a 1-tap 「一键让 AI 修复」 banner.
class HtmlPreviewScreen extends StatefulWidget {
  final String htmlCode;
  final String title;
  final void Function(String htmlCode, String errorSummary)? onRequestAiFix;
  final bool popOnRequestAiFix;

  @visibleForTesting
  final HtmlPreviewTestViewBuilder? webViewBuilderForTesting;

  @visibleForTesting
  final List<HtmlPreviewRuntimeError> initialErrorsForTesting;

  const HtmlPreviewScreen({
    super.key,
    required this.htmlCode,
    this.title = 'HTML 沙盒预览',
    this.onRequestAiFix,
    this.popOnRequestAiFix = true,
    this.webViewBuilderForTesting,
    this.initialErrorsForTesting = const [],
  });

  @override
  State<HtmlPreviewScreen> createState() => _HtmlPreviewScreenState();
}

class _HtmlPreviewScreenState extends State<HtmlPreviewScreen> {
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

  Future<void> _copyHtml() async {
    await Clipboard.setData(ClipboardData(text: widget.htmlCode));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text(AppStrings.copied),
        duration: Duration(seconds: 1),
      ),
    );
  }

  void _handleRequestAiFix() {
    final summary = formatHtmlPreviewErrorSummary(_errors);
    if (summary.isEmpty) return;
    widget.onRequestAiFix?.call(widget.htmlCode, summary);
    if (widget.popOnRequestAiFix && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title),
        leading: IconButton(
          tooltip: AppStrings.close,
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          if (_controller != null)
            IconButton(
              tooltip: AppStrings.reloadPreview,
              icon: const Icon(Icons.refresh_rounded),
              onPressed: _loadHtml,
            ),
          IconButton(
            tooltip: AppStrings.copyHtml,
            icon: const Icon(Icons.copy_rounded),
            onPressed: _copyHtml,
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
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
          SafeArea(
            top: false,
            child: HtmlPreviewErrorBanner(
              errors: _errors,
              onClear: () => setState(() => _errors.clear()),
              onRequestAiFix:
                  widget.onRequestAiFix != null ? _handleRequestAiFix : null,
            ),
          ),
        ],
      ),
    );
  }
}
