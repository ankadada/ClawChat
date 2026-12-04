part of '../inline_chart_view.dart';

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
