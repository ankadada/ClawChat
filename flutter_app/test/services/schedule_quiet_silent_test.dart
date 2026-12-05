import 'dart:io';

import 'package:clawchat/models/scheduled_task.dart';
import 'package:clawchat/services/schedule_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ScheduledTask quiet hours & silent skip', () {
    test('isInQuietHours handles both cross-midnight and same-day ranges', () {
      final overnight = ScheduledTask(
        id: 't1',
        title: '夜间巡检',
        prompt: '检查日程',
        cadence: ScheduleCadence.hourly,
        hour: 0,
        minute: 15,
        quietStartHour: 23,
        quietEndHour: 8,
        createdAt: DateTime(2026, 12, 1),
      );
      expect(overnight.hasQuietHours, isTrue);
      expect(overnight.quietHoursSummary, '23:00–08:00');
      expect(overnight.isInQuietHours(DateTime(2026, 12, 5, 22, 59)), isFalse);
      expect(overnight.isInQuietHours(DateTime(2026, 12, 5, 23, 0)), isTrue);
      expect(overnight.isInQuietHours(DateTime(2026, 12, 6, 3, 30)), isTrue);
      expect(overnight.isInQuietHours(DateTime(2026, 12, 6, 7, 59)), isTrue);
      expect(overnight.isInQuietHours(DateTime(2026, 12, 6, 8, 0)), isFalse);

      final midday = overnight.copyWith(quietStartHour: 12, quietEndHour: 14);
      expect(midday.isInQuietHours(DateTime(2026, 12, 5, 11, 59)), isFalse);
      expect(midday.isInQuietHours(DateTime(2026, 12, 5, 13, 0)), isTrue);
      expect(midday.isInQuietHours(DateTime(2026, 12, 5, 14, 0)), isFalse);
    });

    test('computeNextRunOutsideQuietHours advances hourly task past quiet window', () {
      final next = ScheduledTask.computeNextRunOutsideQuietHours(
        ScheduleCadence.hourly,
        hour: 0,
        minute: 10,
        after: DateTime(2026, 12, 5, 23, 5),
        quietStartHour: 23,
        quietEndHour: 8,
      );
      expect(next, DateTime(2026, 12, 6, 8, 10));
    });

    test('computeNextRunOutsideQuietHours defers cross-midnight daily task to next morning, never early same day', () {
      final next = ScheduledTask.computeNextRunOutsideQuietHours(
        ScheduleCadence.daily,
        hour: 23,
        minute: 30,
        after: DateTime(2026, 12, 5, 6, 0),
        quietStartHour: 23,
        quietEndHour: 8,
      );
      expect(next, DateTime(2026, 12, 6, 8, 30));
    });

    test('silent reply marker detection and stripping work cleanly', () {
      expect(ScheduledTask.isSilentReply('[SILENT] 无重要变化'), isTrue);
      expect(ScheduledTask.isSilentReply('  [silent]：一切正常'), isTrue);
      expect(ScheduledTask.isSilentReply('今天有 2 个重要会议'), isFalse);
      expect(ScheduledTask.stripSilentMarker('[SILENT]：无重要变化'), '无重要变化');
      expect(ScheduledTask.stripSilentMarker('[SILENT]'), '');
    });

    test('ScheduleService persists quiet/silent fields and defers tasks inside quiet hours', () async {
      final dir = Directory.systemTemp.createTempSync('clawchat_sched_quiet_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final svc = ScheduleService(storageDirProvider: () async => dir);
      final task = ScheduledTask(
        id: 'task-q1',
        title: '每小时巡检',
        prompt: '检查未读通知',
        cadence: ScheduleCadence.hourly,
        hour: 0,
        minute: 0,
        silentWhenUnchanged: true,
        quietStartHour: 23,
        quietEndHour: 8,
        createdAt: DateTime(2026, 12, 5, 20, 0),
        nextRunAt: DateTime(2026, 12, 5, 23, 0),
      );
      await svc.upsertTask(task, now: DateTime(2026, 12, 5, 22, 0));
      // upsertTask must recompute an incoming nextRunAt that falls inside quiet hours.
      expect(svc.tasks.single.nextRunAt, DateTime(2026, 12, 6, 8, 0));

      final deferred = await svc.deferTaskPastQuietHours(
        'task-q1',
        DateTime(2026, 12, 5, 23, 0),
      );
      expect(deferred, isNotNull);
      expect(deferred!.nextRunAt, DateTime(2026, 12, 6, 8, 0));

      // Reload from disk to verify JSON round-trip & backward compatibility.
      final reloaded = ScheduleService(storageDirProvider: () async => dir);
      await reloaded.load();
      expect(reloaded.tasks.single.silentWhenUnchanged, isTrue);
      expect(reloaded.tasks.single.quietStartHour, 23);
      expect(reloaded.tasks.single.quietEndHour, 8);
    });
  });
}
