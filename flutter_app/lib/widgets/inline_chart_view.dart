import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'markdown_table_view.dart';

enum ChartType {
  bar,
  horizontalBar,
  line,
  area,
  pie,
  donut,
}

class ChartSeries {
  const ChartSeries({
    required this.name,
    required this.values,
    this.renderAsLine = false,
    this.customColor,
  });

  final String name;
  final List<double> values;
  final bool renderAsLine;
  final Color? customColor;
}

class ParsedChartData {
  const ParsedChartData({
    required this.type,
    required this.labels,
    required this.series,
    this.title,
    this.subtitle,
    this.unit,
    this.yMin,
    this.yMax,
  });

  final ChartType type;
  final String? title;
  final String? subtitle;
  final String? unit;
  final List<String> labels;
  final List<ChartSeries> series;
  final double? yMin;
  final double? yMax;

  bool get isPieLike => type == ChartType.pie || type == ChartType.donut;

  String get kindLabel => switch (type) {
        ChartType.bar => '柱状图',
        ChartType.horizontalBar => '条形图',
        ChartType.line => '折线图',
        ChartType.area => '面积图',
        ChartType.pie => '饼图',
        ChartType.donut => '环形图',
      };

  List<String> get tableHeaders => [
        '项目',
        for (final s in series)
          (unit != null && unit!.isNotEmpty && !s.name.contains(unit!))
              ? '${s.name} ($unit)'
              : s.name,
      ];

  List<List<String>> get tableRows => [
        for (var i = 0; i < labels.length; i++)
          [
            labels[i],
            for (final s in series)
              i < s.values.length ? formatChartNumber(s.values[i]) : '',
          ],
      ];

  String toCsv() {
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
      tableHeaders.map(escapeCell).join(','),
      for (final row in tableRows) row.map(escapeCell).join(','),
    ];
    return lines.join('\n');
  }
}

/// Formats numbers cleanly for chart axes, labels, and tooltips.
String formatChartNumber(double value, {String? unit, bool compact = false}) {
  if (!value.isFinite) return '0';
  final abs = value.abs();
  String formatted;
  if (compact && abs >= 1000000) {
    formatted = '${_trimDecimals(value / 1000000, 1)}M';
  } else if (compact && abs >= 10000) {
    formatted = '${_trimDecimals(value / 1000, 1)}k';
  } else if (abs >= 100 || (value - value.roundToDouble()).abs() < 1e-6) {
    formatted = _trimDecimals(value, abs < 10 ? 2 : 1);
  } else if (abs >= 1) {
    formatted = _trimDecimals(value, 2);
  } else {
    formatted = _trimDecimals(value, 3);
  }
  final cleanUnit = unit?.trim() ?? '';
  if (cleanUnit.isEmpty) return formatted;
  if (cleanUnit == '%' || cleanUnit == '°') return '$formatted$cleanUnit';
  return '$formatted $cleanUnit';
}

String _trimDecimals(double value, int maxDecimals) {
  if ((value - value.roundToDouble()).abs() < 1e-6) {
    return value.round().toString();
  }
  var text = value.toStringAsFixed(maxDecimals);
  if (text.contains('.')) {
    text = text.replaceFirst(RegExp(r'0+$'), '');
    text = text.replaceFirst(RegExp(r'\.$'), '');
  }
  return text == '-0' ? '0' : text;
}

/// Parses a ` ```chart ` JSON payload into [ParsedChartData].
/// Returns null when the content is not a valid chart specification.
ParsedChartData? parseChartData(String raw) {
  final cleaned = _stripTrailingJsonCommas(raw.trim());
  if (cleaned.isEmpty || !cleaned.startsWith('{')) return null;

  dynamic decoded;
  try {
    decoded = jsonDecode(cleaned);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final map = decoded.map((k, v) => MapEntry(k.toString(), v));

  final rawType =
      (map['type'] ?? map['chartType'] ?? map['kind'])?.toString().trim() ?? '';
  var type = _parseChartType(rawType);

  final title = _cleanOptionalString(map['title']);
  final subtitle = _cleanOptionalString(map['subtitle']);
  final unit = _cleanOptionalString(map['unit'] ?? map['yUnit']);
  final yMin = _toDouble(map['yMin'] ?? map['min']);
  final yMax = _toDouble(map['yMax'] ?? map['max']);

  final labels = <String>[];
  final rawLabels = map['labels'] ?? map['categories'] ?? map['xAxis'];
  if (rawLabels is List) {
    for (final item in rawLabels) {
      labels.add(item?.toString().trim() ?? '');
    }
  } else if (rawLabels is Map && rawLabels['data'] is List) {
    for (final item in (rawLabels['data'] as List)) {
      labels.add(item?.toString().trim() ?? '');
    }
  }

  final seriesList = <ChartSeries>[];

  final rawSeries = map['series'] ?? map['datasets'];
  if (rawSeries is List && rawSeries.isNotEmpty) {
    for (var idx = 0; idx < rawSeries.length; idx++) {
      final entry = rawSeries[idx];
      if (entry is Map) {
        final sMap = entry.map((k, v) => MapEntry(k.toString(), v));
        final sName = _cleanOptionalString(sMap['name'] ?? sMap['label']) ??
            '系列 ${idx + 1}';
        final sType = sMap['type']?.toString().trim().toLowerCase();
        final sColor = _parseHexColor(sMap['color']?.toString());
        final rawVals = sMap['values'] ?? sMap['data'];
        if (rawVals is List) {
          final parsed = _extractValuesAndOptionalLabels(rawVals, labels);
          if (parsed.isNotEmpty) {
            seriesList.add(ChartSeries(
              name: sName,
              values: parsed,
              renderAsLine: sType == 'line' || sType == 'area',
              customColor: sColor,
            ));
          }
        }
      } else if (entry is num) {
        // Fallback when someone writes "series": [10, 20, 30]
        final nums = rawSeries.map(_toDouble).whereType<double>().toList();
        if (nums.isNotEmpty) {
          seriesList.add(ChartSeries(name: title ?? '数值', values: nums));
        }
        break;
      }
    }
  }

  // Single-series shorthand: {"labels": [...], "values": [...]} or {"data": [{name, value}, ...]}
  if (seriesList.isEmpty) {
    final rawData = map['values'] ?? map['data'] ?? map['items'] ?? map['slices'];
    if (rawData is List && rawData.isNotEmpty) {
      final parsed = _extractValuesAndOptionalLabels(rawData, labels);
      if (parsed.isNotEmpty) {
        final seriesName =
            _cleanOptionalString(map['seriesName'] ?? map['yLabel']) ??
                (type == ChartType.pie || type == ChartType.donut
                    ? '占比'
                    : '数值');
        seriesList.add(ChartSeries(name: seriesName, values: parsed));
      }
    }
  }

  if (seriesList.isEmpty) return null;

  final maxSeriesLen = seriesList.fold<int>(
    0,
    (prev, s) => s.values.length > prev ? s.values.length : prev,
  );
  if (maxSeriesLen == 0) return null;

  if (labels.isEmpty) {
    for (var i = 0; i < maxSeriesLen; i++) {
      labels.add('${i + 1}');
    }
  } else if (labels.length < maxSeriesLen) {
    for (var i = labels.length; i < maxSeriesLen; i++) {
      labels.add('${i + 1}');
    }
  }

  final pointCount = labels.length;
  final normalizedSeries = <ChartSeries>[
    for (final s in seriesList)
      ChartSeries(
        name: s.name,
        renderAsLine: s.renderAsLine,
        customColor: s.customColor,
        values: [
          for (var i = 0; i < pointCount; i++)
            i < s.values.length ? s.values[i] : 0.0,
        ],
      ),
  ];

  // Auto-upgrade pie to donut when type wasn't explicitly pie vs donut
  type ??= ChartType.bar;
  if (type == ChartType.pie || type == ChartType.donut) {
    final total = normalizedSeries.first.values
        .where((v) => v > 0)
        .fold<double>(0.0, (a, b) => a + b);
    if (total <= 0) return null;
  }

  return ParsedChartData(
    type: type,
    title: title,
    subtitle: subtitle,
    unit: unit,
    labels: labels,
    series: normalizedSeries,
    yMin: yMin,
    yMax: yMax,
  );
}

/// Parses Mermaid `pie` and `xychart-beta` blocks into [ParsedChartData].
ParsedChartData? parseChartFromMermaid(String source) {
  final rawLines = source
      .replaceAll('\r\n', '\n')
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty && !l.startsWith('%%'))
      .toList();
  if (rawLines.isEmpty) return null;

  final header = rawLines.first;
  if (RegExp(r'^pie\b', caseSensitive: false).hasMatch(header)) {
    return _parseMermaidPie(rawLines);
  }
  if (RegExp(r'^xychart(?:-beta)?\b', caseSensitive: false).hasMatch(header)) {
    return _parseMermaidXyChart(rawLines);
  }
  return null;
}

ParsedChartData? _parseMermaidPie(List<String> lines) {
  String? title;
  final headerTitleMatch =
      RegExp(r'\btitle\s+(.+)$', caseSensitive: false).firstMatch(lines.first);
  if (headerTitleMatch != null) {
    title = _stripQuotes(headerTitleMatch.group(1)!.trim());
  }

  final labels = <String>[];
  final values = <double>[];
  final sliceRegex = RegExp(
    r'''^["'“](.+?)["'”]\s*:\s*([+-]?\d+(?:,\d{3})*(?:\.\d+)?)\s*%?$''',
  );

  for (final line in lines.skip(1)) {
    final titleMatch =
        RegExp(r'^title\s+(.+)$', caseSensitive: false).firstMatch(line);
    if (titleMatch != null) {
      title = _stripQuotes(titleMatch.group(1)!.trim());
      continue;
    }
    final sliceMatch = sliceRegex.firstMatch(line);
    if (sliceMatch != null) {
      final label = sliceMatch.group(1)!.trim();
      final val = _toDouble(sliceMatch.group(2));
      if (label.isNotEmpty && val != null && val >= 0) {
        labels.add(label);
        values.add(val);
      }
    }
  }

  final total = values.fold<double>(0, (a, b) => a + b);
  if (labels.isEmpty || total <= 0) return null;

  return ParsedChartData(
    type: ChartType.donut,
    title: title,
    labels: labels,
    series: [
      ChartSeries(name: title ?? '占比', values: values),
    ],
  );
}

ParsedChartData? _parseMermaidXyChart(List<String> lines) {
  final isHorizontal =
      RegExp(r'\bhorizontal\b', caseSensitive: false).hasMatch(lines.first);
  String? title;
  String? unit;
  double? yMin;
  double? yMax;
  var labels = <String>[];
  final barSeries = <ChartSeries>[];
  final lineSeries = <ChartSeries>[];

  for (final line in lines.skip(1)) {
    final titleMatch =
        RegExp(r'^title\s+(.+)$', caseSensitive: false).firstMatch(line);
    if (titleMatch != null) {
      title = _stripQuotes(titleMatch.group(1)!.trim());
      continue;
    }

    final xAxisMatch =
        RegExp(r'^x-axis\s+(?:[^\[\n]*?)?\[(.+)\]\s*$', caseSensitive: false)
            .firstMatch(line);
    if (xAxisMatch != null) {
      labels = _splitBracketItems(xAxisMatch.group(1)!);
      continue;
    }

    final yAxisMatch =
        RegExp(r'^y-axis\s+(.+)$', caseSensitive: false).firstMatch(line);
    if (yAxisMatch != null) {
      final body = yAxisMatch.group(1)!.trim();
      final quotedUnit = RegExp(r'''["'“](.+?)["'”]''').firstMatch(body);
      if (quotedUnit != null) {
        unit = quotedUnit.group(1)!.trim();
      }
      final rangeMatch = RegExp(
        r'([+-]?\d+(?:\.\d+)?)\s*-->\s*([+-]?\d+(?:\.\d+)?)',
      ).firstMatch(body);
      if (rangeMatch != null) {
        yMin = _toDouble(rangeMatch.group(1));
        yMax = _toDouble(rangeMatch.group(2));
      }
      continue;
    }

    final barMatch =
        RegExp(r'^bar\s+(?:["' "'" r']([^"' "'" r']+)["' "'" r']\s+)?\[(.+)\]\s*$',
                caseSensitive: false)
            .firstMatch(line);
    if (barMatch != null) {
      final nums = _splitBracketNumbers(barMatch.group(2)!);
      if (nums.isNotEmpty) {
        final name = _cleanOptionalString(barMatch.group(1)) ??
            (barSeries.isEmpty ? '柱状' : '柱状 ${barSeries.length + 1}');
        barSeries.add(ChartSeries(name: name, values: nums));
      }
      continue;
    }

    final lineMatch =
        RegExp(r'^line\s+(?:["' "'" r']([^"' "'" r']+)["' "'" r']\s+)?\[(.+)\]\s*$',
                caseSensitive: false)
            .firstMatch(line);
    if (lineMatch != null) {
      final nums = _splitBracketNumbers(lineMatch.group(2)!);
      if (nums.isNotEmpty) {
        final name = _cleanOptionalString(lineMatch.group(1)) ??
            (lineSeries.isEmpty ? '趋势' : '趋势 ${lineSeries.length + 1}');
        lineSeries.add(
          ChartSeries(name: name, values: nums, renderAsLine: true),
        );
      }
      continue;
    }
  }

  final allSeries = [...barSeries, ...lineSeries];
  if (allSeries.isEmpty) return null;

  final maxLen = allSeries.fold<int>(
    0,
    (prev, s) => s.values.length > prev ? s.values.length : prev,
  );
  if (maxLen == 0) return null;

  if (labels.isEmpty) {
    labels = [for (var i = 1; i <= maxLen; i++) '$i'];
  } else if (labels.length < maxLen) {
    labels = [
      ...labels,
      for (var i = labels.length + 1; i <= maxLen; i++) '$i',
    ];
  }

  final normalized = [
    for (final s in allSeries)
      ChartSeries(
        name: s.name,
        renderAsLine: s.renderAsLine,
        values: [
          for (var i = 0; i < labels.length; i++)
            i < s.values.length ? s.values[i] : 0.0,
        ],
      ),
  ];

  final ChartType type;
  if (barSeries.isEmpty) {
    type = ChartType.line;
  } else if (isHorizontal && lineSeries.isEmpty) {
    type = ChartType.horizontalBar;
  } else {
    type = ChartType.bar;
  }

  return ParsedChartData(
    type: type,
    title: title,
    unit: unit,
    labels: labels,
    series: normalized,
    yMin: yMin,
    yMax: yMax,
  );
}

List<double> _extractValuesAndOptionalLabels(
  List<dynamic> rawList,
  List<String> targetLabels,
) {
  final values = <double>[];
  final populateLabels = targetLabels.isEmpty;
  for (var i = 0; i < rawList.length; i++) {
    final item = rawList[i];
    if (item is Map) {
      final m = item.map((k, v) => MapEntry(k.toString(), v));
      final val = _toDouble(
        m['value'] ?? m['y'] ?? m['count'] ?? m['amount'] ?? m['val'],
      );
      if (val != null) {
        values.add(val);
        if (populateLabels) {
          final lbl =
              _cleanOptionalString(m['label'] ?? m['name'] ?? m['x'] ?? m['key']) ??
                  '${i + 1}';
          targetLabels.add(lbl);
        }
      }
    } else {
      final val = _toDouble(item);
      if (val != null) {
        values.add(val);
      }
    }
  }
  return values;
}

ChartType? _parseChartType(String raw) {
  switch (raw.toLowerCase().replaceAll('-', '_')) {
    case 'bar':
    case 'column':
    case 'bars':
      return ChartType.bar;
    case 'horizontal_bar':
    case 'horizontalbar':
    case 'hbar':
    case 'bar_horizontal':
    case 'rank':
      return ChartType.horizontalBar;
    case 'line':
    case 'lines':
    case 'trend':
      return ChartType.line;
    case 'area':
      return ChartType.area;
    case 'pie':
      return ChartType.pie;
    case 'donut':
    case 'doughnut':
    case 'ring':
      return ChartType.donut;
    default:
      return null;
  }
}

String _stripTrailingJsonCommas(String input) {
  return input.replaceAllMapped(
    RegExp(r',\s*([}\]])'),
    (m) => m.group(1)!,
  );
}

String? _cleanOptionalString(dynamic value) {
  if (value == null) return null;
  final s = value.toString().trim();
  return s.isEmpty ? null : s;
}

String _stripQuotes(String raw) {
  if (raw.length >= 2) {
    final first = raw[0];
    final last = raw[raw.length - 1];
    if ((first == '"' && last == '"') ||
        (first == "'" && last == "'") ||
        (first == '“' && last == '”')) {
      return raw.substring(1, raw.length - 1).trim();
    }
  }
  return raw;
}

List<String> _splitBracketItems(String inner) {
  final results = <String>[];
  final buf = StringBuffer();
  String? quote;
  for (var i = 0; i < inner.length; i++) {
    final ch = inner[i];
    if (quote != null) {
      if (ch == quote || (quote == '“' && ch == '”')) {
        quote = null;
      } else {
        buf.write(ch);
      }
    } else if (ch == '"' || ch == "'" || ch == '“') {
      quote = ch;
    } else if (ch == ',') {
      final item = buf.toString().trim();
      if (item.isNotEmpty) results.add(item);
      buf.clear();
    } else {
      buf.write(ch);
    }
  }
  final tail = buf.toString().trim();
  if (tail.isNotEmpty) results.add(tail);
  return results;
}

List<double> _splitBracketNumbers(String inner) {
  return _splitBracketItems(inner)
      .map(_toDouble)
      .whereType<double>()
      .toList();
}

double? _toDouble(dynamic value) {
  if (value == null) return null;
  if (value is num) {
    final d = value.toDouble();
    return d.isFinite ? d : null;
  }
  final cleaned = value
      .toString()
      .trim()
      .replaceAll(',', '')
      .replaceFirst(RegExp(r'%$'), '');
  if (cleaned.isEmpty) return null;
  final parsed = double.tryParse(cleaned);
  return (parsed != null && parsed.isFinite) ? parsed : null;
}

Color? _parseHexColor(String? raw) {
  if (raw == null) return null;
  final hex = raw.trim().replaceFirst('#', '');
  if (hex.length == 6) {
    final value = int.tryParse('FF$hex', radix: 16);
    if (value != null) return Color(value);
  } else if (hex.length == 8) {
    final value = int.tryParse(hex, radix: 16);
    if (value != null) return Color(value);
  }
  return null;
}

const _lightChartPalette = <Color>[
  Color(0xFF2563EB), // Blue
  Color(0xFF10B981), // Emerald
  Color(0xFFF59E0B), // Amber
  Color(0xFF8B5CF6), // Violet
  Color(0xFFF43F5E), // Rose
  Color(0xFF06B6D4), // Cyan
  Color(0xFFF97316), // Orange
  Color(0xFF6366F1), // Indigo
];

const _darkChartPalette = <Color>[
  Color(0xFF60A5FA),
  Color(0xFF34D399),
  Color(0xFFFBBF24),
  Color(0xFFA78BFA),
  Color(0xFFFB7185),
  Color(0xFF22D3EE),
  Color(0xFFFB923C),
  Color(0xFF818CF8),
];

Color _seriesColor(BuildContext context, int index, {Color? custom}) {
  if (custom != null) return custom;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final palette = isDark ? _darkChartPalette : _lightChartPalette;
  return palette[index % palette.length];
}

/// Native, zero-dependency inline chart card for assistant replies.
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

class _CartesianChartView extends StatelessWidget {
  const _CartesianChartView({
    required this.data,
    required this.selectedIndex,
    required this.onSelect,
    required this.height,
  });

  final ParsedChartData data;
  final int? selectedIndex;
  final ValueChanged<int?> onSelect;
  final double height;

  static const double _leftPadding = 44;
  static const double _rightPadding = 12;
  static const double _topPadding = 16;
  static const double _bottomPadding = 28;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final colors = [
      for (var i = 0; i < data.series.length; i++)
        _seriesColor(context, i, custom: data.series[i].customColor),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth.isFinite ? constraints.maxWidth : 300.0;
        final plotWidth = math.max(1.0, width - _leftPadding - _rightPadding);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: (details) {
            if (data.labels.isEmpty) return;
            final dx = details.localPosition.dx - _leftPadding;
            if (dx < -8 || dx > plotWidth + 8) return;
            final clamped = dx.clamp(0.0, plotWidth);
            final count = data.labels.length;
            final int index;
            if (count == 1) {
              index = 0;
            } else if (data.type == ChartType.line ||
                data.type == ChartType.area) {
              index = ((clamped / plotWidth) * (count - 1))
                  .round()
                  .clamp(0, count - 1);
            } else {
              index = ((clamped / plotWidth) * count)
                  .floor()
                  .clamp(0, count - 1);
            }
            onSelect(index);
          },
          child: SizedBox(
            width: width,
            height: height,
            child: CustomPaint(
              key: const ValueKey('inline-cartesian-canvas'),
              size: Size(width, height),
              painter: _CartesianChartPainter(
                data: data,
                colors: colors,
                colorScheme: cs,
                selectedIndex: selectedIndex,
                leftPadding: _leftPadding,
                rightPadding: _rightPadding,
                topPadding: _topPadding,
                bottomPadding: _bottomPadding,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _CartesianChartPainter extends CustomPainter {
  _CartesianChartPainter({
    required this.data,
    required this.colors,
    required this.colorScheme,
    required this.selectedIndex,
    required this.leftPadding,
    required this.rightPadding,
    required this.topPadding,
    required this.bottomPadding,
  });

  final ParsedChartData data;
  final List<Color> colors;
  final ColorScheme colorScheme;
  final int? selectedIndex;
  final double leftPadding;
  final double rightPadding;
  final double topPadding;
  final double bottomPadding;

  @override
  void paint(Canvas canvas, Size size) {
    final plotRect = Rect.fromLTWH(
      leftPadding,
      topPadding,
      math.max(1, size.width - leftPadding - rightPadding),
      math.max(1, size.height - topPadding - bottomPadding),
    );
    final count = data.labels.length;
    if (count == 0) return;

    final hasBars = data.type == ChartType.bar &&
        data.series.any((s) => !s.renderAsLine);

    var rawMin = double.infinity;
    var rawMax = double.negativeInfinity;
    for (final s in data.series) {
      for (final v in s.values) {
        if (v < rawMin) rawMin = v;
        if (v > rawMax) rawMax = v;
      }
    }
    if (!rawMin.isFinite || !rawMax.isFinite) {
      rawMin = 0;
      rawMax = 10;
    }

    var minY = data.yMin ?? (hasBars && rawMin > 0 ? 0.0 : rawMin);
    var maxY = data.yMax ?? (hasBars && rawMax < 0 ? 0.0 : rawMax);
    if ((maxY - minY).abs() < 1e-6) {
      final delta = maxY == 0 ? 10.0 : maxY.abs() * 0.25;
      minY = hasBars && maxY >= 0 ? 0.0 : maxY - delta;
      maxY = maxY + delta;
    }

    final bounds = _niceAxisBounds(minY, maxY, tickCount: 4);
    minY = bounds.min;
    maxY = bounds.max;
    final rangeY = math.max(1e-6, maxY - minY);

    double yForValue(double v) {
      final t = ((v - minY) / rangeY).clamp(0.0, 1.0);
      return plotRect.bottom - t * plotRect.height;
    }

    double xForIndex(int index) {
      if (hasBars) {
        final slotWidth = plotRect.width / count;
        return plotRect.left + slotWidth * (index + 0.5);
      }
      if (count == 1) return plotRect.center.dx;
      return plotRect.left + (plotRect.width * index) / (count - 1);
    }

    // 1. Horizontal gridlines & Y ticks
    final gridPaint = Paint()
      ..color = colorScheme.outlineVariant.withValues(alpha: 0.45)
      ..strokeWidth = 0.8;
    const tickDivisions = 4;
    for (var i = 0; i <= tickDivisions; i++) {
      final t = i / tickDivisions;
      final value = minY + rangeY * t;
      final y = plotRect.bottom - plotRect.height * t;
      canvas.drawLine(
        Offset(plotRect.left, y),
        Offset(plotRect.right, y),
        gridPaint,
      );
      final label = formatChartNumber(value, compact: true);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: TextStyle(
            color: colorScheme.onSurfaceVariant,
            fontSize: 10,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout(maxWidth: leftPadding - 6);
      tp.paint(
        canvas,
        Offset(leftPadding - tp.width - 6, y - tp.height / 2),
      );
    }

    // Zero baseline if negative values exist
    final zeroY = yForValue(0.0.clamp(minY, maxY).toDouble());

    // 2. Highlight selected band
    if (selectedIndex != null && selectedIndex! < count) {
      final cx = xForIndex(selectedIndex!);
      final bandWidth = hasBars
          ? (plotRect.width / count) * 0.86
          : math.max(18.0, plotRect.width / math.max(count, 4));
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(cx, plotRect.center.dy),
            width: bandWidth,
            height: plotRect.height,
          ),
          const Radius.circular(6),
        ),
        Paint()..color = colorScheme.primary.withValues(alpha: 0.08),
      );
    }

    // 3. Draw bar series
    final barIndices = <int>[
      for (var i = 0; i < data.series.length; i++)
        if (data.type == ChartType.bar && !data.series[i].renderAsLine) i,
    ];
    if (barIndices.isNotEmpty) {
      final slotWidth = plotRect.width / count;
      final groupWidth = slotWidth * 0.68;
      final barGap = barIndices.length > 1 ? 3.0 : 0.0;
      final singleBarWidth = math.max(
        4.0,
        math.min(
          36.0,
          (groupWidth - barGap * (barIndices.length - 1)) / barIndices.length,
        ),
      );
      final actualGroupWidth =
          singleBarWidth * barIndices.length + barGap * (barIndices.length - 1);

      for (var idx = 0; idx < count; idx++) {
        final groupLeft =
            plotRect.left + slotWidth * (idx + 0.5) - actualGroupWidth / 2;
        final isSelected = selectedIndex == idx;

        for (var b = 0; b < barIndices.length; b++) {
          final sIdx = barIndices[b];
          final value = data.series[sIdx].values[idx];
          final yVal = yForValue(value);
          final top = math.min(yVal, zeroY);
          final bottom = math.max(yVal, zeroY);
          final barHeight = math.max(1.5, bottom - top);
          final left = groupLeft + b * (singleBarWidth + barGap);
          final color = colors[sIdx];
          final alpha =
              (selectedIndex == null || isSelected) ? 0.92 : 0.48;

          final rrect = RRect.fromRectAndCorners(
            Rect.fromLTWH(left, top, singleBarWidth, barHeight),
            topLeft: value >= 0 ? const Radius.circular(4) : Radius.zero,
            topRight: value >= 0 ? const Radius.circular(4) : Radius.zero,
            bottomLeft: value < 0 ? const Radius.circular(4) : Radius.zero,
            bottomRight: value < 0 ? const Radius.circular(4) : Radius.zero,
          );
          canvas.drawRRect(
            rrect,
            Paint()..color = color.withValues(alpha: alpha),
          );

          // Show neat numeric label above bar when compact and readable
          final showValueLabel =
              (barIndices.length == 1 && count <= 7) || isSelected;
          if (showValueLabel && singleBarWidth >= 14) {
            final valTp = TextPainter(
              text: TextSpan(
                text: formatChartNumber(value, compact: true),
                style: TextStyle(
                  color: isSelected
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant,
                  fontSize: 9.5,
                  fontWeight:
                      isSelected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              textDirection: TextDirection.ltr,
              maxLines: 1,
            )..layout();
            final textY = value >= 0
                ? math.max(2.0, top - valTp.height - 2)
                : math.min(plotRect.bottom - valTp.height, bottom + 2);
            valTp.paint(
              canvas,
              Offset(left + (singleBarWidth - valTp.width) / 2, textY),
            );
          }
        }
      }
    }

    // 4. Draw line / area series
    final lineIndices = <int>[
      for (var i = 0; i < data.series.length; i++)
        if (data.type == ChartType.line ||
            data.type == ChartType.area ||
            data.series[i].renderAsLine)
          i,
    ];
    for (final sIdx in lineIndices) {
      final s = data.series[sIdx];
      final color = colors[sIdx];
      final points = <Offset>[
        for (var idx = 0; idx < count; idx++)
          Offset(xForIndex(idx), yForValue(s.values[idx])),
      ];
      if (points.isEmpty) continue;

      if (data.type == ChartType.area && points.length >= 2) {
        final areaPath = Path()..moveTo(points.first.dx, plotRect.bottom);
        for (final p in points) {
          areaPath.lineTo(p.dx, p.dy);
        }
        areaPath
          ..lineTo(points.last.dx, plotRect.bottom)
          ..close();
        canvas.drawPath(
          areaPath,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                color.withValues(alpha: 0.28),
                color.withValues(alpha: 0.02),
              ],
            ).createShader(plotRect),
        );
      }

      if (points.length >= 2) {
        final linePath = Path()..moveTo(points.first.dx, points.first.dy);
        for (var i = 1; i < points.length; i++) {
          linePath.lineTo(points[i].dx, points[i].dy);
        }
        canvas.drawPath(
          linePath,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      }

      for (var idx = 0; idx < points.length; idx++) {
        final isSelected = selectedIndex == idx;
        final radius = isSelected ? 4.8 : (count <= 14 ? 3.2 : 2.2);
        canvas.drawCircle(
          points[idx],
          radius + 1.4,
          Paint()..color = colorScheme.surfaceContainerLow,
        );
        canvas.drawCircle(
          points[idx],
          radius,
          Paint()..color = color,
        );
      }
    }

    // 5. X-axis labels with automatic anti-collision skipping
    final maxVisibleLabels =
        math.max(2, (plotRect.width / 54).floor());
    final step = math.max(1, (count / maxVisibleLabels).ceil());
    final maxLabelWidth =
        math.max(36.0, (plotRect.width / math.min(count, maxVisibleLabels)) - 4);

    for (var idx = 0; idx < count; idx++) {
      final isSelected = selectedIndex == idx;
      if (!isSelected && idx % step != 0 && idx != count - 1) continue;
      // Avoid cramming the penultimate label into the final label
      if (!isSelected &&
          idx != count - 1 &&
          step > 1 &&
          (count - 1 - idx) < step * 0.6) {
        continue;
      }

      final tp = TextPainter(
        text: TextSpan(
          text: data.labels[idx],
          style: TextStyle(
            color: isSelected
                ? colorScheme.primary
                : colorScheme.onSurfaceVariant,
            fontSize: 10,
            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: maxLabelWidth);

      final x = (xForIndex(idx) - tp.width / 2)
          .clamp(plotRect.left - 8, size.width - tp.width - 2);
      tp.paint(canvas, Offset(x, plotRect.bottom + 7));
    }
  }

  @override
  bool shouldRepaint(covariant _CartesianChartPainter oldDelegate) =>
      oldDelegate.data != data ||
      oldDelegate.selectedIndex != selectedIndex ||
      oldDelegate.colorScheme != colorScheme;
}

({double min, double max}) _niceAxisBounds(
  double minVal,
  double maxVal, {
  int tickCount = 4,
}) {
  final rawRange = maxVal - minVal;
  if (rawRange <= 0) return (min: minVal, max: minVal + 1);
  final roughStep = rawRange / tickCount;
  final magnitude =
      math.pow(10, (math.log(roughStep) / math.ln10).floor()).toDouble();
  final fraction = roughStep / magnitude;
  final niceFraction = fraction <= 1.0
      ? 1.0
      : fraction <= 2.0
          ? 2.0
          : fraction <= 2.5
              ? 2.5
              : fraction <= 5.0
                  ? 5.0
                  : 10.0;
  final step = niceFraction * magnitude;
  final niceMin = (minVal / step).floor() * step;
  final niceMax = (maxVal / step).ceil() * step;
  return (min: niceMin, max: niceMax <= niceMin ? niceMin + step : niceMax);
}

class _HorizontalBarChartView extends StatelessWidget {
  const _HorizontalBarChartView({
    required this.data,
    required this.selectedIndex,
    required this.onSelect,
  });

  final ParsedChartData data;
  final int? selectedIndex;
  final ValueChanged<int?> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    var maxValue = 0.0;
    for (final s in data.series) {
      for (final v in s.values) {
        if (v.abs() > maxValue) maxValue = v.abs();
      }
    }
    if (maxValue <= 0) maxValue = 1.0;

    return Column(
      key: const ValueKey('inline-horizontal-bar-chart'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var idx = 0; idx < data.labels.length; idx++) ...[
          if (idx > 0) const SizedBox(height: 8),
          InkWell(
            onTap: () => onSelect(idx),
            borderRadius: BorderRadius.circular(8),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              decoration: BoxDecoration(
                color: selectedIndex == idx
                    ? cs.primary.withValues(alpha: 0.08)
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          data.labels[idx],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurface,
                            fontWeight: selectedIndex == idx
                                ? FontWeight.w600
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                      if (data.series.length == 1) ...[
                        const SizedBox(width: 8),
                        Text(
                          formatChartNumber(
                            data.series.first.values[idx],
                            unit: data.unit,
                          ),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  for (var sIdx = 0; sIdx < data.series.length; sIdx++) ...[
                    if (sIdx > 0) const SizedBox(height: 3),
                    Row(
                      children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(5),
                            child: Container(
                              height: data.series.length == 1 ? 10 : 7,
                              color: cs.surfaceContainerHighest
                                  .withValues(alpha: 0.7),
                              alignment: Alignment.centerLeft,
                              child: FractionallySizedBox(
                                widthFactor: (data.series[sIdx].values[idx]
                                            .abs() /
                                        maxValue)
                                    .clamp(0.02, 1.0),
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: _seriesColor(
                                      context,
                                      sIdx,
                                      custom: data.series[sIdx].customColor,
                                    ).withValues(
                                      alpha: selectedIndex == null ||
                                              selectedIndex == idx
                                          ? 0.92
                                          : 0.5,
                                    ),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (data.series.length > 1) ...[
                          const SizedBox(width: 6),
                          SizedBox(
                            width: 48,
                            child: Text(
                              formatChartNumber(
                                data.series[sIdx].values[idx],
                                compact: true,
                              ),
                              textAlign: TextAlign.right,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: cs.onSurfaceVariant,
                                fontSize: 10.5,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _PieChartView extends StatelessWidget {
  const _PieChartView({
    required this.data,
    required this.selectedIndex,
    required this.onSelect,
    required this.diameter,
  });

  final ParsedChartData data;
  final int? selectedIndex;
  final ValueChanged<int?> onSelect;
  final double diameter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final values = data.series.first.values
        .map((v) => v > 0 ? v : 0.0)
        .toList();
    final total = values.fold<double>(0, (a, b) => a + b);
    final colors = [
      for (var i = 0; i < data.labels.length; i++) _seriesColor(context, i),
    ];

    Widget buildPieCanvas() {
      return GestureDetector(
        onTapUp: (details) {
          final center = Offset(diameter / 2, diameter / 2);
          final delta = details.localPosition - center;
          final dist = delta.distance;
          final outerRadius = diameter / 2 - 8;
          if (dist > outerRadius || (data.type == ChartType.donut && dist < outerRadius * 0.42)) {
            onSelect(null);
            return;
          }
          var angle = math.atan2(delta.dy, delta.dx) + math.pi / 2;
          if (angle < 0) angle += math.pi * 2;
          var acc = 0.0;
          for (var i = 0; i < values.length; i++) {
            final sweep = (values[i] / total) * math.pi * 2;
            if (angle >= acc && angle <= acc + sweep) {
              onSelect(i);
              return;
            }
            acc += sweep;
          }
        },
        child: SizedBox(
          width: diameter,
          height: diameter,
          child: CustomPaint(
            key: const ValueKey('inline-pie-canvas'),
            size: Size.square(diameter),
            painter: _PieChartPainter(
              values: values,
              labels: data.labels,
              total: total,
              colors: colors,
              isDonut: data.type == ChartType.donut,
              selectedIndex: selectedIndex,
              colorScheme: cs,
              unit: data.unit,
            ),
          ),
        ),
      );
    }

    Widget buildLegend() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < data.labels.length; i++)
            InkWell(
              onTap: () => onSelect(i),
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                decoration: BoxDecoration(
                  color: selectedIndex == i
                      ? cs.primary.withValues(alpha: 0.1)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(
                        color: colors[i],
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        data.labels[i],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurface,
                          fontWeight: selectedIndex == i
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${formatChartNumber(values[i], unit: data.unit)} (${((values[i] / total) * 100).toStringAsFixed(1)}%)',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 380;
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              buildPieCanvas(),
              const SizedBox(width: 14),
              Expanded(child: buildLegend()),
            ],
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(child: buildPieCanvas()),
            const SizedBox(height: 10),
            buildLegend(),
          ],
        );
      },
    );
  }
}

class _PieChartPainter extends CustomPainter {
  _PieChartPainter({
    required this.values,
    required this.labels,
    required this.total,
    required this.colors,
    required this.isDonut,
    required this.selectedIndex,
    required this.colorScheme,
    required this.unit,
  });

  final List<double> values;
  final List<String> labels;
  final double total;
  final List<Color> colors;
  final bool isDonut;
  final int? selectedIndex;
  final ColorScheme colorScheme;
  final String? unit;

  @override
  void paint(Canvas canvas, Size size) {
    if (total <= 0 || values.isEmpty) return;
    final center = Offset(size.width / 2, size.height / 2);
    final outerRadius = math.min(size.width, size.height) / 2 - 8;
    var startAngle = -math.pi / 2;

    for (var i = 0; i < values.length; i++) {
      final sweep = (values[i] / total) * math.pi * 2;
      if (sweep <= 0) continue;
      final isSelected = selectedIndex == i;
      final midAngle = startAngle + sweep / 2;
      final offset = isSelected
          ? Offset(math.cos(midAngle) * 5.5, math.sin(midAngle) * 5.5)
          : Offset.zero;

      final sliceRect = Rect.fromCircle(
        center: center + offset,
        radius: outerRadius,
      );
      canvas.drawArc(
        sliceRect,
        startAngle,
        sweep,
        true,
        Paint()
          ..color = colors[i].withValues(
            alpha: (selectedIndex == null || isSelected) ? 0.94 : 0.45,
          ),
      );
      // Thin crisp separator line between slices
      if (values.length > 1) {
        canvas.drawArc(
          sliceRect,
          startAngle,
          sweep,
          true,
          Paint()
            ..color = colorScheme.surfaceContainerLow
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6,
        );
      }
      startAngle += sweep;
    }

    if (isDonut) {
      final holeRadius = outerRadius * 0.56;
      canvas.drawCircle(
        center,
        holeRadius,
        Paint()..color = colorScheme.surfaceContainerLow,
      );

      final String topText;
      final String bottomText;
      if (selectedIndex != null && selectedIndex! < values.length) {
        topText =
            '${((values[selectedIndex!] / total) * 100).toStringAsFixed(1)}%';
        bottomText = labels[selectedIndex!];
      } else {
        topText = formatChartNumber(total, compact: true);
        bottomText = (unit != null && unit!.isNotEmpty) ? '总计 ($unit)' : '总计';
      }

      final topPainter = TextPainter(
        text: TextSpan(
          text: topText,
          style: TextStyle(
            color: colorScheme.onSurface,
            fontSize: 14,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: holeRadius * 1.75);

      final bottomPainter = TextPainter(
        text: TextSpan(
          text: bottomText,
          style: TextStyle(
            color: colorScheme.onSurfaceVariant,
            fontSize: 10,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: holeRadius * 1.75);

      final totalH = topPainter.height + bottomPainter.height + 2;
      topPainter.paint(
        canvas,
        Offset(center.dx - topPainter.width / 2, center.dy - totalH / 2),
      );
      bottomPainter.paint(
        canvas,
        Offset(
          center.dx - bottomPainter.width / 2,
          center.dy - totalH / 2 + topPainter.height + 2,
        ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter oldDelegate) =>
      oldDelegate.values != values ||
      oldDelegate.selectedIndex != selectedIndex ||
      oldDelegate.colorScheme != colorScheme;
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
