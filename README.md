# 海印（Haiyin）

> App 中文名「海印」（12-12 定），名出《楞严经》卷四「如我按指，海印发光」：所有 AI 的状态与对话一眼全见，App 只照见、不动手。看得见的用中文（App 名、`/Applications/海印.app`、文稿目录 `~/Documents/海印/`），程序内部保持英文（`~/.haiyin/`、`haiyin`、App 标识 `local.luotao.haiyin`、可执行文件 `HaiyinApp`、源码仓库 `haiyin`）。

纯 Swift（macOS 15+，零第三方依赖）打造的**本机 AI 调度与协作工作台**。一台干净的 Mac 拖进「应用程序」即可使用，同时 100% 承接日常办公、个人多账号管理和软件开发多 AI 协作。

一个 App 内置全部能力：
- **海印.app**：协作总览与 AI 群聊围观、动作工作台、任务队列、工作区管理、六分页设置、三页首次打开向导、菜单栏面板与悬浮拖拽区；
- **haiyin**：内置在 `海印.app/Contents/MacOS/haiyin`（并自动链接到 `~/.haiyin/bin/haiyin`），统一负责 AI 分屏状态、群聊/私聊投递，以及 Claude / Codex / agy 多账号隔离、额度查询与代理配置。

> **隐私与边界**：本机系统数据（`config.json`、成员登记、账号隔离、hooks、状态与日志）存在 `~/.haiyin/`；用户数据（守则、技能、预设与各项目数据）统一存在 `~/Documents/海印/`。App 与 `HaiyinCore` 绝不联网；内置多账号模块（`AccountCore`）未启用时绝不读钥匙串、不联网、不挂代理。App 只看状态与对话，不自动往 iTerm 打字。
>
> **文稿目录**：用户配置、项目数据和给人看的产出都放 `~/Documents/海印/`（T81，子目录一律英文，换电脑拷这一个文件夹就能用）：
> - `config/`：`rules/`（`BRAIN.md`、`WORKER.md`、`QA.md` 与自定义守则）、`cards/`（技能页 AI 卡片 JSON）、`skills.json`（技能登记表，路径以 `~/` 开头）、`presets.json`（新建会话预设）
> - `projects/<项目>/`：`chats/`（项目群 `chat.jsonl` + 长消息 `<seq>.md` + `meta.json` + 只读 `dm-archive/`）、`asks/`（等你拍板）、`shots/<任务>/`（`haiyin shot` 截图）、`releases.md`（发版记录）
> - `groups/<群名>/`：跨项目群（结构同上）；`.trash/`：删群回收站；`chats-export/`：聊天导出；`worktrees/<项目>/<任务>-<工具>`：工人副本（临时的，迁移不用带）

---

## 快速上手

1. 双击 `/Applications/海印.app`（首次打开自动进入三步引导：检查 iTerm2 与本机已装 AI → 选择「日常办公」或「开发多 AI 协作」→ 添加常用工作区与可选「关于我.md」）。
2. 第一次连接 iTerm2 时，在系统弹窗允许「海印」控制 iTerm2 即可（若点错，到 `系统设置 → 隐私与安全性 → 自动化` 勾选）。
3. 菜单栏托盘图标可随时呼出快捷动作、置顶工作区、悬浮拖拽区和最近任务；文件也可直接拖到主窗口拖拽区、悬浮拖拽区或 Dock 图标。

---

## 界面导航（极窄左图标轨）

| 入口 | 做什么 |
| --- | --- |
| **会话** | 默认首页。左侧按工作区分组显示所有 AI 分屏，点「新建 AI 会话」或工作区旁的 `+` 原地弹出极简浮层（选 AI 与账号、角色，回车即开）；右侧为 ChatGPT 风格的「对话 · 截图 · 文件 · 交付说明」只读视图，点「去 iTerm」直达对应分屏。 |
| **AI 讨论** | 实时围观跨项目群和项目群。跨项目群的成员头像旁显示所属项目，旧私聊按项目并入，支持暂停/继续/结束。群详情顶栏和左栏群行右键菜单均可导出 Markdown，导出后可在访达中显示。 |
| **Skills** | 顶部可切「Skills / 运行队列」。只放 AI 卡片：点卡片（或把文件拖到 Dock 图标）→ 弹窗里选文件、说一句话 → 在 iTerm 开 AI 会话。按 `~/Documents/海印/config/cards/` 分组展示（「通用」组不限文件类型；大工程可按项目分组管理）；装到各家 AI 的小工具（含 `SKILL.md` 的文件夹）自动出现在「小工具」分区。卡片右键可编辑、在访达中显示、打开工作目录、移进废纸篓（小工具为「从各家 AI 卸载」）。运行队列提供实时日志、取消整棵子进程树、重跑、系统通知与防休眠。 |
| **工作区** | 管理任意本地文件夹（不要求是代码仓库）：有 `.git` 时显示分支、改动数与提交时间；普通文件夹显示最近改动的 3 个文件（点击在访达定位）。 |
| **协作看板** | 仅开启「多 AI 协作模式」时显示，内置「导线看板 / 协作历史」切换。 |
| **账号与额度 / 设置** | 固定在左轨底部，直接在主窗口管理三家 AI 多账号与代理、角色预设、动态守则库、工作区、Skills 与通用开关（同时保留 `⌘,` 独立设置窗与浅色/暗夜一键切换）。 |

---

## 核心机制

### 1. 纯文件只读状态（不读屏幕、不截图）
- 状态判断统一放在 `Sources/HaiyinCore/`：按 iTerm2 **分屏**（`window.tab.pane`）扫描，通过 Darwin `sysctl`+`libproc` 找到各分屏内运行的 AI 进程，只读会话文件判断状态，沿用原有英文与颜色：
  - `working`（橙）/ `waiting`（蓝，等批准）/ `error`（红，报错/额度用尽）/ `background`（紫，后台任务）/ `done`（绿）/ `idle`（灰）/ `off`（灰）。
- 成员登记在 `~/.haiyin/members.json`，一对一锁定「分屏 id ↔ 会话文件」。
- 看原始终端直接点「去 iTerm」切回 iTerm2（v2 已移除 App 内置终端窗口）。

### 2. 统一命令行：`haiyin`
装在 `海印.app/Contents/MacOS/haiyin`，软链到 `~/.haiyin/bin/haiyin`：

```bash
# 协作与群聊（不限轮数，长文自动落盘 .md，单行投递）
haiyin who [--json]
haiyin group new <群名> --with a,b "话题"
haiyin group list [--json]
haiyin group close <群名>
haiyin group export <群名|项目名|私聊房间名> [--to <目录>] [--json]
haiyin say <群名> [@成员 …] "内容" [--new]
haiyin say @成员 --file <md文件>
haiyin read <群名或成员> [条数] [--json]
haiyin log <群名或成员> [--json]
haiyin watch [--interval 3]

# iTerm2 标签与分屏
haiyin tab list [--json]
haiyin tab close <成员|分屏ID> [--force] [--forget]
haiyin tab focus <成员|分屏ID>
haiyin tab rename <成员|分屏ID> "<标题>"

# 内置多账号、额度与代理（AccountCore，新机默认代理 off）
haiyin claude|codex|agy [账号名] [原样透传参数...]
haiyin account list [--json]
haiyin account add <claude|codex|agy> <名称>
haiyin account rm <claude|codex|agy> <名称>
haiyin account save agy <名称>
haiyin usage [claude|codex|agy] [--json] [--refresh]
haiyin proxy [status | set <地址> | off]
```

`group new` 创建长期保留的跨项目群，向指定成员发邀请。后续发言只投给被 @ 的成员，大脑默认走收件箱。群聊和私聊按消息条数显示，`read` 默认展示最近 20 条，传 `0` 读取全部。发言速率默认每人在每群 60 秒 4 条，大脑和人类发言免限。

`group export` 按时间导出完整记录，包含展开的长文、@ 对象和投递状态。导出项目群时会带上并入的旧私聊，输入旧私聊房间名可单独导出。默认写到 `~/Documents/海印/chats-export/<日期>-<安全群名>.md`，同名自动加 `-2`、`-3`。用 `--to` 可指定其他目录，用 `--json` 可获取 `path`（导出路径）和 `messageCount`（消息条数）。原始聊天记录只读。

`tab list` 按窗口、标签、分屏列出所有 iTerm2 会话，包括纯 Shell 分屏和空窗口。它显示分屏 ID、标签标题、工作目录、绑定成员和状态，只读终端元数据、进程信息和 AI 会话文件。编号从 1 开始，窗口顺序随焦点变化，操作时用完整分屏 ID 或登记成员名。JSON 中的 `windowId` 是 iTerm2 的窗口 ID，空窗口的标签与分屏字段为 `null`。

`tab close` 只关目标分屏。它先向该分屏的 AI 及其子进程发送 `SIGTERM`，最多等 3 秒，再请 iTerm2 关闭分屏。AI 正在 `working`、`waiting` 或状态无法确认时，需要 `--force`。调用者自己的分屏和大脑分屏始终受保护。`--forget` 在确认分屏关闭后删除对应的成员登记。

`tab rename` 修改目标分屏的名称。iTerm2 默认用标签内当前分屏的标题作为标签标题，具体显示由 iTerm2 的标题设置决定。

> **Quotlet 适配说明**：`haiyin usage --json` 保持与原 `clix usage --json` 兼容的 JSON 字段结构，Quotlet 只需把调用路径改为 `~/.haiyin/bin/haiyin usage --json` 即可。

### 3. 角色预设与动态守则库（设置 `⌘,`）
设置窗口包含 6 个分页：**角色预设 / 守则文件 / 账号与代理 / 工作区 / 动作包 / 通用**。
- 新开会话默认提供零注入的**「自由对话」**（一字不加空白启动）。
- 角色预设支持精简提示词 + 胶囊式自由勾选任意 `.md` 守则（解除旧版 3 文件写死限制）：内置守则（`BRAIN.md`、`WORKER.md`、`QA.md`）和自定义守则统一存放在 `~/Documents/海印/config/rules/`，并支持挂载本地其他目录的 `.md`。
- 注入策略：Claude 走 `--append-system-prompt` 动态读取磁盘最新 `.md`；agy / Codex 将勾选的守则与本次任务合成同一条首条消息，不浪费多余轮次。

### 4. 本地目录结构（`~/.haiyin/` 本机系统数据）

| 路径 | 用途 |
| --- | --- |
| `config.json` | 本机工作区路径、启用分组、默认 AI、多 AI 协作开关、发言速率设置、首次引导完成标记 |
| `members.json` / `events.jsonl` | AI 分屏登记与协作事件流 |
| `state/` / `hooks/` / `logs/` | 运行状态（收件箱游标）、三家 hooks 状态与日志、迁移日志 `migration.log` |
| `accounts/` | 内置 `AccountCore` 的多账号隔离目录、代理配置与额度缓存 |
| `bin/haiyin` | 指向 `/Applications/海印.app/Contents/MacOS/haiyin` 的软链 |

### 5. 卡片 JSON 格式（`~/Documents/海印/config/cards/<分组名>/*.json`）

改完在 App 里按 `⇧⌘R` 即可生效，无需重新编译。新卡片一律做成 AI 卡片（`"ai": true`），具体做法写在工作目录里项目自己的文档或 skill 里，卡片只放简短的预埋提示（`contextPrompt`）。小工具不用写 JSON：在工具文件夹里放 `SKILL.md`，用 `haiyin skill link <文件夹>` 或设置页「装到各家 AI」装好，就会自动出卡片。

```json
{
  "name": "交给 AI 处理",
  "group": "通用",
  "icon": "sparkles",
  "color": "indigo",
  "summary": "拖入任意文件或文件夹，说一句话让 AI 处理",
  "accept": ["*"],
  "filesOptional": true,
  "cwd": "~",
  "ai": true,
  "defaultTool": "claude",
  "inputLabel": "要做什么",
  "promptPlaceholder": "说一句要做什么，按回车立刻在 iTerm 打开"
}
```

常用字段：`accept`（扩展名、`"folder"`、`"*""`）、`filesOptional`、`perFile`、`cwd`、`command`（占位符 `{file}` `{files}` `{dir}` `{name}` `{stem}` `{参数key}`，值已自动单引号转义）、`params`（含可选 `flag`）、`queue`（同队列串行、不同队列并行）、`terminal`、`ai`、`defaultTool`、`contextPrompt`、`quickPrompts`、`quiet`、`confirm`、`pinned`、`icon`、`color`。

---

## 编译与安装

```bash
./app/build.sh
```

- 仅使用 Xcode 自带 Swift 工具链（Swift 5 语言模式，macOS 15+，零第三方包）。
- 脚本会一次编译 `HaiyinCore`、`AccountCore`、`haiyin` 与 `海印`，打包签名安装到 `/Applications/海印.app`（可执行文件仍叫 `海印`），并自动将 `~/.haiyin/bin/haiyin` 链接到 App 内二进制；旧的 `/Applications/海印.app` 如果还在会被移进废纸篓（改名后要把 Dock 图标重新拖一次）。
- 图标生成：`swift app/make-icon.swift app/icon_1024.png && app/make-icns.sh`

## 仓库结构

| 位置 | 内容 |
| --- | --- |
| `Sources/HaiyinCore/` | 协作底座库：路径、模型、Darwin 进程扫描、iTerm2 分屏桥接、三家会话文件状态解析、成员登记、群聊/私聊存储与投递调度 |
| `Sources/AccountCore/` | 内置多账号与额度库（吸收自 `clix`）：Claude / Codex / agy 隔离档案、钥匙串迁移、额度抓取与缓存、代理配置 |
| `Sources/haiyin/` | 统一命令行入口，复用 `HaiyinCore` + `AccountCore` |
| `Sources/HaiyinApp/` | SwiftUI 桌面端（`HaiyinApp`、`MainView`、`CollabView`、`GroupChatView`、`CollabBoard`、`ChatView`、`NewSessionSheet`、`WorkspacesView`、`OnboardingView`、`SettingsView`、`RunSheet`、`TasksView`、`MenuPanel`、`HaiyinConfig`、`Presets`、`RuleFiles`、`Theme` 等） |
| `docs/v2-design.md` | 海印（海印（Haiyin））完整架构与交互设计文档 |
| `~/Library/Application Support/haiyin/tasks.json` | 工作台任务历史记录（最多 300 条） |
| `~/Library/Logs/haiyin/<任务 id>.log` | 各工作台任务完整日志 |
