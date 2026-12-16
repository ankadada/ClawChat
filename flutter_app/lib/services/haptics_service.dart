import 'package:flutter/foundation.dart';

import 'native_feel_and_live_bridge.dart';
import 'ui_feel_prefs.dart';

enum AppHapticPattern {
  tap('tap'),
  streamTick('streamTick'),
  toolStep('toolStep'),
  threshold('threshold'),
  done('done'),
  error('error');

  const AppHapticPattern(this.wireName);

  final String wireName;
}

/// Hardware-aware haptics facade coordinating [UiFeelPrefs] and
/// [NativeFeelAndLiveBridge].
class HapticsService {
  HapticsService({
    UiFeelPrefs? prefs,
    DateTime Function()? clock,
  })  : _prefs = prefs ?? UiFeelPrefs.instance,
        _clock = clock ?? DateTime.now;

  static final HapticsService instance = HapticsService();

  static const Duration composedStreamThrottle = Duration(milliseconds: 55);
  static const Duration tunedStreamThrottle = Duration(milliseconds: 70);
  static const Duration amplitudeStreamThrottle = Duration(milliseconds: 220);

  final UiFeelPrefs _prefs;
  final DateTime Function() _clock;
  HapticCapabilities? _capabilities;
  DateTime? _lastStreamTickAt;

  HapticCapabilities? get cachedCapabilities => _capabilities;

  Future<HapticCapabilities?> loadCapabilities({bool forceRefresh = false}) async {
    if (!forceRefresh && _capabilities != null) return _capabilities;
    final caps = await NativeFeelAndLiveBridge.getHapticCapabilities();
    if (caps != null) {
      _capabilities = caps;
    }
    return _capabilities;
  }

  /// Evaluates whether a pattern should be sent across the platform channel,
  /// avoiding unnecessary bridge calls when disabled or downgraded on rotor
  /// hardware.
  bool shouldDispatch(AppHapticPattern pattern) {
    if (!_prefs.hapticsEnabled) return false;
    final caps = _capabilities;
    if (caps != null && !caps.hasVibrator) return false;
    if (pattern == AppHapticPattern.streamTick) {
      final tier = caps?.tier;
      if (tier == HapticTier.basic) return false;
      final minGap = switch (tier) {
        HapticTier.amplitude => amplitudeStreamThrottle,
        HapticTier.tuned => tunedStreamThrottle,
        _ => composedStreamThrottle,
      };
      final now = _clock();
      final prev = _lastStreamTickAt;
      if (prev != null && now.difference(prev) < minGap) {
        return false;
      }
      _lastStreamTickAt = now;
    }
    return true;
  }

  Future<bool> play(AppHapticPattern pattern) async {
    if (!shouldDispatch(pattern)) return false;
    return NativeFeelAndLiveBridge.performHaptic(pattern.wireName);
  }

  Future<bool> tap() => play(AppHapticPattern.tap);
  Future<bool> streamTick() => play(AppHapticPattern.streamTick);
  Future<bool> toolStep() => play(AppHapticPattern.toolStep);
  Future<bool> threshold() => play(AppHapticPattern.threshold);
  Future<bool> done() => play(AppHapticPattern.done);
  Future<bool> error() => play(AppHapticPattern.error);

  @visibleForTesting
  void setCapabilitiesForTesting(HapticCapabilities? caps) {
    _capabilities = caps;
    _lastStreamTickAt = null;
  }

  @visibleForTesting
  void resetForTesting() {
    _capabilities = null;
    _lastStreamTickAt = null;
  }
}
