part of '../inline_chart_view.dart';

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

