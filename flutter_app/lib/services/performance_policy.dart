import 'package:flutter/foundation.dart';

/// Coarse hardware capability tier used to tune visual effects and frame
/// budgets without requiring per-device allowlists.
enum DeviceTier {
  low,
  medium,
  high,
}

/// User-selected display refresh-rate strategy matching Android
/// `DevicePerformanceHelper` (`system` / `auto` / `max`).
enum RefreshRateMode {
  system,
  auto,
  max;

  String get storageKey => name;

  static RefreshRateMode fromStorageKey(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'auto':
        return RefreshRateMode.auto;
      case 'max':
        return RefreshRateMode.max;
      case 'system':
      default:
        return RefreshRateMode.system;
    }
  }
}

/// Normalized device thermal state mapped from Android
/// `PowerManager.THERMAL_STATUS_*` constants.
enum ThermalLevel {
  none,
  light,
  moderate,
  severe,
  critical;

  /// Maps Android `PowerManager.getCurrentThermalStatus()` integers (`0..6`).
  static ThermalLevel fromAndroidStatus(int status) {
    if (status <= 0) return ThermalLevel.none;
    if (status == 1) return ThermalLevel.light;
    if (status == 2) return ThermalLevel.moderate;
    if (status == 3) return ThermalLevel.severe;
    return ThermalLevel.critical;
  }
}

/// Immutable snapshot of current performance inputs and derived UI degradation
/// flags.
@immutable
final class PerformancePolicySnapshot {
  const PerformancePolicySnapshot({
    required this.deviceTier,
    required this.refreshRateMode,
    required this.thermalLevel,
    required this.thermalAutoDegradeEnabled,
    required this.isBatterySaver,
    required this.reduceMotion,
  });

  final DeviceTier deviceTier;
  final RefreshRateMode refreshRateMode;
  final ThermalLevel thermalLevel;
  final bool thermalAutoDegradeEnabled;
  final bool isBatterySaver;
  final bool reduceMotion;

  /// True when thermal auto-degrade is enabled and thermal pressure is at
  /// least [ThermalLevel.moderate].
  bool get isThermallyThrottled =>
      thermalAutoDegradeEnabled &&
      thermalLevel.index >= ThermalLevel.moderate.index;

  /// True when thermal pressure is severe or critical and auto-degrade is on.
  bool get isSeverelyThrottled =>
      thermalAutoDegradeEnabled &&
      thermalLevel.index >= ThermalLevel.severe.index;

  /// Whether backdrop/glass blur effects should be enabled.
  bool get enableBlur =>
      deviceTier != DeviceTier.low && !isThermallyThrottled && !isBatterySaver;

  /// Whether non-essential rich UI transitions and spring animations should run.
  bool get enableRichAnimations =>
      !reduceMotion &&
      deviceTier != DeviceTier.low &&
      !isThermallyThrottled &&
      !isBatterySaver;

  /// Whether animated shimmer placeholders should animate.
  bool get enableShimmer =>
      !reduceMotion &&
      deviceTier != DeviceTier.low &&
      !isThermallyThrottled &&
      !isBatterySaver;

  /// Whether multi-layer elevated shadows should be rendered.
  bool get enableHeavyShadows =>
      deviceTier != DeviceTier.low && !isSeverelyThrottled && !isBatterySaver;

  /// Whether lightweight visual degradation is active for any reason.
  bool get isLightweightMode =>
      !enableBlur || !enableRichAnimations || !enableShimmer;

  /// Effective refresh-rate mode after thermal / battery-saver clamping.
  RefreshRateMode get effectiveRefreshRateMode {
    if (isBatterySaver || isSeverelyThrottled) {
      return RefreshRateMode.system;
    }
    if (isThermallyThrottled && refreshRateMode == RefreshRateMode.max) {
      return RefreshRateMode.auto;
    }
    if (deviceTier == DeviceTier.low && refreshRateMode == RefreshRateMode.max) {
      return RefreshRateMode.auto;
    }
    return refreshRateMode;
  }

  /// Suggested streaming text flush cadence tailored to device tier and
  /// thermal pressure.
  Duration get streamFlushInterval {
    if (deviceTier == DeviceTier.low || isSeverelyThrottled || isBatterySaver) {
      return const Duration(milliseconds: 50);
    }
    if (deviceTier == DeviceTier.medium || isThermallyThrottled) {
      return const Duration(milliseconds: 32);
    }
    return const Duration(milliseconds: 16);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PerformancePolicySnapshot &&
          deviceTier == other.deviceTier &&
          refreshRateMode == other.refreshRateMode &&
          thermalLevel == other.thermalLevel &&
          thermalAutoDegradeEnabled == other.thermalAutoDegradeEnabled &&
          isBatterySaver == other.isBatterySaver &&
          reduceMotion == other.reduceMotion;

  @override
  int get hashCode => Object.hash(
        deviceTier,
        refreshRateMode,
        thermalLevel,
        thermalAutoDegradeEnabled,
        isBatterySaver,
        reduceMotion,
      );
}

/// Observable runtime performance policy governing device-tier classification,
/// refresh-rate mode clamping, and thermal lightweight degradation flags for
/// blur, animations, and shimmer.
class PerformancePolicy extends ChangeNotifier {
  PerformancePolicy({
    DeviceTier deviceTier = DeviceTier.medium,
    RefreshRateMode refreshRateMode = RefreshRateMode.auto,
    ThermalLevel thermalLevel = ThermalLevel.none,
    bool thermalAutoDegradeEnabled = true,
    bool isBatterySaver = false,
    bool reduceMotion = false,
  })  : _deviceTier = deviceTier,
        _refreshRateMode = refreshRateMode,
        _thermalLevel = thermalLevel,
        _thermalAutoDegradeEnabled = thermalAutoDegradeEnabled,
        _isBatterySaver = isBatterySaver,
        _reduceMotion = reduceMotion;

  static final PerformancePolicy instance = PerformancePolicy();

  DeviceTier _deviceTier;
  RefreshRateMode _refreshRateMode;
  ThermalLevel _thermalLevel;
  bool _thermalAutoDegradeEnabled;
  bool _isBatterySaver;
  bool _reduceMotion;

  DeviceTier get deviceTier => _deviceTier;
  RefreshRateMode get refreshRateMode => _refreshRateMode;
  ThermalLevel get thermalLevel => _thermalLevel;
  bool get thermalAutoDegradeEnabled => _thermalAutoDegradeEnabled;
  bool get isBatterySaver => _isBatterySaver;
  bool get reduceMotion => _reduceMotion;

  PerformancePolicySnapshot get snapshot => PerformancePolicySnapshot(
        deviceTier: _deviceTier,
        refreshRateMode: _refreshRateMode,
        thermalLevel: _thermalLevel,
        thermalAutoDegradeEnabled: _thermalAutoDegradeEnabled,
        isBatterySaver: _isBatterySaver,
        reduceMotion: _reduceMotion,
      );

  bool get enableBlur => snapshot.enableBlur;
  bool get enableRichAnimations => snapshot.enableRichAnimations;
  bool get enableShimmer => snapshot.enableShimmer;
  bool get enableHeavyShadows => snapshot.enableHeavyShadows;
  bool get isLightweightMode => snapshot.isLightweightMode;
  RefreshRateMode get effectiveRefreshRateMode =>
      snapshot.effectiveRefreshRateMode;
  Duration get streamFlushInterval => snapshot.streamFlushInterval;

  /// Pure hardware classifier mapping RAM, CPU core count, and optional
  /// Android API level into a [DeviceTier].
  static DeviceTier classifyDeviceTier({
    required int totalRamMb,
    required int cpuCores,
    int? androidSdkInt,
  }) {
    if (totalRamMb <= 4096 || cpuCores <= 4) {
      return DeviceTier.low;
    }
    if (totalRamMb >= 8192 &&
        cpuCores >= 8 &&
        (androidSdkInt == null || androidSdkInt >= 31)) {
      return DeviceTier.high;
    }
    return DeviceTier.medium;
  }

  /// Updates [deviceTier] from probed hardware metrics.
  void updateDeviceHardware({
    required int totalRamMb,
    required int cpuCores,
    int? androidSdkInt,
  }) {
    setDeviceTier(
      classifyDeviceTier(
        totalRamMb: totalRamMb,
        cpuCores: cpuCores,
        androidSdkInt: androidSdkInt,
      ),
    );
  }

  void setDeviceTier(DeviceTier tier) {
    if (_deviceTier == tier) return;
    _deviceTier = tier;
    notifyListeners();
  }

  void setRefreshRateMode(RefreshRateMode mode) {
    if (_refreshRateMode == mode) return;
    _refreshRateMode = mode;
    notifyListeners();
  }

  void setThermalLevel(ThermalLevel level) {
    if (_thermalLevel == level) return;
    _thermalLevel = level;
    notifyListeners();
  }

  void updateAndroidThermalStatus(int status) {
    setThermalLevel(ThermalLevel.fromAndroidStatus(status));
  }

  void setThermalAutoDegradeEnabled(bool enabled) {
    if (_thermalAutoDegradeEnabled == enabled) return;
    _thermalAutoDegradeEnabled = enabled;
    notifyListeners();
  }

  void setBatterySaver(bool enabled) {
    if (_isBatterySaver == enabled) return;
    _isBatterySaver = enabled;
    notifyListeners();
  }

  void setReduceMotion(bool enabled) {
    if (_reduceMotion == enabled) return;
    _reduceMotion = enabled;
    notifyListeners();
  }

  @visibleForTesting
  void resetForTesting() {
    _deviceTier = DeviceTier.medium;
    _refreshRateMode = RefreshRateMode.auto;
    _thermalLevel = ThermalLevel.none;
    _thermalAutoDegradeEnabled = true;
    _isBatterySaver = false;
    _reduceMotion = false;
    notifyListeners();
  }
}
