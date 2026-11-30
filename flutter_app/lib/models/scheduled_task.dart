/// Recurrence cadence for a local [ScheduledTask].
enum ScheduleCadence {
  once,
  hourly,
  daily,
  weekdays;

  String get label => switch (this) {
        ScheduleCadence.once => '单次',
        ScheduleCadence.hourly => '每小时',
        ScheduleCadence.daily => '每天',
        ScheduleCadence.weekdays => '工作日',
      };

  static ScheduleCadence fromString(String? raw) {
    for (final value in ScheduleCadence.values) {
      if (value.name == raw) return value;
    }
    return ScheduleCadence.daily;
  }
}

/// A lightweight local scheduled prompt that runs inside a ClawChat session.
class ScheduledTask {
  const ScheduledTask({
    required this.id,
    required this.title,
    required this.prompt,
    required this.cadence,
    required this.hour,
    required this.minute,
    this.enabled = true,
    this.workspaceId,
    required this.createdAt,
    this.lastRunAt,
    this.nextRunAt,
    this.lastSessionId,
    this.lastStatus,
  });

  final String id;
  final String title;
  final String prompt;
  final ScheduleCadence cadence;
  final int hour;
  final int minute;
  final bool enabled;
  final String? workspaceId;
  final DateTime createdAt;
  final DateTime? lastRunAt;
  final DateTime? nextRunAt;
  final String? lastSessionId;
  final String? lastStatus;

  String get formattedTime {
    final h = hour.clamp(0, 23).toString().padLeft(2, '0');
    final m = minute.clamp(0, 59).toString().padLeft(2, '0');
    return '$h:$m';
  }

  String get scheduleSummary => switch (cadence) {
        ScheduleCadence.hourly =>
          '每小时 :${minute.clamp(0, 59).toString().padLeft(2, '0')}',
        ScheduleCadence.daily => '每天 $formattedTime',
        ScheduleCadence.weekdays => '工作日 $formattedTime',
        ScheduleCadence.once => '单次 $formattedTime',
      };

  /// Computes the next fire time strictly after [after].
  static DateTime computeNextRun(
    ScheduleCadence cadence, {
    required int hour,
    required int minute,
    required DateTime after,
  }) {
    final safeHour = hour.clamp(0, 23);
    final safeMinute = minute.clamp(0, 59);

    switch (cadence) {
      case ScheduleCadence.hourly:
        var candidate = DateTime(
          after.year,
          after.month,
          after.day,
          after.hour,
          safeMinute,
        );
        if (!candidate.isAfter(after)) {
          candidate = candidate.add(const Duration(hours: 1));
        }
        return candidate;

      case ScheduleCadence.once:
      case ScheduleCadence.daily:
        var candidate = DateTime(
          after.year,
          after.month,
          after.day,
          safeHour,
          safeMinute,
        );
        if (!candidate.isAfter(after)) {
          candidate = candidate.add(const Duration(days: 1));
        }
        return candidate;

      case ScheduleCadence.weekdays:
        var candidate = DateTime(
          after.year,
          after.month,
          after.day,
          safeHour,
          safeMinute,
        );
        if (!candidate.isAfter(after)) {
          candidate = candidate.add(const Duration(days: 1));
        }
        while (candidate.weekday == DateTime.saturday ||
            candidate.weekday == DateTime.sunday) {
          candidate = candidate.add(const Duration(days: 1));
        }
        return candidate;
    }
  }

  ScheduledTask copyWith({
    String? id,
    String? title,
    String? prompt,
    ScheduleCadence? cadence,
    int? hour,
    int? minute,
    bool? enabled,
    String? workspaceId,
    bool clearWorkspaceId = false,
    DateTime? createdAt,
    DateTime? lastRunAt,
    DateTime? nextRunAt,
    bool clearNextRunAt = false,
    String? lastSessionId,
    String? lastStatus,
  }) {
    return ScheduledTask(
      id: id ?? this.id,
      title: title ?? this.title,
      prompt: prompt ?? this.prompt,
      cadence: cadence ?? this.cadence,
      hour: hour ?? this.hour,
      minute: minute ?? this.minute,
      enabled: enabled ?? this.enabled,
      workspaceId:
          clearWorkspaceId ? null : (workspaceId ?? this.workspaceId),
      createdAt: createdAt ?? this.createdAt,
      lastRunAt: lastRunAt ?? this.lastRunAt,
      nextRunAt: clearNextRunAt ? null : (nextRunAt ?? this.nextRunAt),
      lastSessionId: lastSessionId ?? this.lastSessionId,
      lastStatus: lastStatus ?? this.lastStatus,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'prompt': prompt,
        'cadence': cadence.name,
        'hour': hour,
        'minute': minute,
        'enabled': enabled,
        if (workspaceId != null) 'workspace_id': workspaceId,
        'created_at': createdAt.toIso8601String(),
        if (lastRunAt != null) 'last_run_at': lastRunAt!.toIso8601String(),
        if (nextRunAt != null) 'next_run_at': nextRunAt!.toIso8601String(),
        if (lastSessionId != null) 'last_session_id': lastSessionId,
        if (lastStatus != null) 'last_status': lastStatus,
      };

  factory ScheduledTask.fromJson(Map<String, dynamic> json) {
    final createdAt =
        DateTime.tryParse(json['created_at']?.toString() ?? '') ??
            DateTime.now();
    return ScheduledTask(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '未命名任务',
      prompt: json['prompt']?.toString() ?? '',
      cadence: ScheduleCadence.fromString(json['cadence']?.toString()),
      hour: (json['hour'] as num?)?.toInt().clamp(0, 23) ?? 9,
      minute: (json['minute'] as num?)?.toInt().clamp(0, 59) ?? 0,
      enabled: json['enabled'] != false,
      workspaceId: json['workspace_id']?.toString(),
      createdAt: createdAt,
      lastRunAt: DateTime.tryParse(json['last_run_at']?.toString() ?? ''),
      nextRunAt: DateTime.tryParse(json['next_run_at']?.toString() ?? ''),
      lastSessionId: json['last_session_id']?.toString(),
      lastStatus: json['last_status']?.toString(),
    );
  }
}

/// Execution history entry for a [ScheduledTask], linking directly back to the
/// chat session where the task ran.
class ScheduleRunRecord {
  const ScheduleRunRecord({
    required this.id,
    required this.taskId,
    required this.taskTitle,
    required this.startedAt,
    this.finishedAt,
    required this.status,
    this.sessionId,
    this.summary,
  });

  final String id;
  final String taskId;
  final String taskTitle;
  final DateTime startedAt;
  final DateTime? finishedAt;

  /// `'running'`, `'ok'`, or `'error'`.
  final String status;
  final String? sessionId;
  final String? summary;

  ScheduleRunRecord copyWith({
    DateTime? finishedAt,
    String? status,
    String? sessionId,
    String? summary,
  }) {
    return ScheduleRunRecord(
      id: id,
      taskId: taskId,
      taskTitle: taskTitle,
      startedAt: startedAt,
      finishedAt: finishedAt ?? this.finishedAt,
      status: status ?? this.status,
      sessionId: sessionId ?? this.sessionId,
      summary: summary ?? this.summary,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'task_id': taskId,
        'task_title': taskTitle,
        'started_at': startedAt.toIso8601String(),
        if (finishedAt != null) 'finished_at': finishedAt!.toIso8601String(),
        'status': status,
        if (sessionId != null) 'session_id': sessionId,
        if (summary != null) 'summary': summary,
      };

  factory ScheduleRunRecord.fromJson(Map<String, dynamic> json) {
    return ScheduleRunRecord(
      id: json['id']?.toString() ?? '',
      taskId: json['task_id']?.toString() ?? '',
      taskTitle: json['task_title']?.toString() ?? '定时任务',
      startedAt: DateTime.tryParse(json['started_at']?.toString() ?? '') ??
          DateTime.now(),
      finishedAt: DateTime.tryParse(json['finished_at']?.toString() ?? ''),
      status: json['status']?.toString() ?? 'ok',
      sessionId: json['session_id']?.toString(),
      summary: json['summary']?.toString(),
    );
  }
}
