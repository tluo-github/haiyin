# 海印 Windows 原生版（haiyin-win）架构与实施规划

- 日期：2026-12-18（2026-12-23 定案更新）
- 状态：**已定案（准备在 Windows 11 开仓实施）**
- 定位：与 macOS 版 `haiyin` 并列的**独立原生项目**，走 Windows 11 原生架构，不走跨端折中方案，追求原生性能与体验。

---

## 1. 设计原则

沿用海印核心红线，按平台特性落地：

1. **各平台原生，代码零共享，协议 100% 共享**
   - macOS（SwiftUI + Swift）与 Windows（WinUI 3 + C#）分仓独立演进，互不迁就。
   - 严格对齐数据契约：`~/.haiyin/haiyin.sqlite`（表结构与 `schema_version = 6` 一致）、跨机导出/导入数据包格式、`haiyin` CLI 子命令与 JSON 输出格式、hooks 事件协议与本地 MQ（`haiyin mq wait/watch`、`haiyin send`）。
   - 两端导出的数据包可直接互导，无需转换。
2. **数据只在本地、按需通电**
   - 系统数据统一放 `%USERPROFILE%\.haiyin\`（与 macOS 的 `~/.haiyin/` 对等）。
   - 主程序与 `HaiyinCore` 绝不联网；多账号与额度模块未启用时不碰 Windows 凭据管理器、不联网、不挂代理。
3. **只读文件、不读屏幕、不内置终端 UI**
   - 状态与对话内容来自 hooks、各家 AI CLI 会话文件与进程扫描。
   - 不在 App 内重造终端模拟器；用户在默认 Windows Terminal 中保留 100% 原生交互体验。
4. **AI CLI 零配置**
   - 不写 MCP、不破坏各家设置；仅合并写入带 `# haiyin-hook` 标记的 hooks 条目、技能链接与免信任启动参数。

---

## 2. 技术栈选型

- **仓库**：独立仓库 `~/Code/haiyin-win`（或 Windows 11 机上同等路径）
- **语言与运行时**：C# / .NET 9（NativeAOT 或 Self-Contained 单目录发布）
- **桌面 UI**：**WinUI 3 + Windows App SDK**（Win11 原生 Fluent Design、Mica 材质、原生浅色/暗夜、高 DPI、系统托盘）
- **数据库**：`Microsoft.Data.Sqlite`（SQLite WAL 模式，与 Mac 版 `haiyin.sqlite` 完全一致）
- **系统调用**：Win32 P/Invoke（`CsWin32` 生成强类型绑定）：ConPTY、Named Pipe、Toolhelp32 / Job Object、Credential Manager / DPAPI、Windows.Graphics.Capture（可选）
- **开发环境**：Windows 11 x64（支持 ARM64 交叉或本机编译），Visual Studio / `dotnet` CLI

### 工程结构（对标 Mac 版）

| 项目 | 职责 | 对标 Mac 模块 |
|---|---|---|
| `Haiyin.Core` | SQLite、会话文件解析、进程扫描、群聊、拍板、角色、技能、token、MQ、worktree、hooks、ConPTY 代理协议 | `HaiyinCore` |
| `Haiyin.Cli` (`haiyin.exe`) | CLI 全套子命令 + `haiyin wrap` 透明 ConPTY 包装器 | `haiyin` |
| `Haiyin.App` | WinUI 3 原生桌面端（会话、全景、技能、工作区、设置） | `HaiyinApp` |
| `Haiyin.Account`（后期） | 多账号、额度、代理（Windows Credential Manager / DPAPI） | `AccountCore` |
| `Haiyin.Shot`（可选） | 全局热键 `RegisterHotKey` + WGC 截屏 | `ShotKit` |

---

## 3. 核心破局：终端驱动方案（默认 Windows Terminal + `haiyin wrap`）

Windows Terminal 没有类似 iTerm2 AppleScript 的外部自动化接口（无法列举 pane 或向后台 pane 写输入）。为避免强绑第三方终端（WezTerm）或在 App 内重造终端，采用 **透明 ConPTY 代理层**：

```
┌────────────────── Windows Terminal（原生标签 / 分屏） ──────────────────┐
│  wt.exe new-tab / split-pane -d <目录> -- haiyin.exe wrap -- claude ... │
│                                                                        │
│   ┌────────────────────────────────────────────────────────────────┐   │
│   │  haiyin.exe wrap（轻量 ConPTY 透明代理）                         │   │
│   │   ├── 透传 stdin/stdout/resize（WT 配色、快捷键、复制全原生）      │   │
│   │   ├── 托管子进程（claude / codex / agy / opencode），精准拿 PID   │   │
│   │   └── 监听本地 Named Pipe：\\.\pipe\haiyin-pane-<id>             │   │
│   └──────────────────────────────▲─────────────────────────────────┘   │
└──────────────────────────────────┼─────────────────────────────────────┘
                                   │ 写入消息 + 回车（不抢焦点、后台直达）
                      haiyin.exe say / 海印 App
```

### 特性与边界
- **零第三方终端依赖**：直接跑在 Win11 默认 Windows Terminal + PowerShell（或 Git Bash）里，支持 `wt.exe -w 0 new-tab` / `split-pane` 唤起。
- **投递比 iTerm2 更稳**：通过 Named Pipe 直接注入 ConPTY stdin，不抢当前窗口焦点，后台标签页也能精准唤醒。
- **权限与进程管理更干净**：天然拿到真实子进程 PID、工作目录与退出码，进程退出时自动清理成员在线态。
- **手动启动会话的兼容**：用户在终端手动直接敲 `claude` 起的会话，海印照样能通过 hooks + 会话文件只读监控状态；只有通过 `haiyin start` 或 App 启动的会话支持 `haiyin say --type` 精准打字唤醒。

---

## 4. Windows 专属适配清单

1. **AI CLI 运行环境（原生 Windows + WSL2）**
   - **Claude Code**：原生跑在 PowerShell/WT，底层工具依赖 Git Bash（`CLAUDE_CODE_GIT_BASH_PATH`）；会话文件位于 `%USERPROFILE%\.claude\projects\`，hooks 位于 `%USERPROFILE%\.claude\settings.json`。
   - **agy**：验证 Windows 原生路径（`%USERPROFILE%` / `%APPDATA%` / `%LOCALAPPDATA%`）、JSONL 换行符（CRLF/LF）差异，以及 Windows 版是否存在 `-i` 首轮剥离 hooks 问题（若有，复用「等日志就绪后经 Named Pipe 投递」）。
   - **Codex / OpenCode**：Codex 已退订停用，首版不投入适配；OpenCode 按需后续补齐。
   - **WSL2 兼容（二期）**：首版纯 Windows 原生；二期再识别 `\\wsl.localhost\<distro>\...` 路径与 WSL 进程。
2. **命令行转义与 Hooks**
   - Mac 版用 POSIX `shq` 单引号转义；Windows 需区分 PowerShell、CMD 与 Git Bash 三种转义规则。
   - Hooks 命令统一调用 `haiyin.exe hook ...`（确保 `haiyin.exe` 所在目录加入用户 `PATH`）。
3. **软链与技能分发**
   - Windows 创建符号链接在未开启「开发者模式」时需要管理员权限；技能安装策略优先用目录联接（Junction，`mklink /J`，无需管理员权限）或提示开启开发者模式。
4. **打包与分发**
   - 产物：Inno Setup 安装包或 MSIX（带 `haiyin.exe` 自动加入 `PATH`）。
   - 若对外分发免 SmartScreen 蓝屏警告，需后续评估 OV/EV 代码签名证书；自用阶段可先自签或跳过。

---

## 5. 分阶段实施路线（预估 6 ~ 8 周）

### M1：ConPTY 代理 + Core 底座 + CLI（1.5 ~ 2 周）
- 跑通 `haiyin.exe wrap`（Win32 ConPTY 透传 + Named Pipe 注入 + 窗口 resize 同步）。
- 移植 `Haiyin.Core` 核心：SQLite（与 Mac 版 `schema_version = 6` 100% 兼容）、`config.json`、`members`、`chat`、`asks`、`roles`、`skills`、`events`、worktree 管理、hooks、本地 MQ。
- 跑通 `haiyin start`（拉起 `wt.exe` + `wrap`）、`haiyin who`、`haiyin say`、`haiyin send`（忙时入队 Stop 补推）、`haiyin hook`、`haiyin mq wait/watch`。
- **里程碑验收**：纯命令行下能在 Windows Terminal 里开 2 个 Claude Code / agy 分屏，互发消息、进群聊、拍板、MQ 唤醒、事件入库。

### M2：WinUI 3 原生主界面 MVP（2 ~ 3 周）
- 搭好 WinUI 3 壳：Mica 背景、浅色/暗夜双主题、左侧导航（会话、全景、技能、工作区、设置）。
- 完成「会话」页（左栏工作区 + 描述展示 + 会话状态实时刷新 + 正在做什么条 + 单会话输入框走 `haiyin send` + 群聊与拍板面板）和「工作区」页（git 状态、worktree、一键开会话、描述编辑）。
- **里程碑验收**：日常单机/多 AI 协作全流程可在 Win11 上替代 Mac 版使用，且导出的数据包能在 Mac 版海印直接导入。

### M3：功能拉齐（1.5 ~ 2 周）
- 补全「全景」（任务、成果统计、token 汇总、完成/协作时间线、脑图、消息队列）、「技能」页、「设置」页（动态角色、工作区、权限/hooks 一键安装与检测）。
- 补齐 `haiyin` 导出/导入双向兼容测试（Mac ↔ Windows）。

### M4：可选扩展（1 ~ 1.5 周，按需）
- `Haiyin.Account`：多账号、额度与代理（接入 Windows Credential Manager / DPAPI）。
- `Haiyin.Shot`：全局快捷键截图（Win11 自带截图和 Snipaste 已较成熟，优先级最低，按需决定做不做）。
- 外围能力按需补齐：本机翻译服务 `haiyin serve`、在线更新、`.glb` 预览、背景图、WSL2 混合会话与安装包打磨。

---

## 6. 已定案事项（2026-12-23 站长拍板）

1. **首版跳过 `Haiyin.Shot`（截图）与 `Haiyin.Account`（多账号额度）**，专注把 M1 + M2（核心协作与工作台）跑通。
2. **首版 AI CLI 优先级**：先打通 **Claude Code + agy**（跳过已停用的 Codex）。
3. **运行环境**：首版纯 Windows 原生，WSL2 留二期。
