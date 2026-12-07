import 'package:flutter/material.dart';

import '../../app.dart';
import '../../services/tools/android_ui_tool.dart';

/// In-app banner surfaced while an `android_ui` task is paused waiting for the
/// user to complete a manual phone step (CAPTCHA, login, 2FA, payment, etc.).
class PhoneTakeoverBanner extends StatelessWidget {
  const PhoneTakeoverBanner({
    super.key,
    required this.prompt,
    required this.onDone,
    required this.onSkip,
  });

  final PhoneTakeoverPrompt prompt;
  final VoidCallback onDone;
  final VoidCallback onSkip;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('phone-takeover-banner'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.m),
        border: Border.all(
          color: AppColors.statusAmber.withValues(alpha: 0.75),
          width: 1.2,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(
                Icons.pan_tool_alt_outlined,
                size: 18,
                color: AppColors.statusAmber,
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '手机操作已暂停 · 需要你接管一步',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13.5,
                  ),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.statusAmber.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: const Text(
                  '人工接管',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: AppColors.statusAmber,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            prompt.reason,
            style: TextStyle(
              fontSize: 12.5,
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('takeover-done-button'),
                onPressed: onDone,
                icon: const Icon(Icons.check_rounded, size: 16),
                label: const Text('处理好了，继续'),
              ),
              OutlinedButton(
                key: const ValueKey('takeover-skip-button'),
                onPressed: onSkip,
                child: const Text('跳过此步'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
