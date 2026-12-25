# AGENTS.md — 海印 Windows 版（`windows/`）

站长是资深开发：全程中文、精简、照实汇报。先读总架构 `../docs/windows-plan.md`、总持对接契约 `../docs/zongchi-ai-gateway.md` 与任务单 `TODO.md`。

## 定位与红线
- **订阅路线 + 小白无黑框壳**：WinUI 3 + C# / .NET 10 原生桌面端，本机通过 **Win32 ConPTY 后台无黑框托管**用户自己订阅的官方 **Claude Code / agy CLI**（跳过已停用的 Codex），平时不弹出黑框 Windows Terminal。
- **凭据不出本机**：**绝不抽取、读取或中转**各家 AI CLI 的登录凭据与 OAuth token；总持登录令牌必须用 Windows DPAPI（`ProtectedData.Protect`）加密保存，绝不明文落盘或打印日志。
- **AI CLI 零破坏配置**：不写 MCP、不覆盖各家原有设置；仅允许合并写入带 `# haiyin-hook` 标记的 hooks 条目与技能目录联接（Junction，`mklink /J`，无需管理员权限）。
  - **站长授权特例（2026-12-24，同 Mac「启动免信任弹窗」）**：海印托管启动 Claude Code 前，只把 `~/.claude.json` 里 `projects["<工作目录>"].hasTrustDialogAccepted` 置为 true，其他键值原样保留（`ClaudeWorkspaceTrust`）。原因：「Trust this folder?」默认选中「No, exit」，后台托管看不到画面会直接退出。
- **只读文件、不读屏幕**：状态只认 hooks 上报（`haiyin.exe hook`），对话内容与 token 统计只读各家本机 JSONL 会话文件；不解析终端 ANSI 屏幕内容来猜状态。
- **联网边界**：未登录总持账号时 App 100% 本地运行不联网；登录总持账号后仅连 `https://app.quotlet.com` 做账号校验与每日 Token 统计同步（只传项目短名，不传完整路径与聊天正文）。唯一例外（W13，同 Mac 端 `AppUpdater`）：站长手动点「检查更新」时连 GitHub（`releases/latest` 跳转、`SHA256SUMS.txt`、安装包，可选 Release API 取说明），启动与后台绝不自动查更新；安装包 SHA-256 不一致一律删除拒装。
- **不碰 Mac 代码**：只改 `windows/` 目录，不改动上层 `Sources/`、`Tests/`、`Package.swift`、`app/`；装新 NuGet 包先说明；不擅自 `git push`。

## 技术栈与工程结构
- 解决方案：`windows/Haiyin.sln`（.NET 10，WinUI 3 / Windows App SDK 2.7+）
  - `src/Haiyin.Core`：SQLite WAL 存储、总持 PKCE 登录/DPAPI/`PUT /api/ingest/daily` 同步、Win32 ConPTY 无黑框托管、Hooks 状态读写、Claude/agy JSONL 解析、技能/卡片与 Junction 分发、微信流增量收件。
  - `src/Haiyin.Cli`（`haiyin.exe`）：轻量 CLI（`hook` / `inbox` / `attach`）。
  - `src/Haiyin.App`：WinUI 3 原生桌面端（一键安装登录引导、对话工作台、技能与卡片、微信流收件、设置）。
  - `tests/Haiyin.Core.Tests`：xUnit 单测（全部业务逻辑、SQLite、ConPTY/Hook/JSONL/总持/技能/微信流单测，确保 `dotnet test` 零 GUI 依赖即可全跑）。

## 开发与自测约定
- 每个任务对应 `windows/tasks/Wxx.md`：开工先读对应规格，按验收标准写单测。
- 发版：`pwsh installer/build.ps1 -OutputDir <目录>` 产出 `haiyin-<版本>-win-x64-setup.exe` 与 `SHA256SUMS.txt`，两个文件一起传到 GitHub Release（附件名必须 ASCII，中文会被 GitHub 改成点）；版本号在 `Directory.Build.props`。
- 常用命令（在 `windows/` 下运行）：
  - `dotnet test tests/Haiyin.Core.Tests`（零错误零警告）
  - `dotnet build src/Haiyin.App -p:Platform=x64`（零错误零警告）
- `Directory.Build.props` 开了 `TreatWarningsAsErrors`，警告即错误；NuGet 版本统一在 `Directory.Packages.props`。
- 手动跑 App / CLI 自测时设 `HAIYIN_BASE_DIR=<临时目录>`（与 Mac 端同名），不要动真实的 `%USERPROFILE%\.haiyin`。
- 国内网络：nuget.org 会把国内 IP 302 到镜像 `nuget.azure.cn`，直连很快、走代理很慢；.NET 在没有代理环境变量时会退回系统代理，所以有代理时要设 `NO_PROXY=api.nuget.org,nuget.azure.cn,.azure.cn`。
- 实测结论（Claude Code 2.1.358，Windows 11）：hook 命令由 **Git Bash** 执行，所以命令写成 `'C:/…/haiyin.exe' hook claude   # haiyin-hook`；新目录首启会弹信任框（见上方特例）；`claude auth status` 输出 JSON 可判登录。agy 本机未装，其 hooks 路径与行为沿用 Mac 端、尚未在 Windows 实测。
- `haiyin.exe` 必须**自带 .NET 运行时**（`SelfContained`）：hooks 在用户任意环境里被调用，依赖框架的版本在没有 `DOTNET_ROOT` 时以退出码 131 失败，Claude Code 会刷屏「hook failed」（2026-12-24 踩过，回归测试 `HookCliRunsWithoutDotnetOnMachineAndStaysSilent`）。
- App 与测试项目引用 `Haiyin.Cli` 时必须带 `Private="false"`：否则 SDK 会把 `haiyin.runtimeconfig.json` 复制过来，Windows 文件名不分大小写，会覆盖 App 自己的 `Haiyin.runtimeconfig.json`，App 启动报「hostpolicy.dll not found」（App 项目里有编译期守卫 `CheckAppRuntimeConfig`）。
- 询问卡片方案 B 的实测结论（Claude Code 2.1.358）：按一次 Esc 即取消 `AskUserQuestion`，会话记录里马上出现带 `is_error` 的 tool_result，海印据此确认关闭后投递回答；Claude 连按两次 Esc 会打开「回退」菜单，所以 Claude 最多按 2 次、间隔 1.5 秒。
- App 里弹 ContentDialog 一律走 `Ui.ShowDialogAsync`：WinUI 同时只能开一个，重复 `ShowAsync` 会在 async void 里让整个 App 崩溃（实测崩过）。
- 文件 / 文件夹选择框用 `Views/Pickers`（`Microsoft.Windows.Storage.Pickers`，按窗口 Id 打开）；选择框挂在主窗口下，UI 自动化要从主窗口子级找，PrintWindow 截图里看不到它。
- 目录联接只用 `Junction.Remove`（非递归）删除；对含联接的目录做 `Directory.Delete(recursive: true)` 会报拒绝访问（测试清理先摘联接）。
- 微信流收件接口：`%USERPROFILE%\.haiyin\bin\haiyin.exe inbox --source wechatflow --chat <聊天名> [--agent] [--skill] [--meta] --json -- <md> [附件...]`，参数与 `--json` 字段对齐 Mac 端 T52/T59/T71，只增不删；CLI 经本机命名管道（`HaiyinPaths.InboxPipeName`，CurrentUserOnly）交给 App，App 没开就按 `~/.haiyin/state/app-path.txt` 拉起；退出码 0 / 2 参数错 / 4 海印没开且拉不起来（未复制材料，可重试）/ 1 其他。改接口要通知微信流（`D:\Code\WeChatKB`）。增量按「已交付消息条数」切片（微信流合并时会改 md 前部：front matter、红包金额），字节偏移只在没有消息头时兜底；CLI 交单前 `AllowSetForegroundWindow` 让出前台，后台调起时收件窗也能到最前。
- Claude Code（2.1.358 实测）被 Esc 打断时不触发任何 hook：状态靠会话文件里的 `[Request interrupted by user]` 标记复位（`InterruptProbe`）；还没输出就打断时它会撤回这一轮、把原消息放回输入框且不写标记，下次投递前要先发一次 Ctrl+C 清空，否则两条消息会拼在一起。
- 外部唤起时弹窗前要等页面 `XamlRoot` 就绪：App 刚被拉起就 `ShowAsync` 会抛 E_INVALIDARG，在 async void 里直接崩溃（实测崩过）。
- 托管会话不解析终端输出；排错时可用 `HostedSessionManager.RecentOutput` 看去掉控制序列后的最近输出。
- 「在终端打开」= `haiyin.exe attach` 经命名管道附着到同一个伪终端，断开绝不结束会话；`ConPtySession.SubscribeOutput` 的回调在读线程上，只能入队，不能写管道或加锁等待。
- 从 Git Bash / 脚本后台启动的进程可能继承「忽略 Ctrl+C」标志并传给子进程：测试里验证 Ctrl+C 前先 `SetConsoleCtrlHandler(NULL, FALSE)`。
- 双主题统一使用 WinUI `ThemeResource`，不写死黑白颜色值。
- 严禁把任何真实邮箱或本机敏感路径写进代码或测试；做完一项任务更新 `windows/TODO.md` 并做本地提交。
