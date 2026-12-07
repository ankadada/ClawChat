# ClawChat Architecture (v3.9)

ClawChat is a local-first Android AI chat and agent application. Chat is the normal home; Workspace, Terminal, Built-in Browser, Schedules, and Settings are secondary surfaces.

## Runtime shape

- **Flutter UI & State (`flutter_app/lib/`)**:
  - `providers/chat_provider.dart` + cohesive `part` modules (`chat_provider_models`, `init`, `sessions`, `approval`, `aux`, `execution`, `runner`) coordinate multi-session chat state, streaming, approvals, workspaces, drafts, and schedules.
  - `screens/chat_screen.dart` + `widgets/chat/` (`tool_approval_banner` with unified diff & single-use irreversible confirmation mode, `phone_takeover_banner`, `chat_composer_bar` with `Plan / Action` mode toggle, `message_bubble`, `chat_body_sections`, `chat_screen_actions`, `chat_model_picker_sheet`).
  - `screens/settings/` & `screens/settings/model_api/` modularize settings subpages (permissions, environment, skills, appearance, provider profiles, Codex CLI, multimodal media models).
  - `widgets/charts/` renders inline Cartesian, horizontal bar, and pie/donut charts; `widgets/streaming_text.dart` renders Markdown, tables, math, and Mermaid diagrams.
- **Agent Loop & Tools (`flutter_app/lib/services/`)**:
  - `AgentService` runs the local agent loop through `LlmService`, `ToolRegistry`, `ToolPolicy`, `UntrustedDataPolicy`, `WorkspaceRulesLoader` (`AGENTS.md` / `CLAUDE.md` / `CLAWCHAT.md`), and `SessionTodoStore` (`todo_write`).
  - `ToolRegistry` provides workspace tools (`bash`, `read_file`, `edit_file`, `write_file`, `todo_write`), web/browser tools (`web_fetch`, `web_search`, `browser`), `load_skill`, local memory, Android native/Accessibility tools (`phone_read`, `phone_act`, `phone_send`, `android_ui`), and multimodal media tools (`services/tools/media/`).
  - **Dual-gate `Plan / Action` mode**: tools declare `isMutating`. In `AgentMode.plan`, mutating tools (and `deniedToolNames`) are pruned from LLM schemas and hard-blocked at execution time in both `AgentService` and `CodexToolBridge`.
  - **Codex CLI bridge**: `CodexCliRunner` executes OpenAI Codex CLI inside Alpine PRoot and exposes non-native ClawChat tools over an ephemeral loopback-only Bearer-authenticated Streamable HTTP MCP server (`CodexToolBridge`).
- **Android Native Layer (`flutter_app/android/app/src/main/`)**:
  - `MainActivity.kt` dispatches MethodChannel requests to modular extension handlers under `kotlin/com/anka/clawbot/handlers/` (`ProotChannelHandler`, `RootfsImportChannelHandler`, `AudioSpeechChannelHandler`, `NotificationScheduleChannelHandler`, `UpdateChannelHandler`, `FloatingAndPhoneChannelHandler`, `ShareIntentDelegate`).
  - `FloatingAssistService.kt` + `floating/` (`FloatingAssistTheme`, `FloatingBallController`, `FloatingQuickMenuController`, `FloatingAnswerPanelController`, `FloatingLongCaptureController`) power the optional global floating assistant ball and 3-layer long screen reading.
  - `ClawAccessibilityService.kt` + `AccessibilityActionDelegate.kt` + `IrreversibleActionGuard.kt` + `UiScreenDiff.kt` + `UiActionSettlement.kt` + `PhoneTakeoverCoordinator.kt` + `AgentAutomationOverlay.kt` implement rootless Accessibility UI automation with irreversible confirmation, stable incremental diffs, adaptive settlement, and human takeover.
  - `ProcessManager.kt`, `BootstrapManager.kt`, `AgentTaskService.kt`, `CommandCleanupCoordinator.kt`, and JNI/C++ (`secure_import.cpp`, `rootfs_browser_io.cpp`) enforce rootfs security boundaries, foreground wake-locks, and crash cleanup.
- **Storage, HTTP & Updates**:
  - `SessionStorage` is authoritative for local chat history and recovery; `AppHttpClientRegistry` owns shared HTTP transports; `AppUpdateService` verifies GitHub Release SHA-256 checksums and production APK signing before handing off to Android's package installer.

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
