# Redlander

[![CI](https://github.com/m9rco/redlander/actions/workflows/ci.yml/badge.svg)](https://github.com/m9rco/redlander/actions/workflows/ci.yml)
![macOS](https://img.shields.io/badge/macOS-Apple%20Silicon%20%7C%20Intel-333333?logo=apple)
![Linux](https://img.shields.io/badge/Linux-x86__64%20%7C%20ARM64-333333?logo=linux)
![Windows](https://img.shields.io/badge/Windows-x86__64%20%7C%20ARM64-333333?logo=windows)
![iOS](https://img.shields.io/badge/iOS-17%2B-333333?logo=apple)

用 iPhone 端到端加密远程控制本机 AI Coding Agent（**Codex**、**Antigravity / AGV**、**CodeBuddy**）。

Redlander 延续 [tmux-link](https://github.com/m9rco/tmux-link) 的经典三端架构：**内网主机出站 WSS 配对并维持备用隧道 → 零知识公网中心中继 → iPhone 接入**；同时支持**局域网直连模式**，开箱即测。与 `tmux-link` 传输终端字节流不同，Redlander 直接在手机与本机守护进程之间以结构化加密协议同步多 Agent 会话列表、实时流式输出、工具调用卡片、文件 Diff、新建任务、追问续聊与中断控制。

```text
iPhone (Redlander.app)            Public Center (redlander-center)        Mac / Linux / Windows (redlander-agent)
┌──────────────────────┐         ┌────────────────────────────────┐      ┌──────────────────────────────┐
│ SwiftUI 统一控制台     │ mTLS    │ 出站 WSS 配对与隧道池            │ WSS  │ 4 条出站 WSS 备用连接         │
│ CryptoKit E2E v1     │◄═══════►│ 仅转发 E2E 密文（零知识）         │◄════►│ E2E v1 终止 & RPC 路由        │
│ Keychain Ed25519     │         │ 监听回环，nginx mTLS 验权        │      │   ├── Codex (CLI + SQLite)   │
│ 主机指纹 Pinning      │         └────────────────────────────────┘      │   ├── Antigravity (AGV)      │
└──────────────────────┘                                                  │   └── CodeBuddy (CLI + JSONL)│
        └── 亦支持局域网直连（同一套 E2E v1 加密）：ws://<host-ip>:7890 ───►└──────────────────────────────┘
```

## 核心特性

- **统一多 Agent 控制台**：在一台主机下聚合展示本机 **Codex**、**Antigravity (AGV)**、**CodeBuddy** 的活跃与历史会话，按项目目录/关键字搜索、按 Agent 筛选、下拉刷新、实时显示运行状态与往返延迟。
- **结构化交互而非小屏终端**：支持 Markdown 回答渲染、可折叠推理过程（Reasoning）、工具调用/Shell 命令/文件变更卡片、快捷追问词条、随时中断（Stop）正在运行的任务，以及从手机直接选择工作区启动新任务。
- **零知识端到端加密（Redlander E2E v1）**：
  - 每台 iPhone 在系统 Keychain 中持有独立 Ed25519 身份密钥；每台主机持有独立 Ed25519 主机密钥并生成 `SHA256:...` 指纹。
  - 每次连接执行双向签名临时 X25519 握手 + HKDF-SHA256 双向密钥派生 + ChaCha20-Poly1305 AEAD 加密帧（单调序号防重放）。
  - Rust（`redlander-core`）与 Apple `CryptoKit` 字节级互通，**iOS 端零 Rust 静态库 / 零 C FFI 依赖**，CI 内置跨语言测试向量校验。
- **双连接模式**：
  - **公网中继模式（`redlander-center` + `pair` / `serve-paired`）**：内网机器无需公网 IP，自动维持 4 条出站 WSS 备用连接，公网侧搭配 nginx mTLS 与 `deploy/device-cert.py` 设备证书授权。
  - **局域网直连模式（`serve-lan`）**：同 Wi-Fi 下无需公网服务器，一键生成 `redlander://lan?...` 配对链接即可完成 E2E 加密接入。

## 支持的本机 Agent

| Agent | 会话发现与历史读取 | 远程发送 / 新建 / 中断控制 |
| --- | --- | --- |
| **Codex** (`codex`) | 只读解析 `~/.codex/state_5.sqlite` 与 `thread_history_1.sqlite`（支持 `userMessage` / `agentMessage` / `commandExecution` / `fileChange` / `reasoning` / MCP 工具） | 通过 `codex exec --json` / `codex exec resume --json` 实时流式推送，支持 `SIGINT/SIGTERM` 中断 |
| **Antigravity** (`agv`) | 只读解析 `~/.gemini/antigravity/conversation_summaries.db` 并实时追踪 `brain/<id>/.system_generated/logs/transcript.jsonl` | 支持通过官方文档化接口派发：Antigravity `ConversationService` / `agentapi`（运行 `deploy/antigravity/sidecar-bridge.sh` 注入桥接配置）、`agy` CLI 或 `google-antigravity` SDK；实时查看会话无需额外配置 |
| **CodeBuddy** (`codebuddy`) | 扫描 `~/.codebuddy/projects/*/*.jsonl` 并融合 `codebuddy ps --json` 活跃进程状态 | 通过 `codebuddy -p --output-format stream-json --verbose [--resume <id>]` 实时流式推送与中断 |

## 快速开始

### 1. 构建并检查本机 Agent 状态

```sh
cargo build --release --bins
./target/release/redlander-agent status
./target/release/redlander-agent sessions --limit 10
```

Windows（PowerShell，需要 Rust + MSVC 工具链）：

```powershell
cargo build --release --bins
.\target\release\redlander-agent.exe status
```

### 2. 方式 A：局域网直连（立刻在 iPhone 上体验）

在 Mac 上启动局域网模式（仍全程启用 Redlander E2E v1 加密与指纹校验）：

```sh
./target/release/redlander-agent serve-lan --listen 0.0.0.0:7890
```

终端会打印主机 `SHA256:...` 指纹以及一条 `redlander://lan?...` 一键配对链接。在 iPhone 打开 **Redlander** App → 点右上角 **+** → 粘贴链接，核对指纹后点「Confirm Pairing & Save」即可进入会话列表。

### 3. 方式 B：公网中心模式（仿 `tmux-link`，随时随地外网控制）

1. **公网服务器部署 `redlander-center`**：
   - 安装二进制到 `/usr/local/bin/redlander-center`。
   - 按 `deploy/redlander-center.service` 启动中心服务（默认仅监听 `127.0.0.1:7692`）。
   - 使用 `deploy/device-cert.py` 初始化设备 CA 并为 iPhone 签发 P-256 mTLS 客户端证书，将 `deploy/nginx-redlander-map.conf`、`deploy/nginx-redlander-broker-proxy.conf` 与 `deploy/nginx-redlander.conf` 配置到 nginx HTTPS 虚拟主机并重载。
2. **内网 Mac / Linux / Windows 配对并常驻**：

```sh
redlander-agent pair --center center.example.com
```

在 iPhone 上打开/粘贴终端输出的 `redlander://pair?...` 链接并核对指纹确认。配对成功后，在 macOS 上可一键生成并加载后台常驻 LaunchAgent：

```sh
redlander-agent install-launchagent ~/.config/redlander/paired/center.example.com-443/host.json
```

Windows 用户可用 `install.ps1` 一键安装，并用系统服务或计划任务保持后台常驻：

```powershell
.\install.ps1 -Role agent -Connect center.example.com
# 或下载发布 zip 后手动注册服务（参考 deploy/redlander-agent-windows.xml）
```

### 4. 构建并安装 iOS App

需要 Apple Silicon / Intel Mac、完整 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)：

```sh
# 1. 本地配置个人 Apple Development Team（已 gitignore，不会提交）
echo "DEVELOPMENT_TEAM = YOUR_TEAM_ID" > ios/LocalSigning.xcconfig

# 2. 生成工程并安装到已连接/配对的 iPhone
./scripts/build-ios.sh install <YOUR_DEVICE_UDID>
```

也可以直接运行 `cd ios && xcodegen generate && open Redlander.xcodeproj`，在 Xcode 中选择自己的 iPhone 点击 Run。

## 文档与协议

- 架构设计：[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- 线缆与 E2E 加密协议规范：[docs/PROTOCOL.md](docs/PROTOCOL.md)

## 开发与测试

```sh
# Rust 格式化、Clippy 与单元测试（含 center 完整配对 + E2E 转发单测）
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace

# 端到端真实进程加密 RPC 集成测试
./scripts/test-e2e.sh

# iOS 无签名设备构建
./scripts/build-ios.sh device
```

## 路线图（长期维护）

- [x] `Redlander E2E v1` 协议（Rust + Apple CryptoKit 零 FFI 跨语言互通）
- [x] `redlander-center` 出站 WSS 配对与零知识中继中心 + nginx mTLS 部署模板
- [x] `redlander-agent` 本机三 Agent 适配（Codex / Antigravity / CodeBuddy）与实时流式推送
- [x] 原生 SwiftUI iOS 客户端（主机管理、配对验证、会话列表、结构化对话控制台）
- [ ] Live Activities / 灵动岛任务运行进度与完成推送通知
- [ ] 交互式权限审批卡片（远程批准/拒绝工具执行与命令确认）
- [ ] 文件附件上传与代码 Diff 语法高亮查看器
- [ ] 多主机聚合仪表盘与 iPad 分栏布局优化

## License

MIT
