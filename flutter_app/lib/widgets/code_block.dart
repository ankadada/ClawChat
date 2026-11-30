import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../l10n/app_strings.dart';
import '../screens/artifact_preview_screen.dart';
import '../screens/mermaid_preview_screen.dart';

class CodeBlock extends StatefulWidget {
  final String code;
  final String language;
  final int maxLines;

  const CodeBlock({
    super.key,
    required this.code,
    this.language = '',
    this.maxLines = 50,
  });

  @override
  State<CodeBlock> createState() => _CodeBlockState();
}

class _CodeBlockState extends State<CodeBlock> {
  bool _wrapLines = false;

  static final _highlightPattern = RegExp(
    r'("(?:[^"\\]|\\.)*"|' // double-quoted strings
    r"'(?:[^'\\]|\\.)*'|" // single-quoted strings
    r'`(?:[^`\\]|\\.)*`|' // backtick strings
    r'//.*$|' // line comments
    r'#.*$|' // hash comments
    r'/\*[\s\S]*?\*/|' // block comments
    r'\b\d+\.?\d*\b|' // numbers
    r'\b(?:if|else|for|while|return|import|from|class|function|def|const|let|var|async|await|try|catch|finally|throw|new|this|super|static|final|void|int|String|bool|double|true|false|null|None|self|print|extends|implements|abstract|enum|switch|case|break|continue|do|in|is|as|export|default|yield|with|required)\b|' // keywords
    r'\b[a-zA-Z_]\w*(?=\s*\()' // function calls
    r')',
    multiLine: true,
  );

  static final _keywordSet = RegExp(
    r'^(if|else|for|while|return|import|from|class|function|def|const|let|var|async|await|try|catch|finally|throw|new|this|super|static|final|void|int|String|bool|double|true|false|null|None|self|print|extends|implements|abstract|enum|switch|case|break|continue|do|in|is|as|export|default|yield|with|required)$',
  );

  static const _monoFamily = 'DejaVuSansMono';
  static const _monoFallback = [
    'monospace',
    'Noto Sans Mono',
    'Noto Sans Mono CJK SC',
    'Noto Color Emoji',
  ];

  bool get _isDiffLanguage {
    final lang = widget.language.trim().toLowerCase();
    return lang == 'diff' || lang == 'patch';
  }

  _CodePalette _paletteFor(ThemeData theme) {
    final dark = theme.brightness == Brightness.dark;
    return _CodePalette(
      background: dark
          ? theme.colorScheme.surfaceContainerLow
          : theme.colorScheme.surfaceContainerHighest,
      headerBackground: dark
          ? theme.colorScheme.surfaceContainer
          : theme.colorScheme.surfaceContainerHigh,
      defaultColor: theme.colorScheme.onSurface,
      comment: dark ? const Color(0xFF7DD3A8) : const Color(0xFF287348),
      string: dark ? const Color(0xFFF2B8A2) : const Color(0xFF9A4D28),
      number: dark ? const Color(0xFFC4DFA6) : const Color(0xFF546F2F),
      keyword: dark ? const Color(0xFF8FC7FF) : theme.colorScheme.primary,
      function: dark ? const Color(0xFFE5D68A) : const Color(0xFF7A5C00),
      diffAddText: dark ? const Color(0xFF86EFAC) : const Color(0xFF166534),
      diffAddBg: dark ? const Color(0x2E16A34A) : const Color(0x2416A34A),
      diffRemoveText: dark ? const Color(0xFFFCA5A5) : const Color(0xFF991B1B),
      diffRemoveBg: dark ? const Color(0x2EDC2626) : const Color(0x22DC2626),
      diffHunkText: dark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8),
      diffHunkBg: dark ? const Color(0x262563EB) : const Color(0x1C2563EB),
    );
  }

  List<TextSpan> _highlightCode(String code, _CodePalette palette) {
    final spans = <TextSpan>[];
    final lines = code.split('\n');
    final isDiff = _isDiffLanguage;

    for (int i = 0; i < lines.length; i++) {
      if (i > 0) spans.add(const TextSpan(text: '\n'));
      spans.addAll(
        isDiff
            ? _highlightDiffLine(lines[i], palette)
            : _highlightLine(lines[i], palette),
      );
    }
    return spans;
  }

  List<TextSpan> _highlightDiffLine(String line, _CodePalette palette) {
    if (line.startsWith('@@')) {
      return [
        TextSpan(
          text: line,
          style: TextStyle(
            color: palette.diffHunkText,
            backgroundColor: palette.diffHunkBg,
            fontWeight: FontWeight.w600,
          ),
        ),
      ];
    }
    if (line.startsWith('+++') || line.startsWith('---')) {
      return [
        TextSpan(
          text: line,
          style: TextStyle(
            color: palette.defaultColor.withValues(alpha: 0.78),
            fontWeight: FontWeight.w600,
          ),
        ),
      ];
    }
    if (line.startsWith('+')) {
      return [
        TextSpan(
          text: line,
          style: TextStyle(
            color: palette.diffAddText,
            backgroundColor: palette.diffAddBg,
          ),
        ),
      ];
    }
    if (line.startsWith('-')) {
      return [
        TextSpan(
          text: line,
          style: TextStyle(
            color: palette.diffRemoveText,
            backgroundColor: palette.diffRemoveBg,
          ),
        ),
      ];
    }
    return [TextSpan(text: line, style: TextStyle(color: palette.defaultColor))];
  }

  List<TextSpan> _highlightLine(String line, _CodePalette palette) {
    final spans = <TextSpan>[];

    // Check for full-line comment
    final trimmed = line.trimLeft();
    if (trimmed.startsWith('//') || trimmed.startsWith('#')) {
      return [TextSpan(text: line, style: TextStyle(color: palette.comment))];
    }

    int lastEnd = 0;
    for (final match in _highlightPattern.allMatches(line)) {
      if (match.start > lastEnd) {
        spans.add(TextSpan(
          text: line.substring(lastEnd, match.start),
          style: TextStyle(color: palette.defaultColor),
        ));
      }
      final text = match.group(0)!;
      TextStyle style;
      if (text.startsWith('"') ||
          text.startsWith("'") ||
          text.startsWith('`')) {
        style = TextStyle(color: palette.string);
      } else if (text.startsWith('//') ||
          text.startsWith('#') ||
          text.startsWith('/*')) {
        style = TextStyle(color: palette.comment);
      } else if (RegExp(r'^\d').hasMatch(text)) {
        style = TextStyle(color: palette.number);
      } else if (_keywordSet.hasMatch(text)) {
        style = TextStyle(color: palette.keyword);
      } else {
        style = TextStyle(color: palette.function);
      }
      spans.add(TextSpan(text: text, style: style));
      lastEnd = match.end;
    }
    if (lastEnd < line.length) {
      spans.add(TextSpan(
        text: line.substring(lastEnd),
        style: TextStyle(color: palette.defaultColor),
      ));
    }
    return spans;
  }

  bool get _isPreviewableHtml {
    return isPreviewableHtml(widget.code, language: widget.language);
  }

  bool get _isMermaidDiagram {
    return widget.language.trim().toLowerCase() == 'mermaid' &&
        widget.code.trim().isNotEmpty;
  }

  void _showPreview(BuildContext context) {
    Navigator.of(context).push(
      CupertinoPageRoute(
        builder: (_) => ArtifactPreviewScreen(
          htmlContent: widget.code,
          title: AppStrings.artifactsPreview,
        ),
      ),
    );
  }

  void _showMermaidPreview(BuildContext context) {
    Navigator.of(context).push(
      CupertinoPageRoute(
        builder: (_) => MermaidPreviewScreen(
          mermaidSource: widget.code,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = _paletteFor(theme);

    final lines = widget.code.split('\n');
    final displayCode = lines.length > widget.maxLines
        ? '${lines.take(widget.maxLines).join('\n')}\n\n... (${lines.length - widget.maxLines} lines omitted)'
        : widget.code;

    final highlightedSpans = _highlightCode(displayCode, palette);

    final showPreview = _isPreviewableHtml;
    final codeText = Text.rich(
      TextSpan(
        children: highlightedSpans,
        style: const TextStyle(
          fontFamily: _monoFamily,
          fontFamilyFallback: _monoFallback,
          fontSize: 12,
          height: 1.5,
        ),
      ),
      softWrap: _wrapLines,
    );

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: palette.background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.colorScheme.outline.withAlpha(35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.language.isNotEmpty || widget.code.isNotEmpty)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              decoration: BoxDecoration(
                color: palette.headerBackground,
                border: Border(
                  bottom: BorderSide(
                    color: theme.colorScheme.outline.withAlpha(30),
                  ),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  if (widget.language.isNotEmpty)
                    Text(widget.language,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ))
                  else
                    const SizedBox.shrink(),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showPreview)
                        IconButton(
                          tooltip: AppStrings.preview,
                          icon: Icon(Icons.visibility,
                              size: 18, color: theme.colorScheme.primary),
                          onPressed: () => _showPreview(context),
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 36, minHeight: 36),
                        ),
                      if (_isMermaidDiagram)
                        IconButton(
                          key: const ValueKey('codeblock-mermaid-preview-button'),
                          tooltip: '预览图表',
                          icon: Icon(
                            Icons.account_tree_outlined,
                            size: 18,
                            color: theme.colorScheme.primary,
                          ),
                          onPressed: () => _showMermaidPreview(context),
                          padding: EdgeInsets.zero,
                          constraints:
                              const BoxConstraints(minWidth: 36, minHeight: 36),
                        ),
                      IconButton(
                        key: const ValueKey('code-block-wrap-toggle'),
                        tooltip: _wrapLines ? '横向滚动' : '自动换行',
                        icon: Icon(
                          Icons.wrap_text_rounded,
                          size: 18,
                          color: _wrapLines
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                        onPressed: () =>
                            setState(() => _wrapLines = !_wrapLines),
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 36, minHeight: 36),
                      ),
                      IconButton(
                        tooltip: AppStrings.copy,
                        icon: Icon(Icons.copy,
                            size: 18,
                            color: theme.colorScheme.onSurfaceVariant),
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: widget.code));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(AppStrings.copied),
                              duration: Duration(seconds: 1),
                            ),
                          );
                        },
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 36, minHeight: 36),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (_wrapLines)
            Padding(
              padding: const EdgeInsets.all(12),
              child: codeText,
            )
          else
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.all(12),
              child: codeText,
            ),
        ],
      ),
    );
  }
}

class _CodePalette {
  final Color background;
  final Color headerBackground;
  final Color defaultColor;
  final Color comment;
  final Color string;
  final Color number;
  final Color keyword;
  final Color function;
  final Color diffAddText;
  final Color diffAddBg;
  final Color diffRemoveText;
  final Color diffRemoveBg;
  final Color diffHunkText;
  final Color diffHunkBg;

  const _CodePalette({
    required this.background,
    required this.headerBackground,
    required this.defaultColor,
    required this.comment,
    required this.string,
    required this.number,
    required this.keyword,
    required this.function,
    required this.diffAddText,
    required this.diffAddBg,
    required this.diffRemoveText,
    required this.diffRemoveBg,
    required this.diffHunkText,
    required this.diffHunkBg,
  });
}
