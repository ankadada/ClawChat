# ClawChat

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](https://www.gnu.org/licenses/gpl-3.0)
[![Android](https://img.shields.io/badge/Android-10%2B-brightgreen?logo=android)](https://www.android.com/)
[![Flutter](https://img.shields.io/badge/Flutter-3.27-02569B?logo=flutter)](https://flutter.dev/)

<p align="center">
  <img src="assets/ic_launcher.png" alt="ClawChat" width="128"/>
</p>

> **ClawChat v3.10** — 轻量、本地优先的 Android 口袋 AI Agent 客户端：内置 Alpine Linux（PRoot）沙箱与 Codex CLI（支持结构化「换引擎接着做」与共享模型渠道）、全入口 `Plan / Action` 只读规划硬闸门、精确文件编辑与差异审批、沙盒 HTML 实时预览与一键让 AI 修复、Android 16 实况/HyperOS 焦点通知与硬件触感、内置可交互 WebView 浏览器、系统悬浮球长读屏总结、定时任务、免 Root 手机操控（不可逆硬拦截 + 增量 Diff + 自适应判效 + 人工接管续跑）、按需加载 `SKILL.md` 与本地持久记忆。

---

## Features

### AI 对话（BYOM）与执行模式
- **多模型、共享渠道与双引擎协同** — Anthropic Claude、OpenAI、DeepSeek、OpenRouter 及任意 OpenAI/Anthropic 兼容端点，支持共享模型渠道（Keystore 隔离密钥一键同步）、辅助/回退模型以及 Alpine PRoot 内置 **OpenAI Codex CLI**（会话隔离 `CODEX_HOME` + 应用内诊断面板 + 结构化「换引擎接着做」一键跨引擎交接）；API Key 仅加密存储于本机
- **`Plan / Action` 全入口双闸门模式** — 聊天输入区与设置页一键切换只读规划模式（Plan）：在工具 Schema 层自动隐藏并在执行层硬拦截所有写入、命令、设备动作、直接媒体命令（`/image`/`/video`）及 Codex CLI 写入操作，仅保留只读检查与 `todo_write` 任务清单
- **流式输出、沙盒 HTML 预览与后台韧性** — 实时流式响应、可折叠 Extended Thinking、代码块/表格/LaTeX 数学公式、内联 Chart 图表、Mermaid 流程图与带严格 CSP / JS 报错捕获及「一键让 AI 修复」的沙盒 HTML 实时预览；后台自动暂停前台空闲超时（30 分钟墙钟上限）与有界 429 重试预算
- **原生质感与系统协同** — 带上下文占用指示与全屏编辑的胶囊输入栏、切会话/退后台即时落盘的加密草稿、Android 16 实况通知 / HyperOS 焦点通知与四档触感反馈、折叠屏与平板双栏适配、可选全局系统悬浮球速问与基于 `AlarmManager` 的本地定时任务

### 工具能力
- **Alpine Linux 沙箱（`bash` / `read_file` / `edit_file` / `write_file`）** — 嵌入式 PRoot Alpine 多工作区（`/root/workspace`）、文件浏览器与 Git diff 预览、原生终端视图；`edit_file` 支持精确查找替换并在审批横幅中展示红绿高亮上下文 unified diff
- **工作区项目规则与任务清单（`AGENTS.md` / `todo_write`）** — 自动加载当前工作区 `AGENTS.md` / `CLAUDE.md` / `CLAWCHAT.md` 项目约定，并支持会话级 `todo_write` 结构化任务追踪
- **内置 WebView 浏览器自动化（`browser` + `BrowserScreen`）** — 打开网页、提取正文与 `[1..60]` 编号可交互元素、点击、输入、滚动、执行 JS 与截图；用户可随时点开「浏览器」实时观看或手动接管登录/验证
- **Web Fetch / Web Search 与多模态生成** — 轻量网页抓取与搜索；配置后支持文生图（`generate_image`）、语音合成（`text_to_speech`）、语音转写（`transcribe_audio`）与视频生成（`generate_video`）
- **扩展手机原生能力（`phone_read` / `phone_act` / `phone_send`）** — 读取日历、短信、联系人、剪贴板、已安装应用与设备状态；执行闹钟、分享、导航、写入剪贴板、启动应用、日历操作；直接拨号/发短信默认关闭且需显式确认
- **Android 无障碍 UI 自动化（`android_ui`，默认关闭）** — 需用户同时开启应用内开关与 Android 系统无障碍服务；支持跨帧稳定编号与增量 `delta` 节点树、Set-of-Mark 视觉截屏定位、自适应等待与频控感知、支付/发送/删除等不可逆操作单次硬确认拦截，以及验证码/登录/支付场景的人工接管暂停续跑（`request_takeover`）与悬浮球三层长读屏总结
- **轻量本地 Skills（`SKILL.md`）** — 兼容 OpenMinis / Claude Code 风格的 `SKILL.md`（YAML frontmatter），支持内置与工作区 `.skills/` 自动发现、按需 `load_skill` 注入与一键开关/导入
- **不可信数据隔离与分级审批** — 来自外部网页、短信、日历、联系人和其他 App 的文本默认标记为不可信数据；支持 4 档审批策略（每次询问 / 会话首次 / 仅高危 / 沙盒自动）及安全 bash 命令前缀一键放行

### 会话与工作区
- **统一抽屉导航** — 左侧抽屉聚合多会话管理（新建、搜索、重命名、删除）与四大本机工具入口（工作区、Linux 终端、内置浏览器、设置）
- **本地记忆与外观** — 可选跨会话持久化记忆、深色/浅色/跟随系统主题、字体缩放调节
- **普通手机** — 标准单栏布局
- **键盘适配** — 键盘弹出时内容自动上推

---

## Screenshots

See the Releases page for the latest screenshots.

---

## Architecture

```
┌─────────────────────────────────────────┐
│           Flutter App (Dart)            │
│  ┌──────────┐ ┌──────────┐ ┌────────┐  │
│  │  Chat    │ │ Settings │ │Terminal│  │
│  │  Screen  │ │  Screen  │ │ Screen │  │
│  └────┬─────┘ └────┬─────┘ └───┬────┘  │
│       │            │           │        │
│  ┌────┴────────────┴───────────┴──────┐ │
│  │        Native Bridge (Kotlin)      │ │
│  └────────────────┬───────────────────┘ │
└───────────────────┼─────────────────────┘
                    │
┌───────────────────┼─────────────────────┐
│  proot            │        Alpine Linux │
│  ┌────────────────┴──────────────────┐  │
│  │  BusyBox + Bash + Python3 + Git   │  │
│  │  /root/workspace/ (工作区)         │  │
│  │  /root/workspace/skills/ (技能)    │  │
│  └───────────────────────────────────┘  │
└─────────────────────────────────────────┘
```

---

## Quick Start

### Download APK

从 [Releases](https://github.com/ankadada/ClawChat/releases) 下载最新 APK。

首次使用流程：
1. 安装 APK
2. 运行 Setup Wizard 初始化 Alpine 环境
3. 配置 API Key 和模型
4. 打开聊天或终端开始使用

### Build from Source

```bash
git clone https://github.com/ankadada/ClawChat.git
cd ClawChat

# Canonical release build: fetches and verifies PRoot before the build,
# then verifies the packaged APK and production signer before reporting success.
bash scripts/build-apk.sh
```

Releases are APK-only. Android App Bundle publication is intentionally disabled
until the repository has a post-package base-module and delivery verifier with
the same fail-closed PRoot guarantees. PRoot binary provenance and licenses are
recorded in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). The Android
production signing identity, release gate, and rotation procedure are recorded
in the [release signing contract](RELEASE_SIGNING.md).

---

## Requirements

| 要求 | 详情 |
|------|------|
| Android | 10+ (API 29) |
| 存储 | 初始 Alpine minirootfs 下载约 5MB；安装运行时软件包后约 300-500MB |
| 架构 | arm64-v8a, armeabi-v7a, x86_64 |

---

## Configuration

### API 设置
1. 打开 App → 设置
2. 打开“连接”
3. 选择 API 格式（Anthropic / OpenAI 兼容）
4. 输入 API Key 和 Base URL
5. 点击刷新按钮拉取可用模型

### 技能安装
1. 设置 → 更新与扩展 → 技能与扩展
2. 或通过 URL 导入自定义技能
3. GWS 技能需配置 `GOOGLE_ACCESS_TOKEN` 环境变量

## Project documentation

- [Architecture](ARCHITECTURE.md)
- [Design and interaction contract](DESIGN.md)
- [Local automation, memory visibility, workflow templates](docs/local-automation.md)
- [OpenClaw to ClawChat migration archive](docs/migrations/openclaw-to-clawchat.md)

---

## Security

- API Key 使用 Android Keystore 加密存储
- Shell 命令默认从 `/root/workspace` 执行，并带有敏感文件保护
- TLS 证书校验 + API Host 白名单
- 输出自动脱敏（API Key、密码模式）
- Android 系统备份（cloud backup / 设备迁移）：只包含聊天记录（`app_flutter/clawchat_sessions`）与白名单化的非敏感设置快照（`app_flutter/clawchat_settings_backup.json`）。快照含非秘密的供应商 profile 身份元数据（id / 名称 / 模型 / 采样参数，不含 API Key 与 baseUrl），以便恢复后模型组与当前选择仍可解析；恢复在首次启动时等待全部写入完成后才记录 fresh 标记。`FlutterSharedPreferences.xml` 一律排除，避免升级前遗留的明文 `api_key` / `env_vars` 进入备份；API Key、环境变量、供应商档案、MCP 配置等凭据存放在加密的 FlutterSecureStorage 中，同样不会被备份或恢复

---

## License

GPL-3.0 License - see [LICENSE](LICENSE) file for details.

---

<p align="center">
  <b>ClawChat</b> — AI on your pocket
</p>
