import '../models/chat_models.dart';
import '../models/provider_profile.dart';
import 'tools/todo_write_tool.dart';

enum HandoffEngineKind {
  direct,
  codexCli;

  String get displayName => switch (this) {
        HandoffEngineKind.direct => '直连引擎',
        HandoffEngineKind.codexCli => 'Codex CLI',
      };

  String get promptLabel => switch (this) {
        HandoffEngineKind.direct => 'Direct',
        HandoffEngineKind.codexCli => 'Codex CLI',
      };

  HandoffEngineKind get opposite => switch (this) {
        HandoffEngineKind.direct => HandoffEngineKind.codexCli,
        HandoffEngineKind.codexCli => HandoffEngineKind.direct,
      };

  static HandoffEngineKind fromApiFormat(String? apiFormat) {
    return apiFormat == ProviderProfile.codexCliFormat
        ? HandoffEngineKind.codexCli
        : HandoffEngineKind.direct;
  }

  bool matchesProfile(ProviderProfile profile) {
    return fromApiFormat(profile.apiFormat) == this;
  }
}

/// Deterministic message/tool provenance for every extracted handoff fact.
class HandoffProvenance {
  final int messageIndex;
  final int? toolIndex;
  final String? toolName;
  final String? toolUseId;

  const HandoffProvenance({
    required this.messageIndex,
    this.toolIndex,
    this.toolName,
    this.toolUseId,
  });

  String get tag {
    final base = messageIndex >= 0 ? 'm$messageIndex' : 'session';
    if (toolIndex == null) return base;
    return '$base#t$toolIndex';
  }
}

class HandoffGoalItem {
  final String text;
  final HandoffProvenance provenance;

  const HandoffGoalItem({
    required this.text,
    required this.provenance,
  });
}

class HandoffTodoItem {
  final String content;
  final String status;
  final HandoffProvenance provenance;

  const HandoffTodoItem({
    required this.content,
    required this.status,
    required this.provenance,
  });

  bool get isCompleted => status == 'completed';
  bool get isInProgress => status == 'in_progress';
}

class HandoffFileRef {
  final String path;
  final String action;
  final String? diffSummary;
  final HandoffProvenance provenance;

  const HandoffFileRef({
    required this.path,
    required this.action,
    this.diffSummary,
    required this.provenance,
  });
}

class HandoffVerification {
  final String command;
  final int? exitCode;
  final bool passed;
  final String summary;
  final HandoffProvenance provenance;

  const HandoffVerification({
    required this.command,
    this.exitCode,
    required this.passed,
    required this.summary,
    required this.provenance,
  });
}

class HandoffUserTurn {
  final String text;
  final HandoffProvenance provenance;

  const HandoffUserTurn({
    required this.text,
    required this.provenance,
  });
}

/// Structured, deterministic snapshot of a [ChatSession] for seamless handoff
/// between Direct LLM and Codex CLI engines.
class EngineHandoffPacket {
  final String sessionId;
  final String sessionTitle;
  final HandoffEngineKind sourceEngine;
  final HandoffEngineKind targetEngine;
  final List<HandoffGoalItem> goals;
  final List<HandoffTodoItem> completedTodos;
  final List<HandoffTodoItem> pendingTodos;
  final List<HandoffFileRef> filesRead;
  final List<HandoffFileRef> filesChanged;
  final List<HandoffVerification> verifications;
  final List<HandoffUserTurn> recentUserMessages;

  const EngineHandoffPacket({
    required this.sessionId,
    required this.sessionTitle,
    required this.sourceEngine,
    required this.targetEngine,
    required this.goals,
    required this.completedTodos,
    required this.pendingTodos,
    required this.filesRead,
    required this.filesChanged,
    required this.verifications,
    required this.recentUserMessages,
  });

  HandoffVerification? get lastVerification =>
      verifications.isEmpty ? null : verifications.last;

  int get totalTodoCount => completedTodos.length + pendingTodos.length;

  /// Renders a clean, bounded prompt suitable for immediately continuing work
  /// in [targetEngine]. Guaranteed not to exceed [maxChars] characters.
  String toHandoffPrompt({int maxChars = 6000}) {
    final limit = maxChars < 64 ? 64 : maxChars;
    final sections = <String>[];

    final header = StringBuffer()
      ..writeln(
        '# Cross-Engine Handoff (${sourceEngine.promptLabel} -> ${targetEngine.promptLabel})',
      )
      ..writeln('Session: ${_singleLine(sessionTitle, 120)}');
    sections.add(header.toString().trimRight());

    if (goals.isNotEmpty) {
      final buf = StringBuffer('## Goals\n');
      for (final g in goals) {
        buf.writeln('- [${g.provenance.tag}] ${_singleLine(g.text, 220)}');
      }
      sections.add(buf.toString().trimRight());
    }

    if (completedTodos.isNotEmpty || pendingTodos.isNotEmpty) {
      final buf = StringBuffer('## Task Progress\n');
      for (final item in completedTodos) {
        buf.writeln(
          '- [x] (${item.provenance.tag}) ${_singleLine(item.content, 180)}',
        );
      }
      for (final item in pendingTodos) {
        final marker = item.isInProgress ? '[~]' : '[ ]';
        buf.writeln(
          '- $marker (${item.provenance.tag}) ${_singleLine(item.content, 180)}',
        );
      }
      sections.add(buf.toString().trimRight());
    }

    if (filesChanged.isNotEmpty) {
      final buf = StringBuffer('## Files Changed\n');
      for (final f in filesChanged) {
        final diff =
            f.diffSummary != null && f.diffSummary!.isNotEmpty ? ' (${f.diffSummary})' : '';
        buf.writeln('- `${f.path}` [${f.action}$diff, ${f.provenance.tag}]');
      }
      sections.add(buf.toString().trimRight());
    }

    if (filesRead.isNotEmpty) {
      final buf = StringBuffer('## Files Inspected\n');
      for (final f in filesRead) {
        buf.writeln('- `${f.path}` [${f.provenance.tag}]');
      }
      sections.add(buf.toString().trimRight());
    }

    if (verifications.isNotEmpty) {
      final buf = StringBuffer('## Verification Outcomes\n');
      for (final v in verifications) {
        final status = v.passed ? 'PASS' : 'FAIL';
        final code = v.exitCode != null ? ' exit=${v.exitCode}' : '';
        final detail =
            v.summary.isNotEmpty ? ' — ${_singleLine(v.summary, 180)}' : '';
        buf.writeln(
          '- [$status$code, ${v.provenance.tag}] `${_singleLine(v.command, 140)}` $detail'
              .trimRight(),
        );
      }
      sections.add(buf.toString().trimRight());
    }

    if (recentUserMessages.isNotEmpty) {
      final buf = StringBuffer('## Recent User Instructions\n');
      for (final turn in recentUserMessages) {
        buf.writeln('- [${turn.provenance.tag}] ${_singleLine(turn.text, 240)}');
      }
      sections.add(buf.toString().trimRight());
    }

    sections.add(
      '## Next Step\nContinue from the pending tasks and latest verification state above without repeating already completed work.',
    );

    final full = sections.join('\n\n');
    if (full.length <= limit) return full;

    const suffix = '\n...[truncated]';
    final keep = (limit - suffix.length).clamp(0, full.length);
    return '${full.substring(0, keep).trimRight()}$suffix';
  }

  static String _singleLine(String raw, int maxLen) {
    final compact = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.length <= maxLen) return compact;
    return '${compact.substring(0, maxLen - 3)}...';
  }
}

/// Deterministic extractor converting a [ChatSession] into a structured
/// [EngineHandoffPacket] with full message/tool provenance indices.
class EngineHandoffService {
  EngineHandoffService._();

  static final _exitCodeRegex = RegExp(
    r'(?:exit\s*code|exited\s+with\s+(?:code|status)|return\s*code|\[?exit)\s*[:=\s]\s*(-?\d+)',
    caseSensitive: false,
  );
  static final _unifiedDiffHeaderRegex = RegExp(
    r'^\+\+\+\s+(?:b/)?([^\t\r\n]+)',
    multiLine: true,
  );
  static final _codexChangePrefixRegex = RegExp(
    r'^(?:add|edit|modify|update|delete|create|write)\s*:\s*(.+)$',
    caseSensitive: false,
  );
  static final _verificationCmdRegex = RegExp(
    r'\b(?:test|pytest|flutter|dart|gradle|gradlew|npm|pnpm|yarn|vitest|jest|cargo|go\s+test|make|analyze|lint|check|build|tsc|mypy|ruff|rspec)\b',
    caseSensitive: false,
  );

  static EngineHandoffPacket buildPacket({
    required ChatSession session,
    required HandoffEngineKind sourceEngine,
    HandoffEngineKind? targetEngine,
    List<TodoItem>? activeTodos,
    int maxGoals = 4,
    int maxFilesRead = 16,
    int maxFilesChanged = 20,
    int maxVerifications = 8,
    int maxRecentUserMessages = 5,
  }) {
    final resolvedTarget = targetEngine ?? sourceEngine.opposite;

    // Associate each ToolResultContent with the most recent preceding unmatched
    // ToolUseContent of the same tool ID so incomplete calls never steal a
    // later turn's result when IDs are reused across runs.
    final pendingUsesByToolId = <String, List<(int, int)>>{};
    final matchedResultsByUseKey = <(int, int), ToolResultContent>{};
    for (var msgIdx = 0; msgIdx < session.messages.length; msgIdx++) {
      final msg = session.messages[msgIdx];
      if (msg.isSystemNotice || msg.hasAssistantError) continue;
      if (msg.role == 'assistant') {
        final uses = msg.toolUses;
        for (var toolIdx = 0; toolIdx < uses.length; toolIdx++) {
          final id = uses[toolIdx].id;
          if (id.isNotEmpty) {
            pendingUsesByToolId
                .putIfAbsent(id, () => [])
                .add((msgIdx, toolIdx));
          }
        }
      }
      for (final res in msg.toolResults) {
        if (res.toolUseId.isEmpty) continue;
        final stack = pendingUsesByToolId[res.toolUseId];
        if (stack != null && stack.isNotEmpty) {
          matchedResultsByUseKey[stack.removeLast()] = res;
        }
      }
    }

    final goals = <HandoffGoalItem>[];
    final allUserTurns = <HandoffUserTurn>[];
    final filesReadMap = <String, HandoffFileRef>{};
    final filesChangedMap = <String, HandoffFileRef>{};
    final allVerifications = <HandoffVerification>[];
    List<HandoffTodoItem> latestTodos = const [];

    for (var msgIdx = 0; msgIdx < session.messages.length; msgIdx++) {
      final msg = session.messages[msgIdx];
      if (msg.isSystemNotice || msg.hasAssistantError) continue;

      if (msg.role == 'user') {
        final text = msg.textContent.trim();
        if (text.isNotEmpty) {
          final prov = HandoffProvenance(messageIndex: msgIdx);
          allUserTurns.add(HandoffUserTurn(text: text, provenance: prov));
          if (goals.length < maxGoals) {
            _extractGoalsFromUserText(text, prov, goals, maxGoals);
          }
        }
        continue;
      }

      if (msg.role != 'assistant') continue;

      // Scan assistant text for unified diffs (e.g. pasted git diff).
      final assistantText = msg.textContent;
      if (assistantText.contains('+++ ')) {
        _extractDiffsFromText(
          assistantText,
          HandoffProvenance(messageIndex: msgIdx),
          filesChangedMap,
        );
      }

      final toolUses = msg.toolUses;
      for (var toolIdx = 0; toolIdx < toolUses.length; toolIdx++) {
        final tool = toolUses[toolIdx];
        final prov = HandoffProvenance(
          messageIndex: msgIdx,
          toolIndex: toolIdx,
          toolName: tool.name,
          toolUseId: tool.id,
        );
        final matchedResult = matchedResultsByUseKey[(msgIdx, toolIdx)];
        final outputText = matchedResult?.output ?? tool.output ?? '';
        final hasInlineOutcome =
            matchedResult != null || outputText.trim().isNotEmpty;
        final isError = matchedResult?.isError ?? tool.isError;
        final toolName = tool.name.trim().toLowerCase();

        if (!hasInlineOutcome && !isError) {
          // Incomplete tool call without any persisted result: never report as
          // completed work.
          continue;
        }

        if (toolName == 'todo_write') {
          if (isError) {
            allVerifications.add(
              HandoffVerification(
                command: 'todo_write',
                passed: false,
                summary: _summarizeCommandOutput(outputText, null, false),
                provenance: prov,
              ),
            );
          } else {
            final parsed = _parseTodoWrite(tool.input, prov);
            if (parsed != null) {
              latestTodos = parsed;
            }
          }
        } else if (toolName == 'read_file') {
          final path = _normalizePath(tool.input['path']?.toString());
          if (isError) {
            allVerifications.add(
              HandoffVerification(
                command: path != null ? 'read_file($path)' : 'read_file',
                passed: false,
                summary: _summarizeCommandOutput(outputText, null, false),
                provenance: prov,
              ),
            );
          } else if (path != null) {
            filesReadMap[path] = HandoffFileRef(
              path: path,
              action: 'read',
              provenance: prov,
            );
          }
        } else if (toolName == 'write_file' || toolName == 'edit_file') {
          final path = _normalizePath(tool.input['path']?.toString());
          if (isError) {
            allVerifications.add(
              HandoffVerification(
                command: path != null ? '$toolName($path)' : toolName,
                passed: false,
                summary: _summarizeCommandOutput(outputText, null, false),
                provenance: prov,
              ),
            );
          } else if (path != null) {
            final diffSummary = _computeToolEditSummary(
              toolName: toolName,
              input: tool.input,
              output: outputText,
            );
            filesChangedMap[path] = HandoffFileRef(
              path: path,
              action: toolName == 'write_file' ? 'write' : 'edit',
              diffSummary: diffSummary,
              provenance: prov,
            );
          }
        } else if (toolName == 'codex_file_change') {
          if (isError) {
            final path = _normalizePath(tool.input['path']?.toString());
            allVerifications.add(
              HandoffVerification(
                command:
                    path != null ? 'codex_file_change($path)' : 'codex_file_change',
                passed: false,
                summary: _summarizeCommandOutput(outputText, null, false),
                provenance: prov,
              ),
            );
          } else {
            _extractCodexFileChanges(
              tool.input,
              outputText,
              prov,
              filesChangedMap,
            );
          }
        } else if (toolName == 'bash' || toolName == 'codex_bash') {
          final cmd = tool.input['command']?.toString().trim() ?? '';
          if (cmd.isNotEmpty) {
            if (outputText.contains('+++ ')) {
              _extractDiffsFromText(outputText, prov, filesChangedMap);
            }
            final exitCode = _extractExitCode(outputText, matchedResult?.metadata);
            final passed = _inferCommandPassed(
              exitCode: exitCode,
              isError: isError,
              output: outputText,
            );
            allVerifications.add(
              HandoffVerification(
                command: cmd,
                exitCode: exitCode,
                passed: passed,
                summary: _summarizeCommandOutput(outputText, exitCode, passed),
                provenance: prov,
              ),
            );
          }
        }
      }
    }

    // Fallback goals to session title if no user text turns exist.
    if (goals.isEmpty && session.title.trim().isNotEmpty) {
      goals.add(
        HandoffGoalItem(
          text: session.title.trim(),
          provenance: const HandoffProvenance(messageIndex: -1),
        ),
      );
    }

    // Fallback todos to explicit activeTodos or in-memory SessionTodoStore.
    if (latestTodos.isEmpty) {
      final fallbackTodos =
          activeTodos ?? SessionTodoStore.instance.getForSession(session.id);
      if (fallbackTodos.isNotEmpty) {
        latestTodos = fallbackTodos
            .map(
              (item) => HandoffTodoItem(
                content: item.content,
                status: item.status,
                provenance: const HandoffProvenance(
                  messageIndex: -1,
                  toolName: 'todo_write',
                ),
              ),
            )
            .toList(growable: false);
      }
    }

    final completedTodos = latestTodos
        .where((t) => t.isCompleted)
        .toList(growable: false);
    final pendingTodos = latestTodos
        .where((t) => !t.isCompleted)
        .toList(growable: false);

    // Prefer verification-like commands if there are many bash invocations,
    // while keeping chronological order and always preserving the latest run.
    final selectedVerifications = _selectVerifications(
      allVerifications,
      maxVerifications,
    );

    final filesChanged = filesChangedMap.values.toList();
    final boundedChanged = filesChanged.length > maxFilesChanged
        ? filesChanged.sublist(filesChanged.length - maxFilesChanged)
        : filesChanged;

    final filesRead = filesReadMap.values
        .where((f) => !filesChangedMap.containsKey(f.path))
        .toList();
    final boundedRead = filesRead.length > maxFilesRead
        ? filesRead.sublist(filesRead.length - maxFilesRead)
        : filesRead;

    final recentUsers = allUserTurns.length > maxRecentUserMessages
        ? allUserTurns.sublist(allUserTurns.length - maxRecentUserMessages)
        : allUserTurns;

    return EngineHandoffPacket(
      sessionId: session.id,
      sessionTitle: session.title,
      sourceEngine: sourceEngine,
      targetEngine: resolvedTarget,
      goals: List.unmodifiable(goals),
      completedTodos: List.unmodifiable(completedTodos),
      pendingTodos: List.unmodifiable(pendingTodos),
      filesRead: List.unmodifiable(boundedRead),
      filesChanged: List.unmodifiable(boundedChanged),
      verifications: List.unmodifiable(selectedVerifications),
      recentUserMessages: List.unmodifiable(recentUsers),
    );
  }

  static void _extractGoalsFromUserText(
    String text,
    HandoffProvenance prov,
    List<HandoffGoalItem> out,
    int maxGoals,
  ) {
    final lines = text
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (lines.isEmpty) return;

    // First user message anchors the primary goal.
    if (out.isEmpty) {
      out.add(HandoffGoalItem(text: lines.first, provenance: prov));
    }
    for (final line in lines.skip(1)) {
      if (out.length >= maxGoals) break;
      final bulletMatch = RegExp(r'^(?:[-*•]|\d+[.)])\s+(.+)$').firstMatch(line);
      if (bulletMatch != null) {
        final item = bulletMatch.group(1)!.trim();
        if (item.isNotEmpty && !out.any((g) => g.text == item)) {
          out.add(HandoffGoalItem(text: item, provenance: prov));
        }
      }
    }
  }

  static List<HandoffTodoItem>? _parseTodoWrite(
    Map<String, dynamic> input,
    HandoffProvenance prov,
  ) {
    final raw = input['todos'];
    if (raw is! List) return null;
    final items = <HandoffTodoItem>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final content = entry['content']?.toString().trim() ?? '';
      if (content.isEmpty) continue;
      final rawStatus = entry['status']?.toString().trim() ?? 'pending';
      final status = TodoItem.validStatuses.contains(rawStatus)
          ? rawStatus
          : 'pending';
      items.add(HandoffTodoItem(
        content: content,
        status: status,
        provenance: prov,
      ));
    }
    return items;
  }

  static void _extractCodexFileChanges(
    Map<String, dynamic> input,
    String output,
    HandoffProvenance prov,
    Map<String, HandoffFileRef> changedMap,
  ) {
    final entries = <String>[];
    final rawFiles = input['files'];
    if (rawFiles is List) {
      for (final f in rawFiles) {
        final s = f?.toString().trim() ?? '';
        if (s.isNotEmpty) entries.add(s);
      }
    }
    if (entries.isEmpty && output.trim().isNotEmpty) {
      entries.addAll(
        output.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty),
      );
    }
    for (final entry in entries) {
      final m = _codexChangePrefixRegex.firstMatch(entry);
      final rawPath = m != null ? m.group(1)!.trim() : entry;
      final path = _normalizePath(rawPath);
      if (path != null) {
        changedMap[path] = HandoffFileRef(
          path: path,
          action: 'codex_change',
          provenance: prov,
        );
      }
    }
  }

  static void _extractDiffsFromText(
    String text,
    HandoffProvenance prov,
    Map<String, HandoffFileRef> changedMap,
  ) {
    final lines = text.split('\n');
    String? currentPath;
    var added = 0;
    var removed = 0;

    void flush() {
      final path = currentPath;
      if (path == null) return;
      final summary = (added > 0 || removed > 0) ? '+$added/-$removed' : null;
      final existing = changedMap[path];
      changedMap[path] = HandoffFileRef(
        path: path,
        action: existing?.action ?? 'diff',
        diffSummary: summary ?? existing?.diffSummary,
        provenance: prov,
      );
    }

    for (final line in lines) {
      final match = _unifiedDiffHeaderRegex.firstMatch(line);
      if (match != null) {
        flush();
        final candidate = match.group(1)?.trim() ?? '';
        currentPath = candidate == '/dev/null' ? null : _normalizePath(candidate);
        added = 0;
        removed = 0;
        continue;
      }
      if (currentPath == null) continue;
      if (line.startsWith('+') && !line.startsWith('+++')) {
        added++;
      } else if (line.startsWith('-') && !line.startsWith('---')) {
        removed++;
      }
    }
    flush();
  }

  static String? _computeToolEditSummary({
    required String toolName,
    required Map<String, dynamic> input,
    required String output,
  }) {
    if (output.contains('@@')) {
      var added = 0;
      var removed = 0;
      for (final line in output.split('\n')) {
        if (line.startsWith('+') && !line.startsWith('+++')) added++;
        if (line.startsWith('-') && !line.startsWith('---')) removed++;
      }
      if (added > 0 || removed > 0) return '+$added/-$removed';
    }
    if (toolName == 'edit_file') {
      final oldStr = input['old_string']?.toString() ?? '';
      final newStr = input['new_string']?.toString() ?? '';
      final removed = oldStr.isEmpty ? 0 : oldStr.split('\n').length;
      final added = newStr.isEmpty ? 0 : newStr.split('\n').length;
      if (added > 0 || removed > 0) return '+$added/-$removed';
    }
    if (toolName == 'write_file') {
      final content = input['content']?.toString() ?? '';
      if (content.isNotEmpty) {
        return '+${content.split('\n').length} lines';
      }
    }
    return null;
  }

  static int? _extractExitCode(String output, Map<String, dynamic>? metadata) {
    if (metadata != null) {
      final raw = metadata['exit_code'] ?? metadata['exitCode'];
      if (raw is int) return raw;
      if (raw is num) return raw.round();
      final parsed = int.tryParse(raw?.toString() ?? '');
      if (parsed != null) return parsed;
    }
    final matches = _exitCodeRegex.allMatches(output).toList();
    if (matches.isNotEmpty) {
      return int.tryParse(matches.last.group(1) ?? '');
    }
    return null;
  }

  static bool _inferCommandPassed({
    required int? exitCode,
    required bool isError,
    required String output,
  }) {
    if (exitCode != null) return exitCode == 0 && !isError;
    if (isError) return false;
    final lower = output.toLowerCase();
    if (lower.contains('some tests failed') ||
        lower.contains('failed!') ||
        lower.startsWith('error:')) {
      return false;
    }
    return true;
  }

  static String _summarizeCommandOutput(
    String output,
    int? exitCode,
    bool passed,
  ) {
    final nonEmpty = output
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    if (nonEmpty.isEmpty) {
      if (exitCode != null) return 'exit code $exitCode';
      return passed ? 'completed' : 'failed';
    }
    // Prefer the last informative line (test suites put totals at the end).
    final tail = nonEmpty.last;
    return tail.length > 160 ? '${tail.substring(0, 157)}...' : tail;
  }

  static List<HandoffVerification> _selectVerifications(
    List<HandoffVerification> all,
    int maxCount,
  ) {
    if (all.length <= maxCount) return all;
    final prioritized = all
        .where((v) => _verificationCmdRegex.hasMatch(v.command) || !v.passed)
        .toList();
    if (prioritized.isEmpty) {
      return all.sublist(all.length - maxCount);
    }
    if (!prioritized.contains(all.last)) {
      prioritized.add(all.last);
    }
    return prioritized.length > maxCount
        ? prioritized.sublist(prioritized.length - maxCount)
        : prioritized;
  }

  static String? _normalizePath(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.trim().replaceAll('"', '').replaceAll("'", '');
    if (cleaned.isEmpty || cleaned == '/dev/null') return null;
    return cleaned;
  }
}
