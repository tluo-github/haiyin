# 海印 Windows 版任务单

定位与总架构见 `../docs/windows-plan.md`，总持对接契约见 `../docs/zongchi-ai-gateway.md`，工程红线见 `AGENTS.md`，双端交接见 `HANDOFF.md`。
**每个任务对应 `tasks/<编号>.md`，按顺序依次推进。**

## 启动阶段（W01–W06，已完成）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W01 | 搭 WinUI 3 + .NET 10 工程骨架、`Haiyin.Cli` 入口、Mica 双主题三栏壳与 SQLite WAL 底座 | 无 | 已完成 | `tasks/W01.md` |
| W02 | 接入总持（zongchi）Windows PKCE 登录、DPAPI 凭据存储与 `PUT /api/ingest/daily` Token 同步 | W01 | 已完成 | `tasks/W02.md` |
| W03 | 一键安装/登录引导 + `# haiyin-hook` 自动接入 + Win32 ConPTY 无黑框托管 Claude Code / agy + 本机 JSONL 解析 | W01 | 已完成 | `tasks/W03.md` |
| W04 | 对话体验强化：Markdown/表格/代码块/截图粘贴、拖入本地文件与文件夹、`ask_question` 询问卡片点选作答 | W03 | 已完成 | `tasks/W04.md` |
| W05 | 兼容 `SKILL.md` 与快捷卡片 JSON、Windows Junction（`mklink /J`）免管理员分发技能与「技能与卡片」页 | W03 | 已完成 | `tasks/W05.md` |
| W06 | 微信流联动（`Documents\微信流\` 识别、拖入与 `haiyin.exe inbox` 唤起、群名技能记忆与增量续聊） | W04, W05 | 已完成 | `tasks/W06.md` |

## 体验对齐阶段（W07–W10，跳过全景页）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W07 | 左栏多会话体验全面对齐 Mac 端（状态汇总与筛选、折叠与加载更多、选中高亮、一键关会话、微信流工作区收口） | W06 | 已完成 | `tasks/W07.md` |
| W08 | 工作区管理页与工作区设置（中文名/图标/配色/备注、排序与隐藏恢复、按工作区记忆工具与快捷新建会话） | W07 | 已完成 | `tasks/W08.md` |
| W09 | 多会话并发体验打磨（按会话保留输入草稿与附件、右栏真实目录与关联文件、长会话分页与轮询优化、设置缺项红点） | W07 | 已完成 | `tasks/W09.md` |
| W10 | 数据库导出/导入迁移与基础日常设置完善（默认 AI 工具、微信流根目录、忙碌退出二次确认） | W08, W09 | 已完成 | `tasks/W10.md` |

## 进阶打磨阶段（W11–W14，继续跳过全景页）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W11 | 超长会话秒开（尾部 512KB 字节分页）、Token 偏移增量续读、长消息/代码块折叠与 `.md` 应用内预览 | W09 | 已完成 | `tasks/W11.md` |
| W12 | 后台完成/等确认/出错 Windows 原生 Toast 通知 + 新建对话轻弹窗化 | W08 | 已完成 | `tasks/W12.md` |
| W13 | 应用内「检查更新」（GitHub Releases 跳转 + SHA-256 强制校验）与 `build.ps1` 产出 `SHA256SUMS.txt` | W10 | 已完成 | `tasks/W13.md` |
| W14 | 对话区与欢迎页窗口背景图（本地路径、浓度可调、左/顶/右栏保持原生 Mica） | W09 | 已完成 | `tasks/W14.md` |

## 托管交互打磨阶段（W15–W16，对齐 Mac T223–T225）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W15 | 单会话按 `Esc` 直接打断运行中的 AI 会话 + 状态跃迁即刻补读、追底加固与离底「↓ 新消息」浮标 | W11 | 已完成 | `tasks/W15.md` |
| W16 | ConPTY 无损附着到 Windows Terminal（`haiyin.exe attach` 命名管道透传，点「在终端打开」不结束后台会话） | W15 | 待开始 | `tasks/W16.md` |
