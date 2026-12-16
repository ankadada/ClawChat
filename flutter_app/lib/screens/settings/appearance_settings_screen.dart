import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../providers/chat_provider.dart';
import '../../services/haptics_service.dart';
import '../../services/native_feel_and_live_bridge.dart';
import '../../services/performance_policy.dart';
import '../../services/preferences_service.dart';
import '../../services/ui_feel_prefs.dart';
import 'settings_shared_widgets.dart';

// ── Level 2: Appearance & Typography ─────────────────────────────────────────

class AppearanceSettingsScreen extends StatefulWidget {
  const AppearanceSettingsScreen({super.key});

  @override
  State<AppearanceSettingsScreen> createState() =>
      _AppearanceSettingsScreenState();
}

class _AppearanceSettingsScreenState extends State<AppearanceSettingsScreen> {
  final UiFeelPrefs _feelPrefs = UiFeelPrefs.instance;
  HapticCapabilities? _hapticCaps;
  DevicePerformanceStatus? _perfStatus;

  @override
  void initState() {
    super.initState();
    _feelPrefs.addListener(_onFeelPrefsChanged);
    _loadDeviceFeelInfo();
  }

  @override
  void dispose() {
    _feelPrefs.removeListener(_onFeelPrefsChanged);
    super.dispose();
  }

  void _onFeelPrefsChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadDeviceFeelInfo() async {
    await _feelPrefs.ensureLoaded();
    final results = await Future.wait<Object?>([
      HapticsService.instance.loadCapabilities(),
      NativeFeelAndLiveBridge.getDevicePerformanceStatus(),
    ]);
    if (!mounted) return;
    setState(() {
      _hapticCaps = results[0] as HapticCapabilities?;
      _perfStatus = results[1] as DevicePerformanceStatus?;
    });
  }

  Future<void> _updateRefreshRateMode(String mode) async {
    await _feelPrefs.setRefreshRateMode(mode);
    final policy = PerformancePolicy.instance;
    policy.setRefreshRateMode(RefreshRateMode.fromStorageKey(mode));
    final effective = policy.snapshot.effectiveRefreshRateMode.storageKey;
    final updated = await NativeFeelAndLiveBridge.setRefreshRateMode(effective);
    if (!mounted) return;
    if (updated != null) {
      policy.updateAndroidThermalStatus(updated.thermalStatus);
      policy.setBatterySaver(updated.isPowerSaveMode);
      setState(() => _perfStatus = updated);
    }
  }

  Future<void> _updateThermalAutoDegrade(bool enabled) async {
    await _feelPrefs.setThermalAutoDegrade(enabled);
    final policy = PerformancePolicy.instance;
    policy.setThermalAutoDegradeEnabled(enabled);
    final effective = policy.snapshot.effectiveRefreshRateMode.storageKey;
    final updated = await NativeFeelAndLiveBridge.setRefreshRateMode(effective);
    if (!mounted) return;
    if (updated != null) {
      policy.updateAndroidThermalStatus(updated.thermalStatus);
      policy.setBatterySaver(updated.isPowerSaveMode);
      setState(() => _perfStatus = updated);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Consumer<ChatProvider>(
      builder: (context, provider, _) {
        final prefs = provider.prefs;
        final scalePct = (prefs.fontScale.clamp(0.85, 1.30) * 100).round();

        return Scaffold(
          appBar: AppBar(title: const Text('外观与显示')),
          body: centeredSubpageBody(
            children: [
              const SettingsSectionHeader('主题与配色'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.palette_outlined,
                            size: 20,
                            color: cs.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '主题外观',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyLarge
                                  ?.copyWith(fontWeight: FontWeight.w500),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            textStyle: const TextStyle(fontSize: 13),
                          ),
                          segments: const [
                            ButtonSegment(
                              value: 'system',
                              label: Text('自动'),
                            ),
                            ButtonSegment(
                              value: 'light',
                              label: Text('浅色'),
                            ),
                            ButtonSegment(
                              value: 'dark',
                              label: Text('深色'),
                            ),
                          ],
                          selected: {prefs.themeMode},
                          onSelectionChanged: (selection) {
                            final mode = selection.first;
                            setState(() => prefs.themeMode = mode);
                            themeNotifier.value = switch (mode) {
                              'light' => ThemeMode.light,
                              'dark' => ThemeMode.dark,
                              _ => ThemeMode.system,
                            };
                          },
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        '配色方案',
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w500,
                              color: cs.onSurfaceVariant,
                            ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<String>(
                          key: const ValueKey('settings-theme-accent-segmented'),
                          showSelectedIcon: false,
                          style: SegmentedButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 8,
                            ),
                            textStyle: const TextStyle(fontSize: 13),
                          ),
                          segments: const [
                            ButtonSegment(
                              value: PreferencesService.themeAccentMistBlue,
                              label: Text('雾蓝'),
                            ),
                            ButtonSegment(
                              value: PreferencesService.themeAccentGraphite,
                              label: Text('石墨'),
                            ),
                          ],
                          selected: {prefs.themeAccent},
                          onSelectionChanged: (selection) {
                            final accent = selection.first;
                            setState(() => prefs.themeAccent = accent);
                            themeAccentNotifier.value = accent;
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('字体与排版'),
              Card(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.text_fields_rounded, size: 20),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              '字体缩放',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyLarge
                                  ?.copyWith(fontWeight: FontWeight.w500),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: cs.primary.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '$scalePct%',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          const Text(
                            'A-',
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.mutedText,
                            ),
                          ),
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                overlayShape: const RoundSliderOverlayShape(
                                  overlayRadius: 16,
                                ),
                              ),
                              child: Slider(
                                min: 0.85,
                                max: 1.30,
                                divisions: 9,
                                value: prefs.fontScale.clamp(0.85, 1.30),
                                onChanged: (v) {
                                  setState(() => prefs.fontScale = v);
                                  fontScaleNotifier.value = v;
                                },
                              ),
                            ),
                          ),
                          const Text(
                            'A+',
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: AppColors.mutedText,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainer,
                          borderRadius: BorderRadius.circular(AppRadii.s),
                        ),
                        child: Text(
                          '预览效果：ClawChat 正文与列表排版清晰易读。',
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('触觉反馈'),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SwitchListTile(
                      key: const ValueKey('settings-haptics-enabled-switch'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      secondary: Icon(
                        Icons.vibration_rounded,
                        size: 20,
                        color: _feelPrefs.hapticsEnabled ? cs.primary : null,
                      ),
                      title: const Text('交互与任务状态震动'),
                      subtitle: Text(
                        _hapticCaps == null
                            ? '按硬件马达档位自动匹配触感，静音/勿扰下自动收敛'
                            : (_hapticCaps!.hasVibrator
                                ? '${_hapticCaps!.tier.displayLabel} · ${_hapticCaps!.tier.detailDescription}'
                                : '未检测到可用震动马达'),
                      ),
                      value: _feelPrefs.hapticsEnabled,
                      onChanged: (enabled) async {
                        await _feelPrefs.setHapticsEnabled(enabled);
                        if (enabled) {
                          await HapticsService.instance.tap();
                        }
                      },
                    ),
                    if (_hapticCaps != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: Row(
                          children: [
                            Container(
                              key: const ValueKey('settings-haptic-tier-badge'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: cs.primary.withValues(alpha: 0.10),
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                _hapticCaps!.hasVibrator
                                    ? '马达档位：${_hapticCaps!.tier.name.toUpperCase()}'
                                    : '无震动马达',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: cs.primary,
                                ),
                              ),
                            ),
                            const Spacer(),
                            TextButton.icon(
                              key: const ValueKey('settings-haptics-test-button'),
                              onPressed: _feelPrefs.hapticsEnabled
                                  ? () => HapticsService.instance.done()
                                  : null,
                              icon: const Icon(Icons.touch_app_outlined, size: 16),
                              label: const Text('试震'),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              const SettingsSectionHeader('高刷与温控性能'),
              Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.speed_rounded,
                                size: 20,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  '屏幕刷新率策略',
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyLarge
                                      ?.copyWith(fontWeight: FontWeight.w500),
                                ),
                              ),
                              if (_perfStatus != null)
                                Text(
                                  '${_perfStatus!.currentRefreshRate.round()}Hz / 最高 ${_perfStatus!.maxSupportedRefreshRate.round()}Hz',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: SegmentedButton<String>(
                              key: const ValueKey(
                                  'settings-refresh-rate-segmented'),
                              showSelectedIcon: false,
                              style: SegmentedButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 8,
                                ),
                                textStyle: const TextStyle(fontSize: 13),
                              ),
                              segments: const [
                                ButtonSegment(
                                  value: UiFeelPrefs.refreshRateSystem,
                                  label: Text('系统默认'),
                                ),
                                ButtonSegment(
                                  value: UiFeelPrefs.refreshRateAuto,
                                  label: Text('智能高刷'),
                                ),
                                ButtonSegment(
                                  value: UiFeelPrefs.refreshRateMax,
                                  label: Text('最高刷新率'),
                                ),
                              ],
                              selected: {_feelPrefs.refreshRateMode},
                              onSelectionChanged: (selection) =>
                                  _updateRefreshRateMode(selection.first),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Divider(),
                    SwitchListTile(
                      key: const ValueKey('settings-thermal-degrade-switch'),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 4,
                      ),
                      secondary: Icon(
                        Icons.thermostat_outlined,
                        size: 20,
                        color: _perfStatus?.shouldDegradeVisuals == true
                            ? AppColors.statusAmber
                            : null,
                      ),
                      title: const Text('发热时自动降低动效与刷新率'),
                      subtitle: Text(
                        _perfStatus == null
                            ? '中度及以上发热时自动收敛动画与高刷开销，保持长任务流畅'
                            : '当前温控：${_perfStatus!.thermalLabel}${_perfStatus!.isPowerSaveMode ? ' · 省电模式已开' : ''}',
                      ),
                      value: _feelPrefs.thermalAutoDegrade,
                      onChanged: _updateThermalAutoDegrade,
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
