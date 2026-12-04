part of '../inline_chart_view.dart';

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

