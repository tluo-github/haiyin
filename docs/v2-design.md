# 海印（Haiyin） 整体架构与功能设计

- 日期：2026-12-10
- 讨论：站长、Claude（haiyin 分屏）、agy（haiyin 分屏）
- 状态：**已确认定稿**（2026-12-10 站长拍板，具体执行 M1～M7 全部交由 agy 推进，Claude 不再改代码和文档）
- 本文件是 v2 唯一的设计依据；和 README / AGENTS.md 冲突的地方，以本文件为准，做的时候顺手把那两份改过来

---

## 1. 为什么要做 v2

v1 是站长一个人的开发调度台：Claude 当大脑、几个 agy 当工人，App 在旁边看；工作台跑在音闻的录音、字幕、网盘脚本。很多东西写死了：`~/Code`、在音闻的动作、「大脑 / 工人」、Python 写的 agentctl 看屏幕判断状态。

v2 要做成**一台干净 Mac 装上就能解锁全套能力的通用「本机 AI 机甲」**，三件新事：

1. **谁装上都能用**。第一个新用户是站长的朋友：银行司库运维，MacBook M4 Pro，也用 iTerm2，平时不写代码，文件放在自己的文件夹里，数据敏感。
2. **AI 之间能拉群商量，人在 App 里围观**。AI CLI 通过 `haiyin` 自己拉群、自己聊；人不参与，只看着，了解来龙去脉。
3. **内置多 AI 账号与额度模块（吸收 `clix`）**。干净电脑装上 海印 即同时解锁协作群聊 + 多账号切换 + 额度查询 + 代理管理；账号模块按需唤醒，单账号普通用户不启用时绝不碰钥匙串、不联网、不挂默认代理。

站长当前的所有日常工作（震寺多 AI 协作调度、导线看板、`BRAIN/WORKER/COMMON.md`、角色预设、在音闻录音/字幕/网盘全套动作与队列、10 个项目、clix 多账号、菜单栏与悬浮拖拽区）在 v2 里 **100% 完整承接、无缝可用**；只是把写死的部分解耦为「可开关的协作模式」「可扩展的守则文档库」「可切换的动作包」，让非程序员新用户也能零负担上手。

## 2. 定死的设计原则

| # | 原则 | 落到哪里 |
|---|---|---|
| 1 | **数据只在本地、按需通电** | 所有配置、记录、群聊、账号档案都在 `~/.haiyin/`。App 与 `HaiyinCore` 绝不联网；`AccountCore`（多账号/查额度/代理）按需唤醒，单账号不启用时绝不碰钥匙串、不联网、不挂代理 |
| 2 | **AI CLI 零配置** | 不配 MCP，不改各家 AI 的设置文件。AI 靠执行命令（`haiyin`）参与；Skill 例外：站长点「装到各家 AI」后，在 `~/.agents/skills/`（Codex / Gemini CLI / agy 共用）与 `~/.claude/skills/`（Claude 专用）放软链接，原件在工具仓库 |
| 3 | **不加依赖、单包即满血** | 只用 Swift 和系统自带能力，零第三方包。删掉 Python 写的 `agentctl`，并吸收 `clix` 成为内置模块，装一个 App 就全解锁 |
| 4 | **只读文件，不读屏幕** | AI 的状态和说了什么，全部从各工具自己的会话文件里读。不读 iTerm 屏幕内容，不用 iTerm 的 Python 接口 |
| 5 | **精简 prompt** | 不堆冗长套话和繁琐表单。保留并升级现有的「角色预设 + 守则 `.md`」胶囊勾选组合，内容讲究精简精准；新开会话默认提供「自由对话」（一字不加） |
| 6 | **不背历史包袱** | 旧工具、旧格式直接替换，Quotlet 直接改一行适配 `haiyin usage --json`，不写多余兼容层 |
| 7 | **App 往终端投递一律经 `haiyin send`** | App 自己不往任何标签里打字：单会话页输入框调 `haiyin send` 投递（对方忙时入 MQ 排队、停下补推）；其余只读本地文件（仅拍板作答与删群移入回收站写本地文件） |
| 8 | **完整承接站长当前工作** | v2 不能打断站长现有的开发调度与在音闻音视频工作流：原有守则文件、预设、多账号档案、动作与队列、导线看板、英文状态配色全部无缝延续 |

## 3. 参考：Greg Isenberg「How to get dangerously good with AI agents」

文章原文没打开（x.com 读不到），下面依据的是搜索摘要和站长贴的两张图。核心观点：大家用的模型都一样，差距在**模型外面那套纯文本的工作系统**。v2 只吸收和我们原则相合的部分：

| 文章里的 | v2 里对应 | 做法 |
|---|---|---|
| Briefing（像交代新同事那样交代任务） | 新建会话的「这次要做什么」 | 一个可选输入框，不做繁琐模板 |
| Memory / Taste（纯文本记忆与风格） | 守则文档库里的 `.md`（如 `COMMON.md` / `关于我.md`） | 保持精简、只写关键事实和红线 |
| Skill / Evals（固定流程与自查） | 守则文档库里的专题 `.md` + 角色预设勾选组合 | 沿用现有「角色预设 + 守则 `.md`」双层设计，不限文件数量 |
| Worktree（多个 AI 并行） | 已有的多工人副本与协作调度 | 完整保留 |
| Cron（定时自动跑） | v2 不做 | 以后再说 |

## 4. 总体架构（一个工程、双内核、双产物）

```
            ┌──────────────── 人（站长 / 朋友）只看 ──────────────────┐
            │                                                        │
            ▼                                                        │
   ┌─────────────────┐   只读    ┌────────────────────────────┐       │
   │    海印.app     │◀─────────│        ~/.haiyin/       │       │
   │  （可视化驾驶舱） │          │ 配置 · 预设 · 守则 · 群聊 · 账号 │       │
   └────────┬────────┘          └──────────────▲─────────────┘       │
            │ 用                                │ 写                  │
            ▼                                  │                     │
   ┌─────────────────────────────┐      ┌──────┴───────┐             │
   │   HaiyinCore   │ AccountCore  │◀─用──│   haiyin   │◀── 执行 ── AI CLI / 人 / Quotlet
   │  （协作底座）  │（多账号/额度） │      │ （统一命令引擎）│             （Claude / agy / Codex）
   └──────┬───────┴──────┬───────┘      └──────┬───────┘
          │ 只读          │ 按需唤醒             │ 投递：往对方输入框打一行
          ▼              ▼                     ▼
    各 AI 会话文件   钥匙串/账号/代理       iTerm2（只列分屏 + 打字，不读屏幕）
```

### 4.1 四个部件（角色分明）

| 部件 | 是什么 | 谁用 |
|---|---|---|
| **HaiyinCore** | Swift 协作库：发现 AI 会话、从文件判断状态、读写群聊/私聊记录、认成员、列 iTerm 分屏、单行投递。**所有协作规则只写一份，绝不联网** | App 和 `haiyin` |
| **AccountCore** | Swift 账号库（吸收自 `~/Code/clix`）：Claude / Codex / agy 多账号隔离启动、额度查询（`usage --json`）、代理管理。**按需唤醒，未启用时不碰钥匙串/不联网** | App 和 `haiyin` |
| **`haiyin`** | 统一命令行引擎：既管协作群聊（`who / group / say / read / log`），也管多账号启动、额度与代理（`claude/codex/agy`、`account`、`usage`、`proxy`） | AI CLI、人、Quotlet |
| **海印.app**（内部名 海印） | SwiftUI 驾驶舱：协作、群聊、工作台、任务、工作区、设置（含角色预设、守则文件、账号与代理） | 人 |

### 4.2 工程结构

```
Package.swift
  targets:
    HaiyinCore     (library)     Sources/HaiyinCore/
    AccountCore  (library)     Sources/AccountCore/
    haiyin     (executable)  Sources/haiyin/     依赖 HaiyinCore, AccountCore
    海印    (executable)  Sources/HaiyinApp/    依赖 HaiyinCore, AccountCore
```

- `app/build.sh` 一次编齐全部产物，把 `haiyin` 放进 `海印.app/Contents/MacOS/haiyin`，并在 `~/.haiyin/bin/haiyin` 建指向它的软链。**`haiyin` 不需要 App 开着**。
- 不再往 Info.plist 写 `DeskRoot`；App 不依赖源码仓库路径，拷 `.app` 到干净 Mac 即可解锁全套机甲。

### 4.3 iTerm2 只碰两件事

1. **列出分屏**：每个分屏的 id、tty、当前目录（`session.path` 变量）、标题。**按分屏算，不按标签算**（v1 只看每个标签当前选中的分屏，同一标签左右两个分屏会互相看不见）。
2. **投递**：按分屏 id 往输入框打一行字并回车（AppleScript `write text`）。

只需要一个基础权限：系统设置 → 隐私与安全性 → 自动化 →「海印 / haiyin 控制 iTerm」。不需要屏幕录制、辅助功能，也不需要 iTerm 的 Python 接口。

## 5. 数据目录 `~/.haiyin/`

```
~/.haiyin/
  config.json            通用设置：工作区、启用的动作包、默认 AI、多 AI 协作模式开关、主题、发言速率
  members.json           成员登记：分屏 id ↔ 工具 ↔ 会话文件 ↔ 显示名 / 账号 / 端口 / 协作身份
  events.jsonl           协作事件（派活、验收、合并、部署……），历史页用
  state/                 运行状态：收件箱游标等
  hooks/                 三家 AI CLI hooks 状态快照与日志
  logs/                  日志（含一次性迁移日志 migration.log）
  accounts/              多 AI 账号隔离档案与代理配置（吸收自 clix；单账号用户未启用时保持为空）
    claude/<档案名>/     Claude 独立配置目录（符号链接共享 ~/.claude 非凭据项）
    codex/<档案名>/      Codex 独立 CODEX_HOME 目录
    proxy.json           代理设置（新机默认关闭 off；站长本机迁移自动继承原有 7890 配置）
    usage-cache.json     额度查询缓存（90 秒）
  bin/haiyin           指向 App 里的 haiyin
```

App 自己的运行数据不变：任务记录在 `~/Library/Application Support/haiyin/tasks.json`，日志在 `~/Library/Logs/haiyin/`。
用户数据（T81 起，子目录一律英文）统一在 `~/Documents/海印/`，整个拷给另一台 Mac 就能用：
- `config/`：`rules/`（`BRAIN.md`、`WORKER.md`、`QA.md` 与自定义守则）、`cards/`（技能页 AI 卡片 JSON）、`skills.json`（技能登记表，路径以 `~/` 开头保存）、`presets.json`（新建会话预设）
- `projects/<项目>/`：`chats/`（旧项目群只读归档 + `dm-archive/` 旧私聊只读归档；微信流独立保留在 `projects/wechatflow/chats/`）、`asks/`（等你拍板）、`shots/<任务>/`（截图）、`releases.md`（发版记录）
- `groups/ai/`（T102 起：全局唯一「AI 群」）、`groups/<旧群名>/`（旧跨项目群只读归档）、`worktrees/`（工人副本）、`.trash/`（删群回收站）
App 启动时一次性通过 `DataMigration.migrateUserDataIfNeeded()` 将旧位置数据 `rename` 挪过来，不留软链；冲突项不覆盖并记进 `~/.haiyin/logs/migration.log`。

### 5.1 旧文件怎么处理（平滑承接站长当前工作）

| v1 | v2 |
|---|---|
| `BRAIN.md`、`WORKER.md`、`QA.md` 与自定义守则 | **T81 起统一放在 `~/Documents/海印/config/rules/`**（内置三份在根下，自定义守则同在其下，启动时一次性自动挪过去、不留软链），同时支持在界面自由新建更多守则 `.md` |
| `presets.json` | **T81 起移至 `~/Documents/海印/config/presets.json`**（保留现有「调度大脑」「开发工人」预设；守则引用从固定枚举升级为按文件名/路径自由勾选；新增一个零注入的「自由对话」选项） |
| `agents.json` | 迁入 `members.json`（保留站长已有全部工人 id、账号、路径、端口、项目、角色） |
| `~/.config/clix/` 与钥匙串 `clix.agy` | 平滑迁入 `~/.haiyin/accounts/`（一次性迁移，站长已有 5 个多账号档案不用重登）；Quotlet 改一行命令调 `haiyin usage --json` |
| 仓库里的 `projects.json` | 迁入 `config.json` 的 `workspaces`（站长 10 个项目原样保留） |
| 仓库里的 `actions/*.json` | 迁入 `~/Documents/海印/config/cards/在音闻/`（原 `~/.haiyin/skills/`，T81 迁入 `config/cards/`） |
| `bin/agentctl`、`bin/iterm-screen.py`、`~/.haiyin/bin/agentctl` | 删除，由 `haiyin` 接管 |

### 5.2 角色预设与守则文件（保留现有体验，解除数量写死）

- **守则文件**：不再写死只有 `BRAIN.md / WORKER.md / QA.md` 三个。App 自动扫描 `~/Documents/海印/config/rules/`（含子目录）下的 `.md`，顶部标签页直接支持 **+ 新建 / 重命名 / 删除 / 编辑 / MarkRead 预览**；内置三份角色守则排在前面，新用户可以自由建 `关于我.md`、`报表核对.md` 等。
- **角色预设（`presets.json`）**：完整保留现有的可视化字段与体验——名称、说明、启用开关、协作身份（`none` / `brain` / `worker`，多 AI 协作模式关闭时界面隐藏）、Codex YOLO 开关、精简提示词、**附带守则文件**（自由勾选任意守则 `.md`，也可引用本地工作区里的现成 `.md`）、适用 Agent 卡片、启动提示词与真实命令预览、JSON 导入导出。

### 5.3 群聊记录格式（群文件夹里的 `chat.jsonl`）

> T102 起位置：全局唯一「AI 群」在 `~/Documents/海印/groups/ai/chat.jsonl`；「微信流」群独立保留在 `~/Documents/海印/projects/wechatflow/chats/chat.jsonl`；
> 旧项目群（`projects/<项目>/chats/`）、旧跨项目群（`groups/<群名>/`）、旧私聊（`projects/<项目>/chats/dm-archive/`）均为只读归档，不迁移、不改原文件；长消息和 `meta.json` 在同一个群文件夹里。

```json
{"seq":3,"ts":"2026-12-15T10:35:54+08:00","from":"agy-t102","to":["claude-haiyin"],"project":"haiyin","text":"……","file":null,"delivered":true}
```

| 字段 | 说明 |
|---|---|
| `seq` | 群内序号，从 1 开始 |
| `from` / `to` | 成员名（`members.json` 里的显示名）。`to` 为空表示只存档。系统消息的 `from` 为 `system` |
| `project` | 发言人所属项目标签（取发言人成员登记的项目；站长与系统消息可为空），供全局 AI 群筛选与 MQ `brain:<项目>` 路由 |
| `text` | 正文；超过 300 字或有换行时，正文放在 `file`，这里只留开头 |
| `file` | 长消息正文路径，相对文稿目录（如 `groups/ai/12.md`）；历史记录里的旧路径由 `HistoryPaths` 自动映射 |
| `delivered` | 是否已投递；`false` 时带 `error`（对方不在线、在等批准、沙箱拦了……） |

v1 讨论留下的样板：`通用化讨论`（T47 后在 `~/Documents/海印/groups/通用化讨论/chat.jsonl`，字段名是早期版本，没有 meta，群聊页不显示）。

## 6. HaiyinCore：只读文件判断状态

### 6.1 会话状态（沿用现有英文和颜色）

界面展示与配色 **100% 沿用 v1 现有的英文和颜色**，底层改由只读会话文件判断：

| 状态（英文） | 颜色 | 含义 |
|---|---|---|
| `working` | 橙色（`.orange`） | 这一轮正在执行中 |
| `waiting` | 蓝色（`.blue`） | 停在批准框或等用户确认 |
| `background` | 紫色（`.purple`） | 主回合结束，但有后台任务 / 监控在运行 |
| `done` | 绿色（`.green`） | 这一轮已回复完成（含已交付） |
| `idle` | 灰色（`.secondary`） | 空闲待命（刚开或刚清空） |
| `off` | 灰色（`.gray`） | 分屏已关闭或 AI 进程已退出 |

### 6.2 各工具读哪里

| 工具 | 状态 | 说了什么 | 已核实 |
|---|---|---|---|
| Claude Code | `~/.claude/sessions/<进程号>.json` 的 `status`：busy / idle / waiting，等批准时 `waitingFor: "dialog open"`。读不到时按 jsonl 最后一条兜底 | `~/.claude/projects/<路径>/<会话>.jsonl` | ✅ 本机看过。注意这是 Claude 内部文件，没有公开文档，升级可能变 |
| Codex | rollout 文件里每轮的 `task_started` → `task_complete` | `~/.codex/sessions/年/月/日/rollout-*.jsonl` | ✅ 干活 / 空闲；⚠️ 等批准时的记号要实测 |
| agy | 收到指令（`USER_INPUT`）之后，出现不带工具调用的回复（`PLANNER_RESPONSE` 且 DONE）就是这一轮结束 | `~/.gemini/antigravity-cli/brain/<会话>/.system_generated/logs/transcript*.jsonl` | ✅ 干活 / 空闲；⚠️ 等批准时的记号要实测 |

### 6.3 分屏 ↔ 会话文件怎么对上

- **App 或 `haiyin` 新开的会话**：启动时就知道分屏 id、工具、目录和启动时间，立刻把「分屏 id ↔ 会话文件」一对一锁进 `members.json`。
- **非 App 打开的会话（人手动在 iTerm 开的）**：
  - 第一次调用 `haiyin` 时，用环境变量 `ITERM_SESSION_ID`（格式 `w0t5p0:<id>`，取冒号后）和 Claude 的 `CLAUDE_CODE_SESSION_ID` 直接认准并锁进 `members.json`。
  - 还没调过 `haiyin` 的分屏：按分屏 tty → 用系统接口（sysctl，不用 `ps` 命令）找该 tty 上的 AI 进程 → Claude 按进程号查 `sessions/<进程号>.json`；agy / Codex 按工作目录唯一匹配会话文件。**同一个目录下开着多个同工具分屏、认不准对应哪个会话文件时，直接显示「未认出」，不去猜**（等它调一次 `haiyin` 或由人手动绑定）。

### 6.4 投递规则

- 任何成员（大脑或工人）挂着 `haiyin mq watch/wait` 监听自己时，只写 MQ、不往输入框打字，工人 Stop 时也不补推 mention；`--type` 强制打字。
- 只打一行。正文有换行或太长，就写进群文件夹里的 `<seq>.md`，输入框里打「【群·xxx】agy 发来第 3 条，请读 <路径> 后回复」。
- 对方 `working`（干活中）：等它 `done` / `idle` 再投（默认最多等 10 分钟，超时就记 `delivered:false`，返回告诉发言的 AI）。
- 对方 `waiting`（等批准）：不等，立刻返回「对方在等批准」，群里加一条系统消息，App 标出来。
- 对方 `off`（离线）：不投，记 `delivered:false`。
- 已知限制：不读屏幕，就不知道输入框里有没有人敲了一半的字。约定人不在 AI 的分屏里打字；人要插话就先暂停群。

## 7. `haiyin` 统一命令引擎

所有输出默认是中文纯文本；加 `--json` 输出 JSON（给 App、Quotlet 和脚本用）。分两条清晰的命令线：

### 7.1 协作与群聊线（`HaiyinCore`）

| 命令 | 作用 |
|---|---|
| `haiyin who` | 列出所有 AI 分屏：名字、工具、账号、目录、英文状态、在哪些群（启用额度时可顺带显示余量） |
| `haiyin say [@成员 …] "内容"` | 默认发进全局 AI 群（`groups/ai/`），自动带发言人项目标签；只投给被 @ 的成员，任何成员挂着监听就只写 MQ、不打字。写了旧项目名/群名也会落到全局群并提示；微信流独立保留 |
| `haiyin say <成员> "内容"` | 简写，等于在全局 AI 群里 @ 这个人 |
| `haiyin say <成员> --new "内容"` | 先让对方开新对话（Claude / agy 发 `/clear`，Codex 发 `/new`），再发。替代 v1 的 `agentctl task` |
| `haiyin read [条数] [--project <项目>] [--member <成员>]` | 默认读全局 AI 群最近 20 条（传 `0` 读全部）；`--archive <旧群名>` 只读查阅归档旧群 |
| `haiyin group list / delete / export` | 列出全局 AI 群、微信流与归档群 / 移入回收站 / 导出 Markdown（不设暂停与结束） |
| `haiyin log <类型> "说明"` | 记一条协作事件到 `events.jsonl`（派活、验收、合并、部署），不用手写 JSON |

### 7.2 多账号、额度与代理线（`AccountCore`，吸收自 `clix`）

| 命令 | 作用 |
|---|---|
| `haiyin claude [账号] [原样参数...]` | 用指定账号隔离环境启动 Claude Code（不写账号走主账号） |
| `haiyin codex [账号] [原样参数...]` | 用指定账号隔离环境启动 Codex CLI |
| `haiyin agy [账号] [原样参数...]` | 切钥匙串 token 并启动 agy |
| `haiyin account list [--json]` | 列出所有工具的多账号档案 |
| `haiyin account add <claude\|codex\|agy> <名字>` | 新建并登录一个多账号档案 |
| `haiyin account rm <claude\|codex\|agy> <名字>` | 删除账号档案及凭据（不动共享配置） |
| `haiyin account save agy <名字>` | 把 agy 当前登录保存为命名档案 |
| `haiyin usage [claude\|codex\|agy] [--json] [--refresh]` | 查所有账号额度（缓存 90 秒；JSON 格式与原 `clix usage --json` 保持一致，Quotlet 改一行即用） |
| `haiyin proxy [set <地址> \| off \| status]` | 管理 agy / Codex 代理（新电脑默认 `off`，按需开启） |

### 7.3 投递消息（让 AI 零配置就会用）

```
【AI 群·haiyin｜第 2 条｜Claude @了你】Claude：……
回复：~/.haiyin/bin/haiyin say '@claude-haiyin' "你的话"
```

每条投递的消息都带回复方法，所以收到的 AI 不用事先学，也不用改它的配置。

### 7.4 防刷屏

- 群聊不限轮数、不设暂停与结束。旧的轮数设置会被忽略，已有归档聊天记录只读保留。
- 同一个 AI 在同一个群里默认 60 秒内最多发 4 条，达到速率限制时命令提示等几秒再发。大脑和人类发言免限。

## 8. App 功能设计

### 8.1 导航

顶部：**协作 · 工作台 · 任务 · 工作区**（「项目」改名为「工作区」），右上角设置。
协作页的上方分段：**总览 · 群聊 · 任务 · 历史**。「任务（看板）」只在多 AI 协作模式下出现。

### 8.2 协作 · 总览（改底座，界面基本不变）

- 左边按工作区分组列出 AI 会话，右边详情「对话 · 截图 · 文件」保留。
- 状态全部来自 HaiyinCore（只读文件），不再调 agentctl。
- **删掉终端窗口**（实时彩色屏幕、⇧⌘T）。详情底部状态栏的「看原始终端」按钮删掉，留「去 iTerm」（切到那个分屏）。
- 等批准时，状态栏显示它想做什么（Claude 从 jsonl 里还没结果的那次工具调用取命令或文件），按钮「去 iTerm 批准」。

### 8.3 协作 · 群聊（T102 更新）

- **左栏**「AI 群」只列：全局「AI 群」、独立「微信流」；旧项目群、跨项目群、旧私聊折叠在底部「归档群 (N)」（只读，不迁移不改原文件）。工作区区块只列有在线会话的工作区，其余折叠为「其他工作区 (N)」。
- **右边**是聊天时间线，沿用「对话」页的聊天样式：
  - 每个 AI 有自己的头像、名字与**项目小标签**，发言全部靠左（人只是围观）
  - 顶部筛选条：**项目（多选胶囊）**、**成员（下拉）**，筛选只影响显示
  - `@某人` 高亮。长消息直接渲染 `<seq>.md`（ChatMarkdown），折叠时保留完整的行或块，可点「展开全文」
  - 系统消息居中、灰色小字（投递失败、某人在等批准等）
- **顶栏**：群名、在线人数、消息条数、访达定位、导出 Markdown 与右侧信息栏开关（不设「暂停」「结束」按钮）。
- **没有输入框**（v2 不做人插话；拍板问题卡可在卡片内点选作答）。
- 刷新：盯群聊目录，文件变了 1 秒内更新。

### 8.4 新建 AI 会话（三步）

```
① 在哪个文件夹？   最近用过的工作区 / 选择…
② 用哪个 AI？      只列本机装了的（只有一个就自动选中）
③ 什么角色？       「自由对话」（默认，一字不加）· 我的角色预设（如调度大脑、开发工人、报表核对……）
   这次要做什么？（可选，可以把文件拖进来）
▸ 高级（默认收起）
   附带守则微调（临时增减本次要带的 .md 文件）
   协作身份：自己干 / 大脑 / 工人      ← 只在多 AI 协作模式下出现
   账号（装了 clix 才出现）· 端口（开发工人才出现）· Codex 不弹批准框
   查看最终的启动命令
```

- **精简可控的注入策略**：
  - 选「自由对话」且未填「这次要做什么」时，**一字不加，空白启动**。
  - 选了具体角色预设（勾选了对应守则 `.md` 和精简提示词）时：Claude 走 `--append-system-prompt` 动态读取磁盘最新 `.md`（不多跑一轮）；agy / Codex 把勾选的守则引用、预设提示词和「这次要做什么」**合成同一条首条消息**，不单独发多余轮次。
- 开完自动把「分屏 id ↔ 会话文件」登记到 `members.json`。
- 左栏每个工作区的「+」菜单：个人模式下显示「自由对话」+ 最近用过的 3 个角色 +「自定义…」；多 AI 协作模式下保留站长顺手的快速开大脑/工人入口与常用预设。

### 8.5 设置（延续现有高颜值双栏结构，6 个清爽分页）

| 分页 | 内容 |
|---|---|
| 角色预设 | **完整延续现有双栏卡片界面**：搜索、列表、导入/导出 JSON、名称/说明/启用开关、精简提示词编辑、**胶囊式勾选任意守则 `.md`**（不限数量，可引用本地文件）、启动提示词预览 + 真实命令、适用 Agent 横向卡片；新建时可从通用模板库挑（调度大脑、开发工人、自由对话、写作、会议纪要、报表核对、运维值班） |
| 守则文件 | **完整延续现有顶部标签 + 编辑/MarkRead 预览 + 底部字数/保存栏**：解除写死 3 个的限制，顶部直接 `+ 新建守则` / 重命名 / 删除；站长现有的 `BRAIN.md`、`WORKER.md`、`COMMON.md` 原样在最前面 |
| 账号与代理 | 管理内置的 `AccountCore`（吸收自 `clix`）：查看 Claude / agy / Codex 多账号档案与剩余额度条、一键新建/删除档案、开关与修改代理（新机默认关闭，不启用绝不碰钥匙串） |
| 工作区 | 增删任意本地文件夹，设名称、图标、颜色、是否放进菜单栏 |
| 动作包 | 启用 / 停用；导入 / 导出（一个包是一个文件夹，可打包分享） |
| 通用 | 默认 AI、主题、**多 AI 协作模式**开关 |

### 8.6 工作区（原「项目」）

- 任意文件夹都可以加，**不再写死 `~/Code`**。
- 是 git 仓库才显示分支、改动数、最近提交；不是的就显示最近改过的 3 个文件。
- 按钮：「新会话」（打开 8.4，预填这个文件夹）、只为本机装了的 AI 显示快捷按钮、iTerm、访达。
- 协作页里，没登记的 AI 会话按「在哪个工作区里面」自动归组；都不在里面的归到「其他」。

### 8.7 工作台（动作）

- 动作 JSON 格式不变，只是从 `~/.haiyin/packs/<包名>/` 读，按包分组显示。
- **「通用」动作包不加任何限制**：不预先限定放哪些动作、也不限定能接受什么文件类型（支持 `"*"` 任意文件或无文件），用户想加什么动作、拖什么文件都可以随手配，也可以在界面或文件夹里自由增删、导入导出。
- 在音闻那一套是站长自己的「在音闻」包。

### 8.8 首次打开向导（三页）

1. **检测环境**：iTerm2、claude / agy / codex、clix；装了的打勾，没装的给官网说明（不替她装）。请求「控制 iTerm」的权限。
2. **你主要用来做什么**：日常办公 / 软件开发和多 AI 协作。选前者：多 AI 协作模式关，只给「通用」动作包和 2 个办公角色；选后者：全开。
3. **你的文件放在哪**：加 1～3 个工作区；可选在守则文件里建一份极简的「关于我.md」（不填也能直接开干）。

### 8.9 多 AI 协作模式（开关，默认关）

- **关**：界面里不出现「大脑 / 工人」、任务看板、端口。每个会话都是平等的助手；群聊照样能用。
- **开**：站长现在的全部玩法：协作身份、TODO.md 任务看板、导线调度图、端口。

### 8.10 不变的

菜单栏面板、悬浮拖拽区、任务队列（实时日志、取消、重跑、系统通知、防睡眠）、浅色 / 暗夜主题、详情的「对话 · 截图 · 文件」、MarkRead 渲染。只是把里面写死的在音闻、`~/Code` 去掉。

## 9. 安全与隐私

- App 不联网，不收集任何东西。群聊、配置、角色都只在本机的 `~/.haiyin/`。
- 只有 AI CLI 调模型时数据出本机。银行这类数据敏感的场景，建议在守则文件（如 `关于我.md` / `COMMON.md`）里写清红线（比如「客户名、账号不贴给 AI」），由 AI 自觉遵守；v2 不做技术拦截。
- 除了「开发工人」角色，Codex 默认**弹**批准框（不开 YOLO）。
- 权限只要一个：「自动化 → 控制 iTerm」。

## 10. 要删掉的

- `bin/agentctl`、`bin/iterm-screen.py`、`~/.haiyin/bin/agentctl`
- App 里所有调用 agentctl 的地方（`Collab.swift`、`CollabView.swift`、`Terminal.swift`、`TerminalView.swift`）
- 终端窗口（`TerminalView.swift` 整个，⇧⌘T、菜单项）
- 所有看屏幕判断状态的规则（转圈字符、批准框、输入框是否为空……）
- `Models.swift` 里 `DeskRoot`、`zaiyinwen-desk` 旧数据搬家代码；`build.sh` 写 `DeskRoot` 的那行；退出旧 App（在音闻工作台、AI 调度台）的那段
- `RuleFiles.swift` 里写死只有三个守则文件的枚举限制（升级为动态守则文档库；`presets.json` 和站长现有的 `BRAIN.md / WORKER.md / COMMON.md` 均完整保留）
- v1 新建框里「Claude 工人不能和大脑同目录」的绕路代码（按会话文件认人以后不需要）

## 11. 要先实测的风险

| 风险 | 怎么验 | 不行的话 |
|---|---|---|
| agy 的沙箱拦 `haiyin`（沙箱内既拦 AppleScript 也拦写 `~/.haiyin/`） | 保持 `haiyin` 命令前缀固定（`~/.haiyin/bin/haiyin say ...`），在 agy 里点一次「始终允许」后读写与投递全通 | `delivered: false` 只用于对方离线 / 等批准 / 超时，在群聊页清晰标出 |
| agy、Codex 等批准时文件里有没有记号 | 故意让它们执行一个要批准的命令，看文件 | 没有就先显示 `working`，超过 2 分钟没动静提示可能卡在批准框 |
| Claude `sessions/*.json` 改格式 | 读不到 `status` 就自动用 jsonl 兜底 | 兜底规则：最后一条是不带工具调用的回复 → 空闲 |
| 多行投递 | v2 一律只打一行，长文写文件 | — |
| 中文、引号、空格在 `haiyin` 参数里出错 | 用带单引号、全角符号、连续空格的内容测 | — |

## 12. 里程碑和分工

站长拍板：**M1～M7 全部由 agy 执行**（Claude 不动代码和文档）。每个里程碑照 TODO.md「通用规矩」单独开分支推进、编译零警告 + 两套主题截图自查，经站长验收后再合并。

| 里程碑 | 内容 | 负责 | 依赖 | 主要文件 |
|---|---|---|---|---|
| M1 底座与 `haiyin`（协作线） | 拆出 `HaiyinCore`；分屏列表、只读文件判断状态（沿用现有英文与颜色）、成员一对一登记、群聊/私聊记录读写、投递；`haiyin` 协作与群聊全部命令；实测第 11 节风险 | agy | — | `Sources/HaiyinCore/`、`Sources/haiyin/`、`Package.swift`、`app/build.sh` |
| M2 换底座 | App 改用 `HaiyinCore`；删 `agentctl`、删终端窗口（`TerminalView.swift`）、删看屏幕规则；原地保留 `BRAIN/WORKER/COMMON.md` 并同步 `BRAIN.md` 与 `zaiyinwen-zhen/CLAUDE.md` 为 `haiyin` 用法 | agy | M1 | `Collab.swift`、`SessionLogs.swift`、`Terminal.swift`、删 `TerminalView.swift` 与 `bin/agentctl` |
| M3 群聊页 | 8.3 全部（左栏「群聊 / 私聊」分组 + 聊天时间线 + 暂停/结束控制 + 1 秒盯目录刷新） | agy | M1 | 新 `GroupChatView.swift`、`CollabView.swift` 加分段 |
| M4 多账号模块 `AccountCore` | 吸收 `~/Code/clix` 重构为 `Sources/AccountCore/` 并接入 `haiyin`（`claude/codex/agy`、`account`、`usage --json`、`proxy`）；惰性唤醒、新机默认关代理、平滑迁移站长已有 `~/.config/clix/` 账号；给 Quotlet 提供一行适配说明 | agy | M2 | `Sources/AccountCore/`、`Sources/haiyin/`、`Clix.swift` 升级 |
| M5 通用数据目录、新建会话与设置 | `~/.haiyin/` 新结构（`config.json`、`presets.json` 升级、动态守则库、工作区）；去 `DeskRoot` 和写死 `~/Code`；三步新建会话（带账号与额度提示 + 零注入「自由对话」）；设置 6 分页（含「账号与代理」）；协作卡片显额度 | agy | M4 | `Models.swift`、`Desk.swift`、`Presets.swift`、`RuleFiles.swift`、`NewAgentSheet`、`SettingsView.swift` |
| M6 工作区、动作包与向导 | 8.6 工作区页（承接站长 10 个项目）；8.7 动作包分组与不设限的「通用」包 + 完整保留「在音闻」动作包；8.8 三页首次打开向导 | agy | M5 | `ProjectsView.swift`（改名 `WorkspacesView.swift`）、`MainView.swift`、新 `OnboardingView.swift`、`packs/` |
| M7 收尾与全场景验收 | 8.9 多 AI 协作模式开关；核验站长现有全部工作流 100% 畅通；干净账号从零体验「装上即一套机甲」；浅色/暗夜两套主题逐页截图核对；README、AGENTS.md、TODO.md 按 v2 收尾 | agy | M1～M6 | 文档与整体验收 |

## 13. 已拍板事项（2026-12-10）

1. **统一命令名**：`haiyin`（装进 `海印.app/Contents/MacOS/haiyin`，软链到 `~/.haiyin/bin/haiyin`，统一管协作群聊 + 多账号/额度/代理）。
2. **吸收 `clix` 成为内置多账号模块（`AccountCore`）**：一台干净电脑装上 海印 即解锁全套机甲；`AccountCore` 按需唤醒、新机代理默认关闭；平滑迁移站长已有账号；Quotlet 后续改一行调 `haiyin usage --json`。
3. **群聊与私聊不限轮数**（2026-12-11 更新）。界面显示消息条数，发言速率限制保留。
4. **通用动作包**：**不加任何限制**（不预设动作清单限制、不限文件类型，用户想加什么就加什么）。
5. **终端窗口**：删掉 App 里的实时终端窗口，看原始终端直接切到 iTerm2。
6. **会话状态展示**：**沿用当前的英文和颜色**（`working` 橙、`waiting` 蓝、`background` 紫、`done` 绿、`idle` 灰、`off` 灰）。
7. **角色预设与守则 `.md`**：精简 prompt 而非取消体系；**完整保留现有的「角色预设 + 守则文件」双层结构与界面体验**，只解除 3 个固定文件的写死限制，支持自由增删守则 `.md` 并提供零注入的「自由对话」。
8. **无缝承接站长当前工作**：站长现有的震寺多 Agent 调度、导线看板、在音闻全套动作与队列、10 个项目、多账号与守则文件在 v2 中全部完整支持、迁移不断流。
9. **前期未提交改动**：`Collab.swift`、`CollabView.swift` 两处改动已由 Claude 提交到 `main`（`34574a0`）。
10. **执行分工**：M1～M7 全部交由 agy 推进，按 TODO.md 逐个里程碑开工、自查并请站长验收。
