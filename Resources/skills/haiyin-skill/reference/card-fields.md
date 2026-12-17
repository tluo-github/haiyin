# 卡片 JSON 字段说明

卡片存放在 `~/Documents/海印/config/cards/<分组名>/<序号>-<英文名>.json`（每个分组是一个文件夹，文件名按序号排序，如 `10-bank-treasury-troubleshoot.json`）。

> 提示：不要把 `.json` 直接放在 `config/cards/` 根目录里，必须放进某个分组子目录（例如 `通用`、`司库运维`）。

## 一、卡片顶层字段一览

海印解码卡片 JSON 时认的全部 24 个顶层字段如下（与实际解码代码完全一致；写错字段名会被 `haiyin skill check` 拦下）：

| 字段名 | 类型 | 必填 | 默认值 | 说明与可填值 |
| --- | --- | --- | --- | --- |
| `name` | string | 是 | 无 | 卡片标题，显示在技能页和收件面板里（如「银行司库排错」），不能为空。 |
| `group` | string | 否 | `"默认"` | 分组内的小分组标题，同一分组文件夹里有多张卡片时按它再归类。 |
| `icon` | string | 否 | AI 卡片 `"sparkles"`，普通动作 `"terminal"` | macOS SF Symbols 图标名（如 `"stethoscope"`、`"doc.text.magnifyingglass"`、`"sparkles"`）。 |
| `color` | string | 否 | `"gray"` | 图标配色，可填：`"red"`、`"orange"`、`"yellow"`、`"green"`、`"mint"`、`"teal"`、`"cyan"`、`"blue"`、`"indigo"`、`"purple"`、`"pink"`、`"brown"`。 |
| `summary` | string | 否 | 无 | 一两句话简介，显示在卡片标题下方和收件面板里。 |
| `skills` | string[] | 否 | 不引用技能 | 正式引用的已登记技能名数组（如 `["bank-treasury-troubleshoot"]`）。不填就是纯提示词卡片；填了后开会话时开场白会自动带上「请使用以下技能：…」，再接 `contextPrompt`。 |
| `accept` | string[] | 否 | 不接受文件 | 接受的文件种类：小写扩展名且不带点号（如 `"md"`、`"png"`、`"mp3"`）、`"folder"`（文件夹）、`"*"`（任意文件）。不写表示不需要文件。 |
| `filesOptional` | boolean | 否 | `false` | `true` 表示可以拖文件，但不选文件也能直接输入文字运行；`false` 且填了 `accept` 时必须先选文件。 |
| `perFile` | boolean | 否 | `false` | `true` 表示拖入多个文件时每个文件单独开一个任务/标签（模板用 `{file}`）；`false` 表示所有文件合并在一次任务里（模板用 `{files}`）。 |
| `cwd` | string | 否 | `"~"` | 运行或打开 AI 会话时的工作目录，支持 `~/` 开头。收件面板里如果卡片不写 `cwd` 或写 `"~"`，会自动使用本次收件材料所在目录。 |
| `command` | string | 普通动作必填；`ai: true` 时可选 | `ai: true` 时默认 `""` | 普通命令行动作执行的命令模板，可用 `{file}` `{files}` `{dir}` `{name}` `{stem}` 以及 `params` 里定义的 `{key}`。AI 卡片一般省略或留空。 |
| `params` | object[] | 否 | 无 | 普通命令行动作的参数表单定义，每一项的子字段见下方「二、`params` 参数子字段」。AI 卡片一般不需要。 |
| `queue` | string | 否 | `"default"` | 后台命令行任务的排队队列名；同一队列依次跑，不同队列并行跑。 |
| `terminal` | boolean | 否 | `false`（AI 卡片固定在终端跑） | `true` 表示普通命令也在 iTerm 新标签页里交互运行。 |
| `ai` | boolean | 否 | `false` | 设为 `true` 表示这是一张 AI 对话卡片：点开后可选 AI 工具与账号、填提示词，并在 iTerm 里启动 AI 会话。 |
| `defaultTool` | string | 否 | 跟随上次选择或全局默认 | AI 卡片首次打开时的推荐工具，可填 `"claude"`、`"codex"`、`"agy"`。一般建议不填，让用户自由选择并记住上次选的。 |
| `contextPrompt` | string | 否 | 无 | AI 卡片预埋的背景提示词，自动接在 `skills` 开场白后面、用户输入前面，省去每次重复交代背景。 |
| `inputLabel` | string | 否 | `"发给 AI 的话"` | AI 弹窗里提示词输入框上方的标题（如「补充说明（可不填，直接回车开始）」）。 |
| `prompt` | string | 否 | `""` | AI 弹窗打开时的预填提示词模板，支持 `{file}` `{files}` `{dir}` `{name}` `{stem}` 占位符。 |
| `promptPlaceholder` | string | 否 | 默认占位话术 | AI 提示词输入框为空时的灰色提示文字。 |
| `quickPrompts` | string[] | 否 | 无 | AI 弹窗下方的常用快捷提示词按钮列表，点一下直接填入输入框。 |
| `quiet` | boolean | 否 | `false` | 仅普通命令行动作：`true` 表示在后台静默运行、不进运行队列。 |
| `confirm` | string | 否 | 无 | 运行前在弹窗底部显示的黄色提醒文字（例如会消耗付费额度或覆盖文件时提醒）。 |
| `pinned` | boolean | 否 | `false` | 设为 `true` 后，这张卡片也会出现在顶部菜单栏小面板的快捷按钮里。 |

## 二、`params` 参数子字段一览

普通命令行动作（`ai` 为 `false` 或未填）在 `params` 数组里声明输入框时，每个对象支持的全部 7 个字段如下：

| 字段名 | 类型 | 必填 | 默认值 | 说明与可填值 |
| --- | --- | --- | --- | --- |
| `key` | string | 是 | 无 | 参数变量名，在 `command` 模板里以 `{key}` 引用。 |
| `label` | string | 是 | 无 | 表单里给用户看的中文标题。 |
| `placeholder` | string | 否 | `""` | 输入框占位提示文字。 |
| `default` | string | 否 | `""` | 弹窗打开时自动填入的默认值。 |
| `flag` | string | 否 | 无 | 可选命令行开关（如 `"--to"`）。填了值时渲染为 `--to '值'`；没填值时连同旁边空格整段省略。 |
| `required` | boolean | 否 | `false` | 设为 `true` 时不填不让运行。 |
| `help` | string | 否 | 无 | 输入框下方的补充说明小字。 |

## 三、完整卡片样例

### 样例 1：包装「银行司库排错」技能、接受微信流聊天记录的卡片

保存路径示例：`~/Documents/海印/config/cards/司库运维/10-bank-treasury-troubleshoot.json`

```json
{
  "name": "银行司库排错",
  "group": "司库运维",
  "icon": "stethoscope",
  "color": "teal",
  "summary": "拖入微信流导出的司库群聊天记录和报错截图，自动定位原因并起草群里回复",
  "skills": [
    "bank-treasury-troubleshoot"
  ],
  "accept": [
    "md",
    "png",
    "jpg",
    "jpeg",
    "webp"
  ],
  "filesOptional": true,
  "perFile": false,
  "cwd": "~",
  "ai": true,
  "contextPrompt": "请先读取全部聊天记录和相关截图，提取报错码、发生时间、涉及银行与交易流水号，再按技能步骤给出排查结论和可直接发回微信群的简短答复。",
  "inputLabel": "补充说明（可不填，直接回车开始）",
  "promptPlaceholder": "例如：只看今天上午 10 点之后的工行付款失败记录",
  "quickPrompts": [
    "排查这批聊天记录里所有的报错并给出回复草稿",
    "只查付款失败和回单未同步的问题",
    "帮我整理一份要发给银行接口人的排查清单"
  ]
}
```

### 样例 2：不引用技能的纯提示词卡片「交给 AI 处理」

保存路径示例：`~/Documents/海印/config/cards/通用/10-ai-anything.json`

```json
{
  "name": "交给 AI 处理",
  "group": "通用",
  "icon": "sparkles",
  "color": "indigo",
  "summary": "拖入任意文件或文件夹，直接说一句要做什么，立刻在 iTerm 启动 AI 处理（不限文件类型）",
  "accept": [
    "*"
  ],
  "filesOptional": true,
  "cwd": "~",
  "command": "",
  "ai": true,
  "inputLabel": "想让 AI 做什么",
  "promptPlaceholder": "输入一句话，例如「帮我核对这份表格」或「总结关键结论」，按回车立刻开始",
  "quickPrompts": [
    "帮我梳理这份文件的核心要点",
    "检查其中的数据异常或遗漏项",
    "整理成一页简洁的中文汇报"
  ]
}
```
