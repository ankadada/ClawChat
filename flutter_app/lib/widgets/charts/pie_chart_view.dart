part of '../inline_chart_view.dart';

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

