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
    this.silentWhenUnchanged = false,
    this.quietStartHour,
    this.quietEndHour,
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
  final bool silentWhenUnchanged;
  final int? quietStartHour;
  final int? quietEndHour;
  final String? workspaceId;
  final DateTime createdAt;
  final DateTime? lastRunAt;
  final DateTime? nextRunAt;
  final String? lastSessionId;
  final String? lastStatus;

  static const String silentReplyMarker = '[SILENT]';

  bool get hasQuietHours =>
      quietStartHour != null &&
      quietEndHour != null &&
      quietStartHour != quietEndHour;

  String? get quietHoursSummary {
    if (!hasQuietHours) return null;
    final s = quietStartHour!.clamp(0, 23).toString().padLeft(2, '0');
    final e = quietEndHour!.clamp(0, 23).toString().padLeft(2, '0');
    return '$s:00–$e:00';
  }

  /// Returns true when [time] falls inside this task's configured quiet hours.
  /// Supports both same-day ranges (e.g. 13..15) and cross-midnight ranges
  /// (e.g. 23..8).
  bool isInQuietHours(DateTime time) {
    if (!hasQuietHours) return false;
    final start = quietStartHour!.clamp(0, 23);
    final end = quietEndHour!.clamp(0, 23);
    final h = time.hour;
    if (start < end) {
      return h >= start && h < end;
    }
    return h >= start || h < end;
  }

  static bool isSilentReply(String? text) {
    if (text == null) return false;
    return text.trimLeft().toUpperCase().startsWith(silentReplyMarker);
  }

  static String stripSilentMarker(String text) {
    final trimmed = text.trimLeft();
    if (!trimmed.toUpperCase().startsWith(silentReplyMarker)) {
      return text.trim();
    }
    return trimmed
        .substring(silentReplyMarker.length)
        .replaceFirst(RegExp(r'^[\s:：\-—·]+'), '')
        .trim();
  }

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

  /// Computes the next fire time strictly after [after], advancing past
  /// configured quiet hours when [quietStartHour]/[quietEndHour] are active.
  static DateTime computeNextRunOutsideQuietHours(
    ScheduleCadence cadence, {
    required int hour,
    required int minute,
    required DateTime after,
    int? quietStartHour,
    int? quietEndHour,
  }) {
    var candidate = computeNextRun(
      cadence,
      hour: hour,
      minute: minute,
      after: after,
    );
    if (quietStartHour == null ||
        quietEndHour == null ||
        quietStartHour == quietEndHour) {
      return candidate;
    }
    final probe = ScheduledTask(
      id: '',
      title: '',
      prompt: '',
      cadence: cadence,
      hour: hour,
      minute: minute,
      quietStartHour: quietStartHour,
      quietEndHour: quietEndHour,
      createdAt: after,
    );
    if (!probe.isInQuietHours(candidate)) return candidate;
    if (cadence == ScheduleCadence.hourly) {
      // Advance hour-by-hour (at most 24 steps) to the first allowed hour.
      for (var i = 0; i < 24 && probe.isInQuietHours(candidate); i++) {
        candidate = candidate.add(const Duration(hours: 1));
      }
      return candidate;
    }
    // For once/daily/weekdays whose fixed trigger hour falls inside quiet hours,
    // defer to the quiet window end on that day (or next weekday).
    final endH = quietEndHour.clamp(0, 23);
    var deferred = DateTime(
      candidate.year,
      candidate.month,
      candidate.day,
      endH,
      minute.clamp(0, 59),
    );
    if (deferred.isBefore(candidate)) {
      deferred = deferred.add(const Duration(days: 1));
    }
    if (cadence == ScheduleCadence.weekdays) {
      while (deferred.weekday == DateTime.saturday ||
          deferred.weekday == DateTime.sunday) {
        deferred = deferred.add(const Duration(days: 1));
      }
    }
    return deferred;
  }

  ScheduledTask copyWith({
    String? id,
    String? title,
    String? prompt,
    ScheduleCadence? cadence,
    int? hour,
    int? minute,
    bool? enabled,
    bool? silentWhenUnchanged,
    int? quietStartHour,
    int? quietEndHour,
    bool clearQuietHours = false,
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
      silentWhenUnchanged: silentWhenUnchanged ?? this.silentWhenUnchanged,
      quietStartHour: clearQuietHours
          ? null
          : (quietStartHour ?? this.quietStartHour),
      quietEndHour:
          clearQuietHours ? null : (quietEndHour ?? this.quietEndHour),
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
        if (silentWhenUnchanged) 'silent_when_unchanged': true,
        if (hasQuietHours) 'quiet_start_hour': quietStartHour,
        if (hasQuietHours) 'quiet_end_hour': quietEndHour,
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
      silentWhenUnchanged: json['silent_when_unchanged'] == true,
      quietStartHour: (json['quiet_start_hour'] as num?)?.toInt().clamp(0, 23),
      quietEndHour: (json['quiet_end_hour'] as num?)?.toInt().clamp(0, 23),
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
