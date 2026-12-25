# 海印 Windows 版（`windows/`）架构与实施规划

- 日期：2026-12-24（最终定案：本机官方 AI CLI 订阅路线 + 无黑框小白图形壳 + 总持账号与 Token 同步）
- 状态：**已定案（可在 Windows 11 直接克隆本仓库开干）**
- 定位：面向 Windows 11 用户的原生桌面 AI 工作台。**坚持订阅路线**（本机托管用户自己的官方 Claude Code / agy CLI，不走按量 API Key、不抽登录凭据），同时通过**一键安装/登录向导 + Win32 ConPTY 无黑框托管**把命令行完全藏在后台，让不懂命令行的用户也能全程图形界面使用「对话 + 技能/卡片 + 拖入本地文件/文件夹 + 微信流」。

---

## 1. 产品定位与红线

1. **订阅路线，凭据绝不离机**
   - 重度 Agent 场景下订阅制与官方按量 API 价差悬殊；Windows 端直接运行用户本机官方 **Claude Code / agy CLI**（跳过已停用的 Codex），用户通过官方流程在本机登录自己的订阅。
   - **不碰、不抽取、不同步**各家 AI CLI 的登录凭据与 OAuth token；不把个人订阅转成云端中转。
2. **小白化无黑框外壳**
   - 首次打开提供图形化**环境与安装向导**：一键检测/安装依赖与官方 CLI → 点按钮打开浏览器完成官方登录 → 自动合并写入带 `# haiyin-hook` 标记的 hooks。
   - 平时由 `Haiyin.Core` 通过 **Win32 ConPTY 后台无感托管**官方 CLI 子进程，**不弹出黑框 Windows Terminal**；用户在 WinUI 3 里完成全部交互（对话、拖文件、点卡片、微信流续聊、`ask_question` 询问卡片作答），仅排错或高阶用户才点「在终端打开」。
3. **只读文件、零配置接入 CLI**
   - 沿用海印红线：不写 MCP、不破坏各家 CLI 原有配置；状态来自 `# haiyin-hook` 上报，对话内容与 token 统计只读各家本机 JSONL 会话文件。
   - 技能分发在 Windows 上优先用目录联接（Junction，`mklink /J`，无需管理员权限或开发者模式）。
4. **总持（`zongchi`）分工：账号互通 + Token 统计同步**
   - **知量（Quotlet）与海印共用同一套总持账号系统**（`https://app.quotlet.com`）。
   - 总持不做 CLI 订阅中转，也不强制走 API Key 转发；总持负责 **跨端账号登录（Windows PKCE 回环）**、**每日 Token 统计同步（`PUT /api/ingest/daily`）**，以及后续配置/技能跨机漫游。
   - 未登录总持账号时，海印 Windows 版照旧 100% 本地独立运行、不联网。

---

## 2. 总体架构与技术栈

- **仓库布局**：同仓子目录 `windows/`（Mac 端 `Package.swift` 显式指向 `Sources/` 与 `Tests/`，两端代码零干扰；在 Windows 11 上只需 `git clone https://github.com/tluo-github/haiyin.git` 即可拿齐文档、契约、任务单与源码）。
- **语言与框架**：C# / .NET 10 + **WinUI 3（Windows App SDK 2.7+）**（原生 Mica 材质、浅色/暗夜双主题、高 DPI、系统托盘）。
- **本地存储**：`Microsoft.Data.Sqlite`（SQLite WAL 模式，数据目录 `%USERPROFILE%\.haiyin\`，凭据用 Windows DPAPI 加密）。
- **系统调用**：Win32 P/Invoke（ConPTY `CreatePseudoConsole`、Job Object 防孤儿进程、Named Pipe 单实例收件）。
- **分发**：Self-Contained + Inno Setup 安装包（按需加 GitHub Releases 检查更新）。

### 工程结构

| 模块 | 职责 |
|---|---|
| `src/Haiyin.Core` | SQLite 存储、总持 PKCE 登录/DPAPI/`PUT /api/ingest/daily` 同步、Win32 ConPTY 无黑框托管、Hooks 状态读写、Claude/agy JSONL 会话与 Token 解析、技能/卡片与 Junction 分发、微信流增量收件 |
| `src/Haiyin.Cli` (`haiyin.exe`) | 轻量 CLI：`haiyin.exe hook <claude\|agy>`（供 CLI hooks 调用落盘状态）、`haiyin.exe inbox`（供微信流唤起） |
| `src/Haiyin.App` | WinUI 3 原生桌面端（一键安装登录引导、对话工作台与 `ask_question` 询问卡片、技能与卡片、微信流收件、设置与总持账号） |
| `tests/Haiyin.Core.Tests` | xUnit 单测（业务逻辑、SQLite、ConPTY 协议、JSONL/Hook 解析、总持同步、技能与微信流，无 GUI 依赖全跑） |

---

## 3. 核心交互流程

```
┌──────────────────────── 海印 WinUI 3 原生窗口（零黑框） ────────────────────────┐
│ 对话输入框 / 拖入文件与文件夹 / 技能卡片 / 微信流收件 / AI 询问点选卡片          │
└───────────────────────────────┬─────────────────────────────▲──────────────────┘
                                │ 写入 stdin（直打/括号粘贴/Esc） │ 只读 hooks + JSONL 会话文件
┌───────────────────────────────▼─────────────────────────────┴──────────────────┐
│ Haiyin.Core：Win32 ConPTY 后台托管（无黑窗，Job Object 随关闭自动清理）          │
│   └── 官方 Claude Code / agy CLI（用户本机订阅，带 # haiyin-hook 自动上报状态）   │
└────────────────────────────────────────────────────────────────────────────────┘
                                │（可选：登录总持账号后）
                                ▼
              总持 https://app.quotlet.com（账号互通 + PUT /api/ingest/daily）
```

---

## 4. 启动任务路线（`windows/TODO.md`）

| 编号 | 阶段 | 内容 |
|---|---|---|
| **W01** | 底座 | WinUI 3 + .NET 10 工程骨架、`Haiyin.Cli` 入口、Mica 双主题三栏壳与 SQLite WAL 底座 |
| **W02** | 账号互通 | 总持 Windows PKCE 回环登录（`haiyin:` 前缀防同机与知量互踢）、DPAPI 存令牌、`/api/me` 与 `PUT /api/ingest/daily` 同步 |
| **W03** | 核心引擎 | 一键安装/登录引导页 + `# haiyin-hook` 自动接入 + Win32 ConPTY 无黑框托管 Claude Code / agy + 本机 JSONL 会话读取 |
| **W04** | 对话体验 | Markdown/表格/代码块/截图粘贴渲染、拖入本地文件与文件夹送路径给 CLI、`ask_question` / `AskUserQuestion` 询问卡片点选作答 |
| **W05** | 技能卡片 | 兼容 `SKILL.md` 与 `HaiyinAction` 卡片 JSON、Windows Junction（`mklink /J`）免管理员分发技能、内置高频卡片与技能页 |
| **W06** | 微信流 | 识别 `%USERPROFILE%\Documents\微信流\`、拖入与 `haiyin.exe inbox` 唤起、群名技能记忆与同聊天增量续聊 |

---

## 5. 已定案事项（2026-12-24 站长拍板）

1. **订阅路线**：Windows 版不走按量 API Key 中转，本机托管官方 **Claude Code + agy CLI**（跳过已停用的 Codex），凭据不离机。
2. **小白体验**：用一键安装/登录向导 + Win32 ConPTY 无黑框托管把命令行隐藏在后台，全程图形化交互。
3. **总持分工**：知量与海印共用总持账号，负责跨端登录互通与 `PUT /api/ingest/daily` 每日 Token 统计同步（线上接口已现成支持 `windows`，无需改后端即可开干）。
4. **启动入口**：见 `windows/AGENTS.md`、`windows/TODO.md` 及 `windows/tasks/W01.md`～`W06.md`。
5. **改用 .NET 10（LTS）**：.NET 9 已于 2026-11 停止支持，Windows 版统一用 `net10.0-windows10.0.19041.0`；Windows App SDK 随 App 自带（`WindowsAppSDKSelfContained`），用户无需另装运行时。
