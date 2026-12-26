import Foundation
import HaiyinCore

/// 海印命令行帮助单一数据源：
/// 所有公开命令的分组、一句话说明、二级详情与子命令详情都集中在这里，
/// 一级目录由表自动生成，避免改了命令忘改帮助。
enum HaiyinHelp {

  enum Group: String, CaseIterable {
    case collab = "协作与群聊"
    case session = "开会话与终端"
    case skillInbox = "技能与收件"
    case account = "账号额度"
    case shot = "截图"
    case other = "其他"
  }

  struct SubcommandEntry {
    let name: String
    let aliases: [String]
    let detail: String

    init(_ name: String, aliases: [String] = [], detail: String) {
      self.name = name
      self.aliases = aliases
      self.detail = detail
    }

    func matches(_ token: String) -> Bool {
      name == token || aliases.contains(token)
    }
  }

  struct CommandEntry {
    let name: String
    let aliases: [String]
    let group: Group
    let summary: String
    let detail: String
    let subcommands: [SubcommandEntry]

    init(
      _ name: String,
      aliases: [String] = [],
      group: Group,
      summary: String,
      detail: String,
      subcommands: [SubcommandEntry] = []
    ) {
      self.name = name
      self.aliases = aliases
      self.group = group
      self.summary = summary
      self.detail = detail
      self.subcommands = subcommands
    }

    func matches(_ token: String) -> Bool {
      name == token || aliases.contains(token)
    }
  }

  enum InterceptResult: Equatable {
    case print(String)
    case unknownCommand(String)
  }

  // MARK: - 集中帮助表（唯一数据源）

  static let commands: [CommandEntry] = [
    // 协作与群聊
    CommandEntry(
      "who",
      group: .collab,
      summary: "列出所有 AI 分屏、状态、目录与所在群",
      detail: """
      用法：
        haiyin who [--online] [--json]

      列出所有 AI 分屏、状态、目录与所在群。

      选项：
        --online  只列当前在线的分屏，不含已登记但离线的成员
        --json    以 JSON 格式输出

      说明与注意：
        按 iTerm2 分屏列出坐标、成员 ID 与名字、工具、英文状态（working / done / waiting / error / idle / off）、
        工作目录、身份、账号、模型、等批准/报错详情与所在群。
      """
    ),

    CommandEntry(
      "say",
      group: .collab,
      summary: "发消息到全局 AI 群或成员（支持 @、长文、标准输入）",
      detail: """
      用法：
        haiyin say [@成员 …] "<内容>" [选项]
        haiyin say [@成员 …] --file <路径> [选项]
        haiyin say [@成员 …] - [选项]
        haiyin say <成员> "<内容>"

      发消息到全局 AI 群或成员（支持 @、长文、标准输入）。

      选项：
        --file <路径>        从文件读取发言正文（多行长文推荐）
        --new                发消息前先清空对方旧会话
        --wait-timeout <秒>  对方正忙时等待空闲的时长（默认 10，封顶 12 秒）
        --from <成员>        指定发言人身份
        --type               发给大脑（role=brain）时强制往分屏打字（默认只存进群记录）
        --json               以 JSON 格式输出投递结果

      说明与注意：
        - 正文位置填 - 可从标准输入读取内容，适合多行 Markdown。
        - 全局统一一个 AI 群（~/.haiyin/groups/ai/），每条消息自动带上发言人所属项目标签；微信流独立保留。
        - 旧写法 haiyin say <成员> "<内容>" 等于在全局 AI 群里 @ 这个人；写了旧项目名或旧群名也会落到全局 AI 群并给提示。
        - 只往被 @ 的 AI 终端打字，没 @ 任何人的只存档；多行正文原样存进群文件夹里的 .md（往终端打的仍是一行指针）。
        - 整条命令约 30 秒内必退出；只有在对方会话文件里看到这条用户消息才算「已投递」。
        - 对方正忙时消息已可靠写入群聊并入 event 队列（提示已入队，待对方空闲自动投递）。
        - 发给大脑（role=brain）默认不往它分屏打字，只存进群记录「已存，待大脑读取」；--type 强制打字。
        - 有对象投递失败时退出码为 3（发给大脑的「已存，待大脑读取」不算失败）。
      """
    ),

    CommandEntry(
      "send",
      group: .collab,
      summary: "原文直发给某个成员的分屏（对方忙时排队，停下后送达）",
      detail: """
      用法：
        haiyin send <成员> "<内容>" [--json]
        haiyin send <成员> --file <路径> [--json]
        haiyin send <成员> - [--json]
        haiyin send <成员> "<内容>" --now [--drop-queued <seq>] [--json]
        haiyin send <成员> "<内容>" --cancel-prompt [--json]

      原文直发给某个成员的分屏，效果等同在 iTerm 那个分屏里敲字回车。

      选项：
        --file <路径>        从文件读取正文
        --now                不看对方状态，working / waiting 也立即投递
        --drop-queued <seq>  配合 --now：投递成功后销掉这条已排队的消息（seq 即排队时返回的 mqSeq），免得停下后重复补推
        --cancel-prompt      先向分屏发 Esc 取消终端询问弹窗并等待 hooks 确认关闭，再原文投递（超时未取消时报错不盲发）
        --json               以 JSON 输出结果（status：delivered / queued；排队时带 mqSeq）

      说明与注意：
        - 正文位置填 - 可从标准输入读取内容；不加「【群·…】」前缀，不写 AI 群与聊天记录。
        - 对方 idle / done：立即投递并确认送达；多行或较长正文走括号粘贴保留换行。
        - 对方 working / waiting：写一条 MQ input 事件排队，对方 Stop 停下时按顺序原文补推，退出码 0。
        - 在 iTerm 按 Esc 打断不会触发 Stop，排队消息会一直等着，这时用 --now 直接发。
        - 对方离线或没有分屏、投递未确认：报错，退出码非 0。
        - 大脑同样原文投递，不走 watch --inbox；mq wait / watch 默认不输出 input 事件。
      """
    ),

    CommandEntry(
      "read",
      group: .collab,
      summary: "读取全局 AI 群、微信流或归档群发言（自动展开长文）",
      detail: """
      用法：
        haiyin read [条数] [--project <项目>] [--member <成员>] [--json]
        haiyin read <ai|微信流|项目名|成员> [条数] [--json]
        haiyin read --archive <旧群名|私聊房间名> [条数] [--json]

      读取全局 AI 群、微信流或归档群发言（自动展开长文）。

      选项：
        [条数]               默认最近 20 条，0 表示全部
        --project <项目>     只看全局 AI 群里该项目的消息
        --member <成员>      只看与该成员有关的发言
        --archive <旧群名>   只读查看已归档的旧项目群、旧跨项目群或旧私聊
        --json               以 JSON 格式输出（含 meta、messages、sources）

      说明与注意：
        - 不写群名默认读全局 AI 群，并自动展开长文 .md 全文。
        - 传项目名或成员名默认在全局 AI 群里按对应项目或成员筛选；微信流请写 微信流 或 wechatflow。
      """
    ),

    CommandEntry(
      "group",
      group: .collab,
      summary: "管理群聊（list / delete / export）",
      detail: """
      用法：
        haiyin group <子命令> [参数]

      列出、导出或移入回收站管理全局 AI 群、微信流与归档旧群。

      选项：
        --json  以 JSON 格式输出

      子命令：
        list    列出全局 AI 群、微信流与全部归档群的消息条数和最近发言
        delete  把群聊和旧私聊记录移到回收站，可手动找回（别名：rm）
        export  把群聊或归档私聊导出为 Markdown（不写群名默认导出全局 AI 群）

      说明与注意：
        全局统一一个 AI 群，群聊不设暂停与结束。运行 haiyin group <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", detail: """
        用法：
          haiyin group list [--json]

        列出全局 AI 群、微信流与归档群。

        说明与注意：
          列出全局 AI 群、微信流及只读归档旧群的消息条数、成员与最近一条发言。
        """),
        SubcommandEntry("delete", aliases: ["rm"], detail: """
        用法：
          haiyin group delete <群名|项目名> [--json]   （别名：rm）

        将群聊移到回收站（不硬删）。

        说明与注意：
          把全部记录（含并入的旧私聊）挪进 ~/.haiyin/.trash/<日期时间>-<群名>/；
          要找回按原相对路径挪回 ~/.haiyin/ 即可。
        """),
        SubcommandEntry("export", detail: """
        用法：
          haiyin group export [群名|项目名|私聊房间名] [--to <目录>] [--json]

        导出群聊或归档私聊为完整 Markdown。

        选项：
          --to <目录>  指定导出目录，默认 ~/.haiyin/chats-export/（同名自动加编号）
          --json       以 JSON 格式输出导出路径与消息条数
        """),
      ]
    ),

    CommandEntry(
      "ask",
      group: .collab,
      summary: "向站长发起拍板提问或管理问题（list / show / close）",
      detail: """
      用法：
        haiyin ask --project <项目> [--task Tx] [--from 大脑] [--option 选项]… [--image 图片路径]… [--multi] "<问题>" [--json]
        haiyin ask <子命令> [参数]

      向站长发起拍板提问或查看/关闭问题。

      选项：
        --project <项目>  所属项目（发起提问必填，list 时可选过滤）
        --task <编号>     关联任务号（如 T85）
        --from <大脑>     提问人（缺省按当前分屏或项目唯一大脑自动识别）
        --option <选项>   可重复传入，给站长点选的选项
        --image <路径>    可重复传入，参考图片绝对路径（口味类必带）
        --multi           允许多选（默认单选）
        --open            list 时只看待定问题
        --note <备注>     close 时的关闭说明
        --json            以 JSON 格式输出

      子命令：
        list   列出拍板问题
        show   查看问题详情
        close  关闭问题

      说明与注意：
        拍板文件存放在 ~/.haiyin/projects/<项目>/asks/。站长在海印界面点选后，haiyin watch 会输出答复行。
        运行 haiyin ask <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", detail: """
        用法：
          haiyin ask list [--project <项目>] [--open] [--json]

        列出拍板问题。
        """),
        SubcommandEntry("show", detail: """
        用法：
          haiyin ask show <编号> [--json]

        查看单个拍板问题详情。
        """),
        SubcommandEntry("close", detail: """
        用法：
          haiyin ask close <编号> [--note 备注] [--json]

        关闭一个拍板问题（例如站长已在终端答复）。
        """),
      ]
    ),

    CommandEntry(
      "watch",
      group: .collab,
      summary: "监听工人状态、收件箱消息与拍板答复",
      detail: """
      用法：
        haiyin watch [--interval 45] [--agents a,b] [--all] [--verbose] [--inbox <成员> [--from-now]] [--once] [--json]

      监听工人状态、收件箱消息与拍板答复。

      选项：
        --interval <秒>  进程存活检查间隔（默认 45，最小 2 秒；收件箱与 hook 由文件监听实时唤醒）
        --agents <列表>  只关注指定成员 ID 或名字（逗号分隔）
        --all            包含大脑（role=brain）与未识别工具的状态变化
        --verbose        输出全部状态切换（默认只在停下时输出：done / waiting / error / idle / off）
        --inbox <成员>   同时监听发给该成员的新群聊/私聊与拍板答复，启动时补报上次未读消息
        --from-now       跳过历史未读，从当前末尾开始监听
        --once           收到首条事件并输出后立即退出（方便单次唤醒）
        --json           每条事件输出一行 JSON

      说明与注意：
        - 收件箱输出格式：「HH:MM 新群聊/私聊 <群名> 第 N 条 来自 <谁>：<前 60 字> → <正文路径>」。
        - 监听游标与事件存放在 ~/.haiyin/state/ 与 ~/.haiyin/hooks/。
      """
    ),

    CommandEntry(
      "mq",
      group: .collab,
      summary: "本地零丢事件队列（pub / live / wait / watch / pull / ack / status）",
      detail: """
      用法：
        haiyin mq <子命令> [参数]

      本地零丢事件消息队列（统一 event Topic，通吃 Claude / Codex / agy）。

      子命令：
        pub     向指定 Topic 发布一条标准事件（默认 event）
        live    工人开工一键报到，发布 live 事件并原子写入在线快照
        wait    阻塞等待匹配事件，命中即输出并退出 0（通吃三家后台唤醒）
        watch   流式持续监听匹配事件（供 Claude Code Monitor 使用）
        pull    非阻塞一次性领取待处理事件（进入 inflight 租约）
        ack     显式确认已处理事件并推进 committedSeq
        status  查看 Topic 总量与各消费者 committedSeq、未读、inflight 与死信数

      说明与注意：
        - Topic 日志存放在 ~/.haiyin/mq/topics/<topic>/log.jsonl（flock + fsync 只增不改）。
        - 消费状态原子持久化在 ~/.haiyin/mq/consumers/<consumerId>.json，未 ack 超时自动重投。
        - 工人开工报到快照原子存放在 ~/.haiyin/mq/live/<memberId>.json，供海印识别在线干活。
        - 运行 haiyin mq <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("pub", detail: """
        用法：
          haiyin mq pub [--topic event] --kind <mention|state|ask|live|system> --to <目标,...> [--priority urgent|normal] [--project <项目>] [--room <群名>] [--from <来源>] [--file <路径>] [--dedupe <key>] "<摘要>" [--json]

        向指定 Topic 发布一条标准事件。

        选项：
          --topic <名>         目标 Topic，默认 event
          --kind <类型>        必填，mention / state / ask / live / system / input
          --to <目标,...>      必填，逗号分隔路由目标（成员 ID、role:brain、brain:<项目> 等）
          --priority <级别>    urgent 或 normal（默认 normal）
          --project <项目>     关联项目名
          --room <群名>        关联群名
          --from <来源>        事件发送方（默认 haiyin）
          --file <路径>        关联长文或拍板文件路径
          --dedupe <key>       幂等去重键，近期窗口内同 key 不重复入队
          --json               以 JSON 格式输出已落盘事件
        """),
        SubcommandEntry("live", detail: """
        用法：
          haiyin mq live [--member <ID>] [--project <项目>] [--detail "<在做什么>"] [--state <状态>] [--tool <工具>] [--json]

        工人开工一键报到，向 event Topic 发布 live 事件并原子写入在线快照。

        选项：
          --member <ID>        成员 ID（缺省按 ITERM_SESSION_ID 或当前目录匹配成员，否则退化为目录名）
          --project <项目>     所属项目（缺省按成员登记或目录自动推断）
          --detail <说明>      正在做什么的简短说明
          --state <状态>       可选状态覆盖（默认 working，支持 working / done / waiting / error / idle）
          --tool <工具>        可选 AI 工具名（缺省自动识别）
          --json               以 JSON 格式输出已发布的事件与报到快照

        说明与注意：
          - 自动发往 role:brain 及 brain:<项目>（若项目已知），优先级为 normal。
          - 同步原子落盘 ~/.haiyin/mq/live/<memberId>.json，通吃无 hooks 的任意 AI CLI。
        """),
        SubcommandEntry("wait", detail: """
        用法：
          haiyin mq wait --for <目标,...> [--consumer <消费组ID>] [--topic event] [--timeout 1800] [--batch-ms 300] [--lease 180] [--interval 45] [--kind <类型,...>] [--auto-ack] [--from-now] [--json]

        阻塞等待匹配事件并在命中后立即输出退出。

        选项：
          --for <目标,...>     必填，逗号分隔订阅目标（如 agy-haiyin-brain,role:brain）
          --consumer <组ID>    消费组 ID（默认取首个订阅目标），同组断线重连无缝接续
          --topic <名>         监听 Topic，默认 event
          --timeout <秒>       最长等待秒数（默认 1800），超时输出提示并退出 0
          --batch-ms <毫秒>    普通事件短防抖合并窗口（默认 300；含 urgent 立即返回）
          --lease <秒>         inflight 租约秒数（默认 180），超时未 ack 自动重投
          --interval <秒>      可选进程存活巡检间隔，发现进程异常退出补发 state: off
          --auto-ack           输出并刷新 stdout 成功后自动 ack
          --from-now           显式跳过历史积压，从当前末尾开始等待
          --kind <类型,...>    只领这些类型；默认除 input（haiyin send 排队原文）外全部
          --json               每条事件输出一行紧凑 JSON
        """),
        SubcommandEntry("watch", detail: """
        用法：
          haiyin mq watch --for <目标,...> [--consumer <消费组ID>] [--topic event] [--batch-ms 300] [--lease 180] [--interval 45] [--kind <类型,...>] [--auto-ack] [--from-now] [--json]

        流式持续监听匹配事件（不退出）。

        选项：
          --for <目标,...>     必填，逗号分隔订阅目标
          --consumer <组ID>    消费组 ID（默认取首个订阅目标）
          --topic <名>         监听 Topic，默认 event
          --batch-ms <毫秒>    普通事件短防抖合并窗口（默认 300）
          --lease <秒>         inflight 租约秒数（默认 180）
          --interval <秒>      进程存活巡检间隔（默认 45，填 0 关闭）
          --auto-ack           输出并刷新 stdout 成功后自动 ack
          --from-now           显式跳过历史积压，从当前末尾开始监听
          --kind <类型,...>    只领这些类型；默认除 input（haiyin send 排队原文）外全部
          --json               每条事件输出一行紧凑 JSON
        """),
        SubcommandEntry("pull", detail: """
        用法：
          haiyin mq pull --for <目标,...> [--consumer <消费组ID>] [--topic event] [--limit 20] [--lease 180] [--json]

        非阻塞一次性领取待处理事件。

        选项：
          --for <目标,...>     必填，逗号分隔订阅目标
          --consumer <组ID>    消费组 ID（默认取首个订阅目标）
          --topic <名>         Topic 名，默认 event
          --limit <条数>       单次最多领取条数（默认 20）
          --lease <秒>         inflight 租约秒数（默认 180）
          --json               以 JSON 数组格式输出
        """),
        SubcommandEntry("ack", detail: """
        用法：
          haiyin mq ack --consumer <消费组ID> [--topic event] <seq... | --all-inflight> [--json]

        显式确认已处理事件并压缩推进 committedSeq。

        选项：
          --consumer <组ID>    必填，消费组 ID
          --topic <名>         Topic 名，默认 event
          --all-inflight       一次性确认该消费者当前全部 inflight 事件
          --json               以 JSON 格式输出确认结果与最新 committedSeq
        """),
        SubcommandEntry("status", detail: """
        用法：
          haiyin mq status [--topic event] [--consumer <消费组ID>] [--json]

        查看队列事件总量与消费者健康状态。

        选项：
          --topic <名>         Topic 名，默认 event
          --consumer <组ID>    仅查看指定消费者状态
          --json               以 JSON 格式输出
        """),
      ]
    ),

    CommandEntry(
      "member",
      group: .collab,
      summary: "修改或删除成员登记（set / forget）",
      detail: """
      用法：
        haiyin member <子命令> [参数]

      修改或删除成员登记（取代手改 ~/.haiyin/members.json）。

      子命令：
        set     更新成员的显示名、ID、身份、所属项目、任务号或账号
        forget  只删除 ~/.haiyin/members.json 里的登记，不动分屏；分屏还开着时下次 who 会重新自动起名登记（别名：rm / remove）

      说明与注意：
        运行 haiyin member <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("set", detail: """
        用法：
          haiyin member set <成员或分屏ID> [--name <显示名>] [--id <新ID>] [--role <角色ID|none>] [--project <项目>] [--task <任务号>] [--account <账号>] [--json]

        修改成员登记信息。
        """),
        SubcommandEntry("forget", aliases: ["rm", "remove"], detail: """
        用法：
          haiyin member forget <成员> [--json]   （别名：rm / remove）

        删除成员登记（不关闭分屏）。

        说明与注意：
          只删除 ~/.haiyin/members.json 中的记录；分屏如果还开着，下次 who 会重新自动起名登记。
        """),
      ]
    ),

    CommandEntry(
      "role",
      group: .collab,
      summary: "管理动态协作角色（list / add / edit / rm）",
      detail: """
      用法：
        haiyin role <子命令> [参数]

      管理协作角色定义（持久化在 ~/.haiyin/haiyin.sqlite 的 roles 表）。

      子命令：
        list  列出全部角色或指定项目专属 + 全局角色（别名：ls）
        add   新增自定义角色（可设专属项目、颜色、大脑能力、守则与开场提示）
        edit  修改已有角色属性（内置 brain / worker 也可编辑）
        rm    删除自定义角色，内置 brain / worker 不可删除（别名：delete / remove）

      说明与注意：
        角色 ID 只允许小写字母、数字、下划线或连字符（[a-z0-9_-]）。运行 haiyin role <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", aliases: ["ls"], detail: """
        用法：
          haiyin role list [--project <项目>] [--json]

        列出角色定义（指定 --project 时项目专属置前，后跟全局角色）。

        选项：
          --project <项目>  按项目筛选（返回该项目专属 + 全局角色）
          --json            以 JSON 格式输出
        """),
        SubcommandEntry("add", detail: """
        用法：
          haiyin role add <id> --name <中文名> [--summary <简介>] [--project <项目>] [--color <颜色>] [--brain] [--rule <文件>]... [--prompt <文本>] [--tools <工具列表>] [--json]

        新增一个动态协作角色。

        选项：
          --name <中文名>     必填，角色显示名
          --summary <简介>    角色说明
          --project <项目>    绑定项目名（不填则全局通用）
          --color <颜色>      语义色名：rose / cyan / indigo / amber / emerald / purple / slate
          --brain             赋予大脑能力（享受大脑置顶与 role:brain 路由）
          --rule <文件>       绑定守则文件，可重复传入多个
          --prompt <文本>     默认开场提示词
          --tools <工具列表>  逗号分隔支持的工具名（默认 claude,agy,codex,opencode）
          --json              以 JSON 格式输出
        """),
        SubcommandEntry("edit", detail: """
        用法：
          haiyin role edit <id> [--name <中文名>] [--summary <简介>] [--project <项目|global>] [--color <颜色>] [--brain|--no-brain] [--rule <文件>]... [--clear-rules] [--prompt <文本>] [--tools <工具列表>] [--json]

        修改已有角色定义。

        选项：
          --name <中文名>       修改显示名
          --summary <简介>      修改说明
          --project <项目>      修改所属项目（填 global 或空串改回全局）
          --color <颜色>        语义色名：rose / cyan / indigo / amber / emerald / purple / slate
          --brain / --no-brain  开启或关闭大脑能力
          --rule <文件>         替换守则文件列表，可重复传入多个
          --clear-rules         清空已绑定的守则文件
          --prompt <文本>       修改默认开场提示词
          --tools <工具列表>    逗号分隔支持的工具名
          --json                以 JSON 格式输出
        """),
        SubcommandEntry("rm", aliases: ["delete", "remove"], detail: """
        用法：
          haiyin role rm <id> [--json]

        删除指定自定义角色（内置 brain 与 worker 不可删除）。

        选项：
          --json  以 JSON 格式输出
        """),
      ]
    ),

    // 开会话与终端
    CommandEntry(
      "start",
      group: .session,
      summary: "一条命令开工人/大脑/验收员（建副本、后台 PTY 托管并登记）",
      detail: """
      用法：
        haiyin start <claude|codex|agy|opencode> --project <项目名或路径> [--task <如 T9>] [--account <账号或邮箱>]
                     [--model <模型ID>] [--effort <强度>] [--role <角色ID|none>] [--name <显示名>] [--id <成员ID>]
                     [--iterm] [--dry-run] [--json] [--] ["<开场任务>"]

      一条命令开工人/大脑/验收员（建副本、默认后台 PTY 无窗口托管并登记）。

      选项：
        --project <项目>  必填，config.json 里已配置的工作区名或本地目录路径
        --task <任务号>   自动建/复用副本 ~/.haiyin/worktrees/<项目>/<任务>-<工具>（分支 <工具>/<任务>）
        --account <账号>  指定多账号邮箱或档案名（可用 haiyin account list 查看）
        --model <模型ID>  照传给各家 CLI（Claude Code / agy 用 --model，Codex 用 -m），不联网校验；who 里显示「模型:<ID>」
        --effort <强度>   思考强度（low / medium / high / xhigh / max）；Claude Code 透传 --effort，agy 仅在模型不带强度后缀时透传
        --role <身份>     worker（默认）/ brain / qa / none 或任意合法角色 ID（[a-z0-9_-]）；未给开场任务时按 roles 表守则与提示词生成开场白
        --name <显示名>   成员显示名
        --id <成员ID>     成员唯一 ID（缺省按工具与任务/项目自动生成）
        --iterm           在 iTerm2 新标签中启动（默认后台 PTY 无窗口托管，不依赖 iTerm2）
        --dry-run         只算路径、命令与启动方式，不开会话、不建副本、不改 members.json
        --json            以 JSON 格式输出结果

      说明与注意：
        - 默认通过后台 PTY 无窗口托管启动并交开场任务，登记进 ~/.haiyin/members.json 并输出成员 ID；传 --iterm 时改在 iTerm2 新标签启动；带 --task 自动记一笔 dispatch 事件。
        - 权限固定：Claude --permission-mode auto、Codex --approve-for-me 并可写主仓库 .git、agy --dangerously-skip-permissions，不提供 --yolo。
        - 开场任务以 - 开头时请放在 -- 后面。
      """
    ),

    CommandEntry(
      "worktree",
      aliases: ["wt"],
      group: .session,
      summary: "管理 git 副本（list / ensure / rm，别名 wt）",
      detail: """
      用法：
        haiyin worktree <子命令> [参数]

      查看、创建或删除 git 副本（别名：haiyin wt）。

      子命令：
        list    列出主文件夹与全部副本路径、合并状态和未提交改动数（别名：ls）
        ensure  新建或复用副本 ~/.haiyin/worktrees/<项目>/<任务>-<工具>（分支 <工具>/<任务>）（别名：add）
        rm      删除副本（有未提交改动默认拒绝，加 --force 强制删除；分支保留未动）（别名：remove）

      说明与注意：
        不给 --project 时使用当前目录所在 git 仓库。
        运行 haiyin worktree <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", aliases: ["ls"], detail: """
        用法：
          haiyin worktree list [--project <项目名或路径>] [--json]   （别名：ls）

        列出仓库全部副本。
        """),
        SubcommandEntry("ensure", aliases: ["add"], detail: """
        用法：
          haiyin worktree ensure <claude|codex|agy> --task <如 T9> [--project <项目名或路径>] [--dry-run] [--json]   （别名：add）

        新建或复用任务副本。
        """),
        SubcommandEntry("rm", aliases: ["remove"], detail: """
        用法：
          haiyin worktree rm <副本路径> [--project <项目名或路径>] [--force] [--json]   （别名：remove）

        删除副本（保留分支）。
        """),
      ]
    ),

    CommandEntry(
      "tab",
      group: .session,
      summary: "管理 iTerm2 标签与分屏（list / close / focus / rename）",
      detail: """
      用法：
        haiyin tab <子命令> [参数]

      管理 iTerm2 标签与分屏。

      子命令：
        list    列出全部 iTerm2 窗口、标签、分屏与绑定成员
        close   关闭指定分屏
        focus   切到指定分屏
        rename  修改分屏标题

      说明与注意：
        - close 默认拒绝 working / waiting 状态的分屏（加 --force 强制关闭）。
        - 当前分屏和大脑分屏始终受保护，不可关闭。
        - 关标签只关闭，成员登记保留为离线；加 --forget 才删（大脑不删）。
        运行 haiyin tab <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", detail: """
        用法：
          haiyin tab list [--json]

        列出全部后台 PTY 托管会话与 iTerm2 分屏（后台 PTY 坐标显示为 pty）。
        """),
        SubcommandEntry("close", detail: """
        用法：
          haiyin tab close <成员|分屏ID> [--force] [--forget]

        关闭指定成员或分屏。

        说明与注意：
          默认拒绝 working / waiting 状态（加 --force 强制关闭）；当前分屏和大脑分屏始终受保护。
          关标签只关闭，成员登记保留为离线；加 --forget 才删（大脑不删）。
        """),
        SubcommandEntry("focus", detail: """
        用法：
          haiyin tab focus <成员|分屏ID>

        切到指定成员或分屏。
        """),
        SubcommandEntry("rename", detail: """
        用法：
          haiyin tab rename <成员|分屏ID> "<标题>"

        修改分屏标题。
        """),
      ]
    ),

    CommandEntry(
      "focus",
      group: .session,
      summary: "将 iTerm2 切到指定成员或分屏",
      detail: """
      用法：
        haiyin focus <成员名或分屏ID>

      将 iTerm2 切到指定成员或分屏（后台 PTY 会话给出查看提示）。

      说明与注意：
        在当前在线分屏中匹配成员名、成员 ID 或分屏 ID；若目标运行在后台 PTY，会提示在海印单会话页查看而不调用 iTerm2。
      """
    ),

    CommandEntry(
      "host",
      group: .session,
      summary: "管理 Mac 后台 PTY 托管守护进程与无损附着（daemon / status / stop / attach）",
      detail: """
      用法：
        haiyin host [daemon|status|stop|attach] [选项]

      管理海印原生 POSIX PTY 后台托管常驻守护进程，并支持无损实时附着查看与操作底层会话。

      选项：
        --socket <路径>  指定 Unix Domain Socket 路径（默认 ~/.haiyin/state/host.sock）
        --json           status / stop 以 JSON 格式输出

      子命令：
        daemon  前台运行后台 PTY 守护进程（按需自动由独立会话组拉起）
        status  查看守护进程状态与活跃后台 PTY 会话（默认，不触发自启）
        stop    优雅停止守护进程并回收全部托管子会话（不触发自启）
        attach  无损实时附着到运行中的后台 PTY 会话（Ctrl+] 脱附不结束后台进程）

      说明与注意：
        守护进程通过本机 Unix Domain Socket（权限 0600）提供服务，脱离海印 App 生命周期，
        退出或重装海印 App 不会终止正在运行的 AI 会话。运行 haiyin host <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("daemon", detail: """
        用法：
          haiyin host daemon [--socket <路径>]

        前台运行后台 PTY 守护进程，捕获 SIGINT / SIGTERM 优雅退出。

        选项：
          --socket <路径>  指定监听的 Unix Domain Socket 路径
        """),
        SubcommandEntry("status", detail: """
        用法：
          haiyin host status [--socket <路径>] [--json]

        查看后台 PTY 守护进程运行状态与活跃会话列表（绝不触发自启）。

        选项：
          --socket <路径>  指定查询的 Unix Domain Socket 路径
          --json           以 JSON 格式输出
        """),
        SubcommandEntry("stop", detail: """
        用法：
          haiyin host stop [--socket <路径>] [--json]

        优雅停止后台 PTY 守护进程并清理全部子 PTY 会话（绝不触发自启）。

        选项：
          --socket <路径>  指定停止的 Unix Domain Socket 路径
          --json           以 JSON 格式输出
        """),
        SubcommandEntry("attach", detail: """
        用法：
          haiyin host attach <pty-session-id> [--socket <路径>]

        无损实时附着到指定后台 PTY 会话，同步窗口尺寸并原样透传按键（含 Ctrl+C / Esc / 方向键）。

        选项：
          --socket <路径>  指定连接的 Unix Domain Socket 路径

        说明与注意：
          按 Ctrl+] 或直接关闭当前终端标签即可脱附，后台 AI 会话继续运行、不会被终止。
        """),
      ]
    ),

    // 技能与收件
    CommandEntry(
      "skill",
      group: .skillInbox,
      summary: "管理技能软链接、编写说明与校验（list / link / unlink / guide / check）",
      detail: """
      用法：
        haiyin skill <子命令> [参数]

      管理技能软链接、查看海印技能编写说明与检查技能/卡片。

      子命令：
        list    列出已登记的技能（含海印自带技能）、原件路径、两处软链状态及断链提示（别名：ls）
        link    把技能登记进 ~/.haiyin/config/skills.json，并在 ~/.agents/skills 与 ~/.claude/skills 建软链接
        unlink  取消登记并只删除指向原件的那两个软链接，不删原件、不碰目录里其他文件
        guide   打印海印自带技能 haiyin-skill 的 SKILL.md 和两份参考说明全文
        check   不带路径检查全部已登记技能与 ~/.haiyin/config/cards/ 下的卡片；逐条说明哪里错、怎么改；全对输出「全部通过」

      说明与注意：
        运行 haiyin skill <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", aliases: ["ls"], detail: """
        用法：
          haiyin skill list [--json]   （别名：ls）

        列出全部已登记技能与软链状态。
        """),
        SubcommandEntry("link", detail: """
        用法：
          haiyin skill link <含 SKILL.md 的文件夹> [--name <名字>] [--json]

        登记技能并建立软链接。

        说明与注意：
          登记进 ~/.haiyin/config/skills.json，并在 ~/.agents/skills 与 ~/.claude/skills 创建软链接。
        """),
        SubcommandEntry("unlink", detail: """
        用法：
          haiyin skill unlink <名字> [--json]

        取消技能登记并移除软链接（保留原件）。
        """),
        SubcommandEntry("guide", detail: """
        用法：
          haiyin skill guide

        打印海印自带技能编写说明全文。

        说明与注意：
          打印 haiyin-skill 的 SKILL.md 与两份参考说明全文。
        """),
        SubcommandEntry("check", detail: """
        用法：
          haiyin skill check [路径…] [--json]

        检查技能与卡片配置。

        说明与注意：
          不带路径时检查全部已登记技能和 ~/.haiyin/config/cards/ 下的卡片；
          带路径时检查指定的技能目录、SKILL.md 或卡片 JSON。
        """),
      ]
    ),

    CommandEntry(
      "inbox",
      group: .skillInbox,
      summary: "外部收件入口（唤起海印选技能与会话）",
      detail: """
      用法：
        \(InboxOptions.usage)

      外部收件入口（唤起海印选技能与会话）。

      选项：
        --source <来源>  必填，来源标识（如 wechatflow）
        --chat <聊天名>  必填，群名或聊天人
        --agent <工具>   可选，claude / codex / agy / opencode
        --skill <id>     可选，直接指定技能 ID
        --pick [new]     打开收件面板选择（--pick new 命中群记忆可自动接续）
        --meta <路径>    附带元数据 manifest.json
        --json           以 JSON 格式输出结果（ok / pending / inboxDir / memberId / sessionMode）

      说明与注意：
        收件文件列表必须放在 -- 之后；默认通过后台 PTY 托管会话，不依赖 iTerm2 运行，并把收件交给海印处理。
      """
    ),

    // 账号额度
    CommandEntry(
      "account",
      group: .account,
      summary: "管理多账号档案（list / add / rm / save）",
      detail: """
      用法：
        haiyin account <子命令> [参数]

      管理 Claude / Codex / agy 多账号档案。

      子命令：
        list  列出三家全部账号档案、凭据更新时间与当前代理；--no-keychain 跳过钥匙串读取（别名：ls）
        add   启动新账号登录，省略档案名时自动生成
        rm    删除多账号档案与凭据（不动共享配置；主账号不可删除）（别名：remove）
        save  将 agy 当前钥匙串登录保存为命名档案（覆盖已有需加 --force）

      说明与注意：
        多账号隔离目录存放在 ~/.haiyin/accounts/。
        运行 haiyin account <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("list", aliases: ["ls"], detail: """
        用法：
          haiyin account list [--no-keychain] [--json]   （别名：ls）

        列出三家全部账号档案与当前代理。
        """),
        SubcommandEntry("add", detail: """
        用法：
          haiyin account add <claude|codex|agy> [档案名] [额外参数...]

        新增并登录多账号档案。
        """),
        SubcommandEntry("rm", aliases: ["remove"], detail: """
        用法：
          haiyin account rm <claude|codex|agy> <邮箱或档案名>   （别名：remove）

        删除多账号档案与凭据。
        """),
        SubcommandEntry("save", detail: """
        用法：
          haiyin account save agy <名字> [--force]

        将 agy 当前钥匙串登录保存为命名档案。
        """),
      ]
    ),

    CommandEntry(
      "usage",
      group: .account,
      summary: "汇总三家 AI 各账号额度",
      detail: """
      用法：
        haiyin usage [claude|codex|agy ...] [--json] [--refresh] [--max-age 秒]

      汇总三家 AI 各账号额度。

      选项：
        --refresh       忽略缓存，立即向官方查询最新额度
        --max-age <秒>  缓存有效期（默认 90 秒，下限 60 秒）
        --json          以 JSON 格式输出（与原 clix 兼容，供 App 与 Quotlet 使用）

      说明与注意：
        不指定工具名时同时汇总 claude、codex、agy 全部账号。
      """
    ),

    CommandEntry(
      "quota",
      group: .account,
      summary: "只读知量实时额度文件，一行一个账号打印百分比与重置时间",
      detail: """
      用法：
        haiyin quota [claude|codex|agy ...] [--json]

      只读知量实时额度文件，紧凑打印各账号 5h 与周额度。

      选项：
        --json  原样输出过滤后的账号数组，不做标记

      说明与注意：
        只读 ~/Library/Application Support/Quotlet/live-quota.json，不联网、不碰钥匙串、不写文件。
        5h 已用达到 90% 标「不派」，周已用达到 90% 标「见底」；文件超过 10 分钟未更新时提示过期。
      """
    ),

    CommandEntry(
      "serve",
      group: .account,
      summary: "本机 OpenAI 兼容翻译服务（常驻 Claude，可切 agy）",
      detail: """
      用法：
        haiyin serve [子命令] [参数]

      在本机 127.0.0.1 提供 OpenAI 兼容翻译接口（默认常驻 Claude，可切 agy，免 Key）。

      子命令：
        install    安装开机自启 LaunchAgent 并拉起服务
        uninstall  停止服务并删除开机自启（之后启动不再自动安装）
        status     查看安装与运行状态、端口与当前后端（支持 --json）
        backend    切换后端（claude 或 agy，无需重启）

      说明与注意：
        不带子命令时在前台运行服务，供 launchd 与本机调试使用。
        配置文件位于 ~/.haiyin/serve.json（权限 0600），服务仅监听 127.0.0.1，严格校验 Host 与 Origin。
        运行 haiyin serve <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("install", detail: """
        用法：
          haiyin serve install

        安装本机翻译服务开机自启并立即拉起。

        说明与注意：
          若 ~/.haiyin/serve.json 不存在会自动生成默认配置，并将 enabled 写为 true。
        """),
        SubcommandEntry("uninstall", detail: """
        用法：
          haiyin serve uninstall

        停止本机翻译服务并删除 LaunchAgent 开机自启。

        说明与注意：
          同时将 ~/.haiyin/serve.json 中的 enabled 记为 false，后续启动与升级不再自动安装。
        """),
        SubcommandEntry("status", detail: """
        用法：
          haiyin serve status [--json]

        查看本机翻译服务是否安装、是否在跑、端口与当前后端。

        选项：
          --json  以 JSON 格式输出状态信息
        """),
        SubcommandEntry("backend", detail: """
        用法：
          haiyin serve backend <claude|agy>

        切换本机翻译服务后端，无需重启服务。
        """),
      ]
    ),

    CommandEntry(
      "proxy",
      group: .account,
      summary: "管理 agy / Codex 与额度查询代理（status / set / off）",
      detail: """
      用法：
        haiyin proxy [子命令] [参数]

      管理 agy / Codex 与额度查询代理。

      子命令：
        status  查看当前代理配置（默认）
        set     设置代理（支持 http/https/socks5，如 http://127.0.0.1:7890）
        off     关闭代理（跟随系统网络设置）

      说明与注意：
        新电脑默认关闭；也可用环境变量 HAIYIN_PROXY 临时覆盖。
        运行 haiyin proxy <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("status", detail: """
        用法：
          haiyin proxy [status] [--json]

        查看当前代理状态。
        """),
        SubcommandEntry("set", detail: """
        用法：
          haiyin proxy set <http|https|socks5://主机:端口>

        设置代理地址。
        """),
        SubcommandEntry("off", detail: """
        用法：
          haiyin proxy off

        关闭代理（跟随系统网络设置）。
        """),
      ]
    ),

    CommandEntry(
      "claude",
      group: .account,
      summary: "用指定多账号隔离环境启动 Claude Code",
      detail: """
      用法：
        haiyin claude [邮箱或档案名] [claude 参数...]

      用指定多账号隔离环境启动 Claude Code。

      说明与注意：
        - 省略账号则使用主账号（~/.claude）；邮箱重复时可指定「邮箱 · 套餐」。
        - 自动处理 CLAUDE_CONFIG_DIR 多账号隔离与新目录免信任弹窗。
        - 要查看底层 claude 自己的帮助，请直接运行 claude --help。
      """
    ),

    CommandEntry(
      "codex",
      group: .account,
      summary: "用指定多账号隔离环境启动 Codex CLI",
      detail: """
      用法：
        haiyin codex [邮箱或档案名] [codex 参数...]

      用指定多账号隔离环境启动 Codex CLI。

      说明与注意：
        - 省略账号则使用主账号（~/.codex）；邮箱重复时可指定「邮箱 · 套餐」。
        - 自动处理 CODEX_HOME 隔离、代理环境与后台守护进程代理检查。
        - 要查看底层 codex 自己的帮助，请直接运行 codex --help。
      """
    ),

    CommandEntry(
      "agy",
      group: .account,
      summary: "切换钥匙串账号并启动 agy",
      detail: """
      用法：
        haiyin agy [邮箱或档案名] [agy 参数...]

      切换钥匙串账号并启动 agy。

      说明与注意：
        - 省略账号则使用当前钥匙串登录；指定邮箱或档案名时自动加锁切号并同步 session 标记。
        - 自动带入代理配置与工作区信任参数；交互启动默认附带 --sandbox=false 关闭终端沙箱（显式传 --sandbox 可覆盖）。
        - 要查看底层 agy 自己的帮助，请直接运行 agy --help。
      """
    ),

    // 截图
    CommandEntry(
      "shot",
      group: .shot,
      summary: "AI 命令行截图与快捷键截图常驻进程管理",
      detail: """
      用法：
        haiyin shot (--app <应用名> [--window <标题片段>] | --screen [编号] | --sim)
                    [--crop x,y,w,h] [--project <项目>] [--task <任务>] [--name <名>]
        haiyin shot <子命令>
        haiyin shot --daemon

      AI 命令行截图与快捷键截图常驻进程管理。

      选项：
        --app <应用名>       截取指定应用的窗口
        --window <标题片段>  按标题筛选窗口
        --screen [编号]      截取屏幕，编号从 1 开始，默认主屏
        --sim                截取模拟器画面
        --crop x,y,w,h       从左上角按点计算裁剪范围
        --project <项目>     默认取当前分屏成员的项目
        --task <任务>        默认取副本的任务编号，没有编号时用成员 ID
        --name <名>          默认用时间戳，同名覆盖
        --daemon             前台运行常驻进程，供开机自启或手动调试

      子命令：
        status     查看常驻进程、快捷键、屏幕录制权限和最近 5 次耗时
        install    安装开机自启（LaunchAgent local.luotao.haiyin.shot）并立即启动
        uninstall  停止常驻进程并移除开机自启

      说明与注意：
        命令行截图不弹界面，不包含 iTerm，成功只打印图片路径。
        默认存到 ~/.haiyin/projects/<项目>/shots/<任务>/<名>.png，认不出成员时存到 projects/misc/shots/。
        默认快捷键为 Control+Command+A，可在海印设置的「海印截图」里修改。
        运行 haiyin shot <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("status", detail: """
        用法：
          haiyin shot status

        查看截图常驻进程、快捷键与屏幕录制权限。
        """),
        SubcommandEntry("install", detail: """
        用法：
          haiyin shot install

        安装截图常驻进程开机自启并立即拉起。
        """),
        SubcommandEntry("uninstall", detail: """
        用法：
          haiyin shot uninstall

        停止截图常驻进程并移除开机自启。
        """),
      ]
    ),

    // 其他
    CommandEntry(
      "db",
      group: .other,
      summary: "导出或导入本地角色配置与事件历史",
      detail: """
      用法：
        haiyin db <子命令> [参数]

      导出或导入本地 SQLite 数据库中的角色配置与可选事件历史。

      子命令：
        export  导出 JSON 迁移包（可只导出角色）
        import  导入 JSON 迁移包（可覆盖非内置角色）

      说明与注意：
        运行 haiyin db <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("export", detail: """
        用法：
          haiyin db export <输出路径.json> [--roles-only]

        导出本机 SQLite 中的全部角色与事件历史。

        选项：
          --roles-only  仅导出角色配置，不包含事件历史
        """),
        SubcommandEntry("import", detail: """
        用法：
          haiyin db import <输入路径.json> [--replace]

        导入 JSON 迁移包；默认合并，按事件内容去重。

        选项：
          --replace  覆盖非内置角色；内置 brain / worker 始终保留
        """),
      ]
    ),
    CommandEntry(
      "log",
      group: .other,
      summary: "追加一条协作事件到 ~/.haiyin/haiyin.sqlite",
      detail: """
      用法：
        haiyin log <类型> "<说明>" [--project <项目>] [--task <编号>] [--agent <成员>] [--commit <提交>] [--by <操作者>] [--json]

      追加一条协作事件到 ~/.haiyin/haiyin.sqlite。

      选项：
        --project <项目>  所属项目
        --task <编号>     关联任务号（如 T85）
        --agent <成员>    关联工人成员 ID
        --commit <提交>   关联 git 提交号
        --by <操作者>     记录发起人（缺省自动识别）
        --json            以 JSON 格式输出记录的事件

      说明与注意：
        常用类型包括 dispatch（派活）、merge（合并）、deploy（发版）等。
      """
    ),

    CommandEntry(
      "hook",
      group: .other,
      summary: "接收或管理 AI CLI hooks（install / uninstall / status）",
      detail: """
      用法：
        haiyin hook <子命令> [参数]

      接收或管理 Claude / Codex / agy / OpenCode 的 hooks 事件。

      子命令：
        claude|codex|agy|opencode  由 AI CLI hook 触发，从 stdin 读事件写入 ~/.haiyin/hooks/（静默无输出）
        install                    合并写入各家 hooks 配置（带 # haiyin-hook 标记，首次改写前自动备份）
        uninstall                  只移除带 # haiyin-hook 标记的条目，不动他人配置
        status                     查看各家安装状态与 ~/.haiyin/hooks/state/ 活跃快照数

      说明与注意：
        运行 haiyin hook <子命令> -h 查看详细用法。
      """,
      subcommands: [
        SubcommandEntry("install", detail: """
        用法：
          haiyin hook install [claude|codex|agy|opencode ...] [--json]

        安装各家 AI CLI 的海印 hooks。

        说明与注意：
          合并写入带 # haiyin-hook 标记的条目，不动他人配置，首次改写前自动备份 .haiyin-bak。
        """),
        SubcommandEntry("uninstall", detail: """
        用法：
          haiyin hook uninstall [claude|codex|agy|opencode ...] [--json]

        卸载海印 hooks。

        说明与注意：
          只移除带 # haiyin-hook 标记的条目，保留他人配置。
        """),
        SubcommandEntry("status", detail: """
        用法：
          haiyin hook status [claude|codex|agy|opencode ...] [--json]

        查看各家 hooks 安装状态与活跃快照数。
        """),
        SubcommandEntry("claude", aliases: ["codex", "agy", "opencode"], detail: """
        用法：
          haiyin hook <claude|codex|agy|opencode>

        AI CLI hook 事件接收入口。

        说明与注意：
          由 AI CLI 的 hook 自动调起，从 stdin 读取事件 JSON 并写入 ~/.haiyin/hooks/，静默无输出、不联网。
        """),
      ]
    ),
  ]

  // MARK: - 渲染与查找

  /// 从集中表生成一级目录（目标 45 行以内）
  static func renderIndex() -> String {
    let maxNameLen = commands.map(\.name.count).max() ?? 8
    let padWidth = maxNameLen + 2
    var lines: [String] = [
      "用法：haiyin <命令> [参数]",
      "",
      "海印命令行：调度 AI 工人、群聊协作、账号额度与截图。"
    ]
    for group in Group.allCases {
      let entries = commands.filter { $0.group == group }
      guard !entries.isEmpty else { continue }
      lines.append("")
      lines.append("\(group.rawValue)：")
      for entry in entries {
        let padding = String(repeating: " ", count: max(2, padWidth - entry.name.count))
        lines.append("  \(entry.name)\(padding)\(entry.summary)")
      }
    }
    lines.append("")
    lines.append("看某个命令的详细用法：haiyin <命令> -h（或 haiyin help <命令>）")
    return lines.joined(separator: "\n")
  }

  static func command(named raw: String) -> CommandEntry? {
    commands.first { $0.matches(raw) }
  }

  static func detail(for entry: CommandEntry, subcommand: String? = nil) -> String {
    if let sub = subcommand, let matched = entry.subcommands.first(where: { $0.matches(sub) }) {
      return matched.detail
    }
    return entry.detail
  }

  static func detail(for commandName: String, subcommand: String? = nil) -> String? {
    guard let entry = command(named: commandName) else { return nil }
    return detail(for: entry, subcommand: subcommand)
  }

  /// 统一在命令分发前拦截一切帮助请求，保证 `-h` / `--help` / `help` 绝不产生副作用。
  /// 只检查 `--` 之前的参数，避免误伤 `haiyin say @x -- "-h"` 等显式字面量参数。
  static func intercept(_ args: [String]) -> InterceptResult? {
    if args.isEmpty || args[0] == "-h" || args[0] == "--help" {
      return .print(renderIndex())
    }

    if args[0] == "help" {
      let rest = Array(args.dropFirst())
      if rest.isEmpty || rest[0] == "-h" || rest[0] == "--help" {
        return .print(renderIndex())
      }
      guard let entry = command(named: rest[0]) else {
        return .unknownCommand(rest[0])
      }
      let sub = rest.dropFirst().first.flatMap { $0.hasPrefix("-") ? nil : $0 }
      return .print(detail(for: entry, subcommand: sub))
    }

    guard let entry = command(named: args[0]) else {
      return nil
    }
    let rest = Array(args.dropFirst())
    let beforeSeparator = Array(rest.prefix(while: { $0 != "--" }))

    if beforeSeparator.contains("-h") || beforeSeparator.contains("--help") {
      let sub = beforeSeparator.first.flatMap { $0.hasPrefix("-") ? nil : $0 }
      return .print(detail(for: entry, subcommand: sub))
    }

    if !entry.subcommands.isEmpty, beforeSeparator.first == "help" {
      let sub = beforeSeparator.dropFirst().first.flatMap { $0.hasPrefix("-") ? nil : $0 }
      return .print(detail(for: entry, subcommand: sub))
    }

    return nil
  }
}
