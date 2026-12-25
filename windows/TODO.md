# 海印 Windows 版任务单

定位与总架构见 `../docs/windows-plan.md`，总持对接契约见 `../docs/zongchi-ai-gateway.md`，工程红线见 `AGENTS.md`。
**每个任务对应 `tasks/<编号>.md`，按顺序依次推进（总持线上接口已全部就绪，无需等待后端）。**

## 启动阶段（W01–W06）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W01 | 搭 WinUI 3 + .NET 10 工程骨架、`Haiyin.Cli` 入口、Mica 双主题三栏壳与 SQLite WAL 底座 | 无 | 已完成 | `tasks/W01.md` |
| W02 | 接入总持（zongchi）Windows PKCE 登录、DPAPI 凭据存储与 `PUT /api/ingest/daily` Token 同步 | W01 | 已完成 | `tasks/W02.md` |
| W03 | 一键安装/登录引导 + `# haiyin-hook` 自动接入 + Win32 ConPTY 无黑框托管 Claude Code / agy + 本机 JSONL 解析 | W01 | 已完成 | `tasks/W03.md` |
| W04 | 对话体验强化：Markdown/表格/代码块/截图粘贴、拖入本地文件与文件夹、`ask_question` 询问卡片点选作答 | W03 | 已完成 | `tasks/W04.md` |
| W05 | 兼容 `SKILL.md` 与快捷卡片 JSON、Windows Junction（`mklink /J`）免管理员分发技能与「技能与卡片」页 | W03 | 已完成 | `tasks/W05.md` |
| W06 | 微信流联动（`Documents\微信流\` 识别、拖入与 `haiyin.exe inbox` 唤起、群名技能记忆与增量续聊） | W04, W05 | 已完成 | `tasks/W06.md` |
