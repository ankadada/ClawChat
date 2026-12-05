import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../models/scheduled_task.dart';

/// Persists local [ScheduledTask] items and bounded [ScheduleRunRecord] history
/// to a single JSON file using atomic write-then-rename.
class ScheduleService {
  ScheduleService({Future<Directory> Function()? storageDirProvider})
      : _storageDirProvider =
            storageDirProvider ?? getApplicationDocumentsDirectory;

  static const String fileName = 'clawchat_schedules.json';
  static const int maxHistoryEntries = 40;

  final Future<Directory> Function() _storageDirProvider;
  final List<ScheduledTask> _tasks = [];
  final List<ScheduleRunRecord> _history = [];
  bool _loaded = false;

  List<ScheduledTask> get tasks => List.unmodifiable(_tasks);
  List<ScheduleRunRecord> get history => List.unmodifiable(_history);

  Future<File> _storageFile() async {
    final dir = await _storageDirProvider();
    return File('${dir.path}/$fileName');
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final file = await _storageFile();
      if (!await file.exists()) return;
      final raw = await file.readAsString();
      if (raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;

      _tasks.clear();
      final rawTasks = decoded['tasks'];
      if (rawTasks is List) {
        for (final item in rawTasks) {
          if (item is Map<String, dynamic>) {
            final task = ScheduledTask.fromJson(item);
            if (task.id.isNotEmpty) _tasks.add(task);
          }
        }
      }

      _history.clear();
      final rawHistory = decoded['history'];
      if (rawHistory is List) {
        for (final item in rawHistory) {
          if (item is Map<String, dynamic>) {
            final record = ScheduleRunRecord.fromJson(item);
            if (record.id.isNotEmpty) _history.add(record);
          }
        }
      }
      if (_history.length > maxHistoryEntries) {
        _history.removeRange(maxHistoryEntries, _history.length);
      }
    } catch (_) {
      // Corrupt schedule file should never crash app startup.
    }
  }

  Future<void> _save() async {
    try {
      final file = await _storageFile();
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      final payload = jsonEncode({
        'version': 1,
        'tasks': _tasks.map((t) => t.toJson()).toList(),
        'history': _history.map((r) => r.toJson()).toList(),
      });
      await tmp.writeAsString(payload);
      await tmp.rename(file.path);
    } catch (_) {
      // Best-effort persistence.
    }
  }

  Future<ScheduledTask> upsertTask(
    ScheduledTask task, {
    DateTime? now,
  }) async {
    await load();
    final current = now ?? DateTime.now();
    final nextRun = task.enabled
        ? (task.nextRunAt != null &&
                task.nextRunAt!.isAfter(current) &&
                !task.isInQuietHours(task.nextRunAt!)
            ? task.nextRunAt
            : ScheduledTask.computeNextRunOutsideQuietHours(
                task.cadence,
                hour: task.hour,
                minute: task.minute,
                after: current,
                quietStartHour: task.quietStartHour,
                quietEndHour: task.quietEndHour,
              ))
        : null;
    final normalized = task.copyWith(
      nextRunAt: nextRun,
      clearNextRunAt: !task.enabled,
    );
    final idx = _tasks.indexWhere((t) => t.id == normalized.id);
    if (idx >= 0) {
      _tasks[idx] = normalized;
    } else {
      _tasks.insert(0, normalized);
    }
    await _save();
    return normalized;
  }

  Future<void> deleteTask(String taskId) async {
    await load();
    _tasks.removeWhere((t) => t.id == taskId);
    await _save();
  }

  Future<ScheduledTask?> toggleTask(
    String taskId,
    bool enabled, {
    DateTime? now,
  }) async {
    await load();
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return null;
    final current = now ?? DateTime.now();
    final existing = _tasks[idx];
    final updated = existing.copyWith(
      enabled: enabled,
      nextRunAt: enabled
          ? ScheduledTask.computeNextRunOutsideQuietHours(
              existing.cadence,
              hour: existing.hour,
              minute: existing.minute,
              after: current,
              quietStartHour: existing.quietStartHour,
              quietEndHour: existing.quietEndHour,
            )
          : null,
      clearNextRunAt: !enabled,
    );
    _tasks[idx] = updated;
    await _save();
    return updated;
  }

  /// Returns enabled tasks whose [ScheduledTask.nextRunAt] is at or before [now].
  List<ScheduledTask> dueTasks(DateTime now) {
    return _tasks
        .where(
          (t) =>
              t.enabled &&
              t.nextRunAt != null &&
              !t.nextRunAt!.isAfter(now),
        )
        .toList(growable: false);
  }

  /// Defers a task that became due during its configured quiet hours so it
  /// does not spin every ticker interval until quiet hours end.
  Future<ScheduledTask?> deferTaskPastQuietHours(
    String taskId,
    DateTime now,
  ) async {
    await load();
    final idx = _tasks.indexWhere((t) => t.id == taskId);
    if (idx < 0) return null;
    final existing = _tasks[idx];
    final next = ScheduledTask.computeNextRunOutsideQuietHours(
      existing.cadence,
      hour: existing.hour,
      minute: existing.minute,
      after: now,
      quietStartHour: existing.quietStartHour,
      quietEndHour: existing.quietEndHour,
    );
    final updated = existing.copyWith(nextRunAt: next);
    _tasks[idx] = updated;
    await _save();
    return updated;
  }

  /// Marks [task] as started immediately and advances its next scheduled time
  /// (or disables it for [ScheduleCadence.once]) so a concurrent tick never
  /// double-fires the same occurrence.
  Future<ScheduleRunRecord> recordRunStart(
    ScheduledTask task, {
    required String sessionId,
    DateTime? now,
    bool advanceSchedule = true,
  }) async {
    await load();
    final current = now ?? DateTime.now();
    final idx = _tasks.indexWhere((t) => t.id == task.id);
    if (idx >= 0) {
      final existing = _tasks[idx];
      if (advanceSchedule) {
        final keepEnabled =
            existing.enabled && existing.cadence != ScheduleCadence.once;
        _tasks[idx] = existing.copyWith(
          enabled: keepEnabled,
          lastRunAt: current,
          lastSessionId: sessionId,
          lastStatus: 'running',
          nextRunAt: keepEnabled
              ? ScheduledTask.computeNextRunOutsideQuietHours(
                  existing.cadence,
                  hour: existing.hour,
                  minute: existing.minute,
                  after: current,
                  quietStartHour: existing.quietStartHour,
                  quietEndHour: existing.quietEndHour,
                )
              : null,
          clearNextRunAt: !keepEnabled,
        );
      } else {
        _tasks[idx] = existing.copyWith(
          lastRunAt: current,
          lastSessionId: sessionId,
          lastStatus: 'running',
        );
      }
    }

    final record = ScheduleRunRecord(
      id: 'run_${current.microsecondsSinceEpoch}',
      taskId: task.id,
      taskTitle: task.title,
      startedAt: current,
      status: 'running',
      sessionId: sessionId,
    );
    _history.insert(0, record);
    if (_history.length > maxHistoryEntries) {
      _history.removeRange(maxHistoryEntries, _history.length);
    }
    await _save();
    return record;
  }

  Future<void> recordRunFinish(
    String recordId, {
    required String status,
    String? summary,
    DateTime? now,
  }) async {
    await load();
    final current = now ?? DateTime.now();
    final trimmedSummary = summary?.trim();
    final boundedSummary = trimmedSummary != null && trimmedSummary.length > 240
        ? '${trimmedSummary.substring(0, 240)}...'
        : trimmedSummary;

    String? taskId;
    final hIdx = _history.indexWhere((r) => r.id == recordId);
    if (hIdx >= 0) {
      taskId = _history[hIdx].taskId;
      _history[hIdx] = _history[hIdx].copyWith(
        finishedAt: current,
        status: status,
        summary: boundedSummary,
      );
    }
    if (taskId != null) {
      final tIdx = _tasks.indexWhere((t) => t.id == taskId);
      if (tIdx >= 0) {
        _tasks[tIdx] = _tasks[tIdx].copyWith(lastStatus: status);
      }
    }
    await _save();
  }
}
