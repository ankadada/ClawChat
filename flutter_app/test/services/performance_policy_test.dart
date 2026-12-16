import 'package:clawchat/screens/browser_screen.dart';
import 'package:clawchat/services/browser_service.dart';
import 'package:clawchat/services/performance_policy.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  group('PerformancePolicy', () {
    test('classifies device tiers from RAM, cores, and SDK level', () {
      expect(
        PerformancePolicy.classifyDeviceTier(totalRamMb: 3072, cpuCores: 8),
        DeviceTier.low,
      );
      expect(
        PerformancePolicy.classifyDeviceTier(totalRamMb: 6144, cpuCores: 4),
        DeviceTier.low,
      );
      expect(
        PerformancePolicy.classifyDeviceTier(totalRamMb: 6144, cpuCores: 8),
        DeviceTier.medium,
      );
      expect(
        PerformancePolicy.classifyDeviceTier(
          totalRamMb: 12288,
          cpuCores: 8,
          androidSdkInt: 35,
        ),
        DeviceTier.high,
      );
      expect(
        PerformancePolicy.classifyDeviceTier(
          totalRamMb: 8192,
          cpuCores: 8,
          androidSdkInt: 30,
        ),
        DeviceTier.medium,
      );
    });

    test('parses RefreshRateMode keys and applies thermal/tier clamping', () {
      expect(RefreshRateMode.fromStorageKey('system'), RefreshRateMode.system);
      expect(RefreshRateMode.fromStorageKey('auto'), RefreshRateMode.auto);
      expect(RefreshRateMode.fromStorageKey('MAX'), RefreshRateMode.max);
      expect(RefreshRateMode.fromStorageKey('unknown'), RefreshRateMode.system);

      final policy = PerformancePolicy(
        deviceTier: DeviceTier.high,
        refreshRateMode: RefreshRateMode.max,
      );
      expect(policy.effectiveRefreshRateMode, RefreshRateMode.max);
      expect(policy.enableBlur, isTrue);
      expect(policy.enableRichAnimations, isTrue);
      expect(policy.enableShimmer, isTrue);
      expect(policy.isLightweightMode, isFalse);
      expect(policy.streamFlushInterval, const Duration(milliseconds: 16));

      // Moderate thermal throttles blur/animations/shimmer and steps max -> auto.
      policy.updateAndroidThermalStatus(2);
      expect(policy.thermalLevel, ThermalLevel.moderate);
      expect(policy.enableBlur, isFalse);
      expect(policy.enableRichAnimations, isFalse);
      expect(policy.enableShimmer, isFalse);
      expect(policy.enableHeavyShadows, isTrue);
      expect(policy.effectiveRefreshRateMode, RefreshRateMode.auto);
      expect(policy.isLightweightMode, isTrue);

      // Severe thermal clamps refresh rate to system and disables heavy shadows.
      policy.updateAndroidThermalStatus(3);
      expect(policy.thermalLevel, ThermalLevel.severe);
      expect(policy.enableHeavyShadows, isFalse);
      expect(policy.effectiveRefreshRateMode, RefreshRateMode.system);
      expect(policy.streamFlushInterval, const Duration(milliseconds: 50));

      // Disabling thermal auto-degrade restores full effects on high tier.
      policy.setThermalAutoDegradeEnabled(false);
      expect(policy.enableBlur, isTrue);
      expect(policy.enableRichAnimations, isTrue);
      expect(policy.enableShimmer, isTrue);
      expect(policy.effectiveRefreshRateMode, RefreshRateMode.max);
    });

    test('respects low device tier, battery saver, and reduce motion', () {
      final policy = PerformancePolicy(
        deviceTier: DeviceTier.low,
        refreshRateMode: RefreshRateMode.max,
      );
      expect(policy.enableBlur, isFalse);
      expect(policy.enableRichAnimations, isFalse);
      expect(policy.enableShimmer, isFalse);
      expect(policy.enableHeavyShadows, isFalse);
      expect(policy.effectiveRefreshRateMode, RefreshRateMode.auto);

      final highPolicy = PerformancePolicy(
        deviceTier: DeviceTier.high,
        refreshRateMode: RefreshRateMode.max,
      );
      highPolicy.setReduceMotion(true);
      expect(highPolicy.enableBlur, isTrue);
      expect(highPolicy.enableRichAnimations, isFalse);
      expect(highPolicy.enableShimmer, isFalse);

      highPolicy.setReduceMotion(false);
      highPolicy.setBatterySaver(true);
      expect(highPolicy.enableBlur, isFalse);
      expect(highPolicy.enableHeavyShadows, isFalse);
      expect(highPolicy.effectiveRefreshRateMode, RefreshRateMode.system);
    });
  });

  group('BrowserScreen hidden WebView auto-pause', () {
    testWidgets('pauses on app backgrounding, route cover, and pop',
        (tester) async {
      final browser = BrowserService();
      final pauseHistory = <bool>[];

      await tester.pumpWidget(
        ChangeNotifierProvider<BrowserService>.value(
          value: browser,
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => BrowserScreen(
                            onWebViewPauseStateChanged: pauseHistory.add,
                          ),
                        ),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      // Push BrowserScreen -> initial visible mount resumes singleton WebView.
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(pauseHistory, [false]);

      // Background app -> pauses.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(pauseHistory, [false, true]);

      // Inactive while paused -> stays paused (no duplicate transition).
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(pauseHistory, [false, true]);

      // Resume app -> resumes.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(pauseHistory, [false, true, false]);

      // Push another opaque route on top -> route hidden -> pauses.
      final nav = tester.state<NavigatorState>(find.byType(Navigator));
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('Overlay')),
        ),
      );
      await tester.pumpAndSettle();
      expect(pauseHistory, [false, true, false, true]);

      // Pop overlay -> BrowserScreen visible again -> resumes.
      nav.pop();
      await tester.pumpAndSettle();
      expect(pauseHistory, [false, true, false, true, false]);

      // Pop BrowserScreen -> pauses on deactivate/dispose.
      nav.pop();
      await tester.pumpAndSettle();
      expect(pauseHistory, [false, true, false, true, false, true]);

      // Re-open BrowserScreen -> must explicitly resume the singleton WebView!
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(pauseHistory, [false, true, false, true, false, true, false]);
    });
  });
}
