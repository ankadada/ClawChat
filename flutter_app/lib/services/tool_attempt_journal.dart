import 'dart:async';

import '../models/chat_models.dart';
import 'agent_service.dart';
import 'session_storage.dart';
import 'tools/tool_policy.dart';

/// Thrown when persisting pre-execution tool durability state fails so tool
/// execution can pause/abort safely before side effects occur.
class ToolAttemptPersistenceException implements Exception {
  final Object cause;
  const ToolAttemptPersistenceException(this.cause);

  @override
  String toString() => '无法持久化工具执行状态：$cause';
}

/// Manages atomic, validated updates to [ChatSession.inFlightAgentRun] so
/// tool lifecycles (`proposed` -> `approvalPending` -> `started` ->
/// `completed`/`failed` -> `resultPersisted`) are durable on disk before
/// side-effectful tools execute and always satisfy [AgentRunRecoveryMarker]
/// consistency checks.
class ToolAttemptJournal {
  ToolAttemptJournal({
    required SessionStorage storage,
    required this.session,
    required this.runAttemptId,
    required bool Function() isActiveRun,
  })  : _storage = storage,
        _isActiveRun = isActiveRun;

  final SessionStorage _storage;
  final ChatSession session;
  final String runAttemptId;
  final bool Function() _isActiveRun;

  Future<void> _persistChain = Future<void>.value();
  static final RegExp _unsafeIdChars = RegExp(r'[^a-zA-Z0-9._:-]');

  static RecoveryToolRisk toRecoveryRisk(ToolRisk risk) => switch (risk) {
        ToolRisk.safe => RecoveryToolRisk.safe,
        ToolRisk.moderate => RecoveryToolRisk.moderate,
        ToolRisk.dangerous => RecoveryToolRisk.dangerous,
      };

  static String sanitizeId(String raw, {String fallback = 'op'}) {
    final cleaned = raw.trim().replaceAll(_unsafeIdChars, '_');
    if (cleaned.isEmpty) return fallback;
    return cleaned.length <= 120 ? cleaned : cleaned.substring(0, 120);
  }

  /// Writes the initial `modelPending` recovery marker to disk.
  Future<void> persistInitialMarker({DateTime? now}) {
    final ts = now ?? DateTime.now();
    session.inFlightAgentRun = AgentRunRecoveryMarker(
      runAttemptId: sanitizeId(runAttemptId, fallback: 'run'),
      startedAt: ts,
      updatedAt: ts,
      phase: AgentRunRecoveryPhase.modelPending,
    );
    return _enqueuePersist(throwOnError: true);
  }

  /// Records a lifecycle update from [AgentService.onToolAttemptUpdated] and
  /// flushes it to disk before returning.
  Future<void> recordLifecycleUpdate(ToolAttemptUpdate update) async {
    if (!_isActiveRun()) return;
    final opId = sanitizeId(update.operationId, fallback: 'op');
    final toolName = sanitizeId(update.toolName, fallback: 'unknown');
    final marker = _ensureMarker(update.timestamp);
    final existing = _findAttempt(marker, opId);

    final now = _clampAfter(update.timestamp, marker.startedAt);
    final proposedAt = existing != null
        ? _clampAfter(existing.proposedAt, marker.startedAt)
        : now;
    final updatedAt = _clampAfter(now, proposedAt);

    DateTime? executionStartedAt;
    var outcomeKnown = update.executionOutcomeKnown;
    final lifecycle = update.lifecycle;

    switch (lifecycle) {
      case ToolAttemptLifecycle.proposed:
      case ToolAttemptLifecycle.approvalPending:
      case ToolAttemptLifecycle.approvedNotStarted:
        executionStartedAt = null;
        outcomeKnown = false;
      case ToolAttemptLifecycle.started:
        executionStartedAt = existing?.executionStartedAt != null
            ? _clampBetween(existing!.executionStartedAt!, proposedAt, updatedAt)
            : updatedAt;
        outcomeKnown = false;
      case ToolAttemptLifecycle.completed:
        executionStartedAt = existing?.executionStartedAt != null
            ? _clampBetween(existing!.executionStartedAt!, proposedAt, updatedAt)
            : updatedAt;
        outcomeKnown = true;
      case ToolAttemptLifecycle.resultPersisted:
        executionStartedAt = existing?.executionStartedAt != null
            ? _clampBetween(existing!.executionStartedAt!, proposedAt, updatedAt)
            : null;
        outcomeKnown = true;
      case ToolAttemptLifecycle.failed:
        executionStartedAt = existing?.executionStartedAt != null
            ? _clampBetween(existing!.executionStartedAt!, proposedAt, updatedAt)
            : null;
        if (executionStartedAt == null) {
          outcomeKnown = true;
        }
      case ToolAttemptLifecycle.interruptedUnknown:
        executionStartedAt = existing?.executionStartedAt != null
            ? _clampBetween(existing!.executionStartedAt!, proposedAt, updatedAt)
            : updatedAt;
        outcomeKnown = false;
    }

    final attempt = ToolAttemptRecoveryMetadata(
      operationId: opId,
      toolName: toolName,
      risk: toRecoveryRisk(update.risk),
      lifecycle: lifecycle,
      proposedAt: proposedAt,
      updatedAt: updatedAt,
      executionStartedAt: executionStartedAt,
      executionOutcomeKnown: outcomeKnown,
    );
    session.inFlightAgentRun = _upsertNormalized(marker, attempt);

    final mustFailClosed = lifecycle == ToolAttemptLifecycle.started ||
        lifecycle == ToolAttemptLifecycle.approvalPending ||
        lifecycle == ToolAttemptLifecycle.approvedNotStarted;
    try {
      await _enqueuePersist(throwOnError: true);
    } catch (e) {
      if (mustFailClosed) {
        throw ToolAttemptPersistenceException(e);
      }
    }
  }

  /// Records a tool start observed from the event stream (critical for Codex
  /// CLI / synthetic streams that emit [AgentToolStart] directly without
  /// [AgentService.onToolAttemptUpdated]).
  Future<void> recordToolStartEvent({
    required String operationId,
    required String toolName,
    required ToolRisk risk,
    required bool alreadyExecuting,
    DateTime? now,
  }) async {
    if (!_isActiveRun()) return;
    final opId = sanitizeId(operationId, fallback: 'op');
    final safeTool = sanitizeId(toolName, fallback: 'unknown');
    final ts = now ?? DateTime.now();
    final marker = _ensureMarker(ts);
    final existing = _findAttempt(marker, opId);

    // If AgentService already advanced this operation past proposed/started,
    // do not regress its lifecycle.
    if (existing != null && !alreadyExecuting) {
      return;
    }

    final effectiveNow = _clampAfter(ts, marker.startedAt);
    final proposedAt = existing != null
        ? _clampAfter(existing.proposedAt, marker.startedAt)
        : effectiveNow;
    final updatedAt = _clampAfter(effectiveNow, proposedAt);

    final attempt = ToolAttemptRecoveryMetadata(
      operationId: opId,
      toolName: safeTool,
      risk: toRecoveryRisk(risk),
      lifecycle: alreadyExecuting
          ? ToolAttemptLifecycle.started
          : ToolAttemptLifecycle.proposed,
      proposedAt: proposedAt,
      updatedAt: updatedAt,
      executionStartedAt: alreadyExecuting
          ? (existing?.executionStartedAt != null
              ? _clampBetween(
                  existing!.executionStartedAt!,
                  proposedAt,
                  updatedAt,
                )
              : updatedAt)
          : null,
      executionOutcomeKnown: false,
    );
    session.inFlightAgentRun = _upsertNormalized(marker, attempt);
    try {
      await _enqueuePersist(throwOnError: false);
    } catch (_) {}
  }

  /// Marks completed tool attempts as `resultPersisted` once their tool results
  /// are written into [ChatSession.messages] on disk.
  void markAttemptsResultPersisted(
    Iterable<String> operationIds, {
    DateTime? now,
  }) {
    final marker = session.inFlightAgentRun;
    if (marker == null) return;
    final ts = _clampAfter(now ?? DateTime.now(), marker.updatedAt);
    var updated = marker;
    for (final rawId in operationIds) {
      final opId = sanitizeId(rawId, fallback: 'op');
      final existing = _findAttempt(updated, opId);
      if (existing == null) continue;
      final attemptUpdatedAt = _clampAfter(ts, existing.updatedAt);
      final execStart = existing.executionStartedAt != null
          ? _clampBetween(
              existing.executionStartedAt!,
              existing.proposedAt,
              attemptUpdatedAt,
            )
          : null;
      updated = _upsertNormalized(
        updated,
        existing.copyWith(
          lifecycle: ToolAttemptLifecycle.resultPersisted,
          updatedAt: attemptUpdatedAt,
          executionStartedAt: execStart,
          executionOutcomeKnown: true,
        ),
      );
    }
    session.inFlightAgentRun = updated;
  }

  /// Waits for any queued durability writes to finish before finalizing or
  /// flushing session state.
  Future<void> drainPendingPersists() async {
    try {
      await _persistChain;
    } catch (_) {}
  }

  Future<void> _enqueuePersist({required bool throwOnError}) {
    final op = _persistChain.catchError((_) {}).then((_) async {
      if (!_isActiveRun()) return;
      await _storage.saveSession(session);
    });
    _persistChain = op.catchError((_) {});
    return throwOnError ? op : op.catchError((_) {});
  }

  AgentRunRecoveryMarker _ensureMarker(DateTime now) {
    final current = session.inFlightAgentRun;
    if (current != null) return current;
    final created = AgentRunRecoveryMarker(
      runAttemptId: sanitizeId(runAttemptId, fallback: 'run'),
      startedAt: now,
      updatedAt: now,
      phase: AgentRunRecoveryPhase.modelPending,
    );
    session.inFlightAgentRun = created;
    return created;
  }

  ToolAttemptRecoveryMetadata? _findAttempt(
    AgentRunRecoveryMarker marker,
    String operationId,
  ) {
    for (final a in marker.toolAttempts) {
      if (a.operationId == operationId) return a;
    }
    return null;
  }

  AgentRunRecoveryMarker _upsertNormalized(
    AgentRunRecoveryMarker marker,
    ToolAttemptRecoveryMetadata attempt,
  ) {
    final nextMarker = marker.upsertToolAttempt(attempt);
    final markerUpdatedAt = _clampAfter(nextMarker.updatedAt, marker.updatedAt);
    return nextMarker.copyWith(updatedAt: markerUpdatedAt);
  }

  static DateTime _clampAfter(DateTime value, DateTime floor) =>
      value.isBefore(floor) ? floor : value;

  static DateTime _clampBetween(DateTime value, DateTime floor, DateTime ceil) {
    if (value.isBefore(floor)) return floor;
    if (value.isAfter(ceil)) return ceil;
    return value;
  }
}
