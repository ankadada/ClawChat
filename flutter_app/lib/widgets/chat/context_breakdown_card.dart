part of '../../screens/chat_screen.dart';

class _ContextBreakdownCard extends StatelessWidget {
  const _ContextBreakdownCard({
    super.key,
    required this.breakdown,
    this.auxModel,
    this.fallbackModels = const [],
  });

  final ContextBreakdown breakdown;
  final String? auxModel;
  final List<String> fallbackModels;

  String _fmt(int tokens) {
    if (tokens >= 1000) {
      return '${(tokens / 1000).toStringAsFixed(tokens >= 10000 ? 0 : 1)}k';
    }
    return '$tokens';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final total = breakdown.estimatedTotalTokens;
    final segments = <(String, int, Color)>[
      ('系统', breakdown.systemPromptTokens, cs.primary),
      ('技能', breakdown.skillsCatalogTokens, Colors.teal),
      ('工具', breakdown.toolDefinitionsTokens, AppColors.statusAmber),
      ('对话', breakdown.conversationTokens, Colors.indigoAccent),
      ('结果', breakdown.toolResultsTokens, Colors.deepPurpleAccent),
    ];
    final cachePct = breakdown.cacheHitPercent;
    final hasAuxOrFallback =
        (auxModel != null && auxModel!.trim().isNotEmpty) ||
            fallbackModels.isNotEmpty;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.donut_large_rounded, size: 16, color: cs.primary),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  '当前会话上下文构成',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '约 ${_fmt(total)} / ${_fmt(breakdown.budgetTokens)} tok',
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.mutedText,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 7,
              color: cs.surfaceContainerHighest,
              child: total <= 0
                  ? null
                  : Row(
                      children: [
                        for (final seg in segments)
                          if (seg.$2 > 0)
                            Expanded(
                              flex: seg.$2,
                              child: Container(color: seg.$3),
                            ),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            children: [
              for (final seg in segments)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: seg.$3,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${seg.$1} ${_fmt(seg.$2)}',
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.mutedText,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          if (cachePct != null) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.statusGreen.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                'Prompt Cache 命中 $cachePct%（上次输入 ${breakdown.lastInputTokens ?? 0} tok）',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: AppColors.statusGreen,
                ),
              ),
            ),
          ],
          if (hasAuxOrFallback) ...[
            const SizedBox(height: 6),
            Text(
              [
                if (auxModel != null && auxModel!.trim().isNotEmpty)
                  '辅助模型：${auxModel!.trim()}',
                if (fallbackModels.isNotEmpty)
                  '备用：${fallbackModels.join(' → ')}',
              ].join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11,
                color: AppColors.mutedText,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

