import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'markdown_table_view.dart';

part 'charts/chart_data.dart';
part 'charts/cartesian_chart_view.dart';
part 'charts/horizontal_bar_chart_view.dart';
part 'charts/pie_chart_view.dart';

class InlineChartView extends StatefulWidget {
  const InlineChartView({
    super.key,
    required this.data,
    required this.rawSource,
    this.sourceLabel = 'chart',
    this.fullscreen = false,
  });

  final ParsedChartData data;
  final String rawSource;
  final String sourceLabel;
  final bool fullscreen;

  @override
  State<InlineChartView> createState() => _InlineChartViewState();
}

enum _ChartViewMode { visual, table, source }

class _InlineChartViewState extends State<InlineChartView> {
  _ChartViewMode _mode = _ChartViewMode.visual;
  int? _selectedIndex;

  @override
  void didUpdateWidget(covariant InlineChartView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data.labels.length != widget.data.labels.length) {
      _selectedIndex = null;
    }
  }

  void _cycleMode() {
    setState(() {
      _mode = switch (_mode) {
        _ChartViewMode.visual => _ChartViewMode.table,
        _ChartViewMode.table => _ChartViewMode.source,
        _ChartViewMode.source => _ChartViewMode.visual,
      };
    });
  }

  void _copyData() {
    final text = _mode == _ChartViewMode.source
        ? widget.rawSource
        : widget.data.toCsv();
    final toast = _mode == _ChartViewMode.source ? '已复制图表源码' : '已复制图表 CSV';
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(toast),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  void _openFullscreen() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChartFullscreenScreen(
          data: widget.data,
          rawSource: widget.rawSource,
          sourceLabel: widget.sourceLabel,
        ),
      ),
    );
  }

  void _toggleSelection(int? index) {
    setState(() {
      if (index == null || _selectedIndex == index) {
        _selectedIndex = null;
      } else {
        _selectedIndex = index;
      }
    });
  }

  IconData _chartIcon() => switch (widget.data.type) {
        ChartType.bar => Icons.bar_chart_rounded,
        ChartType.horizontalBar => Icons.align_horizontal_left_rounded,
        ChartType.line || ChartType.area => Icons.show_chart_rounded,
        ChartType.pie || ChartType.donut => Icons.pie_chart_outline_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final data = widget.data;

    final headerTitle = (data.title != null && data.title!.isNotEmpty)
        ? data.title!
        : data.kindLabel;
    final subtitleParts = <String>[
      if (data.subtitle != null && data.subtitle!.isNotEmpty) data.subtitle!,
      if (data.unit != null &&
          data.unit!.isNotEmpty &&
          !(data.subtitle?.contains(data.unit!) ?? false))
        '单位: ${data.unit}',
    ];

    final cardContent = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Header bar
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          decoration: BoxDecoration(
            color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
            border: Border(
              bottom: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.55),
                width: 0.8,
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(_chartIcon(), size: 16, color: cs.primary),
              const SizedBox(width: 7),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      headerTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cs.onSurface,
                      ),
                    ),
                    if (subtitleParts.isNotEmpty)
                      Text(
                        subtitleParts.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurfaceVariant,
                          fontSize: 10.5,
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                key: const ValueKey('inline-chart-toggle-mode'),
                tooltip: switch (_mode) {
                  _ChartViewMode.visual => '查看数据表',
                  _ChartViewMode.table => '查看源码',
                  _ChartViewMode.source => '查看图表',
                },
                icon: Icon(
                  switch (_mode) {
                    _ChartViewMode.visual => Icons.table_chart_outlined,
                    _ChartViewMode.table => Icons.code_rounded,
                    _ChartViewMode.source => _chartIcon(),
                  },
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                onPressed: _cycleMode,
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                constraints:
                    const BoxConstraints(minWidth: 30, minHeight: 30),
              ),
              if (!widget.fullscreen)
                IconButton(
                  key: const ValueKey('inline-chart-fullscreen'),
                  tooltip: '全屏查看',
                  icon: Icon(
                    Icons.open_in_full_rounded,
                    size: 15,
                    color: cs.onSurfaceVariant,
                  ),
                  onPressed: _openFullscreen,
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                ),
              IconButton(
                key: const ValueKey('inline-chart-copy'),
                tooltip: _mode == _ChartViewMode.source ? '复制源码' : '复制 CSV',
                icon: Icon(
                  Icons.copy_rounded,
                  size: 15,
                  color: cs.onSurfaceVariant,
                ),
                onPressed: _copyData,
                padding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                constraints:
                    const BoxConstraints(minWidth: 30, minHeight: 30),
              ),
            ],
          ),
        ),
        // Body
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          child: switch (_mode) {
            _ChartViewMode.visual => _buildVisualBody(context),
            _ChartViewMode.table => MarkdownTableView(
                headers: data.tableHeaders,
                rows: data.tableRows,
                alignments: [
                  MarkdownTableColumnAlignment.left,
                  for (var i = 0; i < data.series.length; i++)
                    MarkdownTableColumnAlignment.right,
                ],
                showToolbar: false,
              ),
            _ChartViewMode.source => Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  widget.rawSource.trim(),
                  style: const TextStyle(
                    fontFamily: 'DejaVuSansMono',
                    fontSize: 12,
                    height: 1.45,
                  ),
                ),
              ),
          },
        ),
      ],
    );

    if (widget.fullscreen) {
      return cardContent;
    }

    return Container(
      key: const ValueKey('inline-chart-card'),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.75),
          width: 0.8,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: cardContent,
    );
  }

  Widget _buildVisualBody(BuildContext context) {
    final data = widget.data;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Multi-series legend for non-pie charts
        if (!data.isPieLike && data.series.length > 1) ...[
          Wrap(
            spacing: 12,
            runSpacing: 6,
            children: [
              for (var i = 0; i < data.series.length; i++)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: _seriesColor(
                          context,
                          i,
                          custom: data.series[i].customColor,
                        ),
                        borderRadius: BorderRadius.circular(
                          data.series[i].renderAsLine ||
                                  data.type == ChartType.line ||
                                  data.type == ChartType.area
                              ? 5
                              : 2.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      data.series[i].name,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 8),
        ],

        // Active selection readout strip (for cartesian charts)
        if (!data.isPieLike &&
            _selectedIndex != null &&
            _selectedIndex! < data.labels.length) ...[
          Container(
            key: const ValueKey('inline-chart-selection-banner'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Wrap(
              spacing: 10,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  data.labels[_selectedIndex!],
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
                for (var sIdx = 0; sIdx < data.series.length; sIdx++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: _seriesColor(
                            context,
                            sIdx,
                            custom: data.series[sIdx].customColor,
                          ),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        data.series.length > 1
                            ? '${data.series[sIdx].name}: ${formatChartNumber(data.series[sIdx].values[_selectedIndex!], unit: data.unit)}'
                            : formatChartNumber(
                                data.series[sIdx].values[_selectedIndex!],
                                unit: data.unit,
                              ),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: cs.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],

        // Core chart renderer
        if (data.isPieLike)
          _PieChartView(
            data: data,
            selectedIndex: _selectedIndex,
            onSelect: _toggleSelection,
            diameter: widget.fullscreen ? 200 : 152,
          )
        else if (data.type == ChartType.horizontalBar)
          _HorizontalBarChartView(
            data: data,
            selectedIndex: _selectedIndex,
            onSelect: _toggleSelection,
          )
        else
          _CartesianChartView(
            data: data,
            selectedIndex: _selectedIndex,
            onSelect: _toggleSelection,
            height: widget.fullscreen ? 280 : 204,
          ),
      ],
    );
  }
}


class ChartFullscreenScreen extends StatelessWidget {
  const ChartFullscreenScreen({
    super.key,
    required this.data,
    required this.rawSource,
    this.sourceLabel = 'chart',
  });

  final ParsedChartData data;
  final String rawSource;
  final String sourceLabel;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(data.title?.isNotEmpty == true ? data.title! : data.kindLabel),
        actions: [
          IconButton(
            tooltip: '复制 CSV',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: data.toCsv()));
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                const SnackBar(
                  content: Text('已复制图表 CSV'),
                  duration: Duration(seconds: 1),
                ),
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InlineChartView(
                data: data,
                rawSource: rawSource,
                sourceLabel: sourceLabel,
                fullscreen: true,
              ),
              const SizedBox(height: 16),
              MarkdownTableView(
                headers: data.tableHeaders,
                rows: data.tableRows,
                alignments: [
                  MarkdownTableColumnAlignment.left,
                  for (var i = 0; i < data.series.length; i++)
                    MarkdownTableColumnAlignment.right,
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
