part of '../../screens/chat_screen.dart';

class _MessageOutlineSheet extends StatelessWidget {
  const _MessageOutlineSheet({required this.session});

  final ChatSession session;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final coveredCount = session.contextSummary?.coveredMessageCount ?? 0;

    final turns = <({int floor, int originalIndex, ChatMessage message})>[];
    var floor = 0;
    for (var i = 0; i < session.messages.length; i++) {
      final msg = session.messages[i];
      final isToolCarrier = msg.content.isNotEmpty &&
          msg.content.every((c) => c is ToolResultContent);
      if (msg.role == 'user' && !isToolCarrier) {
        floor++;
        turns.add((floor: floor, originalIndex: i, message: msg));
      }
    }

    // Build rows with an optional compaction boundary divider inserted right
    // after the last user turn that falls inside coveredMessageCount.
    final rows = <Widget>[];
    var insertedCompactionMarker = false;
    for (final turn in turns) {
      if (!insertedCompactionMarker &&
          coveredCount > 0 &&
          turn.originalIndex >= coveredCount) {
        insertedCompactionMarker = true;
        rows.add(_buildCompactionDivider(cs, coveredCount));
      }
      final preview = turn.message.textContent.trim().replaceAll('\n', ' ');
      final timeStr =
          '${turn.message.timestamp.hour.toString().padLeft(2, '0')}:'
          '${turn.message.timestamp.minute.toString().padLeft(2, '0')}';
      final isCompacted = coveredCount > 0 && turn.originalIndex < coveredCount;

      rows.add(
        ListTile(
          key: ValueKey('outline-turn-${turn.originalIndex}'),
          dense: true,
          leading: CircleAvatar(
            radius: 13,
            backgroundColor: isCompacted
                ? cs.surfaceContainerHighest
                : cs.primaryContainer,
            child: Text(
              '#${turn.floor}',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: isCompacted
                    ? cs.onSurfaceVariant
                    : cs.onPrimaryContainer,
              ),
            ),
          ),
          title: Text(
            preview.isEmpty ? '（附件消息）' : preview,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: isCompacted ? cs.onSurfaceVariant : null,
            ),
          ),
          trailing: Text(
            timeStr,
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          onTap: () => Navigator.of(context).pop(turn.originalIndex),
        ),
      );
    }
    if (!insertedCompactionMarker && coveredCount > 0) {
      rows.add(_buildCompactionDivider(cs, coveredCount));
    }

    return SafeArea(
      child: ConstrainedBox(
        key: const ValueKey('chat-outline-sheet'),
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '消息目录（共 ${turns.length} 轮提问）',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: Text('暂无可跳转的对话楼层')),
              )
            else
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  children: rows,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactionDivider(ColorScheme cs, int coveredCount) {
    return Container(
      key: const ValueKey('outline-compaction-marker'),
      margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.compress_rounded, size: 15, color: cs.onSecondaryContainer),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '以上前 $coveredCount 条消息已压缩为上下文摘要',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: cs.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
