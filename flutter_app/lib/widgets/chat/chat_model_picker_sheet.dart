part of '../../screens/chat_screen.dart';

extension _ChatModelPickerSheet on _ChatScreenState {
  void _openModelPicker(ChatProvider provider) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final profiles = provider.profiles;
        final activeProfileId = provider.activeProfile.id;
        final activeModel = provider.currentModelLabel.trim();
        final breakdown = provider.estimateContextBreakdown();
        final cs = Theme.of(ctx).colorScheme;
        final maxSheetHeight = MediaQuery.of(ctx).size.height * 0.78;

        String formatTag(String format) => switch (format) {
              'codex_cli' => 'Codex CLI',
              'openai' => 'OpenAI',
              _ => 'Anthropic',
            };

        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxSheetHeight),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '切换模型',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(ctx)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (!provider.isRunning && provider.currentSession != null)
                        TextButton.icon(
                          key: const ValueKey('model-picker-engine-handoff'),
                          onPressed: () {
                            final session = provider.currentSession;
                            Navigator.of(ctx).pop();
                            if (session != null && mounted) {
                              unawaited(_openEngineHandoff(provider, session));
                            }
                          },
                          icon: const Icon(Icons.swap_horiz_rounded, size: 16),
                          label: const Text('换引擎接着做'),
                        ),
                      TextButton.icon(
                        onPressed: () {
                          Navigator.of(ctx)
                              .pushReplacement(
                                MaterialPageRoute<void>(
                                  builder: (_) =>
                                      const ModelApiSettingsScreen(),
                                ),
                              )
                              .then((_) => provider.notifyProfilesChanged());
                        },
                        icon: const Icon(Icons.settings_outlined, size: 16),
                        label: const Text('管理代理与模型'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        _ContextBreakdownCard(
                          key: const ValueKey('model-picker-context-breakdown'),
                          breakdown: breakdown,
                          auxModel: provider.prefs.auxModel,
                          fallbackModels: provider.prefs.fallbackModels,
                        ),
                        const SizedBox(height: 10),
                        StatefulBuilder(
                          builder: (sheetCtx, setSheetState) {
                            final currentBudget = provider.activeThinkingBudget;
                            final apiFmt = provider.activeProfile.apiFormat;
                            const options = <(int, String)>[
                              (0, '关闭'),
                              (4096, '低'),
                              (10000, '中'),
                              (20000, '高'),
                              (32000, '极高'),
                            ];
                            final detail = currentBudget <= 0
                                ? '默认策略'
                                : (apiFmt == 'codex_cli'
                                    ? 'effort: ${CodexCliService.reasoningEffortForBudget(currentBudget)}'
                                    : (apiFmt == 'anthropic'
                                        ? 'budget: ${currentBudget ~/ 1000}K'
                                        : 'effort: ${LlmService.openAIReasoningEffortForBudget(currentBudget)}'));
                            return Container(
                              key: const ValueKey('model-picker-thinking-card'),
                              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                              decoration: BoxDecoration(
                                color: cs.surfaceContainerLowest,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: cs.outlineVariant.withValues(alpha: 0.7),
                                  width: 0.8,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Icon(
                                        Icons.psychology_outlined,
                                        size: 16,
                                        color: cs.primary,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        '思考强度',
                                        style: Theme.of(sheetCtx)
                                            .textTheme
                                            .labelMedium
                                            ?.copyWith(fontWeight: FontWeight.w600),
                                      ),
                                      const Spacer(),
                                      Text(
                                        detail,
                                        style: Theme.of(sheetCtx)
                                            .textTheme
                                            .labelSmall
                                            ?.copyWith(
                                              color: cs.onSurfaceVariant,
                                            ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    children: [
                                      for (final (budget, label) in options)
                                        ChoiceChip(
                                          key: ValueKey(
                                            'model-picker-thinking-$budget',
                                          ),
                                          visualDensity: VisualDensity.compact,
                                          materialTapTargetSize:
                                              MaterialTapTargetSize.shrinkWrap,
                                          label: Text(
                                            label,
                                            style: const TextStyle(fontSize: 12),
                                          ),
                                          selected: currentBudget == budget ||
                                              (!PreferencesService
                                                      .validThinkingBudgets
                                                      .contains(currentBudget) &&
                                                  budget == 0),
                                          onSelected: (_) async {
                                            HapticFeedback.selectionClick();
                                            await provider
                                                .setActiveThinkingBudget(budget);
                                            if (sheetCtx.mounted) {
                                              setSheetState(() {});
                                            }
                                          },
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 12),
                        for (var idx = 0; idx < profiles.length; idx++) ...[
                          if (idx > 0) const SizedBox(height: 10),
                          Builder(builder: (_) {
                            final p = profiles[idx];
                            final models = p.selectableModels;
                            final missingKey = !p.hasUsableCredentials;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding:
                                      const EdgeInsets.fromLTRB(4, 4, 4, 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          p.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: Theme.of(ctx)
                                              .textTheme
                                              .labelLarge
                                              ?.copyWith(
                                                fontWeight: FontWeight.w700,
                                                color: AppColors.mutedText,
                                              ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 7,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: cs.primary
                                              .withValues(alpha: 0.10),
                                          borderRadius:
                                              BorderRadius.circular(999),
                                        ),
                                        child: Text(
                                          formatTag(p.apiFormat),
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.w600,
                                            color: cs.primary,
                                          ),
                                        ),
                                      ),
                                      if (missingKey) ...[
                                        const SizedBox(width: 6),
                                        const Text(
                                          '未填 Key',
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: AppColors.statusAmber,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                for (final modelId in models)
                                  Builder(builder: (_) {
                                    final isSelected = p.id == activeProfileId &&
                                        modelId == activeModel;
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 1.5,
                                      ),
                                      child: ListTile(
                                        dense: true,
                                        selected: isSelected,
                                        selectedTileColor:
                                            cs.primary.withValues(alpha: 0.10),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(
                                            AppRadii.s,
                                          ),
                                        ),
                                        leading: Icon(
                                          isSelected
                                              ? Icons.check_circle_rounded
                                              : Icons.radio_button_unchecked,
                                          size: 19,
                                          color: isSelected
                                              ? cs.primary
                                              : AppColors.mutedText,
                                        ),
                                        title: Text(
                                          modelId,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13.5,
                                            fontWeight: isSelected
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                        ),
                                        onTap: () async {
                                          Navigator.pop(ctx);
                                          await provider.selectProfileAndModel(
                                            p.id,
                                            modelId,
                                          );
                                        },
                                      ),
                                    );
                                  }),
                              ],
                            );
                          }),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

}
