import 'package:clawchat/constants.dart';
import 'package:clawchat/services/haptics_service.dart';
import 'package:clawchat/services/native_feel_and_live_bridge.dart';
import 'package:clawchat/services/ui_feel_prefs.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(AppConstants.channelName);
  late List<MethodCall> recordedCalls;
  late DateTime fakeNow;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    UiFeelPrefs.instance.resetForTesting(loaded: true);
    recordedCalls = <MethodCall>[];
    fakeNow = DateTime(2026, 12, 16, 12, 0, 0);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      recordedCalls.add(call);
      if (call.method == 'getHapticCapabilities') {
        return {
          'tier': 'composed',
          'hasVibrator': true,
          'sdkInt': 35,
          'supportsPrimitives': true,
          'supportsPredefinedEffects': true,
          'hasAmplitudeControl': true,
        };
      }
      if (call.method == 'performHaptic') {
        return true;
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    HapticsService.instance.resetForTesting();
    UiFeelPrefs.instance.resetForTesting();
  });

  test('loads capabilities and respects hapticsEnabled toggle', () async {
    final service = HapticsService(
      prefs: UiFeelPrefs.instance,
      clock: () => fakeNow,
    );

    final caps = await service.loadCapabilities();
    expect(caps, isNotNull);
    expect(caps!.tier, HapticTier.composed);
    expect(caps.hasVibrator, isTrue);

    expect(await service.tap(), isTrue);
    expect(
      recordedCalls.where((c) => c.method == 'performHaptic').length,
      1,
    );

    await UiFeelPrefs.instance.setHapticsEnabled(false);
    expect(await service.done(), isFalse);
    expect(
      recordedCalls.where((c) => c.method == 'performHaptic').length,
      1,
    );
  });

  test('suppresses streamTick on BASIC motor and throttles on AMPLITUDE/COMPOSED',
      () async {
    final service = HapticsService(
      prefs: UiFeelPrefs.instance,
      clock: () => fakeNow,
    );

    service.setCapabilitiesForTesting(
      const HapticCapabilities(
        tier: HapticTier.basic,
        hasVibrator: true,
        sdkInt: 33,
        supportsPrimitives: false,
        supportsPredefinedEffects: false,
        hasAmplitudeControl: false,
      ),
    );
    expect(await service.streamTick(), isFalse);
    expect(await service.done(), isTrue);
    expect(await service.error(), isTrue);

    recordedCalls.clear();
    service.setCapabilitiesForTesting(
      const HapticCapabilities(
        tier: HapticTier.amplitude,
        hasVibrator: true,
        sdkInt: 30,
        supportsPrimitives: false,
        supportsPredefinedEffects: false,
        hasAmplitudeControl: true,
      ),
    );
    expect(await service.streamTick(), isTrue);
    fakeNow = fakeNow.add(const Duration(milliseconds: 100));
    expect(await service.streamTick(), isFalse);
    fakeNow = fakeNow.add(const Duration(milliseconds: 150));
    expect(await service.streamTick(), isTrue);
  });

  test('UiFeelPrefs persists haptics, refresh rate mode, and thermal degrade',
      () async {
    await UiFeelPrefs.instance.setHapticsEnabled(false);
    await UiFeelPrefs.instance.setRefreshRateMode(UiFeelPrefs.refreshRateMax);
    await UiFeelPrefs.instance.setThermalAutoDegrade(false);

    UiFeelPrefs.instance.resetForTesting(loaded: false);
    await UiFeelPrefs.instance.reload();

    expect(UiFeelPrefs.instance.hapticsEnabled, isFalse);
    expect(UiFeelPrefs.instance.refreshRateMode, UiFeelPrefs.refreshRateMax);
    expect(UiFeelPrefs.instance.thermalAutoDegrade, isFalse);
  });
}
