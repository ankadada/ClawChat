import 'package:flutter/services.dart';

import '../constants.dart';

/// Detected Android vibrator capability tier.
enum HapticTier {
  composed,
  tuned,
  amplitude,
  basic;

  static HapticTier fromWire(String? raw) => switch (raw?.toLowerCase()) {
        'composed' => HapticTier.composed,
        'tuned' => HapticTier.tuned,
        'amplitude' => HapticTier.amplitude,
        _ => HapticTier.basic,
      };

  String get displayLabel => switch (this) {
        HapticTier.composed => '线性马达 · 复合原语',
        HapticTier.tuned => '线性马达 · 预设触感',
        HapticTier.amplitude => '振幅马达 · 波形控制',
        HapticTier.basic => '基础转子马达',
      };

  String get detailDescription => switch (this) {
        HapticTier.composed => 'Android 12+ 精细触觉原语，支持轻盈流式微震与分层反馈',
        HapticTier.tuned => '支持系统预设细腻触感，已开启节流流式反馈',
        HapticTier.amplitude => '支持振幅控制，连续流式触感已自动降频防发闷',
        HapticTier.basic => '已自动关闭连续流式微震，仅保留关键操作与完成/异常脉冲',
      };
}

class HapticCapabilities {
  const HapticCapabilities({
    required this.tier,
    required this.hasVibrator,
    required this.sdkInt,
    required this.supportsPrimitives,
    required this.supportsPredefinedEffects,
    required this.hasAmplitudeControl,
  });

  final HapticTier tier;
  final bool hasVibrator;
  final int sdkInt;
  final bool supportsPrimitives;
  final bool supportsPredefinedEffects;
  final bool hasAmplitudeControl;

  factory HapticCapabilities.fromMap(Map<Object?, Object?> map) {
    return HapticCapabilities(
      tier: HapticTier.fromWire(map['tier'] as String?),
      hasVibrator: map['hasVibrator'] == true,
      sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 0,
      supportsPrimitives: map['supportsPrimitives'] == true,
      supportsPredefinedEffects: map['supportsPredefinedEffects'] == true,
      hasAmplitudeControl: map['hasAmplitudeControl'] == true,
    );
  }
}

class NotificationChannelDiagnostic {
  const NotificationChannelDiagnostic({
    required this.key,
    required this.id,
    required this.name,
    required this.enabled,
    required this.importance,
    required this.isHighImportance,
  });

  final String key;
  final String id;
  final String name;
  final bool enabled;
  final int importance;
  final bool isHighImportance;

  factory NotificationChannelDiagnostic.fromMap(Map<Object?, Object?> map) {
    return NotificationChannelDiagnostic(
      key: (map['key'] as String?) ?? 'status',
      id: (map['id'] as String?) ?? '',
      name: (map['name'] as String?) ?? '',
      enabled: map['enabled'] == true,
      importance: (map['importance'] as num?)?.toInt() ?? 0,
      isHighImportance: map['isHighImportance'] == true,
    );
  }
}

class NotificationDiagnosticsReport {
  const NotificationDiagnosticsReport({
    required this.granted,
    required this.notificationsEnabled,
    required this.canScheduleExactAlarms,
    required this.sdkInt,
    required this.manufacturer,
    required this.isHyperOs,
    required this.hyperOsVersion,
    required this.android16Supported,
    required this.promotedLiveUpdatesAllowed,
    required this.oemGuideType,
    required this.oemGuideSummary,
    required this.overallReady,
    required this.channels,
  });

  final bool granted;
  final bool notificationsEnabled;
  final bool canScheduleExactAlarms;
  final int sdkInt;
  final String manufacturer;
  final bool isHyperOs;
  final String hyperOsVersion;
  final bool android16Supported;
  final bool promotedLiveUpdatesAllowed;
  final String oemGuideType;
  final String oemGuideSummary;
  final bool overallReady;
  final List<NotificationChannelDiagnostic> channels;

  factory NotificationDiagnosticsReport.fromMap(Map<Object?, Object?> map) {
    final rawChannels = (map['channels'] as List<Object?>?) ?? const [];
    final parsedChannels = <NotificationChannelDiagnostic>[];
    for (final entry in rawChannels) {
      if (entry is Map<Object?, Object?>) {
        parsedChannels.add(NotificationChannelDiagnostic.fromMap(entry));
      }
    }
    return NotificationDiagnosticsReport(
      granted: map['granted'] == true,
      notificationsEnabled: map['notificationsEnabled'] == true,
      canScheduleExactAlarms: map['canScheduleExactAlarms'] == true,
      sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 0,
      manufacturer: (map['manufacturer'] as String?) ?? '',
      isHyperOs: map['isHyperOs'] == true,
      hyperOsVersion: (map['hyperOsVersion'] as String?) ?? '',
      android16Supported: map['android16Supported'] == true,
      promotedLiveUpdatesAllowed: map['promotedLiveUpdatesAllowed'] == true,
      oemGuideType: (map['oemGuideType'] as String?) ?? 'standard',
      oemGuideSummary: (map['oemGuideSummary'] as String?) ?? '',
      overallReady: map['overallReady'] == true,
      channels: parsedChannels,
    );
  }
}

class TestNotificationResult {
  const TestNotificationResult({
    required this.sent,
    required this.channelId,
    required this.reason,
  });

  final bool sent;
  final String channelId;
  final String reason;

  factory TestNotificationResult.fromMap(Map<Object?, Object?> map) {
    return TestNotificationResult(
      sent: map['sent'] == true,
      channelId: (map['channelId'] as String?) ?? '',
      reason: (map['reason'] as String?) ?? '',
    );
  }
}

class DevicePerformanceStatus {
  const DevicePerformanceStatus({
    required this.thermalStatus,
    required this.thermalLevel,
    required this.shouldDegradeVisuals,
    required this.shouldThrottleAnimations,
    required this.refreshRateMode,
    required this.currentRefreshRate,
    required this.maxSupportedRefreshRate,
    required this.isPowerSaveMode,
  });

  final int thermalStatus;
  final String thermalLevel;
  final bool shouldDegradeVisuals;
  final bool shouldThrottleAnimations;
  final String refreshRateMode;
  final double currentRefreshRate;
  final double maxSupportedRefreshRate;
  final bool isPowerSaveMode;

  String get thermalLabel => switch (thermalLevel) {
        'none' => '温度正常',
        'light' => '轻微温热',
        'moderate' => '中度发热（建议轻量渲染）',
        'severe' => '明显发热（建议降低动效）',
        'critical' || 'emergency' || 'shutdown' => '高温保护中',
        _ => '未知',
      };

  factory DevicePerformanceStatus.fromMap(Map<Object?, Object?> map) {
    return DevicePerformanceStatus(
      thermalStatus: (map['thermalStatus'] as num?)?.toInt() ?? 0,
      thermalLevel: (map['thermalLevel'] as String?) ?? 'none',
      shouldDegradeVisuals: map['shouldDegradeVisuals'] == true,
      shouldThrottleAnimations: map['shouldThrottleAnimations'] == true,
      refreshRateMode: (map['refreshRateMode'] as String?) ?? 'auto',
      currentRefreshRate: (map['currentRefreshRate'] as num?)?.toDouble() ?? 60,
      maxSupportedRefreshRate:
          (map['maxSupportedRefreshRate'] as num?)?.toDouble() ?? 60,
      isPowerSaveMode: map['isPowerSaveMode'] == true,
    );
  }
}

/// Platform channel bridge for Android Live Updates diagnostics, 4-tier
/// hardware haptics, and device thermal/refresh-rate controls.
class NativeFeelAndLiveBridge {
  static const MethodChannel _channel = MethodChannel(AppConstants.channelName);

  static Future<NotificationDiagnosticsReport?> getNotificationDiagnostics() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getNotificationDiagnostics',
      );
      if (raw == null) return null;
      return NotificationDiagnosticsReport.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<TestNotificationResult> sendTestNotification({
    String channelKey = 'completion',
  }) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'sendTestNotification',
        {'channelKey': channelKey},
      );
      if (raw == null) {
        return const TestNotificationResult(
          sent: false,
          channelId: '',
          reason: '平台未返回结果',
        );
      }
      return TestNotificationResult.fromMap(raw);
    } catch (_) {
      return const TestNotificationResult(
        sent: false,
        channelId: '',
        reason: '当前环境不支持发送原生测试通知',
      );
    }
  }

  static Future<bool> openNotificationChannelSettings(String channelId) async {
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openNotificationChannelSettings',
        {'channelId': channelId},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<HapticCapabilities?> getHapticCapabilities() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getHapticCapabilities',
      );
      if (raw == null) return null;
      return HapticCapabilities.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> performHaptic(String pattern) async {
    try {
      final ok = await _channel.invokeMethod<bool>(
        'performHaptic',
        {'pattern': pattern},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<DevicePerformanceStatus?> getDevicePerformanceStatus() async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getDevicePerformanceStatus',
      );
      if (raw == null) return null;
      return DevicePerformanceStatus.fromMap(raw);
    } catch (_) {
      return null;
    }
  }

  static Future<DevicePerformanceStatus?> setRefreshRateMode(String mode) async {
    try {
      final raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'setRefreshRateMode',
        {'mode': mode},
      );
      if (raw == null) return null;
      return DevicePerformanceStatus.fromMap(raw);
    } catch (_) {
      return null;
    }
  }
}
