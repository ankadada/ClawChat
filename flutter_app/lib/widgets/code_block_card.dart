import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../screens/html_preview_screen.dart';
import '../screens/mermaid_preview_screen.dart';
import 'code_block.dart';
import 'html_code_preview_card.dart';
import 'inline_chart_view.dart';

/// Renders fenced Markdown code blocks extracted from [StreamingText]:
/// - Streaming chart / Mermaid placeholders while the fence is still open.
/// - Parsed [InlineChartView] and [MermaidInlineCard] visuals.
/// - Complete `html` / `htm` blocks with an inline 「预览」 toggle
///   ([HtmlCodePreviewCard]) and full-screen preview ([HtmlPreviewScreen])
///   supporting 1-tap AI runtime error fixing.
/// - Standard syntax-highlighted [CodeBlock] for all other languages.
class CodeBlockCard extends StatefulWidget {
  final String code;
  final String language;
  final bool isClosed;
  final bool isStreaming;
  final void Function(String htmlCode, String errorSummary)? onRequestHtmlFix;

  @visibleForTesting
  final HtmlPreviewTestViewBuilder? htmlPreviewBuilderForTesting;

  const CodeBlockCard({
    super.key,
    required this.code,
    this.language = '',
    this.isClosed = true,
    this.isStreaming = false,
    this.onRequestHtmlFix,
    this.htmlPreviewBuilderForTesting,
  });

  /// Returns true when a completed fenced code block is eligible for inline /
  /// full-screen sandboxed HTML preview.
  static bool isHtmlPreviewFence({
    required String language,
    required String code,
    bool isClosed = true,
  }) {
    if (!isClosed || code.trim().isEmpty) return false;
    final lower = language.trim().toLowerCase();
    return lower == 'html' || lower == 'htm';
  }

  @override
  State<CodeBlockCard> createState() => _CodeBlockCardState();
}

class _CodeBlockCardState extends State<CodeBlockCard> {
  bool _showInlineHtmlPreview = false;

  void _openFullScreenHtmlPreview() {
    Navigator.of(context).push(
      CupertinoPageRoute<void>(
        builder: (_) => HtmlPreviewScreen(
          htmlCode: widget.code,
          onRequestAiFix: widget.onRequestHtmlFix,
          webViewBuilderForTesting: widget.htmlPreviewBuilderForTesting,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lowerLang = widget.language.trim().toLowerCase();
    final isChartFence = lowerLang == 'chart' ||
        lowerLang == 'clawchart' ||
        lowerLang == 'chart-json';
    final isMermaidFence = lowerLang == 'mermaid';

    if ((isChartFence || isMermaidFence) &&
        !widget.isClosed &&
        widget.isStreaming) {
      final cs = theme.colorScheme;
      return Container(
        key: const ValueKey('streaming-chart-placeholder'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: cs.outlineVariant.withValues(alpha: 0.7),
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: cs.primary,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              isMermaidFence ? '正在生成图表 (Mermaid)...' : '正在生成数据图表...',
              style: theme.textTheme.labelMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (isChartFence) {
      final parsed = parseChartData(widget.code);
      if (parsed != null) {
        return InlineChartView(
          data: parsed,
          rawSource: widget.code,
          sourceLabel: lowerLang,
        );
      }
    } else if (isMermaidFence) {
      final mermaidChart = parseChartFromMermaid(widget.code);
      if (mermaidChart != null) {
        return InlineChartView(
          data: mermaidChart,
          rawSource: widget.code,
          sourceLabel: 'mermaid',
        );
      }
      final parsedDiagram = parseMermaidDiagram(widget.code);
      if (parsedDiagram.kind != MermaidDiagramKind.unsupported) {
        return MermaidInlineCard(
          mermaidSource: widget.code,
          diagram: parsedDiagram,
        );
      }
    }

    final canPreviewHtml = CodeBlockCard.isHtmlPreviewFence(
      language: widget.language,
      code: widget.code,
      isClosed: widget.isClosed,
    );
    if (!canPreviewHtml) {
      return CodeBlock(
        code: widget.code,
        language: widget.language,
      );
    }

    final cs = theme.colorScheme;
    return Column(
      key: const ValueKey('html-code-block-card'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  'HTML 沙盒',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const Spacer(),
              TextButton.icon(
                key: const ValueKey('html-code-preview-toggle'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: () => setState(
                  () => _showInlineHtmlPreview = !_showInlineHtmlPreview,
                ),
                icon: Icon(
                  _showInlineHtmlPreview
                      ? Icons.code_rounded
                      : Icons.visibility_outlined,
                  size: 16,
                ),
                label: Text(_showInlineHtmlPreview ? '代码' : '预览'),
              ),
              const SizedBox(width: 4),
              TextButton.icon(
                key: const ValueKey('html-code-fullscreen-button'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 30),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _openFullScreenHtmlPreview,
                icon: const Icon(Icons.open_in_full_rounded, size: 15),
                label: const Text('全屏'),
              ),
            ],
          ),
        ),
        if (_showInlineHtmlPreview)
          HtmlCodePreviewCard(
            htmlCode: widget.code,
            onRequestAiFix: widget.onRequestHtmlFix,
            onOpenFullScreen: _openFullScreenHtmlPreview,
            webViewBuilderForTesting: widget.htmlPreviewBuilderForTesting,
          )
        else
          CodeBlock(
            code: widget.code,
            language: widget.language,
          ),
      ],
    );
  }
}
