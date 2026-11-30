import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

enum MarkdownTableColumnAlignment {
  left,
  center,
  right,
}

String formatMarkdownTableCsv(
  List<String> headers,
  List<List<String>> rows,
) {
  String escapeCell(String raw) {
    if (raw.contains(',') ||
        raw.contains('"') ||
        raw.contains('\n') ||
        raw.contains('\r')) {
      return '"${raw.replaceAll('"', '""')}"';
    }
    return raw;
  }

  final lines = <String>[
    if (headers.isNotEmpty) headers.map(escapeCell).join(','),
    for (final row in rows) row.map(escapeCell).join(','),
  ];
  return lines.join('\n');
}

String formatMarkdownTableGfm(
  List<String> headers,
  List<List<String>> rows, [
  List<MarkdownTableColumnAlignment> alignments = const [],
]) {
  final colCount = headers.isNotEmpty
      ? headers.length
      : rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
  if (colCount == 0) return '';

  String escapeCell(String raw) => raw.replaceAll('|', r'\|').replaceAll('\n', ' ');

  List<String> pad(List<String> cells) => [
        for (var i = 0; i < colCount; i++)
          escapeCell(i < cells.length ? cells[i] : ''),
      ];

  final delimiter = [
    for (var i = 0; i < colCount; i++)
      switch (i < alignments.length
          ? alignments[i]
          : MarkdownTableColumnAlignment.left) {
        MarkdownTableColumnAlignment.center => ':---:',
        MarkdownTableColumnAlignment.right => '---:',
        MarkdownTableColumnAlignment.left => '---',
      },
  ];

  final lines = <String>[
    '| ${pad(headers).join(' | ')} |',
    '| ${delimiter.join(' | ')} |',
    for (final row in rows) '| ${pad(row).join(' | ')} |',
  ];
  return lines.join('\n');
}

class MarkdownTableView extends StatelessWidget {
  final List<String> headers;
  final List<List<String>> rows;
  final List<MarkdownTableColumnAlignment> alignments;
  final bool showToolbar;
  final double maxCellWidth;

  const MarkdownTableView({
    super.key,
    required this.headers,
    required this.rows,
    this.alignments = const [],
    this.showToolbar = true,
    this.maxCellWidth = _defaultMaxCellWidth,
  });

  static const _borderRadius = BorderRadius.all(Radius.circular(10));
  static const _cellPadding = EdgeInsets.symmetric(
    horizontal: 10,
    vertical: 8,
  );
  static const _defaultMaxCellWidth = 220.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final columnCount = _columnCount;

    if (columnCount == 0) {
      return const SizedBox.shrink();
    }

    final mediaQuery = MediaQuery.maybeOf(context);
    final minTableWidth = (mediaQuery?.size.width ?? 360) * 0.72;
    final borderSide = BorderSide(
      color: colorScheme.outlineVariant,
      width: 0.8,
    );

    final tableWidget = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: minTableWidth),
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          border: TableBorder(
            horizontalInside: borderSide,
            verticalInside: borderSide,
          ),
          children: [
            _buildRow(
              context,
              _normalizeCells(headers, columnCount),
              colorScheme.surfaceContainerHighest,
              isHeader: true,
            ),
            for (int i = 0; i < rows.length; i++)
              _buildRow(
                context,
                _normalizeCells(rows[i], columnCount),
                i.isEven
                    ? colorScheme.surface
                    : colorScheme.surfaceContainerLow,
              ),
          ],
        ),
      ),
    );

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: Border.all(color: colorScheme.outlineVariant, width: 0.8),
        borderRadius: _borderRadius,
      ),
      child: ClipRRect(
        borderRadius: _borderRadius,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (showToolbar)
              Container(
                padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.55),
                  border: Border(bottom: borderSide),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.table_chart_outlined,
                      size: 13,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: Text(
                        '${rows.length} 行 · $columnCount 列',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('markdown-table-copy-csv'),
                      tooltip: '复制 CSV',
                      icon: Icon(
                        Icons.copy_rounded,
                        size: 14,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () {
                        Clipboard.setData(
                          ClipboardData(
                            text: formatMarkdownTableCsv(headers, rows),
                          ),
                        );
                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                          const SnackBar(
                            content: Text('已复制表格 CSV'),
                            duration: Duration(seconds: 1),
                          ),
                        );
                      },
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                    ),
                    IconButton(
                      key: const ValueKey('markdown-table-fullscreen'),
                      tooltip: '全屏查看表格',
                      icon: Icon(
                        Icons.open_in_full_rounded,
                        size: 14,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => MarkdownTableFullscreenScreen(
                              headers: headers,
                              rows: rows,
                              alignments: alignments,
                            ),
                          ),
                        );
                      },
                      padding: EdgeInsets.zero,
                      visualDensity: VisualDensity.compact,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                    ),
                  ],
                ),
              ),
            tableWidget,
          ],
        ),
      ),
    );
  }

  int get _columnCount {
    if (headers.isNotEmpty) {
      return headers.length;
    }

    return rows.fold<int>(
      0,
      (maxColumns, row) => row.length > maxColumns ? row.length : maxColumns,
    );
  }

  TableRow _buildRow(
    BuildContext context,
    List<String> cells,
    Color backgroundColor, {
    bool isHeader = false,
  }) {
    final theme = Theme.of(context);
    final baseStyle = isHeader
        ? theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w600,
            color: theme.colorScheme.onSurface,
          )
        : theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurface,
          );

    return TableRow(
      decoration: BoxDecoration(color: backgroundColor),
      children: [
        for (int column = 0; column < cells.length; column++)
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxCellWidth),
            child: Padding(
              padding: _cellPadding,
              child: _buildCellContent(
                context,
                cells[column],
                textAlign: _textAlignForColumn(column),
                baseStyle: baseStyle,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildCellContent(
    BuildContext context,
    String rawText, {
    required TextAlign textAlign,
    required TextStyle? baseStyle,
  }) {
    // Fast path for plain cells: preserves direct Text widget semantics & tests.
    if (!_hasPotentialInlineMarkdown(rawText)) {
      return Text(
        rawText,
        softWrap: true,
        textAlign: textAlign,
        style: baseStyle,
      );
    }
    return _TableCellMarkdownText(
      text: rawText,
      textAlign: textAlign,
      baseStyle: baseStyle,
    );
  }

  static bool _hasPotentialInlineMarkdown(String text) {
    return text.contains('**') ||
        text.contains('`') ||
        text.contains('~~') ||
        text.contains('](') ||
        text.contains('*');
  }

  TextAlign _textAlignForColumn(int column) {
    final alignment = column < alignments.length
        ? alignments[column]
        : MarkdownTableColumnAlignment.left;

    return switch (alignment) {
      MarkdownTableColumnAlignment.center => TextAlign.center,
      MarkdownTableColumnAlignment.right => TextAlign.right,
      MarkdownTableColumnAlignment.left => TextAlign.left,
    };
  }

  List<String> _normalizeCells(List<String> cells, int columnCount) {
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

class _TableCellMarkdownText extends StatefulWidget {
  const _TableCellMarkdownText({
    required this.text,
    required this.textAlign,
    required this.baseStyle,
  });

  final String text;
  final TextAlign textAlign;
  final TextStyle? baseStyle;

  @override
  State<_TableCellMarkdownText> createState() => _TableCellMarkdownTextState();
}

class _TableCellMarkdownTextState extends State<_TableCellMarkdownText> {
  final List<TapGestureRecognizer> _recognizers = [];

  static final _inlineRegex = RegExp(
    r'`([^`]+)`'
    r'|\[([^\]]+)\]\((https?://[^)\s]+)\)'
    r'|\*\*([^*]+)\*\*'
    r'|~~([^~]+)~~'
    r'|\*([^*\n]+)\*',
  );

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final matches = _inlineRegex.allMatches(widget.text).toList();

    if (matches.isEmpty) {
      return Text(
        widget.text,
        softWrap: true,
        textAlign: widget.textAlign,
        style: widget.baseStyle,
      );
    }

    final spans = <InlineSpan>[];
    var cursor = 0;

    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: widget.text.substring(cursor, m.start)));
      }
      if (m.group(1) != null) {
        // Inline code
        spans.add(TextSpan(
          text: m.group(1),
          style: TextStyle(
            fontFamily: 'DejaVuSansMono',
            fontSize: (widget.baseStyle?.fontSize ?? 12) * 0.92,
            backgroundColor: cs.surfaceContainerHighest,
            color: cs.primary,
          ),
        ));
      } else if (m.group(2) != null && m.group(3) != null) {
        // Link
        final url = m.group(3)!;
        final recognizer = TapGestureRecognizer()
          ..onTap = () {
            final uri = Uri.tryParse(url);
            if (uri != null) {
              launchUrl(uri, mode: LaunchMode.externalApplication);
            }
          };
        _recognizers.add(recognizer);
        spans.add(TextSpan(
          text: m.group(2),
          style: TextStyle(
            color: cs.primary,
            decoration: TextDecoration.underline,
            decorationColor: cs.primary,
          ),
          recognizer: recognizer,
        ));
      } else if (m.group(4) != null) {
        // Bold
        spans.add(TextSpan(
          text: m.group(4),
          style: const TextStyle(fontWeight: FontWeight.w700),
        ));
      } else if (m.group(5) != null) {
        // Strikethrough
        spans.add(TextSpan(
          text: m.group(5),
          style: TextStyle(
            decoration: TextDecoration.lineThrough,
            color: cs.onSurfaceVariant,
          ),
        ));
      } else if (m.group(6) != null) {
        // Italic
        spans.add(TextSpan(
          text: m.group(6),
          style: const TextStyle(fontStyle: FontStyle.italic),
        ));
      }
      cursor = m.end;
    }

    if (cursor < widget.text.length) {
      spans.add(TextSpan(text: widget.text.substring(cursor)));
    }

    return Text.rich(
      TextSpan(style: widget.baseStyle, children: spans),
      softWrap: true,
      textAlign: widget.textAlign,
    );
  }
}

class MarkdownTableFullscreenScreen extends StatelessWidget {
  const MarkdownTableFullscreenScreen({
    super.key,
    required this.headers,
    required this.rows,
    this.alignments = const [],
  });

  final List<String> headers;
  final List<List<String>> rows;
  final List<MarkdownTableColumnAlignment> alignments;

  @override
  Widget build(BuildContext context) {
    final colCount = headers.isNotEmpty
        ? headers.length
        : rows.fold<int>(0, (m, r) => r.length > m ? r.length : m);
    return Scaffold(
      appBar: AppBar(
        title: Text('表格详情（${rows.length} 行 · $colCount 列）'),
        actions: [
          IconButton(
            tooltip: '复制 CSV',
            icon: const Icon(Icons.table_rows_outlined),
            onPressed: () {
              Clipboard.setData(
                ClipboardData(text: formatMarkdownTableCsv(headers, rows)),
              );
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('已复制表格 CSV'),
                  duration: Duration(seconds: 1),
                ),
              );
            },
          ),
          IconButton(
            tooltip: '复制 Markdown',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(
                ClipboardData(
                  text: formatMarkdownTableGfm(headers, rows, alignments),
                ),
              );
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('已复制 Markdown 表格'),
                  duration: Duration(seconds: 1),
                ),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: SelectionArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: MarkdownTableView(
              headers: headers,
              rows: rows,
              alignments: alignments,
              showToolbar: false,
              maxCellWidth: 320,
            ),
          ),
        ),
      ),
    );
  }
}
