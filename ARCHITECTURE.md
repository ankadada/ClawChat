# ClawChat Architecture (v3.10)

ClawChat is a local-first Android AI chat and agent application. Chat is the normal home; Workspace, Terminal, Built-in Browser, Schedules, and Settings are secondary surfaces.

## Runtime shape

- **Flutter UI & State (`flutter_app/lib/`)**:
  - `providers/chat_provider.dart` + cohesive `part` modules (`chat_provider_models`, `init`, `sessions`, `approval`, `aux`, `execution`, `runner`) plus `chat_provider_run_guard.dart` coordinate multi-session chat state, synchronous concurrency slot reservation, FIFO approval queues, streaming, workspaces, drafts, and schedules.
  - `screens/chat_screen.dart` + `widgets/chat/` (`tool_approval_banner` with unified diff & single-use irreversible confirmation mode, `phone_takeover_banner`, `chat_composer_bar` with `Plan / Action` mode toggle, context usage ring & fullscreen composer, `engine_handoff_sheet` for 「换引擎接着做」, `message_bubble`, `chat_body_sections`, `chat_screen_actions`, `chat_model_picker_sheet`).
  - `screens/settings/` & `screens/settings/model_api/` modularize settings subpages (permissions, environment, skills, appearance, refresh-rate/thermal performance, notification diagnostics, shared model channels, provider profiles, Codex CLI diagnostics, multimodal media models).
  - `widgets/charts/` renders inline Cartesian, horizontal bar, and pie/donut charts; `widgets/streaming_text.dart` renders Markdown, tables, math, Mermaid diagrams, and `widgets/html_code_preview_card.dart` (sandboxed inline/fullscreen HTML preview with strict CSP, navigation allowlist, JS error capture, and 「一键让 AI 修复」).
- **Agent Loop, Engines & Tools (`flutter_app/lib/services/`)**:
  - `AgentService` runs the local agent loop through `LlmService` (`LlmRetryPolicy` shared 429/5xx retry budget + `LlmLifecycleBridge` background timeout pause with 30-min wall-clock cap), `ToolRegistry`, `ToolPolicy`, `ToolAttemptJournal` (pre-execution durable `toolInFlight` checkpointing), `GuiControlCoordinator` (re-entrant cross-engine physical screen lock), `UntrustedDataPolicy`, `WorkspaceRulesLoader` (`AGENTS.md` / `CLAUDE.md` / `CLAWCHAT.md`), and `SessionTodoStore` (`todo_write`).
  - `ModelChannelService` manages shared API channels with Keystore-isolated secrets and one-tap profile sync; `EngineHandoffService` assembles bounded cross-engine handoff packets with provenance; `PerformancePolicy` and `HapticsService` coordinate adaptive UI smoothness and tactile feedback.
  - `ToolRegistry` provides workspace tools (`bash`, `read_file`, `list_dir`, `grep`, `edit_file`, `write_file`, `todo_write`), web/browser tools (`web_fetch`, `web_search`, `browser` with session-scoped handoff cancellation), `load_skill`, local memory, Android native/Accessibility tools (`phone_read`, `phone_act`, `phone_send`, `android_ui`), and multimodal media tools (`services/tools/media/` with request-level cancellation & bounded error bodies).
  - **Dual-gate `Plan / Action` mode**: tools declare `isMutating`. In `AgentMode.plan`, mutating tools (and `deniedToolNames`) are pruned from LLM schemas and hard-blocked at execution time across `AgentService`, direct `/image`/`/video` commands, `CodexCliRunner` (`--sandbox read-only` or fail-closed), and `CodexToolBridge`.
  - **Codex CLI bridge**: `CodexCliRunner` + `codex_run_guard.dart` execute OpenAI Codex CLI inside Alpine PRoot with per-run cancellation tokens, per-session isolated `CODEX_HOME`, and an ephemeral loopback-only Bearer-authenticated Streamable HTTP MCP server (`CodexToolBridge`).
- **Android Native Layer (`flutter_app/android/app/src/main/`)**:
  - `MainActivity.kt` dispatches MethodChannel requests to modular extension handlers under `kotlin/com/anka/clawbot/handlers/` (`ProotChannelHandler`, `RootfsImportChannelHandler`, `AudioSpeechChannelHandler`, `NotificationScheduleChannelHandler`, `UpdateChannelHandler`, `FloatingAndPhoneChannelHandler`, `ShareIntentDelegate`).
  - `LiveUpdateNotifier.kt`, `HapticFeedbackEngine.kt`, and `DevicePerformanceHelper.kt` deliver Android 16 Live Updates & HyperOS Focus notifications (with unconditional lockscreen redaction and 1.5s terminal hold), 4-tier hardware haptics, and refresh-rate/thermal telemetry.
  - `FloatingAssistService.kt` + `floating/` (`FloatingAssistTheme`, `FloatingBallController`, `FloatingQuickMenuController`, `FloatingAnswerPanelController`, `FloatingLongCaptureController`) power the optional global floating assistant ball and 3-layer long screen reading.
  - `ClawAccessibilityService.kt` + `AccessibilityActionDelegate.kt` + `IrreversibleActionGuard.kt` + `UiScreenDiff.kt` + `UiActionSettlement.kt` + `PhoneTakeoverCoordinator.kt` + `AgentAutomationOverlay.kt` implement rootless Accessibility UI automation with irreversible confirmation, stable incremental diffs, adaptive settlement, and human takeover.
  - `ProcessManager.kt`, `BootstrapManager.kt`, `AgentTaskService.kt`, `CommandCleanupCoordinator.kt`, and JNI/C++ (`secure_import.cpp`, `rootfs_browser_io.cpp`) enforce rootfs security boundaries, foreground wake-locks, and crash cleanup.
- **Storage, HTTP & Updates**:
  - `SessionStorage` + `SessionIndexStore` (rebuildable metadata index + content-fingerprint no-op save skip) are authoritative for local chat history and recovery; `DraftStore` provides O(N) UTF-8 bounded LRU draft storage with immediate background/session-switch flush; `ScheduleService` serializes atomic UUID-keyed task history; `AppHttpClientRegistry` owns shared HTTP transports; `AppUpdateService` checks upstream GitHub Release SHA-256 checksums when provided (conditional) and `VerifiedApkUpdate` always revalidates local update-staging containment, file size, and SHA-256 digest before handing off to Android's package installer (which enforces signing compatibility when updating an installed package).

## Trust, privacy & maintainability guardrails

- Credentials use `FlutterSecureStorage` (Android Keystore-backed, excluded from backup); ordinary preferences and exports contain opaque references only.
- External content (web pages, SMS, calendar, contacts, Accessibility dumps) is tagged untrusted via `RunTaintSet` / `UntrustedDataPolicy`.
- **Anti-bloat guardrails**: `scripts/check_file_sizes.py` enforces an 850-line ceiling on all new/modularized Dart & Kotlin files plus a non-increasing ratchet on legacy files (`scripts/file_size_baseline.json`); `test/services/method_channel_liveness_source_test.dart` enforces 1:1 Kotlin/Dart MethodChannel parity.

## Responsive shell

`flutter_app/lib/layout/foldable_layout.dart` interprets Android `DisplayFeature` geometry. Flat screens retain the adjustable dual-pane shell. Book posture separates list and detail/chat around the hinge. Tabletop posture keeps primary actions in the usable region selected with current IME insets.

## Source-of-truth documents

- Visual and interaction contract: [`DESIGN.md`](DESIGN.md)
- Product boundary: [`PRODUCT.md`](PRODUCT.md)
- Product overview: [`README.md`](README.md)
- Release history: [`CHANGELOG.md`](CHANGELOG.md)
- Agent rules & build gates: [`CLAUDE.md`](CLAUDE.md)
- Runtime implementation: [`flutter_app/`](flutter_app/)
