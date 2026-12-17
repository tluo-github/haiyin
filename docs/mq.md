# 海印通用本地 MQ 设计文档

> 海印多 AI 协作的统一事件总线与可靠投递层。全程本地文件实现、零第三方依赖、不联网、不改各家 AI CLI 配置，通吃 Claude Code、agy、Codex 及未来任意命令行 AI 工具。

---

## 一、为什么做 MQ（要解决的痛点）

在引入 MQ 之前，海印的通知链路分散在三处（hooks 事件日志、群聊收件箱游标、拍板文件），存在四个根本问题：

1. **不同 AI CLI 唤醒机制不统一**：Claude Code 有流式 `Monitor` 工具，但 agy / Codex 后台命令不会按行唤醒 AI，挂着常驻 `watch` 收不到实时通知。
2. **对方正忙导致丢消息**：工人正在干活时，`haiyin say` 投递失败后直接放弃，消息沉底。
3. **换大脑断档**：上一任大脑额度用尽交接给新大脑时，在跑的工人仍在 `@旧大脑ID`，空窗期的报错和汇报容易漏掉。
4. **跨群 `@` 漏收**：如果按项目拆 Topic 让大脑手动订阅，别的项目群或新拉的跨项目群突然 `@` 大脑就会漏掉消息。

**设计核心指标**：**绝不丢事件数据**、换大脑无缝衔接、跨群 `@` 零遗漏、三家及未来所有 AI CLI 零配置通用。

---

## 二、核心架构：群聊留档 + 统一 `event` Topic 总线

```text
  [任意群聊 @] ──┐
  [工人 hooks ] ──┼──▶ 统一 event Topic (~/.haiyin/mq/topics/event/log.jsonl)
  [站长拍板答复] ──┤              │
  [工人 live 报到]─┘              ├──▶ 大脑消费组 (role:brain / 具体ID)
                                  │     ├─ agy / Codex / 通用：haiyin mq wait（命中即退出秒唤醒）
                                  │     └─ Claude Code Monitor：haiyin mq watch（流式）
                                  ├──▶ 工人个人消费者 (member:<ID>)
                                  │     └─ 忙碌时先入队，Stop 空闲时自动补推并 ack
                                  └──▶ 海印 App（全景 → 消息队列：监控 / live 列表 / 清空死信）
```

### 职责边界
- **档案留在 `~/Documents/海印/`**：项目群聊、跨项目群聊（`chats/`）与拍板原件（`asks/`）继续作为给站长看的永久档案，保持干净可读，可整体拷贝迁移到另一台 Mac。
- **运行态消息总线放在 `~/.haiyin/mq/`**：底层支持任意多 Topic（按目录隔离），全站协作默认统一走主 Topic **`event`**。
- **全站统一路由，不用手动订阅项目**：所有群里的 `@`、所有工人的关键状态、所有项目的拍板答复都进同一个 `event` Topic，消费者只按 `to`（点名目标）过滤响应。哪怕大脑主责 `haiyin`，在 `zhiyue`、`WeChatKB` 或新建跨项目群被 `@` 也能一秒收到。

---

## 三、事件模型（`MQEvent`）

每条事件以单行 JSON 追加写入 `~/.haiyin/mq/topics/<topic>/log.jsonl`：

| 字段 | 类型 | 说明 |
|---|---|---|
| `seq` | `UInt64` | Topic 内严格单调递增序号（1, 2, 3…） |
| `id` | `String` | 全局可读编号（如 `event-000042`） |
| `topic` | `String` | 所属 Topic，默认 `"event"` |
| `ts` | `String` | ISO-8601 时间戳 |
| `kind` | `MQEventKind` | 事件类型：`mention` / `state` / `ask` / `live` / `system` |
| `priority` | `MQPriority` | `urgent`（高优，立即唤醒）或 `normal`（可短防抖合批） |
| `from` | `String` | 发件人成员 ID 或显示名 |
| `to` | `[String]` | 点名目标列表：具体成员 ID、角色 `role:brain`、`brain:<项目>`、`all` |
| `project` | `String?` | 所属项目名（如 `haiyin`、`zhiliang`、`zhiyue`） |
| `room` | `String?` | 所属群名（项目群或跨项目群） |
| `summary` | `String` | 一句话纯文本摘要 |
| `file` | `String?` | 关联长文文件路径（如群聊 `.md` 正文，不把大段原文塞进队列） |
| `payload` | `[String: String]?` | 扩展键值（如 `state`、`prevState`、`errorDetail`、`askId`、`chatSeq`） |
| `dedupeKey` | `String?` | 幂等去重键（如 `chat:haiyin:304`、`ask:haiyin:12:answered`） |

### 5 类标准事件
1. **`mention`（`urgent`）**：任意项目群或跨项目群中带 `@` 的发言；被 `@` 成员若 `role == .brain`，自动附带 `role:brain` 与 `brain:<project>`。
2. **`state`（`error`/`waiting` 为 `urgent`，`done`/`off` 为 `normal`）**：工人关键状态变化（停下、报错、额度用尽、等批准、异常离线）；大脑自身停下不发往 `role:brain` 防自唤醒。
3. **`ask`（`urgent`）**：站长答复拍板问题后自动入队，发往提问者与 `role:brain`。
4. **`live`（`normal`，T94）**：工人一开工主动发的上线报到信号，同时写一份轻量快照到 `~/.haiyin/mq/live/<memberId>.json`，让海印直接认出在线干活（通吃未来无 hooks 的任意 AI CLI）。
5. **`system`**：系统级告警、超时提醒或外部扩展通知。

---

## 四、绝不丢事件数据的 6 道硬保障

1. **不可变追加日志 + 独占文件锁 + `fsync` 落盘**
   - 写 `log.jsonl` 前先获取同进程互斥锁 + POSIX `flock(LOCK_EX)`（独立 `.publish.lock`，支持 `EINTR` 重试）。
   - 在锁内分配递增 `seq`，循环写完完整 JSON 行并 `fsync` 落盘后才释放锁。实测 100 个独立进程并发发布零丢失、零乱序、零截断。
2. **极端掉电半行容错**
   - 读端自动跳过尾部未换行的半行留待下次读取；下次 `publish` 发现末尾无换行会自动先补 `\n` 再写新行，绝不污染后续事件。
3. **消费状态原子持久化**
   - 每个消费者/消费组的状态保存在 `~/.haiyin/mq/consumers/<consumerId>.json`，读写加独立 `.lock` 文件锁，落盘走「同目录临时文件 → 完整写入 → `fsync` → 原子 `rename` → 父目录 `fsync`」，断电或进程强杀绝不损坏进度文件。
4. **至少一次送达（At-Least-Once）+ 租约超时自动重领**
   - 消费者 `wait` / `pull` 领走事件只记入 `inflight`（记录 `claimedAtEpoch`、`leaseSeconds` 默认 180 秒），**绝不提前推进 `committedSeq`**。
   - 若 AI 领走后中途崩溃、额度耗尽或未调用 `ack`，租约到期后事件自动重新可领；下一任大脑用同一个消费组（如 `--consumer brain`）接手立刻无缝重收。
   - 重启默认永远从 `committedSeq + 1`（及超时 `inflight`）继续消费，仅显式传 `--from-now` 才跳过历史积压。
   - `--auto-ack` 一律在写完标准输出、`fflush(stdout)` 且无断管错误之后才确认，防止管道中断丢消息。
5. **乱序 `ack` 与连续位点压缩**
   - `claim` 只跳过前置且前面无未确认匹配事件的无关序号；夹在未确认事件后面的无关序号记入 `skippedSeqs`，绝不跨过较小的未确认 `seq`。
   - 每次 `ack` 后自动把从 `committedSeq + 1` 起连续的 `ackedSeqs` / `skippedSeqs` / `deadLetters` 压缩推进 `committedSeq`。
6. **幂等去重与合理死信隔离**
   - `publish` 检查近期窗口（1000 条）内的 `dedupeKey`，相同 key 直接返回已有事件，防重复轰炸。
   - 大脑未 `ack` 导致的租约超时重领只增加 `deliveryCount`，**绝不误进死信**；仅对自动往终端打字失败计次（`pushFailureCount`），超过上限（默认 10 次）才移入 `deadLetters`，防止死循环。

---

## 五、三家（及未来所有）AI CLI 的通用适配

不写 MCP、不改各家配置、不起独立常驻守护进程，用同一套本地队列提供四种协作用法：

| 场景 / 工具 | 用法 | 原理 |
|---|---|---|
| **agy / Codex / 通用大脑主力** | `haiyin mq wait --for <ID>,role:brain --consumer brain` | `DispatchSource` 毫秒级监听目录变化；有匹配未读立刻输出并 **exit 0 退出**，利用 CLI 后台命令结束机制**秒级唤醒 AI**；`urgent` 立即返回，`normal` 默认 300ms 防抖合批；处理完调 `haiyin mq ack` 再续挂 |
| **Claude Code 流式监听** | `haiyin mq watch --for <ID>,role:brain --consumer brain` | 不退出，每来一条吐一行，直接配合 Claude Code 的 `Monitor` 工具 |
| **工人忙碌重投（防 `say` 失败）** | `haiyin say @工人 ...` + `haiyin hook Stop` | 工人正忙时消息先安全入 `event` Topic；工人干完一轮触发 `Stop` hook 时，`MQHookBridge` 短超时自动把积压 `@` 推到分屏并 `ack`（直接投递成功的则当场 `ack` 防重复） |
| **工人开工报到（通吃无 hooks CLI）** | `haiyin mq live [--detail "..."]`（T94） | 工人开工第一步主动发 `live`，写入事件流并落盘快照；海印据此将在线无 hook 会话识别为正常工作（hooks 仍为更高优先级主源） |

> 注：`MQWaiter` 内部兼顾低频进程存活巡检（`MQLivenessMonitor`），若在线成员进程意外退出且未上报 `SessionEnd`，会自动补发一条 `state: off` 事件。

---

## 六、命令行速查

```bash
# 查看队列总览、消费者进度、积压与死信
haiyin mq status [--topic event] [--consumer <ID>] [--json]

# 阻塞等待事件（命中即退出，通吃 agy / Codex / Claude）
haiyin mq wait --for agy-haiyin-brain,role:brain --consumer brain [--timeout 1800] [--batch-ms 300] [--lease 180] [--auto-ack] [--from-now] [--json]

# 流式监听（不退出，配 Claude Code Monitor）
haiyin mq watch --for claude-haiyin,role:brain --consumer brain [--auto-ack] [--from-now] [--json]

# 非阻塞拉取当前未确认事件
haiyin mq pull --for agy-haiyin-brain,role:brain --consumer brain [--limit 20] [--json]

# 显式确认消费，推进 committedSeq
haiyin mq ack --consumer brain <seq...>
haiyin mq ack --consumer brain --all-inflight

# 手动发布事件（测试或外部集成）
haiyin mq pub [--topic event] --kind <mention|state|ask|live|system> --to <目标,...> [--priority urgent|normal] [--project <项目>] [--from <来源>] [--file <路径>] [--dedupe <key>] "<摘要>"

# 工人一键开工报到（T94）
haiyin mq live [--member <ID>] [--project <项目>] [--detail "<正在做什么>"] [--json]
```

> 兼容说明：`haiyin watch` 保留原有命令名与 `--json` 输出结构，已增加 `--once` 选项方便过渡。

---

## 七、目录与代码结构

### 本机存储（`~/.haiyin/mq/`）
```text
~/.haiyin/mq/
├── topics/
│   └── event/
│       ├── log.jsonl          # 只增不改的事件流（按 seq 递增）
│       └── .publish.lock      # 发布独占锁
├── consumers/
│   ├── brain.json             # 消费组进度（committedSeq / ackedSeqs / inflight / deadLetters）
│   └── brain.json.lock        # 消费者状态锁
└── live/                      # （T94）各成员最新开工报到快照
    └── <memberId>.json
```

### 代码模块
- `Sources/HaiyinCore/MQ/MQModels.swift`：事件、消费状态、租约、死信与 `live` 快照模型。
- `Sources/HaiyinCore/MQ/MQStore.swift`：文件锁、`fsync` 追加、半行容错、原子持久化、`publish / claim / ack / status / clearDeadLetters`。
- `Sources/HaiyinCore/MQ/MQWaiter.swift`：`DispatchSource` 毫秒级监听等待器、防抖合批、进程存活巡检。
- `Sources/HaiyinCore/MQ/MQHookBridge.swift`：连接 `haiyin hook` 状态变化入队与工人空闲自动补推。
- `Sources/haiyin/MQCommand.swift`：`haiyin mq` 全套 CLI 子命令。
- `Sources/HaiyinApp/MQMonitorView.swift`（T95）：海印 App「全景 → 消息队列」可视化面板（Topic 总览、在线 `live` 报到列表、消费者进度与二次确认清空死信、最近 100 条可筛选展开事件流）。

---

## 八、分期落地状态

| 阶段 | 任务 | 内容 | 状态 |
|---|---|---|---|
| 一期 | **T92** | MQ 核心存储与防丢保障、统一 `event` Topic、三大生产入口接入、`haiyin mq` 全套命令、100 进程并发压测 | ✅ 已合并装机 |
| 二期 | **T94** | `live` MQ 工人开工报到、海印识别 `mq-live` 在线状态、大脑自身状态防自唤醒、`clearDeadLetters` | 计划中（`docs/tasks/T94.md`） |
| 三期 | **T95** | 海印 App「全景 → 消息队列」第 5 选项卡（Topic 总览、在线 `live` 列表、消费者进度与清空死信、事件流） | 计划中（`docs/tasks/T95.md`） |
