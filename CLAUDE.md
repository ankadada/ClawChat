# ClawChat Agent Rules

## Red Lines

### 1. NEVER install to user's device without explicit instruction

Any command that deploys to a real device (`flutter install`, `adb install`, `adb push`, etc.) is a **destructive operation** — it may uninstall the previous version and wipe all user data (API keys, provider profiles, environment variables stored in FlutterSecureStorage are irrecoverable after uninstall).

- "Verify the build works" = run `bash scripts/build-apk.sh` from the repository root and confirm its PRoot/APK gates pass. Do NOT install.
- "Check it compiles" = run `flutter analyze` + the canonical `bash scripts/build-apk.sh` release lane. Do NOT install.
- Even if the user says "install it", warn them that `flutter install` uninstalls the old version first, causing data loss. Suggest `adb install -r` instead.
- This rule exists because a previous incident wiped all configured API keys and environment variables by running `flutter install` without authorization.

### 2. Code review must include runtime scenario analysis

Static correctness (types, branches, logic) is not enough. Every review MUST include:

- **Background/foreground lifecycle**: Will this code behave correctly when the app is suspended by the OS? Do timers, timeouts, or streams break when the Dart event loop is paused?
- **Network interruption**: What happens if the connection drops mid-operation? Are retries safe? Do they waste attempts in unrecoverable states?
- **State consistency**: After resume/reconnect, is the accumulated state (buffers, counters, subscriptions) still valid?
- **Resource cleanup**: Are HTTP connections, streams, timers properly closed on error paths?

This rule exists because a `.timeout(60s)` on a stream passed code review but would have guaranteed failure whenever the app was backgrounded for over 60 seconds — the Dart Timer keeps ticking while the event loop is suspended.

## Build & Test

```bash
# Anti-bloat file-size guardrail (850-line ceiling + ratchet baseline)
python3 scripts/test_check_file_sizes.py
python3 scripts/check_file_sizes.py

# Analyze (should have 0 errors/warnings)
cd flutter_app && flutter analyze --no-fatal-infos

# Unit & source-guard tests (includes MethodChannel 1:1 liveness check)
cd flutter_app && flutter test

# Kotlin JVM unit tests
cd flutter_app/android && ./gradlew :app:testDebugUnitTest

# Build release APK (verify only — do NOT install)
bash scripts/build-apk.sh
```

## Anti-Bloat & Maintenance Rules

- **File-size ceiling & ratchet (`scripts/check_file_sizes.py`)**: All new and modularized Dart (`flutter_app/lib/**/*.dart`) and Kotlin (`flutter_app/android/app/src/main/kotlin/**/*.kt`) source files must stay **≤ 850 lines**. Legacy grandfathered files listed in `scripts/file_size_baseline.json` may only shrink or hold steady — never grow. Run `python3 scripts/check_file_sizes.py --update-baseline` only after genuinely shrinking a grandfathered file.
- **MethodChannel 1:1 liveness (`test/services/method_channel_liveness_source_test.dart`)**: Every Kotlin `MethodChannel` handler case in `MainActivity.kt` / `handlers/*.kt` must have a live Dart caller in `lib/`, and every Dart `invokeMethod` must map to a Kotlin handler. When removing a Dart feature, remove its native handler in the same change.
- **Doc & version sync checklist**: Whenever bumping a release version or shipping user-visible features, keep `flutter_app/pubspec.yaml`, `flutter_app/lib/constants.dart` (`AppConstants.version`), `CHANGELOG.md`, `README.md`, `PRODUCT.md`, and `ARCHITECTURE.md` synchronized.

## Architecture Notes

- Android only (no iOS)
- API keys and provider profiles are stored in FlutterSecureStorage (encrypted, excluded from Android backup, irrecoverable after uninstall)
- LLM streaming uses SSE over HTTP (`http` package), with `_resilientSseDataStream()` providing unified retry/reconnect
- Background persistence: Android ForegroundService + PARTIAL_WAKE_LOCK via AgentTaskService
- Plan / Action dual-gate mode: mutating tools (`Tool.isMutating == true`) are both pruned from LLM tool schemas and hard-blocked in `ToolPolicy.denyFor` / `CodexToolBridge` when `AgentMode.plan` is active
