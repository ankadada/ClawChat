# Changelog

## v3.11.0 — 无障碍控屏快循环、精简节点输出与有界主列表采集

围绕 PR #15 完成轻量级无障碍控屏体验升级（零新增依赖、零新增权限、零新增 MethodChannel）：

- **动作即回屏（P0-1）**：`click` / `long_click` / `type` / `scroll` / `swipe` / `global` 执行成功且未触发 `blocked` 或 `suggestTakeover` 时，默认自动附带一次带 `abort_on_payment_sheet: true` 的增量读屏；传入 `include_dump: false` 可跳过，后置读屏失败或被拦截时保留原动作成功回执并附提示。
- **精简节点输出与全树分页（P0-2）**：默认省略像素 `bounds` 与 `movedFrom`、精简控件类名、折叠空白并按 rune 安全截断 60 字符；`detail: true` 可按需恢复坐标；新增 `node_offset` 全树分页与 UTF-16 输出预算保护（避免被 12k 消毒上限截断尾部或支付提示），发生截断或偏移时自动调用 `invalidate_dump` 使基线失效，防止漏节点。
- **业务完成边界与 `scroll` 修复（P0-3）**：明确 `effect=done`、界面变化与人工接管「处理好了」均不代表业务成交；移除 `node_id` schema 中对 `scroll` 的误导性声明，并在原生侧拒绝非法滚动方向。
- **有界主列表采集 `action: "collect"`（P1）**：支持主列表纵向向下采集（`max_pages` 1–6，默认 3）与可选 `until` 停止词；复用 `FloatingLongCaptureLogic.TextPageAccumulator`（`preserveRepeatedLines = true`）保留重叠区外的合法重复行；支持分屏窗口边界滑动、同包前景/敏感/支付页护栏、既有 MethodChannel 下的 `collect_cancel` / `invalidate_dump`，中间页只读并在结束时至多原子提交一次基线。
- **支付护栏一致性增强**：`IrreversibleActionGuard` 统一检查 `text` 与去重 `desc`，并在上下文判断、元素命中与行级命中中严格保持 `PAY` 最高优先级。

## v3.10.1 — 轻量加固、Plan 只读搜索与无抢屏优先分流

围绕日常使用稳定性、数据安全与减少无障碍抢屏完成轻量克制加固：

- **核心轻量加固（PR #14 第 1–6 项）**
  - **配置与迁移安全**：`PreferencesService` 在 Profile JSON 解析异常时保留原密文并默认拒绝覆写（暴露 `hasCorruptedProfiles`）；`SessionStorage` 旧会话迁移改用原子写入、校验主文件或回退使用的 `.bak` 文件与待迁移会话 ID 一致并始终刷新索引。
  - **LLM 超时与流终止**：`LlmService` 超时触发即刻完结、`retry` 清理改用可取消调度器，Anthropic 收到 `message_stop` 立即结束流循环防止重复计费。
  - **PRoot 输出与流式脱敏**：`ProcessManager.kt` 改为分块读取排空至 EOF，每次最多读取 4096 个字符（512K 字符输出上限、代理对安全、32K 字符滚动尾诊断），统一分块与 EOF 左到右最长优先流式密钥脱敏；`WorkspaceGitService` 识别截断标记避免误判。
  - **无障碍输入防串框**：`AccessibilityActionDelegate.kt` 与 `android_ui` 严格解析 `node_id`、校验 `session_id` 及目标节点可见/可用/`className`/`resourceId` 一致性，失效时 fail-closed 提示重新 `dump`。
  - **后台稳定性与审批收敛**：`AgentTaskService.kt` 为 `instance` 加 `@Volatile`，清理协调完成后，将通知更新、会话状态维护、超时调度及唤醒锁管理等操作切回主线程；通知栏审批仅放行当前单次 `approvalId`。
  - **确定性缺陷修复**：`bash_tool.dart` 初始化目录加 `|| exit 1`；`codex_cli_service.dart` 订阅提前取消强杀子进程并完善内外层 `finally`；`codex_tool_bridge.dart` 识别 `metadata['isError'] == true`；`provider_message_transform.dart` 单次遍历拆分混排 `tool_result` 块避免丢块。
- **Plan 模式只读搜索与文档同步（PR #14 第 7 项）**
  - 新增 `list_dir` / `grep` 只读工作区工具（`isMutating = false`，带路径穿越防御与多项扫描/输出上限），并同步更新 `PRODUCT.md` 与 `ARCHITECTURE.md`。
- **无抢屏优先分流**
  - 新增共享 `AppConstants.toolRoutingHint`（仅在支持工具且暴露 `android_ui` 时按需注入一次）并同步工具描述与 `phone-control/SKILL.md`：优先走不抢屏的 `web_search`/`web_fetch`、`browser`、`phone_read` 与 Alpine shell，其次为协议直达 `phone_act`，仅在必须操控第三方原生 App 界面时才动用 `android_ui`；明确豁免 `media_play_from_search` 的 `launchStatus="unconfirmed"` 校验。

## v3.10.0 — 执行可靠性加固、后台性能与网络体验、原生灵动实况交互及多引擎/HTML 工作流升级

围绕核心执行可靠性、移动网络与后台长任务韧性、Android 16 实况通知/触感原生质感、以及多引擎协同与沙盒 HTML 预览完成全面升级：

- **执行可靠性与全入口 Plan 模式加固（Codex 深度审查全量闭环）**
  - **全入口 Plan 只读硬闸门**：`/image` 与 `/video` 直接媒体命令在 Plan 模式下执行前即拦截并提示；`CodexCliRunner` 传入 `agentMode` 并强制 `--sandbox read-only`（不支持时 fail-closed），同时 `ChatProvider` 区分暴露当前运行回合模式 `runningTurnAgentMode(sessionId)` 与全局模式，避免运行中切换模式产生语义错乱。
  - **并发、取消与持久化原子边界**：为每次 `CodexCliRunner.run` 引入独立每轮取消令牌（`codex_run_guard.dart`）与 `chat_provider_runner.dart` 世代号 `finally` 守卫（`chat_provider_run_guard.dart`），杜绝取消竞态与旧轮次误清运行态；引入 `ToolAttemptJournal` 在有副作用工具真正执行前持久化 `toolInFlight` 标记，落盘失败则安全中止；并发名额在任何 `await` 前同步预占并把落盘异常与名额释放解耦。
  - **审批、锁、定时任务与会话隔离**：并发审批升级为按会话 FIFO 队列且取消时全部显式释放；`GuiControlCoordinator` 修复同持有者重入释放顺序并下沉到 `ToolRegistry` 实现 HTTP/Codex 跨引擎共享物理屏锁；`BrowserService` 人工接管按 `sessionId`/`runId` 隔离取消；`ScheduleService` 改用 UUID 历史记录 ID、串行原子持久化、启动时将遗留 `running` 标记为 `interrupted` 并准确区分 `cancelled`/`error`/`ok`；Codex CLI 启用按会话隔离 `CODEX_HOME` 避免并发覆写配置；媒体工具补齐请求级取消与错误响应体大小上限；发送被拒时保留输入框草稿；CI 工作流拆分 PR 验证（含 Android JVM 单测）与签名发布构建。
- **移动性能、网络韧性与后台超时守护**
  - **后台感知超时与 429 重试预算**：新增 `LlmLifecycleBridge` 与 `LlmRetryPolicy`，应用退后台时暂停前台空闲/首包超时计时并保留 30 分钟硬墙钟上限，切回前台无缝续算；429/5xx 重试共享单轮总预算（≤4 次请求且零 token 消耗不会无限重置）。
  - **会话索引与草稿存储优化**：新增可自动重建的 `SessionIndexStore` 与内容指纹无变化跳过写盘；`DraftStore` 改为 O(N) UTF-8 截断与 LRU 淘汰；输入栏草稿防抖保存在切会话、退后台与发送前立即刷盘；隐藏 WebView 自动暂停并在展示时恢复；新增 `PerformancePolicy` 统一高频渲染与后台节能策略。
- **原生质感：Android 16 实况通知、HyperOS 焦点通知与四档触感反馈**
  - 新增 `LiveUpdateNotifier.kt`、`HapticFeedbackEngine.kt` 与 `DevicePerformanceHelper.kt`，实现 Android 16 实况通知与 HyperOS 焦点通知（锁屏强制脱敏、终态保留 1.5s 防闪退）、流式/工具步进/审批阈值/完成/错误四档硬件触感、以及刷新率/温控策略设置与通知诊断面板。
  - 聊天输入栏新增上下文占用环形指示器与全屏编辑弹窗，提升长提示词撰写与草稿可靠性。
- **多引擎协同与沙盒 HTML 预览工作流**
  - **共享模型渠道（`ModelChannelService`）**：支持跨模型配置共享供应商渠道与 Keystore 隔离密钥，并提供一键同步能力。
  - **Codex CLI 应用内诊断与结构化「换引擎接着做」**：设置页内置 Codex CLI 诊断面板；聊天更多菜单与模型选择面板新增「换引擎接着做」（`EngineHandoffService` + `EngineHandoffSheet`），自动打包任务清单、修改文件与最近验证结果并附带来源追踪，一键切换引擎继续推进。
  - **沙盒 HTML 代码实时预览与「一键让 AI 修复」**：`StreamingText` 内置 `HtmlCodePreviewCard`，支持内联/全屏沙盒 WebView 预览（严格 CSP 与导航白名单）、运行时 JS/渲染异常自动捕获，点击「一键让 AI 修复」自动把错误摘要与 HTML 片段回发当前会话。

## v3.9.0 — 手机控屏安全与可靠性升级（不可逆硬拦截 + 稳定增量 Diff + 自适应判效 + 人工接管续跑）

在保持 100% 免 Root / 免 Shizuku / 零新增 MethodChannel 的前提下，全面升级无障碍手机控屏的安全性、Token 效率与复杂页面容错能力：

- **原生不可逆操作语义硬拦截门（`IrreversibleActionGuard.kt` + 单次强制确认）**
  - 在 `click` / `long_click` / `type(submit=true)` / `swipe` 真正下发手势前进行中英文语义、控件 `resourceId` 与屏幕上下文判别，硬拦截支付/付款/红包、下单/结算、发送/发布、删除/撤回、提交/投递、非搜索框回车提交以及列表行长距离横滑删除；识别到支付收银台金额线索时连通用「确认/确定」按钮也会升级为强确认，同时豁免「待支付/已付款/支付记录/花呗分期」及输入框清空按钮，并在裸坐标点击、滑动或无 `node_id` 回车时读取实时界面树杜绝陈旧快照绕过。
  - `AndroidUiTool` 强制剥离模型可能伪造的 `confirmed_irreversible` 字段；升级确认通过 `ToolApprovalRequest.forcePromptOnce` 绕过所有自动允许策略与会话白名单，审批卡片隐藏「本会话允许」与策略切换胶囊，仅支持「仅本次允许 / 拒绝」，后台控屏时同步通过高优先级锁屏隐私安全通知确认。
- **跨帧稳定编号与增量 Screen Diff（`UiScreenDiff.kt`）**
  - `UiSnapshotRefStabilizer` 在同一应用与会话内跨滚动、文本编辑保持 `node_id` 稳定，切应用/切会话自动重置；`UiScreenDiff` 自动计算并扣减主滚动偏移 `(shiftX, shiftY)`，后续 `dump` 默认输出紧凑的 `unchanged` 或 `delta`（`+ / - / ~`），超过 60% 变化、超过 60 秒或传入 `full: true` 自动回退全量树，大幅降低多步控屏 Token 消耗。
- **自适应稳定等待、动作判效与频控刹车（`UiActionSettlement.kt`）**
  - 扩展无障碍事件监听至窗口/内容/点击/滚动事件（刻意排除文字输入事件且绝不读取 `event.text`），仅在窗口切换与滚动时推进快照新鲜度代次，避免播放进度条/轮播图误报 `stale_snapshot`。
  - 交互动作后自动基于「250ms 事件静默 + 轻量只读树哈希」动态收敛，无效点击 900ms 快速失败、自绘盲区页面 450ms 提前返回，显式反馈 `effect`（`done` / `place_changed` / `no_effect`）与 `treeBlind`；内置 `LimitNoticeDetector` 自动捕捉「操作过于频繁 / 次数已用完 / daily limit」等频控提示并通知模型停止重试。
- **免 Root 人工接管暂停与自动续跑（`PhoneTakeoverCoordinator.kt` + `PhoneTakeoverBanner`）**
  - `android_ui` 新增 `action="request_takeover"`：遇到滑块验证码、登录/2FA、密码或支付页时暂停自动化，顶部无障碍浮条切换为琥珀色双行卡片（适配 360dp 窄屏，提供「处理好了 / 跳过 / 停止」），同步发出锁屏隐私安全通知与应用内接管横幅；用户手动完成后自动等待通知栏收起并重新全量 `dump` 续跑。
- **模块化精简**：将动作执行逻辑抽离至 `AccessibilityActionDelegate.kt`，`ClawAccessibilityService.kt` 由 815 行精简至 502 行。

## v3.8.0 — 悬浮球三层「长读屏总结」与手动续读（整页嗅探 + 自动滚屏 + 续读拼合）

解决阅读长文章、公众号/知乎长帖或长聊天记录时单屏识屏只能覆盖当前视口的问题，零新增系统权限、零新增 MethodChannel：

- **第一层：无滚动整页节点嗅探（0.1 秒极速读完）**
  - 扩展 `AccessibilityTreeCollector.collectVisibleTextItems(..., includeOffscreen = true)` 与 `ClawAccessibilityService.captureVisibleScreenText`，优先检测浏览器/WebView/原生阅读器中已存在于无障碍树的屏外长文段落；一旦命中整页正文直接跳过滚屏完成采集。
- **第二层：悬浮球「▤ 长读屏总结」自动滚屏采集**
  - 新增 `FloatingLongCaptureLogic.kt`（纯 Kotlin JVM 可测）与 `floating/FloatingLongCaptureController.kt`：
    - **文字优先通道**：最多自动滚动 15 屏、支持至多 24,000 字长文上下文，自动剔除重复的顶部标题栏/底部互动栏并对首尾重叠段落去重拼接；连续 2 屏无新增自动触底停止。
    - **视觉多帧通道（微信 / 公众号 / 图文页兜底）**：最多采集 6 张按阅读顺序排列的 960px 压缩 JPEG（严禁拼接为糊成马赛克的超长竖图），内置 Android 11+ `takeScreenshot` 频控退避与 8×8 内容区亮度指纹触底去重，多帧自动通过安全缓存文件跨 Intent 传递。
    - **顶部进度与随时停胶囊**：采集全程隐藏悬浮球避免遮挡，顶部显示当前屏数与字数；随时点击「停止并总结」立即用已读正文生成总结（避开评论区/推荐流），每一屏持续执行支付/银行类敏感应用隐私拦截。
- **第三层：浮窗面板「+ 续读此屏」与「合并总结」**
  - 浮窗顶部新增紧凑已读上下文条，支持在单屏识屏或长读屏基础上手动滑屏后点击「+ 续读此屏」自由攒屏（文本自动重叠去重、图片自动判重防重复），随后点击「合并总结」或「转入对话」携带完整多屏文字/多张截图进入完整会话。

## v3.7.0 — 免 Root 手机操控可靠性、Agent 协议防护、定时任务免打扰与通知读取

吸收系统级移动 Agent 工程实践，以纯免 Root 标准 Android API 与轻量模块化方式全面加固手机自动化稳定性、定时巡检体验与 Agent Loop 协议边界：

- **无障碍操控可靠性加固**
  - 新增 `AccessibilityInteractionGuard.kt`：实现有界 LRU 窗口内容代次跟踪（`WindowContentGenerations`）与快照防陈旧校验（`SnapshotFreshnessPolicy`），当界面在 `dump`/`screenshot` 后弹出广告、弹窗或发生页面切换时，`click(node_id)` / `type(node_id)` 拒绝盲点并返回 `stale_snapshot` 引导重新看屏。
  - 新增 `TextEditPlanner`：`android_ui(action="type")` 支持 `mode="replace" | "append" | "insert"`（按 UTF-16 光标选区插入或追加文本，密码框 fail-closed 硬拦截）。
  - `phone_act(launchApp)` 与 `playMusic` 移至后台线程执行，并在无障碍开启时轮询确认目标窗口落地（返回 `launchStatus: "window_observed" | "unconfirmed"`），减少盲目等待。
- **Agent Loop 协议防截断与物理屏 GUI 互斥锁**
  - 新增 `AgentLoopProtocolGuard`：当模型返回 `stop_reason` 为 `max_tokens` / `length` / `content_filter` / `refusal` 且携带 `tool_use` 时，拒绝执行可能被截断的工具参数，写回结构化错误供模型拆步重规划。
  - 新增 `GuiControlCoordinator`：为多会话并行与后台定时任务提供 FIFO 物理屏 GUI 独占锁（支持排队即时取消），避免并发任务抢屏打架，同时不影响 Shell/文件/搜索等非 GUI 工具并发执行。
- **定时任务免打扰时段与静默回报**
  - `ScheduledTask` 与定时任务编辑页支持配置**免打扰时段**（支持跨午夜如 `23:00–08:00`，到期自动顺延）与**无变化时静默归档**（`[SILENT]` 标记自动静默归档为 `silent` 状态、不弹完成通知打扰用户）。
- **免 Root 可选通知历史读取**
  - 新增 `ClawNotificationListenerService.kt`（纯内存有界环形缓冲，最多 50 条、2 小时过期、零落盘，自动过滤 ClawChat 自身与支付/银行类敏感应用），通过现有 `phone_read(listNotifications)` 与 `phone_act(openNotificationAccessSettings)` 按需读取近期取件码/快递/提醒通知（零新增 MethodChannel）。

## v3.6.0 — 本地手机操控 Agent 升级（协议直达 + Set-of-Mark 视觉定位 + 急停悬浮条）

将本地 Agent 的手机操作能力升级为「系统协议/Deep Link 优先 + 无障碍与视觉兜底」闭环，显著提升网易云音乐播歌、媒体控制与跨 App 自动化操作的速度、命中率与可控性：

- **Phase 1：高频原生捷径与 `android_ui` 关键原语**
  - 新增 `PhoneMediaAndDeepLinkHelper.kt`，为 `phone_act` 扩展 `playMusic`（支持中英文音乐 App 别名解析，按 `MEDIA_PLAY_FROM_SEARCH` → 安全搜索 Deep Link → 启动 App 兜底三级策略）、`mediaControl`（基于 `AudioManager.dispatchMediaKeyEvent` 毫秒级暂停/继续/切歌）与 `openDeepLink`（白名单安全协议直达，硬拦截 `alipays`/`file`/`content`/`intent`/`tel`/`sms` 等高危与支付协议）。
  - `android_ui` 新增 `wait` 等待动作（解决 App 冷启动与开屏广告竞态）及 `type(..., submit: true)` 输入法回车/搜索提交（Android 11+ `ACTION_IME_ENTER`）。
- **Phase 2：Set-of-Mark 视觉标注框与免悬浮窗权限急停浮条**
  - 新增 `ScreenAnnotationRenderer.kt`：`android_ui(action="screenshot")` 默认在缩放截屏上叠加高对比 `[N]` 可交互节点编号框、真实屏幕像素坐标标尺（`x`/`y`）及内联节点索引清单，视觉模型可直接按 `node_id` 或真实屏幕 `(x, y)` 精准点击（悬浮球识屏问答保持原图无标注）。
  - 新增 `AgentAutomationOverlay.kt`：利用无障碍服务原生 `TYPE_ACCESSIBILITY_OVERLAY`（无需额外开启 `SYSTEM_ALERT_WINDOW` 权限），在 Agent 操控第三方 App 时于屏幕顶部展示当前步骤与红色「停止」急停按钮（支持 45 秒看门狗自动回收，并在截屏与顶部点击时自动避让）。
- **Phase 3：内置 `phone-control` Skill**
  - 新增内置 [phone-control/SKILL.md](flutter_app/assets/skills/phone-control/SKILL.md)，沉淀音乐播放、媒体控播、广告跳过、视觉识屏兜底与对外发消息/支付前强制人工确认的安全执行规范。

## v3.5.2 — 修复应用内更新切后台与锁屏下载失败（前台保活 + 断点续传）

解决下载新版本 APK 时切到后台、息屏锁屏或收起弹窗导致连接中断、进度丢失或后台调起安装器失效的问题：

- **Android 前台服务保活与下载进度通知**
  - 应用内更新复用现有 `AgentTaskService` 前台服务与 `PARTIAL_WAKE_LOCK`（保留专用会话 ID `__clawchat_app_update__`，不新增 MethodChannel 接口），切后台与锁屏时避免系统冻结网络和 Dart Isolate，并在通知栏实时展示下载进度与「停止」操作；锁屏公开通知保持隐私脱敏（`NotificationPrivacy` 新增 `downloading` 文案）。
- **HTTP Range 断点续传与瞬断自动重试**
  - 新增 `app_update_downloader.dart`：下载遇到 `SocketException`、`TimeoutException`、代理 EOF 或 5xx 瞬断时保留 `.tmp` 临时文件，自动携带 `Range: bytes=<已下载>-` 请求 `206 Partial Content` 续传（完整校验 `Content-Range` 起始与总大小；若服务端返回 `200` 或 `416` 则自动回退从头下载；下载完成统一做整包体积与 SHA-256 校验后原子落盘）。
- **后台下载解耦与回到前台安全拉起安装**
  - 新增 `AppUpdateDownloadManager` 单例接管下载生命周期，并将 `AppUpdateSheet` 拆分为独立组件（`widgets/app_update_sheet.dart`，`settings_screen.dart` 顺带瘦身至 618 行并移出大文件基线）。
  - 下载面板新增「后台下载」按钮，收起面板不再误取消下载，设置页「获取更新」副标题实时展示后台进度或就绪状态；若在后台/锁屏状态下载完成，则发送完成通知并挂起安装意图，待切回前台后自动安全调起系统安装器。

## v3.5.1 — 微信及复杂界面双层识屏升级（增强无障碍 + Android 11+ 视觉截屏兜底）

针对微信（自绘气泡、小程序、公众号 XWeb、多窗口与图片消息）等第三方应用无障碍读字受限的场景，落地「增强无障碍遍历 + Android 11+ 视觉截屏多模态兜底」双层识屏架构：

- **Layer 1：增强无障碍多窗口与可见视口遍历**
  - `accessibility_service_config.xml` 新增 `flagIncludeNotImportantViews` 与 `android:canTakeScreenshot="true"`。
  - `ClawAccessibilityService.kt` 升级为多 `TYPE_APPLICATION` 窗口优先级遍历（先校验全部可见窗口敏感包名黑名单再提取文本，保障支付/银行拦截不可绕过）、放宽遍历深度与节点上限，并在父容器误报 `isVisibleToUser=false` 时不提前剪断子树，结合屏幕视口交集过滤离屏 Tab/列表项。
- **Layer 2：Android 11+ `takeScreenshot` 视觉识屏兜底与「视觉识屏」入口**
  - 新增 `ScreenCaptureHelper.kt` 与 `FloatingScreenCaptureController.kt`：当「识屏总结 / 屏幕翻译 / 附带当前屏幕」提取文字为空或仅剩少量导航壳文字（< 40 字）时，自动隐藏悬浮球/面板、静默截取并等比缩放压缩当前画面（最长边 ≤ 1280px，JPEG ≤ 350KB），直接交由多模态视觉模型解读；仍严格遵循系统 `FLAG_SECURE` 与金融包名黑名单。
  - 悬浮球快捷菜单新增「视觉识屏」入口，可直接强制视觉读图；「转入完整对话」与冷启动 Intent（经私有缓存文件避免 Binder 1MB 超限）均保留屏幕截图作为内联图片消息。
  - 当当前配置为纯文本模型或 Codex CLI 且仅捕获到画面时，返回清晰的切换多模态模型引导，避免无效调用。
- **`android_ui` 工具视觉能力**：新增 `action="screenshot"`，支持 Agent 在 `dump` 节点稀疏时截取当前屏幕并返回不可信多模态图像块。

## v3.5.0 — 零功能损失瘦身、模块化重构与 Agent 核心能力升级

本版完成三件事：在不删减任何有效功能的前提下彻底清理 v2.x 遗留死代码并拆分 8 个 Dart/Kotlin 巨石文件；建立 CI 级文件体积棘轮与 MethodChannel 活性守卫防止再次回涨；吸收 DroidAgent 思路落地 `edit_file` + 差异审批、`Plan / Action` 只读硬闸门、工作区规则自动注入与会话级 `todo_write`。

- **零功能损失死代码清理**
  - 移除无调用方的原生 MCP stdio 残留（`McpStdioRegistry.kt`、`mcp_launch_io.cpp` 及关联 JNI 桥接与 `ProcessManager.kt` 死代码）、已弃用的 `BackgroundTaskLease` / `AgentIslandOverlay` 原生代码与 20+ 无调用 MethodChannel 分支，以及 10 个零引用 Dart 孤立文件与 5 个孤立测试。
  - 完整保留 `SecureImportNative` / `secure_import.cpp` / `rootfs_browser_io.cpp` 安全边界、`CommandCleanupCoordinator` 清理链路与 `CodexToolBridge`。
- **8 个巨石文件结构化拆分（拆分产出全部 ≤ 850 行）**
  - Dart 侧拆分：`settings_subpages.dart`（→ `screens/settings/`）、`inline_chart_view.dart`（→ `widgets/charts/`）、`media_tools.dart`（→ `services/tools/media/`）、`model_api_settings_screen.dart`（→ `screens/settings/model_api/`）、`chat_screen.dart`（→ `widgets/chat/`）、`chat_provider.dart`（→ 7 个职责清晰的 `part` 模块）。
  - Kotlin 侧拆分：`MainActivity.kt`（3,315 → 355 行，拆分 7 个 handler 至 `handlers/`）、`FloatingAssistService.kt`（2,300 → 732 行，拆分主题/悬浮球/快捷菜单/面板至 `floating/`）。
- **防回涨 CI 守卫**
  - 新增 `scripts/check_file_sizes.py` + `scripts/file_size_baseline.json`（单测 `scripts/test_check_file_sizes.py`），接入 `.github/workflows/flutter-build.yml`：新建/已拆分 Dart/Kotlin 源文件硬上限 850 行，历史遗留大文件仅允许缩小、禁止增长。
  - 新增 `test/services/method_channel_liveness_source_test.dart`：强制校验 Kotlin MethodChannel 分支与 Dart `invokeMethod` 调用 1:1 对齐，杜绝孤立原生接口。
- **Agent 核心能力升级（借鉴 DroidAgent）**
  - **精确编辑 `edit_file` 与审批 Diff 视图**：新增 `EditFileTool`（支持单处精确替换与 `replace_all`、共享 `WorkspacePathUtils` 路径校验）和 `Tool.buildApprovalPreview()`；`ToolApprovalBanner` 在审批 `edit_file` / `write_file` 时默认渲染红绿高亮上下文 unified diff，并支持一键切换查看原始 JSON 参数。
  - **`Plan / Action` 硬双闸门运行模式**：全量工具标注 `isMutating`；切换至 `Plan` 只读规划模式时，同时在 Schema 暴露层裁剪所有写操作/执行工具（并同步裁剪 `deniedToolNames`）并在执行层由 `ToolPolicy` + `CodexToolBridge` 硬拦截；聊天输入框上方与「权限、审批与保活」设置页均提供一键切换。
  - **工作区项目规则自动注入**：新增 `WorkspaceRulesLoader`，自动读取当前 `/root/workspace` 下的 `AGENTS.md` / `CLAUDE.md` / `CLAWCHAT.md`（最多 2 个文件、单文件 6,000 字符上限，不可覆盖安全与审批策略）并注入系统提示词。
  - **轻量会话级 `todo_write` 工具**：新增 `SessionTodoStore` 与只读规划工具 `todo_write`（Action / Plan 双模式均可用），每轮迭代动态回注当前会话任务清单，删除/清空会话时自动释放内存。

## v3.0.1 – v3.4.19 — Codex CLI、悬浮球、定时任务与体验演进（汇总）

- **多引擎与多模态**：新增 Alpine PRoot 内置 OpenAI Codex CLI 引擎及本地回环 Streamable HTTP MCP 桥（`CodexToolBridge`）；新增多模型聚合配置、辅助/回退模型、文生图 / TTS / STT / 视频生成工具与内联 Chart / Mermaid / 数学公式渲染。
- **系统集成与自动化**：新增全局系统悬浮球助手（`FloatingAssistService`，支持截屏/文字/语音速问）、基于 `AlarmManager` 的本地定时任务（`ScheduleService` / `ScheduleAlarmReceiver`）、应用内 GitHub Release 检查与 SHA-256 + 签名校验更新流程，以及工具审批策略升级（沙盒自动 / 仅高危 / 会话首次 / 每次询问 + 安全 bash 命令前缀一键放行）。
- **流式性能与工作区体验**：引入 `streamingRevision` 节流刷新与粘性自动滚动、工作区文件浏览器与 Git diff 预览、多工作区切换与会话分支（fork）。

## v3.0.0 — 精简重构：口袋本地 Agent（对标 OpenMinis）

本版聚焦「在 Android 手机本地运行的轻量个人 Agent 客户端」，移除非核心与过度工程化模块，并新增内置 WebView 浏览器自动化、Android 无障碍 UI 自动化、扩展手机原生能力与全面简化的现代 UI。此前未提交的 v2.19/v2.20 重型治理改动已保存在本地归档分支 `archive/v2.20-heavy`。

- **架构大幅瘦身（-56% 代码量）**
  - 移除 Remote Agent 远端代理、MCP / MCP Rich Surface、Structured Result、XDS 专有工具、多模型对比（Compare View）、图片生成、TTS/Whisper 语音、应用内更新事务引擎、以及多余的后台任务/定时任务/Run Center/Trace/Journal/Dashboard/本地数据恢复与配置备份镜像模块。
  - `SkillService` 简化为轻量 OpenMinis / Claude Code 风格 `SKILL.md` 按需加载（YAML frontmatter 解析、内置 + 用户/工作区目录扫描、即时开关与导入，系统提示词仅注入目录摘要）。
  - 重构并瘦身三大巨石文件：`chat_provider.dart`（9,228 → 868 行）、`chat_screen.dart`（7,270 → ~680 行）、`settings_screen.dart`（5,411 → ~560 行），保留全部加密存储键与会话 JSON 升级兼容。
  - 从 `archive/v2.20-heavy` 精选保留轻量的 `ProviderErrorClassifier`（友好错误分类）与 `DraftStore`（加密草稿持久化）。
- **内置 WebView 浏览器自动化（`browser` 工具 + `BrowserScreen`）**
  - 新增 `BrowserService` 与 `BrowserTool`：支持 `open`（仅允许 `http`/`https`）、`snapshot`（提取页面文本与 `[1..60]` 编号可交互元素）、`click`、`type`（含提交）、`scroll`、`back`/`forward`/`reload`、`eval_js`、`screenshot`（支持多模态视觉回传），所有页面输出均标记 `untrusted`。
  - 新增实时交互式 `BrowserScreen`：与 Agent 共享同一个 live WebView，支持在聊天页随时点击「浏览器」实时观看或手动接管登录/验证。
- **扩展 Android 原生能力与无障碍 UI 自动化（`android_ui` + `phone_read` / `phone_act`）**
  - `phone_read` 新增剪贴板读取（`readClipboard`）、已安装应用查询（`listInstalledApps`）与设备状态摘要（`getDeviceInfo`）；`phone_act` 新增写入剪贴板（`writeClipboard`）与启动应用（`launchApp`）。
  - 新增用户显式开启的 Android 无障碍服务 `ClawAccessibilityService` 与 `android_ui` 工具：支持 `status`、`dump`（紧凑编号 UI 节点树）、`click`、`long_click`、`type`、`scroll`、`swipe`、`global`（返回/主页/多任务/通知栏）；默认关闭，需应用内开关 + Android 系统无障碍双重授权，且所有读取内容标记 `untrusted`。
- **UI 与交互升级**
  - 统一精简的暗色/浅色主题与卡片层级；首页聚焦对话与四类快捷任务卡片，左侧抽屉统一收口会话列表与四大本机工具入口（工作区 / 终端 / 浏览器 / 设置）。
  - 精简设置页为 5 个清晰分区：模型与 API、手机原生权限与无障碍自动化（含实时系统无障碍状态与一键跳转开启）、本地 Skills（`SKILL.md`）、本地环境与工具、外观与关于。

## v2.18.0 — Android 原生能力：权限 broker、通知分类与存储前置检查

本版按 `docs/android-roadmap.md` §5 收口 Android 原生能力。**以「验证 + 补缺口」为主，不重写既有分享 / 文件 / 通知管线**：分享入站出站、SAF 备份、锁屏隐私、缓存配额沿用前序版本实现，只修真实缺口。逐条实现 / 缺口矩阵见 `docs/android-v2.18-gap-matrix.md`。

- **AND-5 权限 broker：永久拒绝可识别、可引导** — 新增 `PermissionAskResult` / `PermissionRequestGuard.classify`：已授权 → `GRANTED`；本 Activity 生命周期内尚未请求 → `REQUESTED`（只弹一次系统框）；已请求且系统不再展示 rationale → `PERMANENTLY_DENIED`。`PhoneIntentManager` 的 7 个权限点（日历读写、短信读、联系人、拨号、发短信）统一走 `permissionError()`：永久拒绝返回 `permission_permanently_denied` + `settingsRequired: true`，不再谎称「已请求，请授权后重试」；参数带 `runAttemptId` 时原样回传，便于把引导绑定到具体 run。Dart 侧 `phone_tools` 对两种错误码都给出「系统设置 → 应用 → ClawChat → 权限」的可执行文案（永久拒绝额外说明系统不会再弹框），工具卡片 `_needsPermissionFix` 对两种错误码都显示「打开权限设置」按钮。**撤销后仍能恢复**：`ensurePermission` 每次调用都重新读取实时授权，不缓存结果；权限弹框仍严格限制为每个权限每个 Activity 一次。
- **AND-4 通知：渠道分类修正** — 新增 `NotificationChannelCatalog`（可 JVM 单测）：`clawchat_status_v2`（`IMPORTANCE_LOW`，静默进度）、`clawchat_approval_v1`（`IMPORTANCE_HIGH`，工具审批与后台任务复查）、`clawchat_agent_complete_v2`（完成提醒），并保留旧 `clawchat_main` 通道用于更新既有通知。修复点：审批提示此前与静默状态通知共用低优先级渠道，agent 卡在等待确认时可能完全无提示；现在按「是否需要用户动作」选渠道，`canShowApprovalNotification` 也改为读取待确认渠道。锁屏隐私不变（`VISIBILITY_PRIVATE` + 通用 `publicVersion`），新渠道全部 `lockscreenVisibility = PRIVATE`；空完成文案沿用「点击查看回复」兜底。
- **AND-6 存储与清理：统一低存储前置检查** — 新增 `StorageBudget`（64 MiB 基准 + 调用方额外需求，可注入可用空间读取器）：已接入多目标备份（空间不足**不生成包、不写任何目标**，所有目标记失败并给出可执行文案）与技能包导入（URL / 本地路径，空间不足在**任何 staging 命令之前**失败）。决策：**未知可用空间不阻塞**（读取失败或平台未上报时按 `unknown` 放行，写入自身的错误路径仍然可见），避免误报满盘让正常设备无法导入 / 备份；真正的失败不静默。
- **AND-1 / AND-2 / AND-3 验证结论** — 分享入站（`ACTION_SEND` / `ACTION_SEND_MULTIPLE`、文本/主题/URI 上限 64 KB / 1 KB / 64、缓存配额 64 MiB / 64 文件、不可读来源 fail-closed 反馈）、分享出站（长文本截断提示 + 原生上限）、SAF 导入导出与多目标备份（每个目标独立结果，取消保留本地包）均**已在前序版本实现**，本版未放宽任何语义；工作区范围规则与 `MANAGE_EXTERNAL_STORAGE` 仅限用户发起流程的约束不变。
- **测试** — 新增 `NotificationChannelCatalogTest.kt`（渠道互异、静默 vs 告警、无 `IMPORTANCE_NONE`、全部锁屏私有、按需选渠道）、`PermissionRequestGuardTest` 扩展 7 例（含撤销后重查、永久拒绝、reset）、`test/services/storage_budget_test.dart`（阈值 / 额外需求 / 未知 / 读取异常 / 文案）、`backup_run_service_test.dart` 新增满盘与未知空间两例、`skill_remote_import_security_test.dart` 新增满盘零 staging 一例、`phone_tools_test.dart` 与 `tool_call_card_test.dart` 各新增永久拒绝一例。

### 真机复现修复（第二轮：SAF 大小上限 / 紧凑弹窗 / 拒发草稿 / 通知正文）

- **超过上限的 SAF 导入不再静默失败（AND-3 / AND-6）** — 原生新增 `PickedContentLimits`：50 MiB 硬上限、`PICKED_CONTENT_TOO_LARGE` / `PICKED_CONTENT_INVALID` / `PICKED_CONTENT_UNAVAILABLE` 三个明确错误码，并用 `PickedContentTooLargeException` 回传 `limitBytes` / `actualBytes`；**声明大小超限时在打开流之前就拒绝**（不复制任何字节）。Dart 侧 `NativeBridge.stagePickedContentUri` 把该错误码翻译成带数字的 `AttachmentBudgetException`，`FileAttachmentService` 在**调用原生 staging 之前**先用选择器上报的 `size` 拦截，且**永不把大小错误降级成通用“无法读取”**（`failClosed` 分支同样抛大小错误）；`FilePickerException` 增加 `fileName`/`actualBytes`/`limitBytes`，文案形如「文件过大，未导入：big.zip（60.0 MB，上限 50.0 MB）…」。技能包导入（本地/远程）同样给出中文可执行文案（「技能包过大：…（26.0 MB，上限 25.0 MB）」），本地归档在**任何 storage 检查、scratch 目录或复制之前**按文件大小拒绝。测试：`PickedContentLimitsTest`（原生契约）、`file_attachment_service_test`（超限内容 URI 不触发 staging）、`skill_service_test`（超限归档零 proot 命令、零桥调用、无 staging 残留）、`chat_oversized_pick_test`（两端到端 SnackBar 文案含文件名与实际大小）。
- **紧凑态导出配置弹窗主按钮完整命中（AND-2/无障碍）** — 抽出 `lib/widgets/export_config_dialog.dart`：窄屏（< 380dp）或大字号（> 1.3×）时主按钮改为弹窗正文内的**全宽按钮**（不再被 `OverflowBar` 挤到屏幕边缘），所有布局下最小 48dp 高、文案不截断，并带独立 `Semantics(label: 导出配置, hint: …)` 节点；`settings_screen` 改为调用该弹窗。测试：`export_config_dialog_test`（320dp 窄屏、1.8× 大字号下角点点击命中、语义节点含 isButton/isEnabled/tap、宽屏仍走 action row）。
- **发送被拒绝时不再丢草稿（显式重试入口）** — `sendMessageWithWorkspaceImports` 改为返回**接受结果**：只有 run 已持久化接受（或消息已入队）才返回 `true`；所有拒绝路径（缺 API Key、会话删除中、并发上限、持久化失败、远程仅文本等）在 `finally` 中返回 `false`。`chat_screen` 收到 `false` 时**保留草稿与附件**，并显示「消息未发送，草稿已保留（原因）」；缺凭据时提供「去设置」入口。仍**不自动重跑**：失败 run 的新消息由用户显式发送才启动新 run（回归测试覆盖）。另修：`notifyListeners()` 在 `dispose()` 之后静默丢弃（迟到的 run 续作不再触发 disposed 断言），`dispose()` 幂等。
- **通知正文合规复核（AND-4）** — 锁屏：审批 publicCopy 在携带凭据的 destination（含 `api_key=`、`Bearer`、命令、电话号码）下仍只输出通用文案（新增 Kotlin 用例）；`publicVersion` / `VISIBILITY_PRIVATE` 由源码守卫逐 builder 校验（`AgentTaskService`/`MainActivity`），终端前台通知补 `VISIBILITY_PRIVATE`，且全套通知无 `setBypassDnd(true)`/`setSound(`（免打扰由系统决定）。解锁态：新增 `ChatProvider.maskConfiguredSecretsForNotification`（环境变量 + 各 Provider API Key），通知预览在进入原生之前先掩码；测试断言流式回显 env secret 与 API Key 时通知预览均不含明文。
- **可本机验证的通知/权限/备份补测（AND-4/AND-5/AND-6）** — 抽出 `AgentNotificationIds`（会话与完成通知 id 稳定、并行会话不碰撞、完成不覆盖运行中）并加 Kotlin 用例；多目标备份新增**真实目录**用例（两个成功目标落盘字节精确一致、失败目标不留半成品、本地包保留待重试）；`phone_tools` 新增表驱动用例覆盖日历读/写、短信读/发、联系人、电话六个权限点均返回带中文标签与「系统设置」指引的 `permission_required`；新增 `android_notification_privacy_source_test`（锁屏通用文案、完成通知可点击且 auto-cancel、每会话独立通知 id + group summary、无免打扰绕过、终端通知无用户内容）。

### 最终复核修复（第三轮：远程附件拒绝 / 备份原子发布）

- **远程 Agent + 工作区附件 → 发送前明确拒绝（不伪造发送）** — `_sendMessage` 在进入 `_sendRemoteAgentMessage` 之前检查 `workspaceImports`：非空即 fail-closed，置错误文案「远程 Agent 不支持工作区附件导入：请在本地会话中发送，或先移除附件后重试。」，**不发起任何远程请求**，并保持 `acceptance=false`。`chat_screen` 收到拒绝后**保留草稿与附件（receipt 仍归草稿所有）**，不再丢弃 receipt；被拒路径不 ACK、不丢弃、不写入会话（无孤儿 receipt）。远程会话的纯文本发送行为不变。回归测试：`remote_agent_chat_provider_test`（无远程请求、零 ACK/丢弃、会话无消息无 marker、纯文本仍可发送）+ `chat_attachment_receipt_lifecycle_source_test`（拒绝分支不含 `discardWorkspaceImport`）。
- **备份包与目标文件改为临时文件 + 原子发布** — 新增 `lib/services/atomic_file_write.dart`：先写**同目录随机 `.part`** 文件、`flush()`（fsync）后 `close()`，再 `rename` 覆盖最终路径；**任何异常（含写一半、rename 失败、满盘竞态）都会删除 `.part`**，最终路径要么不存在、要么是完整包。`FileBackupPackageStore.save`（本地暂存包，支持注入 rename 供测试）与 `BackupDestination.folder`（每个备份目标）都改用它。另修：本地包未成功暂存时不再谎称「已保留本地包」（`localPackageKept` 只在暂存成功后为 true，失败时 `localPackagePath` 保持为空）。回归测试：写一半失败无半成品、rename 失败目标路径不存在且目录为空、暂存失败不报「保留」、多目标真实目录一成功一失败且全树无 `.part` 残留。

### 最终复核修复（第四轮：配置导入 50 MiB 硬上限）

- **设置 → 数据与恢复 → 导入配置：超限在选择后立即 fail-closed** — `ConfigExportService` 新增 `maxImportBytes = 50 MiB`、`ConfigImportTooLargeException`、`ConfigImportUnreadableException` 与 `configImportSizeError(...)`。`settings_screen._importConfig` 现在：① 用**选择器上报的声明大小**在读取 / 复制 / staging / 解析之前拦截（超限文案含**文件名 + 实际大小 + 上限**：「配置文件过大，未导入：huge-config.json（60.0MB，上限 50.0MB）…」）；② 无可用路径时给出可执行提示（不再静默 return）；③ 读取改为 `BoundedFileReader.readBytes` + 字节数复查，**选择后变大的文件同样无法越界**，读取失败统一为「无法读取配置文件 xxx。请换一个文件或重新选择。」；④ `importConfig` / `previewImport` 增加二次硬上限（任何调用方都无法解析超限载荷，且在写入任何偏好之前抛出）。**零 staging、零残留**：配置导入不经过原生 staging，超限路径连文件都不会被打开。
- 测试：`config_export_service_test`（上限为 50 MiB、边界值放行、超限消息含文件名/大小/上限、`checkImportBytes` fail-closed、超限载荷在写入任何偏好之前被拒、`previewImport` 同样拒绝）；新增 `test/screens/settings_config_import_limit_test.dart`（Widget：60 MiB 选择 → 可见文案含文件名+60.0MB+上限 50.0MB 且无 staging 调用、无「导入配置失败」；无路径选择 → 「无法读取配置文件」提示；恰好 50 MiB → 不被大小守卫拒绝且无 staging）。

### 真机验收与 Residual in 2.18.0

- 远程 Agent 的 workspace import 在本版**按设计拒绝**（不是待补功能）：协议没有 receipt acknowledgement，因此带 receipt 的发送在本地就被拦下并给出可执行提示；最新设备因附件选择器限制未能实际生成 receipt，代码测试仍覆盖零请求、零 ACK/丢弃与草稿保留。
- 最新封板 APK `f0e94b00bad0604413e371bdd9265275a99311427af8e947f9f9aff354b5dd07` 已实测通过：配置导入 60 MiB 上限且无残留、窄屏大字导出按钮、无凭据保留草稿、通知关闭、DND 新通知静音、多会话通知、v2.17 journal、v2.16 workspace/file-browser。
- 仍为 `PARTIAL` / `NOT RUN`：分享四来源与完整出站矩阵、锁屏实际渲染、电话 / 发短信权限与设置撤销、接近满盘、真机备份失败 / 取消注入、通用 SAF 大文件缓存，以及远程 receipt 真机触发。联系人 / 短信拒绝与永久拒绝有同 hash 前一轮证据；失败 / 中断会话显式重发也有同 hash 前一轮证据。
- 本版不宣称“全矩阵通过”；逐项状态与证据见 `docs/android-v2.18-gap-matrix.md` §9。所有未运行项保持明确标注，不能用静态测试或旧 APK 结果替代。
- 永久拒绝判定依赖 `shouldShowRequestPermissionRationale`，部分厂商 ROM 行为有差异，需真机确认。
- 权限请求的 run 绑定停在工具 / 审批层（`ToolApprovalRequest.runAttemptId`）：Dart 各 action 只白名单转发原生参数，未把 run id 穿透进原生调用。
- 分享缓存 / 更新 staging 的配额与清理沿用既有实现，本版未新增后台清理策略。
- 不做端侧大模型；v2.18 不包含 v2.19 的网络韧性与 v2.20 的生态信任更新。

## v2.17.0 — Agent run journal、取消与恢复

- **持久化 run journal（仅本地、加密、有界、脱敏）** — 新增 `RunJournalEntry` / `RunJournalToolAttempt`：每次 run 记录 `runAttemptId`、`sessionId`、起止时间、终态与 `endReason`；每次工具尝试记录 `operationId`、工具名、风险档、策略阶段（proposed / 等待审批 / 已批准 / 已开始 / 结果已保存 / 失败 / 中断）与 `outcomeKnown`。**不保存任何参数、提示词、结果或凭据**：载荷字段是白名单，测试断言整个 payload 不含 `arguments` / `result` / `content` / `prompt` / `apiKey`。存储走加密应用私有存储 `clawchat.run_journal.v1`（sha256 信封，复用与信任标记同一加密桥），上限 24 个 run、每个 run 64 次尝试；损坏或校验不符时 fail-closed（显示为空但仍可写新记录），并保留手动清理入口（设置 → 数据管理 → 运行日志）。
- **取消语义不放松** — 取消仍保留已生成文本与已完成/已持久化的工具结果；没有结果的工具尝试写 unknown。journal 把终态分为 completed / cancelled / failed / interrupted / unknown_outcome：**任何无法证明结果的终态（包括取消与失败）都会降级为 `unknown_outcome`**，不会显示为成功或干净的取消；终态由既有前台服务停止路径同时收尾，取消后不自动重试、不重复工具调用（源码守卫与既有取消回归测试覆盖）。
- **进程被杀 / 重启只展示不重跑** — 启动时 `reconcileAtStartup` 把仍是 `running` 的记录标为 `interrupted`（`process_death`），把 `started` 的尝试标为中断且结果未知；在此之前不启动任何模型或工具。手动继续仍在会话横幅 / Agent Run Center，产生新的 `runAttemptId` 与新 `operationId`；journal 页面只是只读视图，没有任何 resume/retry/approve 动作。
- **前台生命周期收敛** — 终态（完成 / 失败 / 取消）沿既有路径停止前台服务，通知保持粗粒度且不包含正文或参数；`RECEIVE_BOOT_COMPLETED` 仍仅供 `CommandCleanupJobService` 做清理，`AgentTaskService` 无任何 boot 入口（新增源码守卫）。
- **边界收敛（不做大重构）** — journal 模型/服务作为独立的 Run/ToolAttempt 记录边界，`ChatProvider` 只在既有生命周期点接入 begin / mirror / end / reconcile，不重写状态机；写入等待有界（2s），失败只标记记录不完整并显示出来，不阻塞也不冒充成功。
- **审查修复（第三轮：终态收尾全覆盖 / writer 真串行）** —
  - **终态收尾全覆盖**：stream `onError` / `onDone`（流中断）、初次 encrypted recovery 空载荷与重试失败、model fallback（成功与失败）、AgentError / provider 异常、取消、dismiss、截断删除、partial-response 保存等路径统一为「先 await 终态 journal 提交（失败/超时也记录 incomplete，sticky），再清/存 recovery marker，再发布终态」；stream 同步回调里的清 marker 改为 `_endRunFromStreamCallback` 延迟执行；`_persistAssistantFailureMarker` 增加 `terminal` 门槛——pre-fallback 失败不再提前清 marker（run 可能仍会用另一个模型继续），且 helper 不再自己清 marker。
  - **writer 真串行**：移除「前序超过 2s 跳过」逻辑；显式互斥队列只在**前序底层 write 真正完成后**才启动下一个 operation，2s 仅为调用方等待 deadline（超时只标记 incomplete，不解除串行链）；store 以单调 revision 在底层写完成后校验并拒绝 stale payload。新增 delayed-storage 测试：A 的底层 write 未完成时 B 完全不触底 store；A 落地后 B 才开始且 revision 递增，最终内容为最新 payload。
  - 保留 H3 sticky incomplete、M1 envelope 预算与 M2 UI guards 不回归。
- **审查修复（第二轮：全终态屏障 / 严格 writer / sticky 不完整 / envelope 预算）** —
  - **H1 统一终态顺序**：所有会丢弃 recovery marker 或宣告终态的路径（正常完成、加密内容重试成功、模型 fallback 成功、AgentError/Provider 异常、取消、dismiss、截断删除、流式 AgentComplete）统一为「先有界等待 journal 终态提交（超时/失败则记录 incomplete），再清 marker / 保存 marker / 发布终态 / notify」；`AgentComplete` 的同步回调不再直接清 marker，改由被 await 的终态路径 `_completePositiveTerminal` 完成；终态消息落盘失败时不再宣称干净完成（journal 记 `interrupted/terminal_persist_failed`，marker 保留待用户确认）。
  - **H2 严格 writer 队列**：显式互斥队列保证 commit 严格串行（不再依赖跨 future 等待，也不会因超时而让旧写晚到覆盖新写），store 额外做单调 revision 的原子拒绝（stale payload 直接丢弃）；调用方等待仍有 2s 上限，队列积压超过上限立即失败并记 incomplete。
  - **H3 sticky 不完整**：同一 `runAttemptId` 一旦有 commit 失败/超时，后续成功提交不会清除该标记（只有新 run 或 clear/裁剪才重置），且该 run 的终态一律降级为 `unknown_outcome`。
  - **M1 envelope 预算统一**：service 裁剪时为 schema/revision/checksum 信封预留 512B，store 对最终信封再做 96KB 硬上限，二者不再互相打架。
  - **UI 守卫**：`run_journal_screen` 所有 await 后有 mounted + generation 守卫，新增 dispose race 与陈旧读取测试；`test/flutter_test_config.dart` 让 widget 测试默认使用内存 journal（生产为加密平台存储）。
- **第一轮审查修复（commit barrier / 字节预算 / UI 守卫）** — beginRun、工具 dispatch 前的 attempt transition、终态（含清除 recovery marker 之前）改为**有界可观察的 commit barrier**：写入有 `RunJournalService.commitTimeout`（2s）上限，超时或失败把该 run 标记为 incomplete（`isRunIncomplete` / `writeFailed`），UI 明确显示“日志可能不完整”，绝不假称完整轨迹；journal 仍不参与执行授权（recovery marker 仍是唯一安全权威）。实际执行 `maxRunJournalPayloadBytes`（96 KB UTF-8）：service 先按“优先裁剪最旧终态记录、无安全可裁则 fail-closed”的策略处理，store 再做硬上限二次拒绝；不再只依赖 24/64 次数上限。`run_journal_screen` 所有 await 后增加 mounted + generation 守卫，迟到的读取不再写回已销毁或已被新刷新取代的状态。
- **测试** — 新增 `test/models/run_journal_test.dart`（严格 JSON / 脱敏 / 边界 / markInterrupted）、`test/services/run_journal_service_test.dart`（终态降级、上限、启动 reconcile、损坏 fail-closed、加密信封篡改、载荷白名单）、`test/services/run_journal_commit_barrier_test.dart`（提交顺序、滞死/失败 store、重启窗口、96 KB 预算裁剪、store 硬拒绝）、`test/services/run_lifecycle_source_test.dart`（journal 无执行 API、启动不重跑、boot 边界、终态停服务）、`test/screens/run_journal_screen_test.dart`（中断展示、清理确认、dispose race、陈旧读取不覆盖新刷新、写入失败可见）。

### Residual in 2.17.0

- 远程 Agent run 仍只用会话 recovery marker，不写 journal（下个版本可补）。
- 本版为 Android 侧载交付；强杀/崩溃/取消/重启真机矩阵（`docs/android-roadmap.md` §4.4）仍需在至少两台真机上执行，未跑项必须标 NOT RUN。
- journal **不提供导出/分享**（只在设置里查看与清理），也未做 Session/Run/ToolAttempt/Machine 的完整对象拆分（降级为后续版本）。
- 不做端侧大模型；不做 v2.18 的权限 broker 或 v2.19 的网络韧性。

## v2.16.0 — Android P0：工作区点击区域、键盘布局与发布质量

- **宽横屏工作区 chip 的整块点击区域** — 聊天顶栏的工作区控件从标题区移入 actions 槽：标题是 AppBar 的 header 语义节点，会把子控件的标签吸收进标题，而可点击的只是 24dp 高的药丸本体，不是整块可见区域。现在它是独立控件，拥有自己的 semantics 节点（label + button + tap 指向同一动作）与 48dp 命中盒（宽度贴合药丸、上限 160dp，不会伸到旁边按钮下面）；宽横屏、320dp 与 200% 字体下，可见区域内的任意位置（含四角）与读屏激活都会进入工作区页。
- **工作区命名页取消按钮** — AppBar leading 宽度随字体缩放增长（`max(56, 2×label + 24)`），取消按钮填满整个 slot（最小 48×56），标签不再被固定 56dp 挤压到自身点击盒之外；窄屏、200% 字体与 IME 打开时点击角点仍能关闭页面。
- **横屏 + IME 的输入区不再溢出** — 800×360 + 键盘时聊天 body 只有约 104dp，输入区两行 48dp 内容会溢出（RenderFlex overflow 17px）。现在输入区可滚动内容高度按“body 高度 − 消息列表最小 96dp − 输入区垂直内边距”封顶、底部锚定滚动，并在矮窗口下隐藏纯信息性的执行上下文行；文本输入行始终可见，键盘关闭后信息行恢复。
- **测试** — 新增 `test/screens/workspace_hit_target_test.dart`（6 个 widget 测试）：宽横屏 chip 七点采样 + 语义动作导航、320dp/200% 紧凑 chip、IME 打开时 chip 与输入行、命名页取消按钮整个 slot 与角点点击、320dp/200% + 键盘下的取消与字段布局。既有 `chat_screen_render_window_test.dart`、`workspaces_screen_test.dart` 保持通过。
- **版本与门禁** — pubspec `2.16.0+16`、`lib/constants.dart` 2.16.0、CHANGELOG 顶部 v2.16.0 三者一致（build number 递增）；`flutter analyze` 0 issue，`flutter test --no-pub` 全绿，`./gradlew :app:testDebugUnitTest` 全绿，`dart run tool/skill_evals/run_skill_evals.dart` PASS。

### Residual in 2.16.0

- 本版仍为 Android 侧载交付；真机矩阵（多机型 × 320dp/200% / 横屏 + IME / 折叠姿态）需按 `docs/android-roadmap.md` §3 在至少两台真机上执行，未跑项必须标记 NOT RUN。
- 矮窗口（键盘打开且 body 高度 < 200dp）下执行上下文行隐藏，键盘关闭后自动恢复；这是版面取舍，不是功能删除。
- 本版不做端侧大模型（见 `docs/android-roadmap.md` §1.3），也不涉及 v2.17 的 run journal / 架构拆分。
- 既有非阻断项：仓库中已跟踪的 Android 构建日志、生成文件仍建议在后续清理提交中处理。

## v2.15.0 — Local automation, memory visibility, workflow templates

- **计划执行（本地计划）** — 已批准的本地任务可以排下一次时间：一次性或每 15–1440 分钟，支持暂停 / 继续 / 删除、下次运行提示、失败次数与重试上限、最多 20 条执行历史。计划存储在 `clawchat_scheduled_tasks_v1`，只保存 `taskId` 与调度元数据（任务内容仍留在加密的后台任务存储）。**没有执行 API**：到期后计划只进入“等待确认”，实际运行仍走任务中心的人工确认与既有审批策略；一次性计划跑完即结束，需要新的时间才会再跑，间隔计划按计划时间推进而不补跑错过的次数。新建计划必须勾选“到期后需要我再次确认才会执行”。入口：任务中心 → 计划执行。
- **记忆可见性** — 记忆管理为每条事实标明 `用户确认（可信）` 或 `来自 <source>`，删除按钮改用 `forgetFact(text)`，使事实与其信任记录一起移除。新增“本轮记忆”（聊天命令面板）：显示**最近一次回复实际注入**的记忆快照与来源，因为是运行快照，事后改开关不会改写当时用了什么。每个会话可单独开关记忆（与全局值一致时清除覆盖、回到跟随全局，旧设置语义不变），全局开关、覆盖值与最终生效值分别显示。会话覆盖从 guest 可写的 `root/.clawchat_memory_sessions.json` 迁到加密应用私有存储（`clawchat.memory_session_modes.v1`，sha256 信封）：旧文件不再被读取、只被检测并退休，被 agent shell 改写的 `enabled` 不再生效；存储损坏（非 Map / schema 错误 / 校验和不符 / 读不到）按 **disabled 优先**，用户再次设置开关即重写合格式存储。信任标志存储同样收紧：合法 JSON 但顶层不是 Map、键或值类型不对、未知来源名都标记为整份加载失败，所有事实按不可信处理且不被静默修复。不可信事实仍进入 Untrusted memories 段落与运行期 taint 集合。
- **工作流模板** — 技能与扩展新增“工作流模板”：内置 2 个本地模板（每日工作总结：workspace 读写 + memory 读取；日程提醒草稿：手机日历读取 + workspace 写入）。安装前预览所需权限、是否联网、会接触的隐私数据、风险说明，以及安装会写入的 capability 清单；校验拒绝未知能力、超过 16 KiB 的正文，以及正文包含 `http(s)://` / `curl` / `wget` 的模板。模板正文在应用内编译（无 URL 字段、无远程下载），安装写入 `workspace/skills/<id>/SKILL.md` 与受控的 `skill.json`（声明 tools / filesystem / android / networkDomains / riskTier，并带 sha256 自校验摘要），上一份包文件保留为 `.rollback`。清单是唯一能力来源：`scanSkills` 按带清单技能读取且能力快照与预览一致，清单被改动即判无效；启用必须通过既有已安装技能同意流程记录 grant（否则 `setEnabled` 返回 `template_consent_required`），正文或清单变化后需重新同意；运行期未声明的工具被 `skill_tool_undeclared` 拒绝，文件读写仍是显式 `skill_filesystem_unenforceable` 拒绝，可按包回滚且回滚后保持禁用。

### Residual in 2.15.0

- 计划不会在应用未运行、被杀或重启后自动恢复执行，也没有系统闹钟 / WorkManager 触发；`due()` 只是本地查询，重启后仍需用户在任务中心确认。
- 模板只有“上一份包（正文 + 清单）”这一级回滚，没有版本仓库或签名。
- 从旧版本升级时，如果 guest 可写的 `root/.clawchat_memory_sessions.json` 仍存在，本次启动按 disabled 优先且不导入其内容；文件被退休后下一次启动回到全局设置，用户重新设置会话开关即可。
- 本路线没有原生 Android 代码改动，也是唯一没有设备验证的部分。

## v2.14.0 — Multi-destination backup

- **A backup run can write one config package to several local folders** — 数据管理 adds 多目标备份 beside the existing single-file 导出配置. The run stages the existing export package locally, writes it to each folder chosen through the existing file picker, shows per-destination progress, and can be cancelled; each destination is recorded success or failure, secrets stay redacted unless the user confirms the existing plaintext option, and the staged local package is deleted only after every selected destination succeeds (a failed or cancelled run leaves it for a retry). Restore still uses the existing import preview.
- **Provider routing and bounded summary** — a selected model group now resolves only members whose provider profile has a usable credential (an API key, or an explicitly configured keyless local / self-hosted base URL) and fails with the existing missing-key message when none remain, instead of silently falling through to an unrelated profile. Manual context summary is bounded to 30 seconds and 2 model calls, reports started / summarizing / done / failed, and a cancel or timeout keeps the previous summary.
- **Long pastes become chips, hardware shortcuts live at the shell** — a paste over 800 characters or 20 lines into the composer becomes a `[Pasted#N]` chip, so the composer stays short; tapping the chip shows the full text and offers removal, and sending expands every token back to the full text in order so the model receives it intact. Ctrl/Cmd+N creates a new chat and Ctrl/Cmd+F opens the current-conversation search, wired at the app shell so they work on every route; neither key is taken while another editable text field has focus, while the composer keeps Ctrl/Cmd+N.
- **Chat reading width and reply actions** — on a wide (dual-pane) chat pane the message list, composer, and agent status now share one 860dp reading column and stay centered, while phone width keeps its previous rule. The message action sheet gains 复制全文 and 复制纯文本 (plain text drops the markdown markers), and a user message gains 从此处删除, which removes that message and every later message after a confirmation and refuses while the session is sending. A tool result that carries an image (a data URL or an image path) is shown in the tool card. A model stream that ends before its completion event (a dropped connection, for example) keeps the text already produced and marks the turn interrupted instead of discarding the partial assistant message.
- **Second-review hardening** — every agent notification (session status, tool approval, completion, background-task lease, group summary, auto-approved tool) is `VISIBILITY_PRIVATE` with a generic `publicVersion`, and the multi-task summary no longer repeats session titles; the MCP stdio write path rejects an oversized UTF-8 frame, serializes every frame per child, and settles pending requests immediately when a write fails; the exported share Intent bounds `EXTRA_TEXT` (64 KB), `EXTRA_SUBJECT` (1 KB), and the stream-URI list (64) natively, with a second Dart cap; a platform call that can no longer reach Dart fails with `ACTIVITY_DESTROYED` / `PLATFORM_CALL_CANCELLED` instead of leaving the future pending; Android backup now keeps chat history and non-secret settings while still excluding the encrypted credential store; the build pins NDK 27.0.12077973 (the highest version requested by the plugin matrix).
- **Third-review hardening** — `readRootfsFileBytes` now reads through the JNI broker's descriptor-relative walk (`openat` with `O_NOFOLLOW` on every component, `O_NONBLOCK` on the final file, `fstat` type and link-count verification, identity re-check after the bounded read), so a concurrent writer cannot swap a parent-directory symlink, a FIFO or device node, or a larger file into the read; `FlutterSharedPreferences.xml` is excluded from Android backup again, so a legacy plaintext `api_key` / `env_vars` from an upgraded install can never enter a backup or device transfer, while non-secret settings travel in an allowlisted `clawchat_settings_backup.json` snapshot; and `cache/shared_intents` now has a total byte and file-count quota that prunes the oldest shared images before each write and rejects a write that cannot fit.
- **Fourth-review hardening** — the share cache writes into a random `.part` file first: a failed or interrupted provider read deletes the temp file and never evicts a cached image, and the final name is only published by an atomic rename after the quota plan is accepted. Share URIs are deduplicated before the 64-item cap, so a sender that repeats one URI cannot starve a genuinely new attachment. The settings mirror now also carries non-secret provider profile identity metadata (id, name, model, sampling parameters — never the API key or base URL), and the restore runs profile placeholders first so restored model groups and the active selection survive on a new device. `importAllSettings` is now a `Future<void>` that awaits every preferences, model-group and profile write, and the fresh-restore marker is written only after all of them succeed, so an interrupted restore is retried on the next launch instead of being silently consumed.

### Residual in 2.14.0

- Legacy memory import cannot grant user trust; MCP stdio lines are capped in both directions and stdin writes are serialized per child; every agent notification is lock-screen private; `read_file` is bounded natively and `readRootfsFileBytes` reads descriptor-relative; Android backup excludes `FlutterSharedPreferences.xml` and restores settings from an allowlisted mirror; the share-image cache has a total quota; AGP is 8.13.2 and the NDK is pinned to 27.0.12077973.
- Tool-result image blocks land in this same version (2.14.0); they were not exercised on a device here.
- SAF device verification and the on-device MCP stdio smoke are **NOT RUN** and stay deferred to a later physical-device pass. No device pass is claimed for 2.14.0.
- The I7 runtime split is not part of this release.

## v2.10.0 — Linux Runtime Health

### Linux runtime
- **System Health covers the machine, not just the container** — the health destination now reports the disk used by the rootfs and its `/root/workspace`, the guest `resolv.conf` DNS status, and the last command state (running / exited / unknown). Every check is read-only local state: it starts no proot process, mounts no shared storage, and adds no telemetry or health score. Low free space, a missing nameserver, and an unknown last command ask the user to act; a failed check stays **unknown**, never ready.
- **Command lifecycle in chat** — a bash attempt shows `started`, `running`, `completed`, `cancelled`, or `interrupted-unknown`. The `running` signal comes from the live tooling status, `cancelled` from the existing cancellation result, and `interrupted-unknown` from the interrupted run marker. After the app is killed mid-command the card states that the command did not finish; there is no silent retry.
- **Workspace boundary** — agent bash still does not bind `/storage` or `/sdcard`. A Dart regression test pins the `mountStorage: false` argument and the absence of any storage-mount input, and a JVM test pins the native flag builder (`buildInstallCommand(..., mountStorage = false)`) against a default `/storage` bind. `MANAGE_EXTERNAL_STORAGE` is retained for user-initiated flows only; it never becomes an agent-bash bind.
- **No new durable process** — this lane adds no daemon, MCP supervisor, or additional foreground-service owner. It tracks user-started commands tied to an agent run or one-shot terminal/bash.

## v2.9.0 — Phone Senses

### Phone data and actions
- **Split phone tools** — `phone_read` (calendar, SMS, contacts), `phone_act` (alarm, share, navigation, calendar UI), and `phone_send` (call, SMS). `phone_intent` stays registered but hidden as a one-version compatibility alias.
- **SMS read** — `listSms` / `getSms` with `READ_SMS` requested at first use. Bounded snippets (280 chars) and bodies (4000 chars), default limit 20 / max 50, no `RECEIVE_SMS`, no broadcast watcher, no body logging.
- **Tighter calendar and contacts reads** — calendar default window is start of today → +7 days, with a title/location/description query, default limit 20 / max 50, `allDay`, local ISO times, and a redacted `description` (URLs, emails, `tel:`). Contacts accept a query, or a limit capped at 10, so the address book is never dumped.
- **Outbound stays default-off** — `phone_send` returns `disabled_by_user` until the matching setting is on; SMS still confirms per send and fails closed when the app is not resumed.

### Untrusted tool data
- **Run-scoped taint** — `phone_read` results and `web_fetch` / `web_search` bodies are tagged `trust: untrusted` on the transcript entry and feed a run-scoped taint set. A tainted destination is hard-denied for `phone_send`, the local-handoff `phone_act` actions, `bash` network exfil, and the hidden `phone_intent` alias.
- **Complete `bash` network matcher** — beyond `curl` / `wget` / `nc`, a tainted destination is hard-denied for `busybox wget`, `python3` / `python` using `urllib` / `http.client` / `requests`, `git` `clone` / `fetch` / `push` / `ls-remote`, the `node` / `nodejs` / `bun` deny class below, and any unknown binary whose arguments carry a tainted URL or host. This is not a default-deny outbound firewall.
- **Match bar** — the deny also fires on URLs, hosts, `tel:` numbers, and emails extracted from the untrusted payload, so an SMS that says `go to evil.example` blocks `curl https://evil.example` and `openWeb` even though the tool argument is not a raw substring of the SMS.
- **Memory laundering is closed** — a `memory_write` of a value that arrived from untrusted tool data is stored as untrusted; a later `memory_get` re-seeds the run taint set with the original source, so a subsequent `curl` / `phone_send` of that value is hard-denied. The trust flags live in **encrypted app storage** (`flutter_secure_storage`, key `clawchat.memory_untrusted.v1`), not a file the guest shell can rewrite; the pre-2.9.0 rootfs file and the interim plain file are imported once (merged) and deleted. An absent or unreadable trust entry with stored facts, and any fact with no recorded provenance, fails closed as untrusted. Untrusted facts are also listed under a separate **Untrusted memories** prompt heading, and the run taint set is seeded from them at run start even when the session replays no tool result. The flag clears when the user deletes the fact in Settings (or the exact stored text is confirmed through `MemoryService.confirmMemoryText`, which is not a model-facing tool); an ordinary user-typed write stays trusted. If the trust store cannot be read, every stored fact is treated as untrusted.
- **History replay is enforced** — at the start of a run the taint set is seeded from prior transcript tool results whose `trust` is `untrusted`, so a phone number read in one turn still hard-denies `phone_send` in the next. Only the **triggering** user message clears a value; an older typed URL does not.
- **Background share is checked** — before a `share_text_v1` task runs, its text is compared with untrusted tool-result values already in the session transcript; a match denies the task. An unreadable transcript fails closed.
- **Web→web follow is Ask** — following a link found in fetched content shows the approval card with the exact URL, in-app and in the background notification (which carries the URL as `detail`), even when Auto Allow is on. Web taint is only cleared for the exact URL the user confirmed.
- **Sequential tools only** — parallel tool execution is rejected before any tool starts, so a sibling call cannot race the taint set.
- **Behavior change** — following a link found in a fetched page used to be silent; it now requires Ask.
- **One canonicalization layer** — before every bash / phone / web match the argument is canonicalized: percent-decoding, one base64 layer (an argument fed to `base64 -d` / `--decode`, or a single argument that decodes to a URL, host, email, or phone), and empty-string quote-splitting (`""` / `''`). Nested encodings stay out.
- **Redirect hops are checked** — `web_fetch` keeps `followRedirects = false` and checks every `Location` hop against the run taint set, hard-denying before that hop is requested. A web→web chain that is not otherwise tainted still uses the existing Ask path.
- **`node` / `nodejs` / `bun`** — a named deny class like python: denied with a tainted URL or host, and an eval flag (`-e`, `--eval`, `-p`, `--print`) denied outright when any tainted value is in the command. `node` is **not** installed in the Alpine baseline.
- **Same-run file copies** — a `write_file` whose content matches the run taint set marks the normalized `/root/workspace` path; a later `read_file` of that path returns `trust: untrusted` with its original source and re-seeds the same run taint set; bash that reads that path while carrying a tainted destination is hard-denied. The path set is in-memory for the run only: a new run does not inherit file taint and nothing survives a restart.

### Permission recovery
- **One-tap Fix** — a `phone_read` result that returns `permission_required` shows a **打开权限设置** button in the chat tool card that opens the OS App details screen (`ACTION_APPLICATION_DETAILS_SETTINGS`). If the native open fails the text instruction remains and the run continues.
- **No prompt loop** — each runtime permission is requested at most once per activity lifetime; later calls return the stable `permission_required` code with the exact Settings path.

### Product boundary
- **PRODUCT.md** — thesis, the two runtimes, non-goals, privacy, and a written owner scenario for every manifest permission.
- **Settings** — “手机集成” is now “手机数据与动作”, with separate 读取 and 外发 rows. The existing `allow_phone_call` / `allow_sms` keys are preserved on upgrade.
- **Default system prompt** — describes the Alpine-hosted machine and the phone tools; it states that phone read works only after the runtime permission is granted.
- `READ_SMS` is added. `RECEIVE_BOOT_COMPLETED` is retained for the persisted cleanup job.

### Compatibility
- Includes the v2.6–v2.8 gates. Transcripts written before 2.9.0 have no `trust` field and read back as trusted. Memory entries written before 2.9.0 have no untrusted flag and read back as trusted.

### Known residual (not closed by 2.9.0)
- DNS rebinding, IP-literal versus hostname, and homograph / punycode domains are not detected: the matcher compares strings, not resolved addresses.
- There is no default-deny outbound firewall; an unknown binary with no tainted URL or host is allowed.
- Nested encodings, non-empty shell concatenation, shortlink services whose hop is never fetched, and `perl` / `eval` indirection are not covered.

## v2.13.0 — Background Honesty

- **The island is developer tooling** — Dynamic Island / floating status is behind Developer Mode and **off by default**. A normal install and the first agent run never prompt for `SYSTEM_ALERT_WINDOW`; the overlay permission is requested only after Developer Mode is on and the user enables the 灵动岛 / 悬浮状态 toggle. Turning Developer Mode off turns the island off and hides any existing overlay. The island code is kept, not deleted.
- **Notification copy describes the machine** — status lines read as a machine doing work (机器正在思考 / 机器正在执行工具 / 机器仍在运行), and the completion summary is 机器任务完成. Notification-only is the core path; the island is an add-on.
- **Stop cancels only that session** — the notification Stop action still cancels the single session that raised it, leaving parallel sessions running. Existing durable receipts and `unknown_outcome` behavior are unchanged; there is no automatic resume after process death or reboot, and `RECEIVE_BOOT_COMPLETED` is not used to start an agent run.

## v2.12.0 — MCP in proot

- **Run-scoped stdio MCP bridge** — Android now starts stdio MCP servers inside Alpine through a proot bridge instead of refusing them. A child starts for the agent run that needs its tools and is killed when that run ends, is cancelled, or the foreground-service lease drops. There is no durable MCP supervisor and no restart after process death.
- **Allowlisted environment, never inheritance** — the guest environment is only the fixed `HOME` / `PATH` / `LANG` / `TMPDIR` baseline plus the keys the user typed on that `McpServerConfig.env`. `GOOGLE_ACCESS_TOKEN` and other app secrets are never copied in. The values are written to an app-private launch script rather than the process argument vector. Docs and settings now state that MCP env is not the place for Gmail/Drive tokens.
- **A failed start is visible** — when proot is not ready, the child crashes, or a start times out, settings and the tool result show the reason instead of an empty tool list. The Alpine readiness answer is surfaced in the MCP settings section.
- **MCP results are untrusted** — every MCP tool result is tagged `trust: untrusted` with source `mcp` and enters the existing deny engine, so an MCP result cannot drive `phone_send`, the local-handoff `phone_act` sinks, or a tainted `curl` / web destination without the user typing or confirming the value.
- **Device smoke not run** — the on-device smoke (pinned stdio server starting for one run, listing a tool, executing it, child gone at run end) is **not run** in this lane and is not claimed as a device pass.

## v2.11.0 — Skills disposition

- **Fate table applied** — every bundled preset now has one explicit fate. `gws-calendar`, `gws-gmail`, `gws-drive`, `web-search`, `file-manager`, and `system-info` ship and are installed **disabled**; the existing legacy skill consent is the only unlock.
- **Google presets are Google API, not phone data** — settings and each preset state that Gmail / Drive / Calendar call Google APIs, there is **no in-app OAuth**, and the user must supply `GOOGLE_ACCESS_TOKEN` in environment variables. Asking about the phone calendar uses `phone_read` and does not require the token or `gws-calendar`.
- **`web-search` points at the host tool** — the preset now calls the built-in `web_search` / `web_fetch` tools instead of ad-hoc shell fetching.
- **`file-manager` and `system-info` rewritten** — `file-manager` describes workspace + Android SAF (not whole-device storage); `system-info` describes machine health in the Alpine/proot runtime (not `uname` presented as phone state).
- **`github`, `translator`, `code-review` leave the app bundle** — they move to `docs/skill-examples/` as examples. Left-over installed copies of the old preset IDs stay blocked, and `code-review` is not installed by default. A skill markdown still cannot grant `phone_send` or bypass Ask.

## v2.8.0 — Safe Background Tasks

### Durable local tasks

- **Preview-first task state** — Adds bounded protected local task records, explicit finite task definitions, durable receipts, recovery-required/unknown-outcome states, and no automatic retry or resume.
- **Owner-scoped foreground lease** — Native Android only holds a task owner lease and privacy-safe notification; request-level readiness, interruption fencing, collision-safe notification IDs, and stop isolation prevent effects without the active lease.
- **Two-confirmation external flow** — External work requires plan approval plus just-in-time confirmation with task-bound target evidence; task center recovery exposes inspect/discard only and never dispatches from notifications.

### Compatibility

- Includes the v2.7 fixed-schema result/action UI and all v2.6 Skill discovery, consent, import-inspection, authorization, and foldable-safety gates.

## v2.7.0 — Fixed Schema Results and Optional Rich Display

### Results and actions

- **Strict structured results** — Accepts only the bounded v1 document schema with deterministic plain-text projection, API chronology preservation, invalid-data fallback, and durable local presentation.
- **Native action lifecycle** — Keeps approval, hard-deny, skill authorization, fresh operation IDs, receipt persistence, restart reconciliation, and effect execution in native Flutter; the only initial action is the exact app-owned local memory write.
- **Accessible result UI** — Provides four fixed block renderers, 48dp semantics-aware controls, 200% text support, and compact/book/tabletop/IME geometry protection.

### Optional rich surface

- **MCP App-style supplement** — A host-owned fixed local WebView renderer can be explicitly expanded beside the native card for bounded detail display. It accepts no arbitrary HTML, URL, tool, secret, or payload; actions return only result/action IDs to the native policy and receipt path, and geometry changes collapse it safely.

## v2.6.2 — xd-skill Discovery and Consent Repair

### Skill Management

- **CLI skill discovery** — Finds skills installed by `xd-skill` under `/root/workspace/.agents/skills` in addition to App-managed skills under `/root/workspace/skills`.
- **Explicit consent and activation** — Shows CLI-managed skills in Settings, supports explicit consent/enable, and activates the uniquely installed skill by stable ID with fresh digest verification.
- **Ownership-safe actions** — Keeps Update, History, and Rollback disabled for CLI-managed skills so package lifecycle remains owned by `xd-skill`.
- **Conflict protection** — Excludes duplicate enabled IDs from the model index and rejects consent when the same stable ID exists at another installed path.

### Compatibility

- Preserves the v2.6.1 UI and brand refresh and the v2.6.0 Skill Eval, import-inspection, authorization, and foldable-safety gates.

## v2.6.1 — UI and Brand Refresh Integration

### User Experience

- **Focused chat surface** — Restores the grouped command menu, local-workspace empty state, reduced assistant chrome, and clearer session-aware actions.
- **Production-theme contrast** — Uses the real light and dark theme surfaces for selected sessions and keeps readable on-surface foregrounds.
- **Cleaner maintenance UI** — Reduces repeated bordered containers in settings and tool results while preserving existing interaction semantics.
- **Brand and privacy alignment** — Adds adaptive and round launcher icons, exposes the privacy policy from About, and aligns the public privacy copy with the local-first architecture.

### Compatibility

- Includes all v2.6.0 skill-eval, import-inspection, legacy-preset, authorization, and foldable-safety changes unchanged.
- Release builds now fail closed unless the official signing configuration is present, and the packaged APK signer, package, and version are verified before publication.

## v2.6.0 — Host-Owned Skill Evals and Safe Import Inspection

### Security and Quality Gates

- **Host-owned Skill Evals** — Binds all nine shipped skill assets to exact SHA-256 inventory entries, a closed repository-owned corpus, strict schemas, deterministic goldens, and positive/negative/near-miss coverage.
- **Inert device import inspection** — Parses bounded imported bytes without executing archive-provided scripts, tools, models, JavaScript, or network requests; reports only fixed rule IDs and count-only capability summaries.
- **Strict manifest parsing** — Rejects invalid UTF-8, BOMs, duplicate JSON keys, unknown fields, unsupported manifest versions, invalid integrity metadata, oversized files, unsafe archive paths, and duplicate normalized members before extraction.
- **Non-authorizing eval invariant** — A passing host eval or import inspection cannot bypass global hard denies, per-skill capability checks, Ask, Auto Allow eligibility, or recovery reauthorization.

### Bundled Preset Safety

- **Nine legacy presets locked** — Existing bundled presets remain unavailable with a fixed user-visible reason until their advertised behavior can be enforced by current runtime policy.
- **Catalog and runtime closure** — Locked presets cannot install, enable, enter the model index, load by ID/path, update, restore, or roll back; similarly named third-party nested skills remain unaffected.
- **Accessible status UI** — Locked states and import inspection summaries are covered at 320dp/200% text, book-fold hinge, tabletop posture, and IME layouts.

---

## v2.3.0 — Multi-Session Parallel AI

### New Features

- **多会话并行 Agent** — 多个 chat session 可同时运行 AI agent，每个 session 独立维护发送状态、streaming 文本、队列、LLM client 与错误状态
- **每会话通知** — Android 前台服务通知按 session 独立显示状态和预览，多任务时自动分组并显示 summary；通知栏停止按钮只取消对应 session
- **灵动岛轮播** — 后台多个 agent 同时运行时，悬浮窗灵动岛每 3 秒轮播不同 session 的状态；单 session 时保持原有无编号展示
- **Session 状态指示** — 会话列表显示 agent 运行状态 badge，便于快速识别正在思考、回复、执行工具或出错的会话

### Bug Fixes

- **删除运行中会话** — 删除 session 前会先取消该 session 的 agent 并清理状态，避免残留通知或后台任务
- **并发工具授权** — 非当前 session 的工具授权按后台任务处理，不会抢占当前会话的授权弹窗
- **环境变量修改提示** — 有 agent 运行时修改环境变量会提示“下次启动 Agent 时生效”

---

## v2.2.0 — Message Queue, Config Backup & Agent UX

### New Features

- **消息队列** — AI 回复过程中可以继续输入和发送消息，FIFO 排队（上限 3 条），当前回复完成后自动发送下一条。取消 agent 时队列保留，用户可手动发送或清空
- **配置导入/导出** — 支持将 Provider Profiles（含 API 密钥）、环境变量、应用设置导出为 JSON 文件。默认 AES-256-GCM 加密（PBKDF2-SHA256 密钥推导），可选明文导出（带风险提示）。导入支持预览、密码解密、冲突策略（合并/覆盖/跳过）
- **环境变量隐私模式** — 工具执行输出发送给 LLM 前自动脱敏环境变量值（默认开启），聊天 UI 中用户仍看到原始输出
- **Agent 最大轮次可配置** — 设置页 Slider 调整，范围 1-99，默认 25

### Bug Fixes

- **取消 Agent 时保留部分回复** — 之前取消会丢弃所有已收到的内容，现在保存已完成轮次和正在 streaming 的部分文本
- **多轮任务增量显示** — Agent 每完成一轮（工具调用+结果）立即写入聊天记录并在 UI 显示，不再等整个任务完成
- **多模型对比修复** — 修复无 session 时静默失败、深色模式透明背景、三模型对比无反应、错误反馈缺失等问题
- **灵动岛回前台不消失** — 回前台无条件隐藏 overlay，不再依赖 `_isSending` 状态
- **Agent error 卡住** — AgentError 时补全 completer，防止 UI 停留在 thinking 状态

---

## v2.1.0 — Background Stream Resilience & Dynamic Island

### New Features

- **Dynamic Island Overlay** — 后台运行 Agent 时在屏幕顶部显示灵动岛胶囊，实时展示思考/回复/工具执行状态。状态变化时自动向下展开显示预览，3 秒后收缩。点击跳回 App，完成时变为主题蓝色后消失。需悬浮窗权限，拒绝则静默降级为通知
- **增强前台通知** — Agent 运行时通知栏实时更新状态标题、输出预览（BigTextStyle 展开）、thinking 阶段进度条，并提供"查看"和"停止"操作按钮。原生侧 500ms 节流防止 ANR
- **Heads-up 完成通知** — Agent 后台完成后弹出横幅卡片通知（IMPORTANCE_HIGH），点击跳转查看回复

### Bug Fixes

- **后台流式请求断连** — 所有 LLM 代理（Mimo、Anthropic、OpenAI 兼容）切后台时 HTTP 连接被代理/系统关闭导致 `Connection closed while receiving data`。添加 HTTP Keep-Alive 头 + 统一重连机制（最多 2 次，指数退避）+ 重连去重（跳过已输出内容避免重复）
- **后台 Timeout 误触发** — `.timeout(60s)` 在 Dart event loop 被系统挂起时仍然计时，后台超 60 秒必然假超时。改为手动 Timer + `isInBackground` 检查，后台时不触发超时

### Enhancements

- **国产手机悬浮窗适配** — 小米 MIUI / 华为 HarmonyOS 权限跳转 intent 适配，OPPO/vivo 悬浮窗拦截时 try-catch 静默降级
- **通知停止按钮** — 通知栏"停止"按钮通过 MethodChannel 回调 Dart 侧 `cancelAgent()`，延迟 1 秒再停止服务确保清理完成

---

## v1.8.6 — Config Repair, Gateway Mode & Node.js Update

### Bug Fixes

- **Config Corruption Fix (#83, #88)** — Provider model entries were written as bare strings instead of objects (`{ id: "model-name" }`), causing OpenClaw config validation to reject the file with "expected object, received string". Fixed both the Node.js script path and the direct file I/O fallback in `ProviderConfigService`. Existing corrupted configs are now auto-repaired on gateway init
- **Gateway Start Failure (#93, #90)** — The gateway blocked with "set gateway.mode=local (current: unset)". Now `gateway.mode=local` is set automatically in openclaw.json during provider config saves, gateway config writes, bionic bypass installation, and on startup repair
- **Config Auto-Repair on Init (#88)** — Added `_repairConfigFile()` that runs on every `GatewayService.init()` to fix corrupted model entries and missing `gateway.mode`, preventing the crash-restart loop (5 restarts → stopped)
- **Bionic Bypass Installation Robustness (#94)** — Added retry logic with parent directory creation if the initial `mkdirs()` fails silently on some devices
- **Pre-seed Config on Setup** — `installBionicBypass()` now creates a default `openclaw.json` with `gateway.mode=local` during initial setup, so the gateway works immediately after installation
- **Setup Re-prompt After Node Upgrade (#97)** — Expanded auto-repair on splash screen to reinstall Node.js and OpenClaw when their binaries are missing but rootfs is intact, instead of forcing a full re-setup

### Enhancements

- **Node.js Updated to 22.14.0** — Upgraded from 22.13.1 to latest 22.x LTS for better stability and compatibility (#87)
- **npm Package Synced to 1.8.6** — Updated package.json version, refreshed dependencies, bumped engine to Node >= 22
- **Removed Outdated Model** — Dropped `claude-3-5-sonnet-20241022` from Anthropic provider defaults

---

## v1.8.4 — Serial, Log Timestamps & ADB Backup

### New Features

- **Serial over Bluetooth & USB (#21)** — New `serial` node capability with 5 commands (`list`, `connect`, `disconnect`, `write`, `read`). Supports USB serial devices via `usb_serial` and BLE devices via Nordic UART Service (flutter_blue_plus). Device IDs prefixed with `usb:` or `ble:` for disambiguation
- **Gateway Log Timestamps (#54)** — All gateway log messages (both Kotlin and Dart side) now include ISO 8601 UTC timestamps for easier debugging
- **ADB Backup Support (#55)** — Added `android:allowBackup="true"` to AndroidManifest so users can back up app data via `adb backup`

### Enhancements

- **Check for Updates (#59)** — New "Check for Updates" option in Settings > About. Queries the GitHub Releases API, compares semver versions, and shows an update dialog with a download link if a newer release is available

### Bug Fixes

- **Node Capabilities Not Available to AI (#56)** — `_writeNodeAllowConfig()` silently failed when proot/node wasn't ready, causing the gateway to start with no `allowCommands`. Added direct file I/O fallback to write `openclaw.json` directly on the Android filesystem. Also fixed `node.capabilities` event to send both `commands` and `caps` fields matching the connect frame format

### Node Command Reference Update

| Capability | Commands |
|------------|----------|
| Serial | `serial.list`, `serial.connect`, `serial.disconnect`, `serial.write`, `serial.read` |

---

## v1.8.3 — Multi-Instance Guard

### Bug Fixes

- **Duplicate Gateway Processes (#48)** — Services now guard against re-entry when Android re-delivers `onStartCommand` via `START_STICKY`, preventing duplicate processes, leaked wakelocks, and repeated answers to connected apps
- **Wakelock Leaks** — All 5 foreground services release any existing wakelock before acquiring a new one
- **Orphan PTY Instances** — Terminal, onboarding, configure, and package install screens now kill the previous PTY before starting a new one on retry
- **Notification ID Collisions** — SetupService and ScreenCaptureService no longer share notification IDs with other services

---

## v1.8.2 — DNS Reliability, Screenshot Capture, Custom Models & Setup Detection

### Bug Fixes

- **Setup State Detection (#44)** — `openclawx onboard` no longer says setup isn't done after a successful setup. Replaced slow proot exec check with fast filesystem check for openclaw detection, with a longer-timeout fallback
- **DNS / No Internet Inside Proot (#45)** — resolv.conf is now written to both `config/resolv.conf` (bind-mount source) and `rootfs/ubuntu/etc/resolv.conf` (direct fallback) at every entry point: app start, every proot invocation, gateway start, SSH start, and all terminal screens. Survives APK updates
- **NVIDIA NIM Config Breaks Onboarding (#46)** — Provider config save now falls back to direct file write if the proot Node.js one-liner fails (e.g. due to DNS issues)

### New Features

- **Screenshot Capture** — All terminal and log screens now have a camera button to capture the current view as a PNG image saved to device storage
- **Custom Model Support (#46)** — AI Providers screen now allows entering any custom model name (e.g. `kimi-k2.5`) via a "Custom..." option in the model dropdown
- **Updated NVIDIA Models (#46)** — Added `meta/llama-3.3-70b-instruct` and `deepseek-ai/deepseek-r1` to NVIDIA NIM default models

### Reliability

- **resolv.conf at Every Entry Point** — `MainActivity.configureFlutterEngine()` ensures directories and resolv.conf exist on every app launch. `ProcessManager.ensureResolvConf()` guarantees it before every proot invocation. All Kotlin services and Dart screens have independent fallbacks writing to both paths
- **APK Update Resilience** — Directories and DNS config are recreated on engine init, so the app recovers automatically after an APK update clears filesDir

---

## v1.8.0 — AI Providers, SSH Access, Ctrl Keys & Configure Menu

### New Features

- **AI Providers** — New "AI Providers" screen to configure API keys and select models for 7 providers: Anthropic, OpenAI, Google Gemini, OpenRouter, NVIDIA NIM, DeepSeek, and xAI. Writes configuration directly to `~/.openclaw/openclaw.json`
- **SSH Remote Access** — New "SSH Access" screen to start/stop an SSH server (sshd) inside proot, set the root password, and view connection info with copyable `ssh` commands. Runs as an Android foreground service for persistence
- **Configure Menu** — New "Configure" dashboard card opens `openclaw configure` in a built-in terminal for managing gateway settings
- **Clickable URLs** — Terminal and onboarding screens detect URLs at tap position (joining adjacent lines, stripping box-drawing characters) and offer Open/Copy/Cancel dialog

### Bug Fixes

- **Ctrl Key with Soft Keyboard (#37)** — Ctrl and Alt modifier state from the toolbar now applies to soft keyboard input across all terminal screens (terminal, configure, onboarding, package install). Previously only worked with toolbar buttons
- **Ctrl+Arrow/Home/End/PgUp/PgDn (#38)** — Toolbar Ctrl modifier now sends correct escape sequences for arrow keys and navigation keys (e.g. `Ctrl+Left` sends `ESC[1;5D`)
- **resolv.conf ENOENT after Update (#40)** — DNS resolution failed after app update because `resolv.conf` was missing. Now ensured on every app launch (splash screen), before every proot operation (`getProotShellConfig`), and in the gateway service init — covering reinstall, update, and normal launch

### Dashboard

- Added "AI Providers" and "SSH Access" quick action cards

---

## v1.7.3 — DNS Fix, Snapshot & Version Sync

### Bug Fixes

- **DNS Breaks After a While (#34)** — `resolv.conf` is now written before every gateway start (in both the Flutter service and the Android foreground service), not just during initial setup. This prevents DNS resolution failures when Android clears the app's file cache
- **Version Mismatch (#35)** — Synced version strings across `constants.dart`, `pubspec.yaml`, `package.json`, and `lib/index.js` so they all report `1.7.3`

### New Features

- **Config Snapshot (#27)** — Added Export/Import Snapshot buttons under Settings > Maintenance. Export saves `openclaw.json` and app preferences to a JSON file; Import restores them. A "Snapshot" quick action card is also available on the dashboard
- **Storage Access** — Added Termux-style "Setup Storage" in Settings. Grants shared storage permission and bind-mounts `/sdcard` into proot, so files in `/sdcard/Download` (etc.) are accessible from inside the Ubuntu environment. Snapshots are saved to `/sdcard/Download/` when permission is granted

---

## v1.7.2 — Setup Fix

### Bug Fixes

- **node-gyp Python Error** — Fixed `PlatformException(PROOT_ERROR)` during setup caused by npm's bundled node-gyp failing to find Python. Now installs `python3`, `make`, and `g++` in the rootfs so native addon compilation works properly
- **tzdata Interactive Prompt** — Fixed setup hanging on continent/timezone selection by pre-configuring timezone to UTC before installing python3
- **proot-compat Spawn Mock** — Removed `node-gyp` and `make` from the mocked side-effect command list since real build tools are now installed

---

## v1.7.1 — Background Persistence & Camera Fix

> Requires Android 10+ (API 29)

### Node Background Persistence

- **Lifecycle-Aware Reconnection** — Handles both `resumed` and `paused` lifecycle states; forces connection health check on app resume since Dart timers freeze while backgrounded
- **Foreground Service Verification** — Watchdog, resume handler, and pause handler all verify the Android foreground service is still alive and restart it if killed
- **Stale Connection Recovery** — On app resume, detects if the WebSocket went stale (no data for 90s+) and forces a full reconnect instead of silently staying in "paired" state
- **Live Notification Status** — Foreground notification text updates in real-time to reflect node state (connected, connecting, reconnecting, error)

### Camera Fix

- **Immediate Camera Release** — Camera hardware is now released immediately after each snap/clip using `try/finally`, preventing "Failed to submit capture request" errors on repeated use
- **Auto-Exposure Settle** — Added 500ms settle time before snap for proper auto-exposure/focus
- **Flash Conflict Prevention** — Flash capability releases the camera when torch is turned off, so subsequent snap/clip operations don't conflict
- **Stale Controller Recovery** — Flash capability detects errored/stale controllers and recreates them instead of failing silently

---

## v1.7.0 — Clean Modern UI Redesign

> Requires Android 10+ (API 29)

### UI Overhaul

- **New Color System** — Replaced default Material 3 purple with a professional black/white palette and red (#DC2626) accent, inspired by Linear/Vercel design language
- **Inter Typography** — Added Google Fonts Inter across the entire app for a clean, modern feel
- **AppColors Class** — Centralized color constants for consistent theming (dark bg, surfaces, borders, status colors)
- **Dark Mode** — Near-black backgrounds (#0A0A0A), subtle surface (#121212), bordered cards
- **Light Mode** — Clean white backgrounds, light borders (#E5E5E5), bordered cards

### Component Redesign

- **Zero-Elevation Cards** — All cards now use 1px borders with 12px radius instead of drop shadows
- **Pill Status Badges** — Gateway and Node controls show pill-shaped badges (icon + label) instead of 12px status dots
- **Monochrome Dashboard** — Removed rainbow icon colors from quick action cards; all icons use neutral muted tones
- **Uppercase Section Headers** — Settings, Node, and Setup screens use letterspaced muted grey headers
- **Red Accent Buttons** — Primary actions (Start Gateway, Enable Node, Install) use red filled buttons; destructive/secondary actions use outlined buttons
- **Terminal Toolbar** — Aligned colors to new palette; CTRL/ALT active state uses red accent; bumped border radius

### Splash Screen

- **Fade-In Animation** — 800ms fade-in on launch with easeOut curve
- **App Icon Branding** — Uses ic_launcher.png instead of generic cloud icon
- **Inter Bold Wordmark** — "OpenClaw" displayed in Inter weight 800 with letter-spacing

### Polish

- **Log Colors** — INFO lines use muted grey (not red); WARN uses amber instead of orange
- **Installed Badges** — Package screens use consistent green (#22C55E) for "Installed" badges
- **Capability Icons** — Node screen capabilities use muted color instead of primary red
- **Input Focus** — Text fields highlight with red border on focus
- **Switches** — Red thumb when active, grey when inactive
- **Progress Indicators** — All use red accent color

### CI

- Removed OpenClaw Node app build from workflow (gateway-only CI now)

---

## v1.6.1 — Node Capabilities & Background Resilience

> Requires Android 10+ (API 29)

### New Features

- **7 Node Capabilities (15 commands)** — Camera, Flash, Location, Screen, Sensor, Haptic, and Canvas now fully registered and exposed to the AI via WebSocket node protocol
- **Proactive Permission Requests** — Camera, location, and sensor permissions are requested upfront when the node is enabled, before the gateway sends invoke requests
- **Battery Optimization Prompt** — Automatically asks user to exempt the app from battery restrictions when enabling the node

### Background Resilience

- **WebSocket Keep-Alive** — 30-second periodic ping prevents idle connection timeout
- **Connection Watchdog** — 45-second timer detects dropped connections and triggers reconnect
- **Stale Connection Detection** — Forces reconnect if no data received for 90+ seconds
- **App Lifecycle Handling** — Auto-reconnects node when app returns to foreground after being backgrounded
- **Exponential Backoff** — Reconnect attempts use 350ms-8s backoff to avoid flooding

### Fixes

- **Gateway Config** — Patches `/root/.openclaw/openclaw.json` to clear `denyCommands` and set `allowCommands` for all 15 commands (previously wrote to wrong config file)
- **Location Timeout** — Added 10-second time limit to GPS fix with fallback to last known position
- **Canvas Errors** — Returns honest `NOT_IMPLEMENTED` errors instead of fake success responses
- **Node Display Name** — Renamed from "OpenClaw Termux" to "OpenClawX Node"

### Node Command Reference

| Capability | Commands |
|------------|----------|
| Camera | `camera.snap`, `camera.clip`, `camera.list` |
| Canvas | `canvas.navigate`, `canvas.eval`, `canvas.snapshot` |
| Flash | `flash.on`, `flash.off`, `flash.toggle`, `flash.status` |
| Location | `location.get` |
| Screen | `screen.record` |
| Sensor | `sensor.read`, `sensor.list` |
| Haptic | `haptic.vibrate` |

---

## v1.5.5

- Initial release with gateway management, terminal emulator, and basic node support
