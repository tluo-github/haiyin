# AGENTS.md — 海印（haiyin）

站长是资深开发：全程中文、精简。待办 `TODO.md`，架构 `docs/v2-design.md`，长期决定 `docs/DECISIONS.md`（大脑读）。

## 红线
- 数据只在本地：全部在 `~/.haiyin/`。App 与 `HaiyinCore` 不联网（唯一例外：站长手动点「检查更新」时，`AppUpdater.swift` 只连 GitHub 查 Release、下载并校验安装包）；`haiyin serve` 是只监听 `127.0.0.1` 的本机翻译接口，默认开、可在设置里关掉（关后不再自动装），只启动官方 CLI，不碰登录凭据；`AccountCore` 未启用时不碰钥匙串、不联网、不挂代理。
- AI CLI 零配置：不写 MCP、不改各家设置。仅允许：skill 软链、启动免信任弹窗、带 `# haiyin-hook` 标记且只调 `haiyin hook` 的 hooks 条目、站长在「设置 → 权限」开启的步骤清单；一律合并写入，关掉只删自己那段。
- 只读文件、不读屏幕：状态只来自 hooks、会话文件、进程；不读/截 iTerm 屏幕、不用 iTerm2 Python API；不删改其他仓库。
- App 往终端投递一律经 `haiyin send`（单会话页输入框），App 自己不打字；其余只写本地文件（群聊控停、拍板作答）。
- `haiyin start` 权限固定：Claude/Codex 固定自动审核参数，agy 用 `--dangerously-skip-permissions`；聊天记录只增不改；不动真实讲课录音；装新工具先问；不擅自 `git push`。

## 架构（Swift Package，macOS 15+，Swift 5，零第三方依赖）
- `HaiyinCore`：分屏、进程、会话状态、成员、群聊、投递、拍板、token、MQ。
- `AccountCore`：多账号、额度、代理。
- `haiyin`：CLI，改 `watch` / `usage --json` / `inbox` 输出结构要通知调用方。
- `HaiyinApp`：SwiftUI，链接上面三个库与 `ShotKit`。

## 工程约定
- 工人只跑相关单测 `swift test --filter <测试类>`，零错误零警告；全量 `swift test` 与 Release 编译由大脑合并时做（要截图时工人才 `swift build -c release`）。
- 双主题：`NSApp.appearance` / `preferredColorScheme` 设明确值；颜色用 `.primary / .secondary / DS.* / Color(nsColor:)`，浅色暗夜都要看。
- `HaiyinAction.render` 用 `shq` 单引号转义；`config.multiAgentCollab` 关时隐藏任务看板、大脑/工人标签与开发端口；不加回内置终端和旧「网格」页。
