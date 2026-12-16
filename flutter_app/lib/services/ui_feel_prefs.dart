import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lightweight SharedPreferences-backed store for UI feel settings (haptics,
/// refresh-rate preference, and thermal auto-degradation), kept decoupled from
/// `PreferencesService`.
class UiFeelPrefs extends ChangeNotifier {
  UiFeelPrefs._();

  static final UiFeelPrefs instance = UiFeelPrefs._();

  static const String keyHapticsEnabled = 'clawchat_ui_haptics_enabled';
  static const String keyRefreshRateMode = 'clawchat_ui_refresh_rate_mode';
  static const String keyThermalAutoDegrade = 'clawchat_ui_thermal_auto_degrade';

  static const String refreshRateSystem = 'system';
  static const String refreshRateAuto = 'auto';
  static const String refreshRateMax = 'max';

  bool _loaded = false;
  bool _hapticsEnabled = true;
  String _refreshRateMode = refreshRateAuto;
  bool _thermalAutoDegrade = true;

  bool get isLoaded => _loaded;
  bool get hapticsEnabled => _hapticsEnabled;
  String get refreshRateMode => _refreshRateMode;
  bool get thermalAutoDegrade => _thermalAutoDegrade;

  static String normalizeRefreshRateMode(String? raw) => switch (raw) {
        refreshRateSystem => refreshRateSystem,
        refreshRateMax => refreshRateMax,
        _ => refreshRateAuto,
      };

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    await reload();
  }

  Future<void> reload() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _hapticsEnabled = prefs.getBool(keyHapticsEnabled) ?? true;
      _refreshRateMode = normalizeRefreshRateMode(
        prefs.getString(keyRefreshRateMode),
      );
      _thermalAutoDegrade = prefs.getBool(keyThermalAutoDegrade) ?? true;
    } catch (_) {
      // Safe fallback in host tests without SharedPreferences mock.
    }
    _loaded = true;
    notifyListeners();
  }

  Future<void> setHapticsEnabled(bool value) async {
    if (_hapticsEnabled == value) return;
    _hapticsEnabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(keyHapticsEnabled, value);
    } catch (_) {}
  }

  Future<void> setRefreshRateMode(String mode) async {
    final normalized = normalizeRefreshRateMode(mode);
    if (_refreshRateMode == normalized) return;
    _refreshRateMode = normalized;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(keyRefreshRateMode, normalized);
    } catch (_) {}
  }

  Future<void> setThermalAutoDegrade(bool value) async {
    if (_thermalAutoDegrade == value) return;
    _thermalAutoDegrade = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(keyThermalAutoDegrade, value);
    } catch (_) {}
  }

  @visibleForTesting
  void resetForTesting({
    bool hapticsEnabled = true,
    String refreshRateMode = refreshRateAuto,
    bool thermalAutoDegrade = true,
    bool loaded = false,
  }) {
    _hapticsEnabled = hapticsEnabled;
    _refreshRateMode = normalizeRefreshRateMode(refreshRateMode);
    _thermalAutoDegrade = thermalAutoDegrade;
    _loaded = loaded;
    notifyListeners();
  }
}
