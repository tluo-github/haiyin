# T52：海印新增「收件」能力（站长 12-13 17:40 提，原文）

> 下面是站长原始需求，参数名、优先级、返回格式都按这里来。末尾「大脑补充」是大脑看过后提醒要在方案里回答的点。

## 背景与目标架构
微信 ──► 微信流（只把消息变成文件：聊天 .md + 截图 + 群名，不管技能和提示词）
                 ▼
              海印（唯一负责处理）
                 ├─ 技能：SKILL.md 唯一原件（~/.agent-desk/skills/<分组>/<id>/，已用 desk-cli skill link 装到 ~/.claude/skills 与 ~/.agents/skills）
                 ├─ 选技能：默认让 AI 按技能 description 自己选；按群名记住上次的选择；需要时弹出列表让我点一下
                 └─ 新开 AI 会话：工作目录由技能声明

原则：我只维护 SKILL.md 这一样东西，不再维护「场景」或动作卡片。

## 现状（请先读代码核实）
- 微信流现在转发时调用 desk-cli 在海印新开会话，交过来的是拼好的提示词（「请阅读微信流导出的聊天记录：」+「Markdown 文件：」+ 路径），失败时把内容放进剪贴板，让我手动粘贴。
- 已有 `desk-cli start <claude|codex|agy> --project ...`、`desk-cli skill list --json`、`~/.agent-desk/skill-links.json`（skills[].name / sourcePath）、config.json 里的 workspaces（name / path）。
- 请先找出微信流现在具体调用的是哪个 desk-cli 子命令、带了哪些参数，新接口要兼容这条老路径，不能把它弄坏。

## 要做的
### 1. 新命令 `desk-cli inbox`（这是和微信流之间的接口约定，参数名请严格按这里来）
```
desk-cli inbox --source <来源标识，如 wechatflow> --chat "<群名或聊天人>" \
               --agent <claude|codex|agy> [--pick] [--skill <id>] [--json] \
               [--meta <manifest.json>] -- <文件1> [文件2 ...]
```
- **收材料**：把文件复制到 `~/Documents/海印/inbox/<YYYYMMDD-HHMMSS>-<群名安全化>/`，并写入 `manifest.json`：source、chat、agent、files（相对路径）、receivedAt，以及 `--meta` 里带来的群名、时间范围、发送人等。传入的文件可能是临时文件，必须复制，不能只记路径。
- **选技能，优先级从高到低**：① `--skill` 指定；② `--pick`：弹出海印的技能选择面板，列出已安装技能，外加一项「让 AI 自己选」；③ 群名记忆命中；④ 都没有：不指定技能，交给 AI 自己选。
- **定工作目录，优先级从高到低**：① 已选定的技能在 SKILL.md frontmatter 里写了 `metadata.workspace`（支持 `~`）；② 该群在群名记忆里记过的工作目录；③ 新增设置「收件默认工作目录」（默认 `~`）。路径不存在时退回默认目录，并在返回结果里写一条警告。
- **开场消息**（中文，简短）：说明「这是从<来源>转来的「<群名>」聊天记录（时间范围），材料在 <inbox 目录>：聊天 <md 文件名>、截图 N 张」。选定了技能：加一句「请使用 <id> 技能处理」；没选定：加一句「请判断适用哪个已安装的技能并按它处理；没有合适的技能就先总结要点，再问我要做什么」。
- **启动会话**：复用 `start` 的启动逻辑（新 iTerm 标签、账号、权限模式、members 登记），在上面定出的工作目录启动指定的 agent。
- **返回结果**：`--json` 时输出 `{ok, agent, skill|null, workspace, inboxDir, member, warnings[]}`。整条命令约 10 秒内必须退出；出错时退出码非 0，并带上可读的中文原因，微信流会据此退回到剪贴板方式。

### 2. 群名记忆（存在海印里，是自动学习的结果，不是需要人维护的配置）
- 键：source + 群名；值：最近使用的技能 id、工作目录、更新时间。
- 写入时机：我在 `--pick` 面板里选了某个技能；尽力而为：对 Claude Code 会话，从会话记录里识别首次调用的技能（Skill 工具）后回写。Codex 和 agy 做不到就不做。
- 海印设置里加一个「收件」小区块，内容只有三样：默认工作目录、群名记忆列表（可以查看、改技能、删除）、最近收件记录（打开 inbox 目录）。不要做成场景编辑器。

### 3. 技能 frontmatter 约定
- 认识 `metadata.workspace`；`desk-cli skill list --json` 每一项加上 `workspace` 字段。字段缺失时完全兼容，按上面的优先级处理。

## 约束
- 不联网，材料只留在本机；不读取、也不回显文件内容到日志（日志里只记路径和计数）。
- 不改变 `start`、`say`、`skill` 等现有命令的行为。
- 新建分支 `feat/inbox`，只在本地提交，不推送、不合并。

## 工作方式
1. 先读代码，用中文给我一份简短方案：改哪些文件、新增哪些类型、`--pick` 面板怎么从命令行唤起 App、群名记忆存在哪。我确认后再动手。
2. 写单元测试：参数解析、技能和工作目录的优先级、manifest 内容、frontmatter 解析。测试用临时目录，不要碰真实的 ~/.agent-desk。
3. 自测：用一个假的 md 和两张图片执行 `desk-cli inbox --source test --chat 测试群 --agent claude --json -- ...`，把输出和新开的会话截图给我。
4. 最后告诉我怎么打 Release 包（签名由我来做），以及我需要手工验证的点。
回答先说结论，再说明细。

## 大脑补充（方案里要回答）
- **`--pick` 和「10 秒内退出」怎么兼顾**：等站长点选可能远超 10 秒。请在方案里写清楚是「命令立即返回（如 `{ok:true, pending:true, ...}`），由海印 App 在站长点选后再开会话」，还是别的做法；以及 App 没开着时怎么拉起（`open` / URL scheme / 分布式通知等，不联网）。
- **红线核对**（AGENTS.md）：App 唯一往 iTerm 打字的途径是 `desk-cli`；面板点选后开会话要走和 Skills 页 AI 卡片同一条路，说明是哪条。
- **微信流仓库 `~/Code/WeChatKB` 只读**，只看它怎么调 desk-cli，不改它的任何文件；微信流那边要配合改的，写成一份给微信流的接口说明附在方案里。
- 新增 `~/Documents/海印/inbox/` 目录要符合 AGENTS.md「项目数据统一进 `~/Documents/海印/`」的分工，在方案里说明为什么放这里而不是 `<项目>/` 下。

## 站长 / 大脑 12-13 17:50 确认的补充（发在项目群第 142 条）
### 站长拍板
1. **同意 `pending:true`**：`--pick` 需要弹面板时，收件 + 海印回执后立即返回 `{ok:true, pending:true, ...}`，站长点完由海印开会话。
2. **加 `--pick new`**：群名记忆命中就直接用，没命中才弹面板；`--pick`（不带值）= 每次弹。微信流设置做成「从不弹 / 新群才弹 / 每次弹」。
3. **返回值加 `skillSource`**：`specified / picked / memory / auto`（pending 时为 null）。
4. **切到前台由 inbox 自己做**：开好会话后 inbox 自己 focus，微信流不用再调 `desk-cli focus`；`member` 照样返回。

### 大脑定的（客观项）
5. **`--meta` 用结构化字段**：`{"chat", "timeRange":{"start","end"}, "senders":[], "messageCount"}`，时间 ISO 8601，字段都可缺，由海印自己排成中文写进开场消息；不认识的字段原样存进 manifest 的 `meta`。
6. **iTerm 没开**：inbox **先检查 iTerm、再复制材料**。没开就由 inbox 自己拉起 iTerm 并等它就绪（算在总时限内）；仍不行就在复制前以退出码 4 退出、带中文原因，保证重试不会多出一份收件。
7. 微信流新版不再调 `start`、inbox 失败不回退 `start`（只回剪贴板）；`start` 仍保持原样给旧版微信流用。
8. 微信流最多等 15 秒；inbox 总时限照方案约 10 秒。


## 12-13 18:30 站长改定（T54，推翻上面「一律复制到 ~/Documents/海印/inbox/」与「收件默认工作目录」）
- **材料留在原处**：微信流「转到海印」导出到自己的知识库 `~/Documents/微信流/<聊天名>/`（长期保存），再把这些路径交给海印。交来的文件已在长期位置时，海印**不复制**，也不再建 `~/Documents/海印/inbox/<时间>-<群名>/`。
- **只有临时文件才复制**：文件在系统临时目录（`$TMPDIR`、`/var/folders`、`/private/var/folders`、`/tmp`、`/private/tmp`）下时，照旧复制到 `~/Documents/海印/inbox/…`，给以后别的 App 兜底。
- **工作目录**：① 选定技能的 `metadata.workspace`；② md 所在的文件夹（复制的情况下是收件目录）。去掉群名记忆里的工作目录和「收件默认工作目录」设置；群名记忆只记技能。
- **收件记录**：不往微信流的文件夹里写 `manifest.json`；每单追加一行到 `~/.agent-desk/inbox-log.jsonl`（source、chat、agent、绝对路径 files、receivedAt、meta、skill、skillSource、workspace），设置页「最近收件」读它，「打开」打开 md 所在文件夹。
- **群名**：微信流拿不到群名或聊天人时，用「微信聊天-<时间>」之类，不拿消息正文（微信流那边改）。

## 12-14 T59 改定：海印每次弹面板选「工具 + 账号」（给微信流的接口说明）
- **起因**：站长 agy 有 3 个号，微信流写死开 agy，落到额度用尽的号上。站长定：微信流不用管开哪个 AI，由海印收件面板每次选。
- **海印现在的行为**：`desk-cli inbox` 不管带不带 `--pick`，一律收件后返回 `{ok:true, pending:true, ...}`，由海印面板点选「技能 + 工具 + 账号」后开会话。面板里每个账号带额度，用尽的标红。
- **参数**：`--agent` 改为**可选**，给了只当默认选中的参考；`--pick` / `--pick new` 照收不报错但已无作用；`--skill` 只当技能默认选中。旧版微信流（v1.0.6）照旧能用。
- **返回值 / 记录**：`inbox-log.jsonl` 和群名记忆多记 `agent`、`account`。
- **微信流以后可以做（不急）**：设置里去掉「由海印开哪个 AI」「技能面板」两项，调用时不再传 `--agent` / `--pick`。

## 12-14 T71 改定：接续微信流工作区已有会话与增量投递
- **收件面板「交给谁」**：面板最上面列出微信流工作区（`~/Documents/微信流/` 及其子目录，外加同聊天记忆会话）里已有的会话：
  - 同一聊天的会话排最前，默认选最近活跃的那个；展示工具、账号（邮箱）、最后活跃时间、在线/已下线状态；
  - 其他聊天的会话默认折叠在「其他会话」里；
  - 最后一项是「开新会话」（沿用原来的技能 + 工具 + 账号流程）。从没处理过的聊天默认选「开新会话」。
- **选已有会话时的投递与恢复**：
  - **在线**：直接走现有 `DeskCoordinator.say` 投递增量材料（AI 正忙时排队等待、不无限重试）并聚焦原 iTerm 标签；
  - **已下线**：在原工作目录新开 iTerm 标签恢复原会话（沿用 `desk-cli start` 固定自动审批参数和原成员 ID），确认收到后再聚焦：
    - Claude：`claude --permission-mode auto --resume <sessionId> <prompt>`
    - Codex：`codex resume --approve-for-me <sessionId> <prompt>`
    - agy：`agy --mode auto --conversation <conversationId> -i <prompt>`
  - 恢复失败时给出清晰中文原因，自动切回「开新会话」方便直接重试。
- **增量投递话术**：续办已有会话时不再让 AI 重读旧内容，只告知本次新增消息段和新增附件（有 `--meta` 用 `messageCount` + `timeRange`，无 `--meta` 自动对比该会话上次已收到的文件清单）：
  - `「<聊天名> 有新材料：新增 N 条消息（<起>～<止>），在 `<聊天名>.md` 末尾；新增附件：……。接着前面的处理，不用重读旧内容。」`
- **群名记忆自动处理**：`--pick new` 且未传 `--skill` 命中群名记忆时不弹面板；有同聊天在线/可恢复会话直接接续，否则按记忆自动开新会话（失败才退回弹面板）。
- **返回值兼容**：`desk-cli inbox --json` 保持向后兼容，只增不删字段，新增 `sessionMode`（`"continue"` / `"new"`）和 `memberId`（`String | null`）。
