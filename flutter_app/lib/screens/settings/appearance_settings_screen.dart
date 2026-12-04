import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../app.dart';
import '../../providers/chat_provider.dart';
import '../../services/preferences_service.dart';
import 'settings_shared_widgets.dart';

// ── Level 2: Appearance & Typography ─────────────────────────────────────────

class AppearanceSettingsScreen extends StatefulWidget {
  const AppearanceSettingsScreen({super.key});

  @override
  State<AppearanceSettingsScreen> createState() =>
      _AppearanceSettingsScreenState();
}

class _AppearanceSettingsScreenState extends State<AppearanceSettingsScreen> {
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
            ],
          ),
        );
      },
    );
  }
}
