import '../models/chat_models.dart';

/// Synchronous concurrency slot reservation guard shared by manual sends,
/// direct media commands, regenerations, and scheduled tasks.
///
/// Reserving a slot synchronously before the first `await` prevents race
/// conditions where concurrent sends both observe `runningSessionCount < cap`
/// across an async draft/session save boundary.
class SessionConcurrencyGuard {
  final Map<String, int> _slots = {};
  int _nextToken = 0;

  int get reservedCount => _slots.length;

  bool isReserved(String sessionId) => _slots.containsKey(sessionId);

  Set<String> get reservedSessionIds => Set.unmodifiable(_slots.keys);

  /// Atomically reserves a concurrency slot for [sessionId] if [activeCount]
  /// (counting both reserved and running sessions) is strictly below
  /// [maxConcurrent]. Returns a unique reservation token, or `null` if denied.
  int? tryReserve(
    String sessionId, {
    required int maxConcurrent,
    required Iterable<String> runningSessionIds,
  }) {
    if (_slots.containsKey(sessionId)) return null;
    final active = <String>{..._slots.keys, ...runningSessionIds};
    if (active.length >= maxConcurrent) return null;
    final token = ++_nextToken;
    _slots[sessionId] = token;
    return token;
  }

  /// Transfers an existing reservation token from a temporary key (such as a
  /// pending scheduled task key before session creation) to [toSessionId].
  bool transfer({
    required String fromKey,
    required String toSessionId,
    required int token,
  }) {
    if (_slots[fromKey] != token) return false;
    _slots.remove(fromKey);
    _slots[toSessionId] = token;
    return true;
  }

  /// Returns true if [token] is the active reservation for [sessionId].
  bool owns(String sessionId, int token) => _slots[sessionId] == token;

  /// Releases the slot for [sessionId] only when [token] matches the current
  /// holder, preventing a stale/cancelled run from releasing a newer run's slot.
  void release(String sessionId, int token) {
    if (_slots[sessionId] == token) {
      _slots.remove(sessionId);
    }
  }

  /// Releases any active reservation for [sessionId] immediately (e.g. when
  /// [ChatProvider.cancelAgent] stops an in-flight run so an immediate resend
  /// can acquire a fresh token without being blocked by the cancelled run's
  /// pending `finally`).
  void releaseSession(String sessionId) {
    _slots.remove(sessionId);
  }

  /// Computes the total distinct active sessions across reserved and running
  /// sets.
  int activeCount(Iterable<String> runningSessionIds) {
    if (_slots.isEmpty) return runningSessionIds.length;
    final active = <String>{..._slots.keys, ...runningSessionIds};
    return active.length;
  }

  void clear() {
    _slots.clear();
  }
}

/// Builds API messages safe for switching mid-session between Codex CLI and
/// direct HTTP providers (DeepSeek / OpenAI / Anthropic).
List<Map<String, dynamic>> buildCrossEngineApiMessagesHelper(
  List<ChatMessage> messages,
) {
  final codexToolIds = <String>{};
  final toolOutputs = <String, String>{};
  for (final m in messages) {
    if (m.isSystemNotice || m.hasAssistantError) continue;
    for (final block in m.content) {
      if (block is ToolUseContent && block.name.startsWith('codex_')) {
        codexToolIds.add(block.id);
      } else if (block is ToolResultContent) {
        toolOutputs[block.toolUseId] = block.output;
      }
    }
  }

  if (codexToolIds.isEmpty) {
    return messages
        .where((m) => !m.isSystemNotice && !m.hasAssistantError)
        .map((m) => m.toApiJson())
        .where((m) =>
            m['content'] != null &&
            !(m['content'] is List && (m['content'] as List).isEmpty))
        .toList();
  }

  final raw = <Map<String, dynamic>>[];
  for (final m in messages) {
    if (m.isSystemNotice || m.hasAssistantError) continue;
    final convertedBlocks = <Map<String, dynamic>>[];
    for (final block in m.content) {
      if (block is ToolUseContent && codexToolIds.contains(block.id)) {
        final out = (toolOutputs[block.id] ?? '').trim();
        final clippedOut =
            out.length > 600 ? '${out.substring(0, 600)}...' : out;
        final summary = clippedOut.isEmpty
            ? '[Codex ${block.name}: ${block.input}]'
            : '[Codex ${block.name}: ${block.input} -> $clippedOut]';
        convertedBlocks.add({'type': 'text', 'text': summary});
      } else if (block is ToolResultContent &&
          codexToolIds.contains(block.toolUseId)) {
        continue;
      } else {
        convertedBlocks.add(block.toApiJson());
      }
    }
    if (convertedBlocks.isEmpty) continue;
    raw.add({'role': m.role, 'content': convertedBlocks});
  }

  final merged = <Map<String, dynamic>>[];
  for (final msg in raw) {
    final role = msg['role'] as String;
    final blocks = List<Map<String, dynamic>>.from(msg['content'] as List);
    if (merged.isNotEmpty && merged.last['role'] == role) {
      final prevBlocks =
          List<Map<String, dynamic>>.from(merged.last['content'] as List);
      prevBlocks.addAll(blocks);
      merged[merged.length - 1] = {'role': role, 'content': prevBlocks};
    } else {
      merged.add({'role': role, 'content': blocks});
    }
  }
  return merged;
}

/// Builds the prompt string passed to Codex CLI stdin for [session].
/// When [includeHistory] is true, always includes recent conversation context
/// even if [session.codexThreadId] is set (used as a fallback if legacy thread
/// state cannot be migrated into an isolated per-session `CODEX_HOME`).
String buildCodexPromptHelper(
  ChatSession session, {
  bool includeHistory = false,
}) {
  final textMessages = session.messages
      .where((m) =>
          !m.isSystemNotice &&
          !m.hasAssistantError &&
          m.textContent.trim().isNotEmpty)
      .toList();
  if (textMessages.isEmpty) return '';
  final latest = textMessages.last.textContent.trim();
  if ((!includeHistory && session.codexThreadId != null) ||
      textMessages.length <= 1) {
    return latest;
  }
  final prior = textMessages.sublist(0, textMessages.length - 1);
  final recent = prior.length > 8 ? prior.sublist(prior.length - 8) : prior;
  final buf = StringBuffer('[Previous conversation context]\n');
  for (final m in recent) {
    final role = m.role == 'user' ? 'User' : 'Assistant';
    buf.writeln('$role: ${m.textContent.trim()}');
  }
  buf
    ..writeln()
    ..writeln('[Current user request]')
    ..write(latest);
  return buf.toString();
}

/// Parses direct slash media commands (`/image`, `/img`, `/画图`, `/video`,
/// `/vid`, `/视频`).
({String kind, String prompt})? parseDirectMediaSlashCommandHelper(String raw) {
  final trimmed = raw.trim();
  final imgMatch = RegExp(
    r'^/(?:image|img|画图)\s+(.+)$',
    caseSensitive: false,
    dotAll: true,
  ).firstMatch(trimmed);
  if (imgMatch != null) {
    final prompt = imgMatch.group(1)!.trim();
    if (prompt.isNotEmpty) return (kind: 'image', prompt: prompt);
  }
  final vidMatch = RegExp(
    r'^/(?:video|vid|视频)\s+(.+)$',
    caseSensitive: false,
    dotAll: true,
  ).firstMatch(trimmed);
  if (vidMatch != null) {
    final prompt = vidMatch.group(1)!.trim();
    if (prompt.isNotEmpty) return (kind: 'video', prompt: prompt);
  }
  return null;
}
