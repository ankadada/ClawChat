import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/app_strings.dart';
import '../screens/mermaid_preview_screen.dart';
import 'code_block.dart';
import 'inline_chart_view.dart';
import 'markdown_table_view.dart';
import 'math_renderer.dart';
import 'tool_call_card.dart';

/// Temporarily repairs an unfinished trailing Markdown line during streaming so
/// unclosed `**bold**` or `` `code` `` renders smoothly without flashing raw
/// markers, while suppressing bare incomplete syntax prefixes (`#`, `-`, ```` ``` ````).
@visibleForTesting
String repairStreamingMarkdownTail(String trailing) {
  if (trailing.isEmpty) return '';
  final trimmed = trailing.trim();
  if (trimmed.isEmpty) return trailing;
  // Suppress bare incomplete block markers or half-typed code fences / image links.
  if (RegExp(
          r'^(?:#{1,6}|[-*>]|`{1,3}[a-zA-Z0-9_-]*|\*\*|!\[[^\]]*(?:\]\([^)]*)?)$')
      .hasMatch(trimmed)) {
    return '';
  }

  var repaired = trailing;
  // Close unclosed inline code backtick (ignore fenced ```).
  if (!repaired.contains('```')) {
    final tickCount = '`'.allMatches(repaired).length;
    if (tickCount.isOdd && !repaired.endsWith('`')) {
      repaired = '$repaired`';
    }
  }
  // Close unclosed bold **...** if text already started after the opening **.
  final boldCount = '**'.allMatches(repaired).length;
  if (boldCount.isOdd && !repaired.endsWith('**')) {
    repaired = '$repaired**';
  }
  return repaired;
}

/// Resolves a Markdown image source (`![alt](src)`) to a displayable
/// [ToolResultImage] for workspace files (`/root/workspace/...` or relative
/// `generated/...`), data URLs, or https URLs.
@visibleForTesting
ToolResultImage? resolveMarkdownImageSource(String rawSrc) {
  final src = rawSrc.trim();
  if (src.isEmpty || src.contains('..') || src.contains('\x00')) return null;
  if (src.startsWith('data:image/')) {
    return ToolResultImage(ToolResultImageKind.data, src);
  }
  if (src.startsWith('https://') || src.startsWith('http://')) {
    return ToolResultImage(ToolResultImageKind.network, src);
  }
  final lower = src.toLowerCase();
  final hasImageExt = lower.endsWith('.png') ||
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg') ||
      lower.endsWith('.webp') ||
      lower.endsWith('.gif');
  if (!hasImageExt) return null;

  if (src.startsWith('/root/workspace/')) {
    return ToolResultImage(ToolResultImageKind.path, src);
  }
  final cleaned = src.replaceFirst(RegExp(r'^\./'), '');
  if (!cleaned.startsWith('/') && cleaned.isNotEmpty) {
    return ToolResultImage(
      ToolResultImageKind.path,
      '/root/workspace/$cleaned',
    );
  }
  return null;
}

/// Previewable local HTML file or loopback dev-server URL mentioned in a reply.
class ReplyPreviewTarget {
  const ReplyPreviewTarget({
    required this.label,
    required this.target,
    required this.isLocalHtml,
  });

  final String label;
  final String target;
  final bool isLocalHtml;
}

/// Extracts deduplicated `/root/workspace/.../*.html` paths and
/// `http://localhost:...` / `http://127.0.0.1:...` URLs from Markdown text so
/// replies can offer one-tap preview inside ClawChat's built-in WebView browser.
List<ReplyPreviewTarget> extractReplyPreviewTargets(String markdown) {
  if (markdown.isEmpty) return const [];
  final seen = <String>{};
  final results = <ReplyPreviewTarget>[];

  final htmlRegex = RegExp(
    r'/root/workspace/[^\s`"\x27*~<>()\[\]{}，。；：、！？（）、【】《》「」『』“”‘’]+\.(?:html|htm)(?=[\s`"\x27*~<>()\[\]{}，。；：、！？（）、【】《》「」『』“”‘’.,;:!?]|$)',
    caseSensitive: false,
  );
  for (final m in htmlRegex.allMatches(markdown)) {
    final path = m.group(0)!;
    if (path.contains('..') || !seen.add(path)) continue;
    final name = path.split('/').last;
    results.add(ReplyPreviewTarget(
      label: name,
      target: path,
      isLocalHtml: true,
    ));
    if (results.length >= 4) return results;
  }

  final localUrlRegex = RegExp(
    r'https?://(?:localhost|127\.0\.0\.1)(?::\d+)?(?:/[^\s)`\]"<>]*)?',
    caseSensitive: false,
  );
  for (final m in localUrlRegex.allMatches(markdown)) {
    var url = m.group(0)!;
    url = url.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
    if (!seen.add(url)) continue;
    final uri = Uri.tryParse(url);
    final label = uri != null
        ? '${uri.host}${uri.hasPort ? ':${uri.port}' : ''}${uri.path == '/' ? '' : uri.path}'
        : url;
    results.add(ReplyPreviewTarget(
      label: label,
      target: url,
      isLocalHtml: false,
    ));
    if (results.length >= 4) return results;
  }
  return results;
}

class StreamingText extends StatefulWidget {
  final String text;
  final bool isStreaming;
  final bool renderFullText;
  final VoidCallback? onOpenFullResponse;
  final void Function(String url)? onOpenInAppUrl;

  const StreamingText({
    super.key,
    required this.text,
    this.isStreaming = false,
    this.renderFullText = false,
    this.onOpenFullResponse,
    this.onOpenInAppUrl,
  });

  @override
  State<StreamingText> createState() => _StreamingTextState();

  @visibleForTesting
  static int get cacheEntryCountForTesting =>
      _MarkdownBlockCache.instance.entryCount;

  @visibleForTesting
  static int get cacheCharacterCountForTesting =>
      _MarkdownBlockCache.instance.characterCount;

  @visibleForTesting
  static int get cacheMaxCharactersForTesting =>
      _MarkdownBlockCache.maxCharacters;

  @visibleForTesting
  static void clearCacheForTesting() {
    _MarkdownBlockCache.instance.clear();
  }
}

class _StreamingTextState extends State<StreamingText>
    with SingleTickerProviderStateMixin {
  static const int _longTextCollapseThreshold =
      _MarkdownBlockCache.maxCharacters ~/ 3;
  static const int _longTextTailCharacters = 24000;

  // Block-level line patterns (single-pass O(N) block scanner).
  static final _fenceOpenRegex = RegExp(r'^[ \t]*```([^\n`]*)$');
  static final _fenceCloseRegex = RegExp(r'^[ \t]*```\s*$');
  static final _singleLineMathBlockRegex = RegExp(r'^\s*\$\$(.+?)\$\$\s*$');
  static final _mathFenceRegex = RegExp(r'^\s*\$\$\s*$');
  static final _tableDelimiterCellRegex = RegExp(r'^:?-{3,}:?$');
  static final _hrLineRegex = RegExp(r'^(?:---+|\*\*\*+|___+)$');
  static final _headingLineRegex = RegExp(r'^(#{1,6})\s+(.+)$');
  static final _standaloneImageRegex = RegExp(r'^!\[([^\]]*)\]\(([^)\s]+)\)$');
  static final _blockquoteLineRegex = RegExp(r'^>\s?(.*)$');
  static final _bulletLineRegex = RegExp(r'^([ \t]*)[-*•]\s+(.+)$');
  static final _orderedLineRegex = RegExp(r'^([ \t]*)(\d+)\.\s+(.+)$');

  // Inline patterns parsed inside paragraphs, list items, headings, and quotes.
  static final _inlineCodeRegex = RegExp(r'`([^`]+)`');
  static final _inlineMathRegex =
      RegExp(r'(?<!\$)\$(?!\$)([^$\n]+?)(?<!\$)\$(?!\$)');
  static final _embeddedMathBlockRegex = RegExp(r'\$\$([^$\n]+?)\$\$');
  static final _boldRegex = RegExp(r'\*\*(.+?)\*\*');
  static final _inlineImageRegex = RegExp(r'!\[([^\]]*)\]\(([^)\s]+)\)');
  static final _linkRegex = RegExp(r'\[([^\]]+)\]\(([^)]+)\)');

  final List<TapGestureRecognizer> _recognizers = [];
  List<_PreparedBlock>? _cachedPrepared;
  String? _cachedText;
  bool? _cachedIsStreaming;
  int? _cachedThemeSig;

  /// Stable block-level `TextSpan` cache reused across streaming frames so
  /// completed paragraphs/bullets skip regex parsing and Skia re-layout.
  final Map<String, TextSpan> _streamingSpanCache = {};
  int? _streamingSpanCacheThemeSig;

  late final AnimationController _cursorController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 780),
  );
  late final Animation<double> _cursorAnimation;

  @override
  void initState() {
    super.initState();
    _cursorAnimation = Tween<double>(begin: 0.45, end: 1).animate(
      CurvedAnimation(parent: _cursorController, curve: Curves.easeInOutSine),
    );
    _syncCursorAnimation();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    _streamingSpanCache.clear();
    _cursorController.dispose();
    super.dispose();
  }

  void _syncCursorAnimation() {
    if (widget.isStreaming) {
      _cursorController.repeat(reverse: true);
    } else {
      _cursorController.stop();
      _cursorController.value = 1;
    }
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void didUpdateWidget(StreamingText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isStreaming != widget.isStreaming) {
      _syncCursorAnimation();
      if (!widget.isStreaming) {
        _streamingSpanCache.clear();
      }
    }
    if (oldWidget.text != widget.text &&
        !widget.text.startsWith(oldWidget.text)) {
      _streamingSpanCache.clear();
    }
  }

  int _themeSignature(ThemeData theme) {
    final colors = theme.colorScheme;
    return Object.hash(
      colors.primary,
      colors.onSurface,
      colors.onSurfaceVariant,
      colors.surfaceContainerHighest,
      colors.outline,
      theme.brightness,
      theme.textTheme.bodyMedium?.fontSize,
      theme.textTheme.bodyMedium?.height,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shouldProtectLongText = !widget.isStreaming &&
        !widget.renderFullText &&
        widget.text.length > _longTextCollapseThreshold;

    return LayoutBuilder(
      builder: (context, constraints) {
        Widget content = shouldProtectLongText
            ? _buildProtectedLongText(theme)
            : _buildMarkdownContent(widget.text, theme);

        // If placed directly in a bounded-height non-scrollable box (such as a
        // constrained preview or test harness), clip tall multi-block content
        // gracefully just like a single Text.rich would instead of overflowing.
        if (constraints.hasBoundedHeight) {
          content = SingleChildScrollView(
            primary: false,
            physics: const NeverScrollableScrollPhysics(),
            child: content,
          );
        }

        if (constraints.hasBoundedWidth) {
          return content;
        }
        return SizedBox(
          width: MediaQuery.sizeOf(context).width * 0.78,
          child: content,
        );
      },
    );
  }

  Widget _buildProtectedLongText(ThemeData theme) {
    final tailLength =
        _longTextTailCharacters.clamp(0, widget.text.length).toInt();
    final omittedCharacters = widget.text.length - tailLength;
    final tailStart = widget.text.length - tailLength;
    final tailText = widget.text.substring(tailStart);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _longTextToggle(
          theme,
          omittedCharacters: omittedCharacters,
        ),
        const SizedBox(height: 8),
        _buildMarkdownContent(tailText, theme),
      ],
    );
  }

  Widget _longTextToggle(
    ThemeData theme, {
    int omittedCharacters = 0,
  }) {
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.outline.withAlpha(80)),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 4,
        children: [
          Icon(
            Icons.vertical_align_bottom,
            size: 16,
            color: colors.onSurfaceVariant,
          ),
          Text(
            '已折叠前 ${_formatCharacterCount(omittedCharacters)} 字符',
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
          TextButton(
            onPressed: () {
              widget.onOpenFullResponse?.call();
            },
            child: const Text(AppStrings.openFullResponse),
          ),
        ],
      ),
    );
  }

  String _formatCharacterCount(int count) {
    if (count < 10000) return count.toString();
    final value = count / 10000;
    return '${value.toStringAsFixed(value >= 10 ? 0 : 1)}万';
  }

  List<_PreparedBlock> _getOrPrepareBlocks(String text, ThemeData theme) {
    final themeSig = _themeSignature(theme);
    if (_cachedPrepared != null &&
        _cachedText == text &&
        _cachedIsStreaming == widget.isStreaming &&
        _cachedThemeSig == themeSig) {
      return _cachedPrepared!;
    }

    if (!widget.isStreaming) {
      final shared = _MarkdownBlockCache.instance.get(
        text: text,
        theme: theme,
      );
      if (shared != null) {
        _disposeRecognizers();
        _cachedPrepared = shared;
        _cachedText = text;
        _cachedIsStreaming = false;
        _cachedThemeSig = themeSig;
        return shared;
      }
    }

    if (_streamingSpanCacheThemeSig != themeSig) {
      _streamingSpanCache.clear();
      _streamingSpanCacheThemeSig = themeSig;
    }

    _disposeRecognizers();
    final rawBlocks = _parseMarkdownBlocks(
      text,
      isStreaming: widget.isStreaming,
    );

    final prepared = <_PreparedBlock>[];
    for (var idx = 0; idx < rawBlocks.length; idx++) {
      final block = rawBlocks[idx];
      final isLastBlock = idx == rawBlocks.length - 1;
      final isStablePrefix = widget.isStreaming && !isLastBlock;

      if (block is _ParagraphBlock) {
        final effectiveText = widget.isStreaming && isLastBlock
            ? _repairLastLine(block.text)
            : block.text;
        if (effectiveText.isEmpty) continue;
        final span = _buildTextSpanCached(
          cacheKey: 'p:$effectiveText',
          text: effectiveText,
          theme: theme,
          useStreamingCache: isStablePrefix,
        );
        prepared.add(_PreparedBlock(block: block, span: span));
      } else if (block is _HeadingBlock) {
        final effectiveText = widget.isStreaming && isLastBlock
            ? repairStreamingMarkdownTail(block.text)
            : block.text;
        if (effectiveText.isEmpty) continue;
        final span = _buildTextSpanCached(
          cacheKey: 'h${block.level}:$effectiveText',
          text: effectiveText,
          theme: theme,
          useStreamingCache: isStablePrefix,
        );
        prepared.add(_PreparedBlock(block: block, span: span));
      } else if (block is _ListItemBlock) {
        final effectiveText = widget.isStreaming && isLastBlock
            ? repairStreamingMarkdownTail(block.text)
            : block.text;
        if (effectiveText.isEmpty) continue;
        final span = _buildTextSpanCached(
          cacheKey: 'li:${block.marker}:$effectiveText',
          text: effectiveText,
          theme: theme,
          useStreamingCache: isStablePrefix,
        );
        prepared.add(_PreparedBlock(block: block, span: span));
      } else if (block is _BlockquoteBlock) {
        final effectiveText = widget.isStreaming && isLastBlock
            ? _repairLastLine(block.text)
            : block.text;
        if (effectiveText.isEmpty) continue;
        final span = _buildTextSpanCached(
          cacheKey: 'q:$effectiveText',
          text: effectiveText,
          theme: theme,
          useStreamingCache: isStablePrefix,
        );
        prepared.add(_PreparedBlock(block: block, span: span));
      } else {
        prepared.add(_PreparedBlock(block: block));
      }
    }

    _cachedPrepared = prepared;
    _cachedText = text;
    _cachedIsStreaming = widget.isStreaming;
    _cachedThemeSig = themeSig;

    if (!widget.isStreaming && _recognizers.isEmpty) {
      _MarkdownBlockCache.instance.put(
        text: text,
        theme: theme,
        blocks: prepared,
      );
    }

    return prepared;
  }

  TextSpan _buildTextSpanCached({
    required String cacheKey,
    required String text,
    required ThemeData theme,
    required bool useStreamingCache,
  }) {
    if (useStreamingCache) {
      final cached = _streamingSpanCache[cacheKey];
      if (cached != null) return cached;
    }

    final beforeRecognizers = _recognizers.length;
    final children = _parseInlineSpans(text, theme);
    final createdRecognizer = _recognizers.length > beforeRecognizers;
    final span = children.length == 1 && children.first is TextSpan
        ? children.first as TextSpan
        : TextSpan(children: children);

    if (useStreamingCache && !createdRecognizer) {
      if (_streamingSpanCache.length > 240) {
        _streamingSpanCache.clear();
      }
      _streamingSpanCache[cacheKey] = span;
    }
    return span;
  }

  String _repairLastLine(String text) {
    final lastNewline = text.lastIndexOf('\n');
    if (lastNewline < 0) {
      return repairStreamingMarkdownTail(text);
    }
    final head = text.substring(0, lastNewline);
    final tail = repairStreamingMarkdownTail(text.substring(lastNewline + 1));
    if (tail.isEmpty) return head;
    return '$head\n$tail';
  }

  Widget _buildMarkdownContent(String text, ThemeData theme) {
    final prepared = _getOrPrepareBlocks(text, theme);
    if (prepared.isEmpty) {
      if (widget.isStreaming) {
        return _buildStandaloneCursor(theme);
      }
      return const SizedBox.shrink();
    }

    final bodyStyle = theme.textTheme.bodyMedium;
    final children = <Widget>[];
    var cursorAttachedInline = false;

    for (var i = 0; i < prepared.length; i++) {
      final entry = prepared[i];
      final isLast = i == prepared.length - 1;
      final attachCursor = widget.isStreaming && isLast;

      if (i > 0) {
        final gap = _verticalGapBetween(prepared[i - 1].block, entry.block);
        if (gap > 0) {
          children.add(SizedBox(height: gap));
        }
      }

      final block = entry.block;
      if (block is _ParagraphBlock) {
        cursorAttachedInline = attachCursor;
        children.add(
          Text.rich(
            _withOptionalCursor(entry.span!, theme, attachCursor),
            style: bodyStyle,
          ),
        );
      } else if (block is _HeadingBlock) {
        cursorAttachedInline = attachCursor;
        final headingStyle = (block.level == 1
                ? theme.textTheme.titleMedium
                : block.level == 2
                    ? theme.textTheme.titleSmall
                    : theme.textTheme.bodyLarge)
            ?.copyWith(
          fontWeight: FontWeight.w700,
          color: theme.colorScheme.onSurface,
        );
        children.add(
          Text.rich(
            _withOptionalCursor(entry.span!, theme, attachCursor),
            style: headingStyle,
          ),
        );
      } else if (block is _ListItemBlock) {
        cursorAttachedInline = attachCursor;
        final leftIndent = 4.0 + (block.indentLevel * 14.0);
        children.add(
          Padding(
            padding: EdgeInsets.only(left: leftIndent),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  block.marker,
                  style: bodyStyle?.copyWith(
                    fontWeight: block.isOrdered ? FontWeight.w500 : null,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text.rich(
                    _withOptionalCursor(entry.span!, theme, attachCursor),
                    style: bodyStyle,
                  ),
                ),
              ],
            ),
          ),
        );
      } else if (block is _BlockquoteBlock) {
        cursorAttachedInline = attachCursor;
        children.add(
          Container(
            padding: const EdgeInsets.only(left: 10, top: 2, bottom: 2),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  color: theme.colorScheme.primary.withValues(alpha: 0.45),
                  width: 3,
                ),
              ),
            ),
            child: Text.rich(
              _withOptionalCursor(entry.span!, theme, attachCursor),
              style: bodyStyle?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
        );
      } else if (block is _CodeBlockData) {
        children.add(
          RepaintBoundary(
            child: _buildCodeOrVisualBlock(theme, block),
          ),
        );
      } else if (block is _MathBlockData) {
        children.add(
          RepaintBoundary(
            child: MathFormulaBlock(rawLatex: block.latex),
          ),
        );
      } else if (block is _TableBlockData) {
        children.add(
          RepaintBoundary(
            child: MarkdownTableView(
              headers: block.headers,
              rows: block.rows,
              alignments: block.alignments,
            ),
          ),
        );
      } else if (block is _ImageBlockData) {
        children.add(
          RepaintBoundary(
            child: WorkspaceImagePreview(image: block.image),
          ),
        );
      } else if (block is _HrBlock) {
        children.add(
          Divider(
            height: 12,
            thickness: 1,
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          ),
        );
      }
    }

    if (widget.isStreaming && !cursorAttachedInline) {
      children.add(const SizedBox(height: 4));
      children.add(_buildStandaloneCursor(theme));
    }

    if (children.length == 1) {
      return children.first;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  Widget _buildCodeOrVisualBlock(ThemeData theme, _CodeBlockData block) {
    final lowerLang = block.language.trim().toLowerCase();
    final isChartFence = lowerLang == 'chart' ||
        lowerLang == 'clawchart' ||
        lowerLang == 'chart-json';
    final isMermaidFence = lowerLang == 'mermaid';

    if ((isChartFence || isMermaidFence) && !block.closed && widget.isStreaming) {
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
      final parsed = parseChartData(block.code);
      if (parsed != null) {
        return InlineChartView(
          data: parsed,
          rawSource: block.code,
          sourceLabel: lowerLang,
        );
      }
    } else if (isMermaidFence) {
      final mermaidChart = parseChartFromMermaid(block.code);
      if (mermaidChart != null) {
        return InlineChartView(
          data: mermaidChart,
          rawSource: block.code,
          sourceLabel: 'mermaid',
        );
      }
      final parsedDiagram = parseMermaidDiagram(block.code);
      if (parsedDiagram.kind != MermaidDiagramKind.unsupported) {
        return MermaidInlineCard(
          mermaidSource: block.code,
          diagram: parsedDiagram,
        );
      }
    }

    return CodeBlock(
      code: block.code,
      language: block.language,
    );
  }

  double _verticalGapBetween(_MarkdownBlock prev, _MarkdownBlock next) {
    if (next is _HeadingBlock) return 12;
    if (prev is _HeadingBlock) return 4;
    if (prev is _ListItemBlock && next is _ListItemBlock) return 5;
    return 8;
  }

  InlineSpan _withOptionalCursor(
    TextSpan base,
    ThemeData theme,
    bool includeCursor,
  ) {
    if (!includeCursor) return base;
    return TextSpan(
      children: [
        base,
        _cursorSpan(theme),
      ],
    );
  }

  Widget _buildStandaloneCursor(ThemeData theme) {
    final fontSize = theme.textTheme.bodyMedium?.fontSize ?? 14;
    return RepaintBoundary(
      child: FadeTransition(
        opacity: _cursorAnimation,
        child: Container(
          width: 2.5,
          height: fontSize * 1.15,
          decoration: BoxDecoration(
            color: theme.colorScheme.primary,
            borderRadius: BorderRadius.circular(1.5),
          ),
        ),
      ),
    );
  }

  InlineSpan _cursorSpan(ThemeData theme) {
    final fontSize = theme.textTheme.bodyMedium?.fontSize ?? 14;
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: RepaintBoundary(
        child: FadeTransition(
          opacity: _cursorAnimation,
          child: Container(
            width: 2.5,
            height: fontSize * 1.12,
            margin: const EdgeInsets.only(left: 2),
            decoration: BoxDecoration(
              color: theme.colorScheme.primary,
              borderRadius: BorderRadius.circular(1.5),
            ),
          ),
        ),
      ),
    );
  }

  List<_MarkdownBlock> _parseMarkdownBlocks(
    String rawText, {
    required bool isStreaming,
  }) {
    if (rawText.isEmpty) return const [];
    final normalized = rawText.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    final blocks = <_MarkdownBlock>[];

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      final trimmed = line.trim();

      if (trimmed.isEmpty) {
        i++;
        continue;
      }

      // 1. Fenced code block (```lang ... ```)
      final fenceMatch = _fenceOpenRegex.firstMatch(line);
      if (fenceMatch != null) {
        final lang = fenceMatch.group(1)?.trim() ?? '';
        final hasNextLine = i + 1 < lines.length;
        if (!hasNextLine && isStreaming) {
          // Suppress bare incomplete opening fence until body lines arrive.
          i++;
          continue;
        }
        final codeLines = <String>[];
        var j = i + 1;
        var closed = false;
        while (j < lines.length) {
          if (_fenceCloseRegex.hasMatch(lines[j])) {
            closed = true;
            j++;
            break;
          }
          codeLines.add(lines[j]);
          j++;
        }
        if (closed || isStreaming || codeLines.isNotEmpty) {
          // Drop trailing empty line if closing fence followed a newline.
          while (codeLines.length > 1 && codeLines.last.isEmpty && !isStreaming) {
            codeLines.removeLast();
          }
          blocks.add(_CodeBlockData(
            language: lang,
            code: codeLines.join('\n'),
            closed: closed,
          ));
          i = j;
          continue;
        }
      }

      // 2. Display math block ($$...$$ single-line or multi-line)
      final singleMath = _singleLineMathBlockRegex.firstMatch(line);
      if (singleMath != null) {
        final latex = singleMath.group(1)?.trim() ?? '';
        if (latex.isNotEmpty) {
          blocks.add(_MathBlockData(latex: latex));
          i++;
          continue;
        }
      }
      if (_mathFenceRegex.hasMatch(line)) {
        final mathLines = <String>[];
        var j = i + 1;
        var closed = false;
        while (j < lines.length) {
          if (_mathFenceRegex.hasMatch(lines[j])) {
            closed = true;
            j++;
            break;
          }
          mathLines.add(lines[j]);
          j++;
        }
        if (closed) {
          final latex = mathLines.join('\n').trim();
          if (latex.isNotEmpty) {
            blocks.add(_MathBlockData(latex: latex));
          }
          i = j;
          continue;
        }
        if (isStreaming) {
          // Unclosed $$ block while streaming: show raw lines as plain text.
          if (mathLines.isNotEmpty) {
            blocks.add(_ParagraphBlock(text: mathLines.join('\n')));
          }
          i = j;
          continue;
        }
      }

      // 3. GFM Markdown table
      if (line.contains('|') && i + 1 < lines.length) {
        final headerAndAlign =
            _parseMarkdownTableHeaderAndAlignments(line, lines[i + 1]);
        if (headerAndAlign != null) {
          final rows = <List<String>>[];
          var j = i + 2;
          while (j < lines.length) {
            final rowLine = lines[j];
            if (rowLine.trim().isEmpty || !rowLine.contains('|')) break;
            final cells = _splitMarkdownTableRow(rowLine);
            rows.add(
              _normalizeMarkdownTableCells(cells, headerAndAlign.headers.length),
            );
            j++;
          }
          blocks.add(_TableBlockData(
            headers: headerAndAlign.headers,
            rows: rows,
            alignments: headerAndAlign.alignments,
          ));
          i = j;
          continue;
        }
      }

      // 4. Horizontal rule
      if (_hrLineRegex.hasMatch(trimmed)) {
        blocks.add(const _HrBlock());
        i++;
        continue;
      }

      // 5. Heading (# .. ######)
      final headingMatch = _headingLineRegex.firstMatch(line);
      if (headingMatch != null) {
        blocks.add(_HeadingBlock(
          level: headingMatch.group(1)!.length,
          text: headingMatch.group(2)!.trimRight(),
        ));
        i++;
        continue;
      }

      // 6. Standalone image (![alt](src))
      final imageMatch = _standaloneImageRegex.firstMatch(trimmed);
      if (imageMatch != null) {
        final alt = imageMatch.group(1)?.trim() ?? '';
        final rawSrc = imageMatch.group(2) ?? '';
        final resolved = resolveMarkdownImageSource(rawSrc);
        if (resolved != null) {
          blocks.add(_ImageBlockData(image: resolved));
        } else {
          blocks.add(_ParagraphBlock(
            text: alt.isNotEmpty ? '[$alt]' : trimmed,
          ));
        }
        i++;
        continue;
      }

      // 7. Blockquote (> ...)
      final quoteMatch = _blockquoteLineRegex.firstMatch(line);
      if (quoteMatch != null) {
        final quoteLines = <String>[];
        var j = i;
        while (j < lines.length) {
          final qm = _blockquoteLineRegex.firstMatch(lines[j]);
          if (qm == null) break;
          quoteLines.add(qm.group(1) ?? '');
          j++;
        }
        final quoteText = quoteLines.join('\n').trim();
        if (quoteText.isNotEmpty) {
          blocks.add(_BlockquoteBlock(text: quoteText));
        }
        i = j;
        continue;
      }

      // 8. Unordered bullet item (- / * / •)
      final bulletMatch = _bulletLineRegex.firstMatch(line);
      if (bulletMatch != null) {
        final indent = ((bulletMatch.group(1)?.length ?? 0) ~/ 2).clamp(0, 3);
        blocks.add(_ListItemBlock(
          marker: '•',
          text: bulletMatch.group(2)!,
          indentLevel: indent,
          isOrdered: false,
        ));
        i++;
        continue;
      }

      // 9. Ordered list item (1. ...)
      final orderedMatch = _orderedLineRegex.firstMatch(line);
      if (orderedMatch != null) {
        final indent = ((orderedMatch.group(1)?.length ?? 0) ~/ 2).clamp(0, 3);
        blocks.add(_ListItemBlock(
          marker: '${orderedMatch.group(2)}.',
          text: orderedMatch.group(3)!,
          indentLevel: indent,
          isOrdered: true,
        ));
        i++;
        continue;
      }

      // 10. Normal paragraph (group consecutive non-block lines)
      final paraLines = <String>[line];
      i++;
      while (i < lines.length) {
        final next = lines[i];
        if (next.trim().isEmpty || _startsBlock(lines, i)) {
          break;
        }
        paraLines.add(next);
        i++;
      }
      blocks.add(_ParagraphBlock(text: paraLines.join('\n')));
    }

    return blocks;
  }

  bool _startsBlock(List<String> lines, int index) {
    final line = lines[index];
    final trimmed = line.trim();
    if (_fenceOpenRegex.hasMatch(line)) return true;
    if (_singleLineMathBlockRegex.hasMatch(line)) return true;
    if (_mathFenceRegex.hasMatch(line)) return true;
    if (_hrLineRegex.hasMatch(trimmed)) return true;
    if (_headingLineRegex.hasMatch(line)) return true;
    if (_standaloneImageRegex.hasMatch(trimmed)) return true;
    if (_blockquoteLineRegex.hasMatch(line)) return true;
    if (_bulletLineRegex.hasMatch(line)) return true;
    if (_orderedLineRegex.hasMatch(line)) return true;
    if (line.contains('|') &&
        index + 1 < lines.length &&
        _parseMarkdownTableHeaderAndAlignments(line, lines[index + 1]) !=
            null) {
      return true;
    }
    return false;
  }

  List<InlineSpan> _parseInlineSpans(String text, ThemeData theme) {
    if (text.isEmpty) return const [];
    // Fast path when no inline Markdown delimiter exists.
    if (!text.contains('`') &&
        !text.contains('*') &&
        !text.contains(r'$') &&
        !text.contains('[')) {
      return [TextSpan(text: text)];
    }

    final allMatches = <_MatchInfo>[];
    bool overlaps(int start, int end) =>
        allMatches.any((m) => start < m.end && end > m.start);

    if (text.contains('`')) {
      for (final m in _inlineCodeRegex.allMatches(text)) {
        if (!overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'inline', m));
        }
      }
    }
    if (text.contains(r'$$')) {
      for (final m in _embeddedMathBlockRegex.allMatches(text)) {
        if (!overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'mathinline', m));
        }
      }
    }
    if (text.contains(r'$')) {
      for (final m in _inlineMathRegex.allMatches(text)) {
        final candidate = m.group(1) ?? '';
        if (looksLikeInlineMath(candidate) && !overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'mathinline', m));
        }
      }
    }
    if (text.contains('**')) {
      for (final m in _boldRegex.allMatches(text)) {
        if (!overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'bold', m));
        }
      }
    }
    if (text.contains('![')) {
      for (final m in _inlineImageRegex.allMatches(text)) {
        if (!overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'image', m));
        }
      }
    }
    if (text.contains('](')) {
      for (final m in _linkRegex.allMatches(text)) {
        if (!overlaps(m.start, m.end)) {
          allMatches.add(_MatchInfo(m.start, m.end, 'link', m));
        }
      }
    }

    if (allMatches.isEmpty) {
      return [TextSpan(text: text)];
    }

    allMatches.sort((a, b) => a.start.compareTo(b.start));

    final spans = <InlineSpan>[];
    var lastEnd = 0;
    for (final info in allMatches) {
      if (info.start < lastEnd) continue;
      if (info.start > lastEnd) {
        spans.add(TextSpan(text: text.substring(lastEnd, info.start)));
      }

      switch (info.type) {
        case 'inline':
          spans.add(TextSpan(
            text: info.match.group(1),
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              backgroundColor: theme.colorScheme.surfaceContainerHighest,
              color: theme.colorScheme.primary,
            ),
          ));
        case 'mathinline':
          final formatted = formatLatexToUnicode(info.match.group(1) ?? '');
          spans.add(TextSpan(
            text: formatted,
            style: TextStyle(
              fontStyle: FontStyle.italic,
              color: theme.colorScheme.primary,
              backgroundColor: theme.colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.6),
            ),
          ));
        case 'bold':
          spans.add(TextSpan(
            text: info.match.group(1),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ));
        case 'image':
          final alt = info.match.group(1)?.trim() ?? '';
          spans.add(TextSpan(
            text: alt.isNotEmpty ? '[$alt]' : info.match.group(0)!,
          ));
        case 'link':
          final linkText = info.match.group(1)!;
          final url = info.match.group(2)!;
          final recognizer = TapGestureRecognizer()
            ..onTap = () {
              final uri = Uri.tryParse(url);
              if (uri == null ||
                  (uri.scheme != 'http' && uri.scheme != 'https')) {
                return;
              }
              final host = uri.host.toLowerCase();
              if ((host == 'localhost' || host == '127.0.0.1') &&
                  widget.onOpenInAppUrl != null) {
                widget.onOpenInAppUrl!(url);
                return;
              }
              launchUrl(uri);
            };
          _recognizers.add(recognizer);
          spans.add(TextSpan(
            text: linkText,
            style: TextStyle(
              color: theme.colorScheme.primary,
              decoration: TextDecoration.underline,
            ),
            recognizer: recognizer,
          ));
      }

      lastEnd = info.end;
    }

    if (lastEnd < text.length) {
      spans.add(TextSpan(text: text.substring(lastEnd)));
    }

    return spans;
  }

  _TableHeaderAndAlignments? _parseMarkdownTableHeaderAndAlignments(
    String headerLine,
    String delimiterLine,
  ) {
    final headers = _splitMarkdownTableRow(headerLine);
    final delimiterCells = _splitMarkdownTableRow(delimiterLine);

    if (headers.isEmpty ||
        delimiterCells.isEmpty ||
        delimiterCells.length != headers.length) {
      return null;
    }

    final alignments = <MarkdownTableColumnAlignment>[];
    for (final cell in delimiterCells) {
      final marker = cell.replaceAll(RegExp(r'\s+'), '');
      if (!_tableDelimiterCellRegex.hasMatch(marker)) {
        return null;
      }

      final isLeftAligned = marker.startsWith(':');
      final isRightAligned = marker.endsWith(':');
      if (isLeftAligned && isRightAligned) {
        alignments.add(MarkdownTableColumnAlignment.center);
      } else if (isRightAligned) {
        alignments.add(MarkdownTableColumnAlignment.right);
      } else {
        alignments.add(MarkdownTableColumnAlignment.left);
      }
    }

    return _TableHeaderAndAlignments(
      headers: headers,
      alignments: alignments,
    );
  }

  List<String> _splitMarkdownTableRow(String row) {
    var trimmed = row.trim();
    if (trimmed.startsWith('|')) {
      trimmed = trimmed.substring(1);
    }
    if (trimmed.endsWith('|')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }

    return trimmed.split('|').map((cell) => cell.trim()).toList();
  }

  List<String> _normalizeMarkdownTableCells(
    List<String> cells,
    int columnCount,
  ) {
    if (cells.length == columnCount) {
      return cells;
    }

    if (cells.length > columnCount) {
      return cells.take(columnCount).toList();
    }

    return [
      ...cells,
      for (int i = cells.length; i < columnCount; i++) '',
    ];
  }
}

sealed class _MarkdownBlock {
  const _MarkdownBlock();
}

final class _ParagraphBlock extends _MarkdownBlock {
  final String text;
  const _ParagraphBlock({required this.text});
}

final class _HeadingBlock extends _MarkdownBlock {
  final int level;
  final String text;
  const _HeadingBlock({required this.level, required this.text});
}

final class _ListItemBlock extends _MarkdownBlock {
  final String marker;
  final String text;
  final int indentLevel;
  final bool isOrdered;
  const _ListItemBlock({
    required this.marker,
    required this.text,
    required this.indentLevel,
    required this.isOrdered,
  });
}

final class _BlockquoteBlock extends _MarkdownBlock {
  final String text;
  const _BlockquoteBlock({required this.text});
}

final class _CodeBlockData extends _MarkdownBlock {
  final String language;
  final String code;
  final bool closed;
  const _CodeBlockData({
    required this.language,
    required this.code,
    this.closed = true,
  });
}

final class _MathBlockData extends _MarkdownBlock {
  final String latex;
  const _MathBlockData({required this.latex});
}

final class _TableBlockData extends _MarkdownBlock {
  final List<String> headers;
  final List<List<String>> rows;
  final List<MarkdownTableColumnAlignment> alignments;
  const _TableBlockData({
    required this.headers,
    required this.rows,
    required this.alignments,
  });
}

final class _ImageBlockData extends _MarkdownBlock {
  final ToolResultImage image;
  const _ImageBlockData({required this.image});
}

final class _HrBlock extends _MarkdownBlock {
  const _HrBlock();
}

class _PreparedBlock {
  final _MarkdownBlock block;
  final TextSpan? span;

  const _PreparedBlock({required this.block, this.span});
}

class _MatchInfo {
  final int start;
  final int end;
  final String type;
  final RegExpMatch match;

  _MatchInfo(this.start, this.end, this.type, this.match);
}

class _TableHeaderAndAlignments {
  final List<String> headers;
  final List<MarkdownTableColumnAlignment> alignments;

  const _TableHeaderAndAlignments({
    required this.headers,
    required this.alignments,
  });
}

class _MarkdownBlockCache {
  static final instance = _MarkdownBlockCache();
  static const int maxEntries = 160;
  static const int maxCharacters = 220000;

  final _entries = <_MarkdownBlockCacheKey, _MarkdownBlockCacheEntry>{};
  int _characterCount = 0;

  int get entryCount => _entries.length;
  int get characterCount => _characterCount;

  List<_PreparedBlock>? get({
    required String text,
    required ThemeData theme,
  }) {
    final key = _MarkdownBlockCacheKey.from(
      text: text,
      theme: theme,
    );
    final entry = _entries.remove(key);
    if (entry == null) return null;
    _entries[key] = entry;
    return entry.blocks;
  }

  void put({
    required String text,
    required ThemeData theme,
    required List<_PreparedBlock> blocks,
  }) {
    if (text.isEmpty || text.length > maxCharacters ~/ 3) return;
    final key = _MarkdownBlockCacheKey.from(
      text: text,
      theme: theme,
    );
    final previous = _entries.remove(key);
    if (previous != null) {
      _characterCount -= previous.characterCount;
    }
    _entries[key] = _MarkdownBlockCacheEntry(
      blocks: List<_PreparedBlock>.unmodifiable(blocks),
      characterCount: text.length,
    );
    _characterCount += text.length;
    _evictToBudget();
  }

  void _evictToBudget() {
    while (_entries.length > maxEntries || _characterCount > maxCharacters) {
      final oldestKey = _entries.keys.first;
      final oldest = _entries.remove(oldestKey);
      if (oldest == null) break;
      _characterCount -= oldest.characterCount;
    }
  }

  void clear() {
    _entries.clear();
    _characterCount = 0;
  }
}

class _MarkdownBlockCacheKey {
  final String text;
  final int colorHash;
  final Brightness brightness;

  const _MarkdownBlockCacheKey({
    required this.text,
    required this.colorHash,
    required this.brightness,
  });

  factory _MarkdownBlockCacheKey.from({
    required String text,
    required ThemeData theme,
  }) {
    final colors = theme.colorScheme;
    return _MarkdownBlockCacheKey(
      text: text,
      colorHash: Object.hash(
        colors.primary,
        colors.onSurface,
        colors.onSurfaceVariant,
        colors.surfaceContainerHighest,
        colors.outline,
      ),
      brightness: theme.brightness,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is _MarkdownBlockCacheKey &&
        text == other.text &&
        colorHash == other.colorHash &&
        brightness == other.brightness;
  }

  @override
  int get hashCode => Object.hash(text, colorHash, brightness);
}

class _MarkdownBlockCacheEntry {
  final List<_PreparedBlock> blocks;
  final int characterCount;

  const _MarkdownBlockCacheEntry({
    required this.blocks,
    required this.characterCount,
  });
}
