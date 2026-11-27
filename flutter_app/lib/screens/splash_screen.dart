import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../app.dart';
import '../providers/chat_provider.dart';
import '../services/native_bridge.dart';
import '../services/preferences_service.dart';
import 'onboarding_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    final provider = context.read<ChatProvider>();
    await provider.init();

    bool bootstrapped = false;
    try {
      bootstrapped = await NativeBridge.isBootstrapComplete();
    } catch (_) {
      bootstrapped = true;
    }

    final prefs = PreferencesService();
    final needsOnboarding = !bootstrapped ||
        (!prefs.setupComplete && prefs.activeProfile.apiKey.trim().isEmpty);

    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (_) => needsOnboarding
            ? OnboardingScreen(initiallyBootstrapped: bootstrapped)
            : const ResponsiveHomeShell(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 68,
              height: 68,
              decoration: BoxDecoration(
                color: cs.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Icon(
                Icons.terminal_rounded,
                size: 34,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'ClawChat',
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.4,
                  ),
            ),
            const SizedBox(height: 6),
            Text(
              'Pocket AI Agent',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: AppColors.mutedText,
                  ),
            ),
            const SizedBox(height: 24),
            SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(
                strokeWidth: 2.2,
                color: cs.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
