# T52 海印收件方案（12 月 13 日已确认，含项目群第 142 条）

**新增独立的 `desk-cli inbox`。** 微信流只交文件和聊天信息，海印先检查 iTerm2，再保存，再选技能、定目录、开普通会话。默认同步返回成员 ID。只有需要点选时才唤起海印，返回 `pending:true` 表示「已收件，等选择」。点选后由海印开会话。无论哪种启动方式，海印都负责切到前台。

## 核实过的老路径

只读核对了 `~/Code/WeChatKB/macos/Sources/` 下的 `WeChatBridgeApp/{ActionRunner,DeskCLIRunner}.swift` 和 `WeChatBridgeCore/DeskCLIBridge.swift`。新开会话实际按参数数组调用，等价于

```sh
desk-cli start <claude|codex|agy> --project "<工作目录>" --role none --name "微信·<群名>" --json -- "<单行开场任务>"
desk-cli focus <返回的 id>
```

- Markdown 只有一个父目录就用它，否则依次用配置的知识库目录、首个文件的父目录、家目录。无群名时叫「微信流」，长群名取前 20 个字符加省略号。
- 有场景提示就用它，没有才用「请阅读微信流导出的聊天记录：」，再列 Markdown、其他文件和同级 `attachments/` 路径。开场为空时省略 `--` 和正文。
- 现有启动超时 30 秒，iTerm2 没开会拉起再试一次。成功且有 ID 才聚焦（另限 10 秒），失败按原计划回剪贴板。保留这套参数、退出码、原 JSON 和聚焦逻辑。先升级海印，旧微信流可照常用。

## 收件和选择

1. 材料属于用户，刚收到时还不知道归哪个项目，同一群也可能切换工作区。放在 `~/Documents/海印/inbox/<YYYYMMDD-HHMMSS>-<安全群名>/`，和 `groups/`、`chats-export/` 同级，便于查找和迁移。给 `DeskPaths` 加保留名，避免误认成项目。若已有同名项目，保留其旧 `inbox/chats/` 读写和发现逻辑。
2. 复制前先检查 iTerm2，没开就由收件命令拉起并等待就绪，仍不可用返回 4 和中文原因，不创建收件。然后复制到临时目录，按聊天 Markdown 所在目录保留全部子目录相对路径，避免图片和压缩包链接失效。同秒同名加序号，禁止覆盖或路径越界。写好 `manifest.json` 再原子改名。字段为 `source, chat, agent, files, receivedAt, meta`，文件用相对路径，时间用 ISO 8601，`--meta` 的 JSON 对象嵌入 `meta`，不能覆盖主字段。只复制材料，不解析正文，日志只记路径和数量，全程本机处理。
3. 技能按 `--skill` → `--pick` → 来源和群名记忆 → AI 自选。以 `SkillLinks.list()` 里目标工具已安装的 `name` 为 ID。指定无效时报错，旧记忆失效则警告并交给 AI。带 `--pick new` 时先查记忆，未命中可用技能才弹面板。面板选「让 AI 自己选」跳过旧技能。只读原件 `SKILL.md`，不建场景或卡片。
4. 工作目录按技能头部嵌套的 `metadata.workspace` → 群记忆目录 → `config.json` 的 `inboxDefaultWorkspace`（默认 `~`）。展开 `~`，选中的路径不存在或不是目录就直接退回默认并给警告，默认也失效则回家目录。按需求原文拼中文开场，含来源、群名、可选时间范围、用反引号包住的收件路径、文件名和截图数，再指定技能或请 AI 自选，无匹配先总结再询问。

## 点选怎样在约 10 秒内返回

- CLI 保存材料后，在 `~/.agent-desk/state/inbox/` 写一份随机 UUID 命名的待选请求，用 `/usr/bin/open -a <海印.app 路径> <请求文件>` 拉起或唤醒 App。沿用 `DeskApp.application(_:open:)`，仅接收该目录内有效的一次性请求，普通拖入文件照旧。App 排队接收并写回执，CLI 收到回执即返回，不等人点。唤起失败或超时则原子撤销未接收请求，迟到的事件不能再开会话。
- 从命令入口统一计时，复制、回执和直接启动共用约 10 秒，给 `ITermBridge.openTab` 传剩余时间（当前默认 20 秒），另设总超时保护。失败非零退出并给中文原因。已接收的请求重启可恢复，点选仅执行一次。取消保留材料、不启动、不学习。异步启动失败由海印提示并提供重试和复制路径，原调用已经结束。
- **现有两条路径确实不同。** Skills 页走 `RunSheet → Desk.runAI → Clix.promptLaunchCommand → Terminal.run`，直接新建标签，不一定经过 CLI，也不走 `start` 登记。把 `Desk.runAI` 的开会话步骤抽成共用入口 `Desk.openAISession`，卡片保留原分支，面板走同一入口的收件分支，用 `Process` 调内置 `desk-cli` 的内部续办入口，只传已接收的请求 ID 和选择。App 不向 iTerm 打字。直接收件和续办共用 CLI 的 `WorkerLaunch.startCommand → ITermBridge.openTab → MemberStore.update`，沿用账号和自动审核，身份 `none`，每单独立 ID，按实际选定目录启动，避免旧 `start` 把 Git 子目录转回主仓库。

## 文件和记忆

- `Sources/DeskCore/` 改 `DeskPaths.swift`、`SkillLinks.swift`，新增 `InboxStore.swift`（清单、开场、群记忆和存取）、`InboxRequest.swift`（点选和 Claude 学习）、`InboxOptions.swift`（参数和 `InboxResolver`）。技能列表 JSON 每项加 `workspace`，缺失为 `null`，不改注册表和旧文本输出。
- `Sources/desk-cli/` 改 `main.swift` 分派和帮助，新增 `InboxCommand.swift`，从 `start` 抽取 `DeskCLI.launch` 共用启动和登记。旧 `start` 保留原目录、命名和超时策略，`say`、`watch --inbox` 不变。
- `Sources/AgentDesk/` 改 `DeskApp.swift`、`Desk.swift`、`DeskConfig.swift`、`SettingsView.swift`、`Collab.swift`，新增 `InboxPicker.swift`、`InboxSettingsPane.swift`。设置只放默认目录、可改技能或删除的群记忆、可打开目录的最近收件（从清单读取）。
- `~/.agent-desk/inbox-memory.json` 是内部学习结果，按 `(source, chat)` 原文联合匹配，跨进程加锁、原子替换。示例为 `[{"source":"wechatflow","chat":"测试群","skill":"demo","workspace":"/Users/test/Work","updatedAt":"2026-12-13T10:00:00Z"}]`。点选具体技能并开好后记住。Claude 自动选择时，App 在收件后 24 小时内刷新时尝试读取本单绑定的会话文件前 2 MiB，识别首个 `tool_use.name == "Skill"` 的 `input.skill`，核对安装状态后回写，仅补空缺，不覆盖后续手改或删除。绑定不明就跳过，Codex 和 agy 不猜。

## 给微信流的接口说明

保留现有 CLI 查找和剪贴板兜底。改 `ActionRunner` 的海印分支，跳过场景提示、技能检查和目录选择。每个聊天一单，`DeskCLIBridge` 用独立参数传绝对路径，显式列出本次全部文件（含 `attachments/`、`archives/` 和其他子目录里的文件），以 Markdown 父目录为基准保留层级。海印在返回前完成复制，收到 `pending:true` 也可以释放临时文件。

```sh
desk-cli inbox --source wechatflow --chat "<群名或聊天人>" --agent <claude|codex|agy> \
  [--pick [new]] [--skill <id>] [--json] [--meta <manifest.json>] -- <文件1> [文件2 ...]
```

始终带 `--json`，用 `--agent` 指定工具。技能面板三档分别对应不传（从不弹）、`--pick new`（新群才弹）、`--pick`（每次弹）。明确传 `--skill` 时优先使用它。

`--meta` 传 JSON 文件路径，下面各字段均可缺，时间用 ISO 8601。海印把时间、发送人和条数排成中文。以 `--chat` 为群名，完整元数据和未知字段保留在清单的 `meta` 下。

```json
{"chat":"测试群","timeRange":{"start":"2026-12-13T09:00:00+08:00","end":"2026-12-13T10:00:00+08:00"},"senders":["甲"],"messageCount":5}
```

- 微信流最多等 15 秒，海印总时限约 10 秒。成功时读取 `{ok,pending,agent,skill,skillSource,workspace,inboxDir,member,warnings}`。直接启动时 `member` 是成员 ID，微信流不用再调 `focus`。展示警告。
- `skillSource` 为 `specified`（明确指定）、`picked`（面板续办选定）、`memory`（群记忆）或 `auto`（AI 自选，`skill:null`）。
- 退出 0 且 `ok:true,pending:true` 时，`skill/skillSource/workspace/member` 均为 `null`，只提示「已交海印，等待选择」。后续由 App 负责，不等待第二次返回。
- 非零退出时 `--json` 输出 `ok:false` 和中文 `error`，标准错误也带「收件失败」。非零退出、超时或响应异常时提示中文原因，只回剪贴板。新版不调用 `start`，也不自动重发。

## 验收与发布

- 用 `swift test` 在临时目录测参数、选择优先级、清单、技能头部、重复请求和学习。用假聊天和两张图验收开场、聚焦、两套主题与附件。若默认目录是家目录，开启「只显示已配置工作区」时会隐藏该会话，临时关闭过滤即可查看。
- 手验微信流三档、同名不同来源、修改和删除记忆、无效目录警告、Claude 首次调用技能、iTerm2 与海印都没开时的启动，以及失败回剪贴板。
- 先运行 `./app/build.sh`，由站长本人执行 `NOTARY_PROFILE=<notary-profile> ./app/release.sh`，公证后的 DMG 在 `~/Documents/海印/安装包/`。
