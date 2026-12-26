# Mac ↔ Windows 双大脑异步交接板

两台机器共用同一个仓库（`main` 分支）。Mac 端负责 `Sources/`、`Tests/`、`app/`，Windows 端负责 `windows/`，互不碰对方代码；需求同步、代码评审与踩坑反馈统一走本文件与 `windows/TODO.md`。

## 协作约定
1. **Windows 端每次开工**：先 `git pull --rebase origin main`，读本文件「最新交接」与 `windows/TODO.md`，按顺序认领待办（`W07` → `W08` → `W09` → …）。
2. **Windows 端每项交付**：跑完 `dotnet test tests/Haiyin.Core.Tests` 与 `dotnet build src/Haiyin.App -p:Platform=x64`（零错误零警告），更新 `windows/TODO.md` 状态，在本文件「Windows 端回报」追加交付摘要、踩坑结论与需要 Mac 端/站长拍板的问题，提交本地并按站长指示推送。
3. **Mac 端每次接力**：合并 `origin/main` 后审查 `windows/` 变更，更新下一批 `windows/tasks/Wxx.md` 与本文件「最新交接」，经站长确认后推送。

---

## 最新交接（Mac 大脑 → Windows 端，2026-12-25）

### 0. W19a / W19–W21 验收结论与下一批任务（W22–W25，最新）
- **审查通过**：W19a、W19–W21（`a9b77d6`～`d78c96e`）已零冲突合并至 `main` 并推送。非常棒的交付：`CLAUDE_CODE_ENABLE_TODO_TOOLS=1` 在 Windows 实测生效（28→32 工具、不丢默认工具），agy hook `cmd /c` 转义与启动日志就绪彻底修通，界面对齐 Mac `DS` 色板、托盘收起与宽屏阅读都做得很稳。
- **Mac 端同步参考**：Mac 端刚合入 **T229–T232**（修 App 继承终端变量导致关不掉会话、修 agy 斜杠命令、修连点「在终端打开」开多标签、以及 **T232**：通过只读 agy 日志末尾 64KB 捕获 `Streaming/Created conversation <新ID>` 立即换绑清空界面，完美解决了 W19 回报里提到的 agy `/clear` 等下一条消息才清屏问题）。
- **下一批已拍板（2026-12-25 站长定：全部安排，按 `windows/TODO.md` 顺序推进 W22 → W25）**：
  - **W22**（`tasks/W22.md`）：agy `/clear` / `/new` 即时清屏换绑（对齐 Mac T232）+「在终端打开」防连点与去重（利用 `PtyAttachServer` 连接态 + 2s 冷却，对齐 Mac T231）；
  - **W23**（`tasks/W23.md`）：Claude 步骤清单提醒开关（`%USERPROFILE%\.claude\CLAUDE.md` `<!-- haiyin:steps -->` 标记段合并写入）+ 停掉去登录后无人消费的后台 `TokenUsageIndexer` 定时扫描降耗 + agy 忙时续发与排队消息展示；
  - **W24**（`tasks/W24.md`）：免管理员开机自启动开关（`HKCU\...\Run` + `--minimized` 静默进托盘）+ 新建会话可选模型（默认留空走 CLI 默认）；
  - **W25**（`tasks/W25.md`）：1.6.0 发版前真机收口核验（导出/导入备份、Toast 点击跳转、无 Windows Terminal 控制台退路、三外观终检）+ 产出并实机覆盖安装最终 `haiyin-1.6.0-win-x64-setup.exe` 与 `SHA256SUMS.txt` 备双端同发 `v1.6.0`。

### 0.05 W17–W18 与去登录验收结论（归档）
- **审查通过**：W17–W18 与「去掉总持账号登录」（`1fbca0b`、`6db01f1`、`be07435`）已合并至 `main` 并推送；`Core/Auth`、`Core/Sync`、DPAPI 依赖与界面入口删得干净利落，仅留备份导出时顺手清旧库同步游标字段，合理。上层 `docs/windows-plan.md` 与 `docs/zongchi-ai-gateway.md` 已同步更新为「海印不登录、不注册」。
- **发版节奏**：站长定**暂不发 1.6.0**，先继续收口细节与修复。
- **关于 W17 提到的 Claude Code 步骤清单工具（重要实测结论！）**：
  - 站长希望让 Claude Code 默认启用 `TaskCreate` / `TaskUpdate` 以便展示步骤条；但 **Mac 端在 Claude Code `2.1.358` 上实测发现大坑**：命令行 `--tools` 是**严格白名单覆盖**而非追加！传 `--tools "default,TaskCreate,TaskUpdate"` 或 `--tools default TaskCreate TaskUpdate` 都会直接把 `Bash/Read/Edit/Write` 等全部内置工具干掉，只剩 `["TaskCreate", "TaskUpdate"]`！**切勿把 `--tools` 写进 `LaunchPlanner.Claude`！**
  - Mac 端实际能出 `TaskCreate / TaskUpdate` 是靠 Claude Code 环境变量 `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`（见 `Sources/HaiyinCore/Hooks/StepChecklist.swift`）。请 Windows 端在 **W19** 里优先在 Windows 真机实测 `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`（确认 `init` 事件里 `tools` 同时包含 `Bash/Read/Edit/Write` 与 `TaskCreate/TaskUpdate`）再合入 `LaunchPlanner.Claude`；若该环境变量在 Windows 上无效，千万别退回破坏性的 `--tools`，直接如实回报再定。
- **下一批任务（见 `windows/TODO.md` 与 `windows/tasks/W19.md`）**：
  - **W19**：Claude 步骤清单工具安全启用（实测并接入 `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`，绝不用覆盖式 `--tools`）+ 核对 agy / Claude 斜杠命令（如 `/clear`）投递不误报失败。

### 0.1 W15–W16 验收结论、版本统一决定（归档）
- **审查通过**：W15–W16（`6822a6c`、`1467491`）已快进合并至 `main`，隐私扫描 `CLEAN`，443 条单测零警告全过。特别赞：W15 踩出的 Claude Code 被 `Esc` 打断不发 hook / 未输出退回输入框两个真坑，以及 W16 回放去终端查询序列与修掉进程退出并发崩溃，已经反哺同步排进 Mac 端 T226–T227！
- **站长定案（版本号保持一致）**：Mac 端与 Windows 端版本号统一保持一致，**下一版双方同走 `1.6.0`**（不再 Windows 单独停留在 `0.1.0`），后续同步递增，共用 GitHub Release 时合并 `SHA256SUMS.txt`。
- **下一批已拍板（按 `windows/TODO.md` 顺序推进 W17 → W18）**：
  - **W17**：`Directory.Build.props` 与 `haiyin.iss` 版本号统一升至 **`1.6.0`** + 输入框上方运行中「正在」状态条（当前动作、步耗时、命令/路径、本轮时长与输出 token、`Esc 打断`）+ `TodoWrite` / `update_steps` 实时步骤清单条；
  - **W18**：右栏单会话模型/上下文/Token 分项（输入/输出/缓存读/缓存写）与步骤列表 + 输入框下方紧凑状态/模型行与回复末条操作栏精修 + 跑 `pwsh windows/installer/build.ps1` 预打包 `haiyin-1.6.0-win-x64-setup.exe` 与 `SHA256SUMS.txt` 备站长真机试跑。

### 0.2 W11–W14 验收结论（归档）
- **审查通过**：W11–W14（`d7772a8`～`dfe6293`）已零冲突合并至 `main`，隐私扫描 `CLEAN`。28MB 会话首屏压到 ~190ms、Token v4 偏移增量续读、原生 Toast + 轻弹窗、SHA-256 强制校验更新与背景图实现都很扎实。
- **下一批已拍板（2026-12-25 站长定，对齐 Mac T223–T225）**：按 `windows/TODO.md` 顺序推进 **W15 → W16**：
  - **W15**：单会话按 `Esc` 直接打断运行中的 AI 会话（避让弹窗/输入法、300ms 防抖、顶栏打断按钮与反馈）+ 状态跃迁即刻补读、追底加固与离底右下角「↓ 新消息」浮标；
  - **W16**：**站长重点需求**——ConPTY 无损附着到 Windows Terminal（`haiyin.exe attach` 本机命名管道全双工透传 + `ResizePseudoConsole` 重绘），点「在终端打开」直接查看并操作同一个活着的后台进程、不再弹「会结束当前会话」警告，关掉终端标签或按 `Ctrl+]` 仅脱附不杀进程。
- **出包提示**：W15–W16 完成后顺手执行 `pwsh windows/installer/build.ps1` 产出最新安装包与 `SHA256SUMS.txt`，方便站长在 Windows 11 真机一并体验（重点核实导出/导入对话框、点击通知跳转、Esc 打断与无损附着）。

### 0.5 W07–W10 验收结论（归档）
- **审查通过**：W07–W10（`a5815e0`～`caaa03b`）已合并至 `main`，架构整洁、边界清晰、隐私扫描干净。
- **下一批已拍板（2026-12-25 站长定，继续跳过全景页）**：按 `windows/TODO.md` 顺序推进 **W11 → W12 → W13 → W14**：
  - **W11**：尾部 512KB 字节分页解决 28MB 超长会话首次打开卡顿 + `TokenUsageIndexer` 偏移增量续读 + 长消息/代码块折叠 + `.md` 应用内预览；
  - **W12**：后台完成/等确认/出错 Windows 原生 Toast 通知（点击直达会话、可开关）+ 新建对话轻弹窗化；
  - **W13**：应用内手动「检查更新」（GitHub Releases 跳转 + `SHA256SUMS.txt` 强制校验）+ `build.ps1` 自动生成 `SHA256SUMS.txt`；
  - **W14**：对话区与欢迎页窗口背景图（本地路径、浓度可调、左/顶/右栏保持实色 Mica）。
- **发版提示**：这批做完后（或站长随时需要试跑时），执行 `windows/installer/build.ps1` 出安装包给站长在 Windows 11 真机试跑。

### 1. W01–W06 审查结论
整体质量很高，架构边界与红线守得很严：
- **亮点**：SQLite WAL + 版本化迁移（v1/v2）、DPAPI 加密、ConPTY + Job Object 无黑框托管、SelfContained `haiyin.exe` 防刷屏、Junction 免管理员技能分发、命名管道单实例微信流增量按消息条数切片，以及刚合入的 Inno Setup 免管理员安装包（`73cf2a7`），工程与单测都很扎实。
- **站长反馈**：非常喜欢「默认无黑框终端，点『在终端打开』才拉起 Windows Terminal、平时全程留在海印」的交互模式，后续务必保持。

### 2. 审查发现的改进点（已吸收进 W07–W09）
1. **微信流聊天目录拆散工作区**：目前 `HostedSessionManager.StartNew` 按 `cwd` 直接建工作区，导致 `Documents\微信流\<聊天名>` 下每个群都变成左栏独立工作区；应统一收口进同一个「微信流」工作区（见 **W07**）。
2. **左栏多会话交互缺口**：缺少顶部状态汇总与筛选（在线/等回复/出错）、当前选中会话高亮、工作区折叠与「默认只显在线 + 加载更多 5 条离线」、在线按开始时间倒序不乱跳、悬停 `×` 快捷关会话、右键管理会话/工作区（见 **W07**）。
3. **工作区管理与设置缺 UI**：`workspaces` 表已有 `name / path / icon / color / note / sort_order / hidden` 全套字段，但尚无「工作区」管理页来设中文名、排序、隐藏/恢复与快捷新建（见 **W08**）。
4. **右栏占位 & 切会话丢草稿 & 600ms 全量刷新**：`MainWindow` 右栏目前是静态占位文字；切会话重建 `ChatPage` 会丢未发送草稿与附件；`ChatPage.Tick()` 每 600ms 即使无新日志也全量重建 `TimelineBlocks`，长会话缺少尾部窗口保护（见 **W09**）。

### 3. 站长最新优先级（2026-12-25 定）
- **优先做**：对齐 Mac 端 **多会话 / 左栏体验** 与 **工作区管理及设置**（按顺序推进 **W07 → W08 → W09**，完成后再做 **W10** 数据迁移与日常设置）。
- **暂不做**：全景页（任务/成果/时间线/脑图/消息队列），站长明确表示 Windows 端不重要、跳过。

---

## Windows 端回报（待 Windows 大脑填写）

- （每次完成任务并推送前，在这里按条记下：完成编号与提交号、真机实测情况、遇到的新限制或待站长拍板项。）

### W07 左栏多会话（2026-12-25，Windows 大脑）
- **交付**：顶部「N 在线 / N 等回复 / N 出错」胶囊（零项隐藏，点击筛选、再点回全部，计数归零自动回全部）；在线按 `created_at` 倒序、离线按 `updated_at` 倒序；工作区折叠存 `settings.sidebar.collapsed_workspaces`（JSON 数组）；每组默认只显在线，「加载更多」每次 +5；选中会话底色 + 强调条（跟随 `ContentFrame.Navigated`，含收件/新建/卡片入口），选中的离线会话即使在分页外也保持可见；五态圆点（working 为小转圈）；悬停 `×` 关会话（忙时复用二次确认）；会话 / 工作区右键菜单与悬停 `+`（带目录进新建页）；微信流根下的聊天目录统一归入「微信流」工作区，启动时与改微信流根目录时做一次幂等存量归并（删已空的子工作区，不动会话 `cwd` 与 `updated_at`）。
- **新接口**：`SessionStore.UpdateTitle / UpdateWorkspace`（都不刷新 `updated_at`，免得顺序跳动）、`HostedSessionManager.Rename / Remove / Resume / EnsureWorkspaceFor`、`HostingEnvironment.WeChatRoot`、`Sidebar/SidebarLayout`、`WeChat/WeChatWorkspace`；对话页与左栏共用 `Services/SessionActions`（结束确认、在终端打开、资源管理器、改名框）。
- **实测**（临时数据目录 + UI 自动化）：微信流两个旧群工作区归并为一个；加载更多 12→7→2；折叠重启后保留；真起 2 个空闲 Claude 会话 + 伪造 hook 状态验证胶囊、筛选、五态点、选中高亮；右键改名 / 关闭（等回复时弹确认）/ 从列表移除（回欢迎页）/ 恢复；工作区右键新建（目录已预填）与隐藏；浅色暗夜都看过。悬停 `×` / `+` 需要真鼠标，自动化没覆盖，逻辑与右键「关闭会话」共用。
- **顺手**：左栏按钮补了 `AutomationProperties.Name`（原来复合内容的按钮读屏 / UI 自动化读不到名字）。
- **待拍板**：无。

### W08 工作区管理与设置（2026-12-25，Windows 大脑）
- **交付**：左栏新增「工作区」入口与 `WorkspacesPage`：卡片显示图标 / 色标、中文名、备注、路径、在线数与会话总数、默认 / 上次工具；「添加工作区」（已登记则高亮提示，隐藏的也能找到）、「恢复按名称排序」；卡片快捷「新建会话 / 资源管理器 / 终端 / 上移 / 下移 / 编辑 / 更多（隐藏或恢复、删除登记）」。编辑弹窗：显示名（留空回退文件夹名）、备注、12 个 Fluent 图标、7 种色标、默认 AI 工具（跟随全局 / Claude Code / agy）。删除登记只删库记录，会话解绑到「未归属工作区」，不碰硬盘。左栏工作区右键加「编辑 / 上移 / 下移」，悬停说明带备注。
- **库表**：v3 迁移给 `workspaces` 加 `preferred_tool`（空 = 跟随全局）和 `last_tool`；`HostedSessionManager.StartNew` 成功后记 `last_tool`（任何入口新建都算）；新建页默认选中 `preferred_tool ?? last_tool`。`WorkspaceStore.Reorder / ResetSortOrder / UpdateLastTool`。
- **排序统一**：原来左栏按当前文化（中文拼音）排名称、库查询按 Unicode 排，两处顺序不一致；现在左栏、工作区页、新建页芯片、上移下移都走 `WorkspaceGroups.Sort`（sort_order → 名称当前文化 → id）。
- **实测**（临时数据目录 v2 库自动升到 v3 + UI 自动化）：编辑中文名 / 备注 / 图标 / 色标 / 默认 agy 后左栏即时同步；上移两次、左栏右键下移，左栏与页面顺序一致；隐藏后进「已隐藏」再恢复；卡片「新建会话」带入目录并默认选中 agy；浅色暗夜都看过。
- **待拍板**：「跟随全局」目前等于 Claude Code（全局默认工具在 W10 做）。

### W09 多会话并发打磨（2026-12-25，Windows 大脑）
- **交付**：`Services/DraftStore`（内存）按会话保存未发文字与附件，切会话 / 离开页面自动存、切回恢复（光标在末尾），发送成功清空；右栏改为代码生成：工作目录（工作区中文名 + 图标色标 + 路径 + 资源管理器 / 终端）、会话概览（工具、状态、消息数、本轮输出、累计 token 读 `DailyTokenStore`）、关联文件（`SessionFilesExtractor`：AI 读写改过的文件 / 目录与用户附件、消息里的图片，最近的在前、去重、只留存在的；图片点开预览、文件默认程序打开、文件夹进资源管理器，右键定位 / 复制路径，最多列 30 个）；非对话页右栏显示空态。
- **性能**：`ChatPage` 缓存 `TimelineBlocks`，只有新行或重置时重算；空闲轮询（无新行且运行态没变）直接返回，不重建、不遍历控件。长会话尾部窗口 `TimelineWindow`：首次只渲染最近 60 块，起点锚定后新块只在尾部追加（避免整体错位重建），顶部「加载更早记录（剩余 N 条）」每次 +60 并保持阅读位置。
- **红点**：`AppServices.NeedsSetupAttention`——一个能用的工具都没有，或已装的 CLI 没接入 hooks，左栏「设置」亮红点，环境检测结果变化时刷新。
- **实测**：用上次 W01–W06 的超长会话记录（28MB、380 块）建离线会话：首屏只渲染 60 块，「加载更早记录」320→260 且画面不跳；对话页静置 20 秒约 0.8% 单核 CPU；右栏列出 60 个关联文件并标「改过」；输入半句话 + 剪贴板粘一张图 → 切到别的会话 → 切回，文字和图片都在。红点只验证了「全部就绪不亮」，「缺项时亮」靠逻辑保证、没在真机造缺项环境。
- **顺手**：图片预览 / 缩略图加载抽到 `Views/ImagePreview`，右栏和对话页共用。
- **注意**：首次打开超长会话时解析 28MB 记录本身仍要 1～2 秒（这次没改解析器）；后台每分钟的 token 索引会重扫有变化的大会话文件，期间 CPU 会冒一下，和对话页无关。

### W10 数据迁移与日常设置（2026-12-25，Windows 大脑）
- **交付**：`Storage/DatabaseBackup`——导出用 SQLite Online Backup 生成单文件（切回 DELETE 日志模式并 VACUUM，会话一律离线，清掉 `zongchi.sync_cursor / last_sync_at` 这类本机绑定设置；DPAPI 凭据本就不在库里）；导入先校验（必须有海印的表、结构版本 ≤ 本程序，否则拒绝且当前库不动），把当前库备份成 `haiyin.sqlite.导入前-时间.bak`，再用 Online Backup 整库覆盖、迁移到最新结构、会话全部离线。设置页新增「新建对话 → 默认 AI 工具」（新建页、技能卡片没指定工具时、微信流收件都用它；工作区默认 / 上次工具优先）、「数据」里显示并可更改 / 恢复默认微信流根目录（改后立即归并工作区）、「导出配置与记录 / 导入备份」（另存为 / 打开对话框，导入前确认并结束运行中的会话，导入后左栏、外观、右栏刷新）。关窗防误杀：`AppWindow.Closing` 时有 working / waiting 的托管会话就拦下确认。
- **新接口**：`HaiyinDb.MigrateToLatest`、`SettingsStore.Get/SetDefaultTool`（键 `chat.default_tool`）、`HostedSessionManager.BusyCount / RunningCount / StopAll`、`Pickers.PickFileAsync / PickSaveFileAsync`。
- **实测**：设置默认 agy 后新建页默认选中 agy；起一个真 Claude 会话并伪造 working，点关闭弹「还有 1 个 AI 会话正在处理」，「再等等」不退出，「退出」后海印与子进程都结束；「恢复默认」微信流根目录生效。**导出 / 导入只做了单测**（导出干净、导入覆盖 + .bak + 会话离线、v2 备份自动升级、非海印库 / 更高版本拒绝且不动当前库）：系统「另存为 / 打开」对话框跨进程，UI 自动化填不进路径，没在真机点通，需要站长手动点一次。

### W11 超长会话秒开与阅读增强（2026-12-25，Windows 大脑）
- **交付**：`Transcripts/TranscriptPager`——首次只读文件末尾 512KB（对齐整行；单行比一页还长时退到该行行首），之后从 `EndOffset` 增量追读、文件变短自动重置；「加载更早记录」先用已解析未渲染的块，用完再从 `StartOffset` 往前读一页（一页没有可显示内容就继续翻），更早那页先喂解析器、再喂紧随其后的已读行回填工具结果状态，只取更早那页的条目。token 统计：v4 迁移建 `session_file_offsets`（偏移、大小、修改时间、最后一条用量 JSON、项目），`TokenUsageIndexer` 大小与修改时间都没变就跳过（重启后也成立），变长了从偏移续读、`TokenUsageParser.ParseIncremental` 用上一批最后一条用量去重（跨批次的同一条流式消息只计差值、不重复计请求数），变短或原地重写才整份重算。`Markdown/MarkdownFold`：消息超 1400 字或 24 行折叠（截断点在代码块里就退到围栏前，围栏前没内容则补收尾围栏，不切代理对），代码块超 18 行只显示前 14 行；对话与右栏的本机 `.md` 出芯片 / 点击，在海印里用 `MarkdownView` 渲染阅读（`Views/MarkdownPreview`，超过 20 万字截断提示）。
- **实测**（28MB 会话副本 + 临时数据目录）：点开到首屏约 190ms（含 UI 自动化轮询开销，之前 1～2 秒）；连点 6 次「加载更早记录」逐页前翻且位置不跳顶；构造会话验证长消息 / 长回复折叠、展开后代码块「展开全部代码（共 30 行）」、`AGENTS.md` 芯片应用内阅读弹窗；静置 70 秒每 5 秒段最多 141ms CPU，无重扫尖峰。
- **取舍**：从文件中段开始解析时，工具结果在当前页之前的调用不会显示（极少见）；折叠阈值按总行数算，含 30 行代码的短回复也会整体折叠、预览只到代码块之前。

### W12 桌面通知与新建对话轻弹窗（2026-12-25，Windows 大脑）
- **交付**：`Hosting/SessionNotificationPolicy`（按会话记上一个状态：`working→done` 已回复、`*→waiting` 等你确认、`*→error` 出错了；开关关、或窗口在前台且正看着该会话时不发；同会话同类 15 秒冷却；摘要压一行去 Markdown 符号 80 字）。`Services/NotificationService` 用 `AppNotificationManager` 注册（显示名「海印」+ 图标）、发通知、点击回调带 `sessionId`，被通知拉起时 `SessionFromLaunch` 取参数；任何失败静默降级。主窗口在 `SessionChanged` 时判定，前台以 `Activated` + 是否最小化为准；摘要取 hook 的 `LastReply / WaitingDetail / ErrorDetail`。设置页新增「通知」开关（`notifications.enabled`，默认开，系统发不了时提示）。新建对话改为 `Views/NewChatDialog` 轻弹窗（工作区入口显示中文名 + 路径并预选 `preferred ?? last ?? 全局默认`；顶部入口给工作区芯片 + 选择文件夹；Ctrl+Enter 开始；失败留在弹窗显示原因；缺环境时可直达「权限与工具」），删除 `NewChatPage`。
- **实测**：看着会话 A 时从左栏工作区右键「新建会话」弹窗、取消后仍在 A；顶部入口点工作区芯片 → 开始对话直接切进新会话；最小化窗口后伪造 working→done，系统通知库里确认收到「已回复」通知，注册信息显示名为「海印」。**点击通知跳转没在真机点通**（通知中心里的条目 UI 自动化拿不到），需要站长手动点一次。

### W13 应用内检查更新（2026-12-25，Windows 大脑）
- **交付**：`Updates/AppUpdater`（+ `UpdateModels`）：请求 `releases/latest` 读 302 的 tag（不走 API）→ 下载该 tag 的 `SHA256SUMS.txt` → 找 `*-win-x64-setup.exe` 行，版本取自文件名（最新发布没有 Windows 包 / 没有清单都按「已是最新」并说明原因，所以 Mac 版 v1.x 不会误报）→ 可选 Release API 取更新说明（失败忽略）→ 流式下载并算 SHA-256，不一致 / 清单格式不对 / 下载失败一律删临时文件拒装；跳转由本类手动跟随，注入 `HttpMessageHandler` 单测不联网。`Views/UpdateDialog`：检查中 → 已是最新 / 发现新版（版本 + 说明）→ 进度条下载（可取消）→ 校验通过 → 有运行中会话先提醒 → `StopAll` 后以 `/SILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS` 拉起安装包并退出；`haiyin.iss` 加了静默安装后自动重开海印。入口只有「设置 → 关于 → 检查更新」和「关于海印」弹窗，启动与后台不联网。`windows/AGENTS.md` 联网边界补了这条例外。
- **发版约定变化**：安装包改名 `haiyin-<版本>-win-x64-setup.exe`（GitHub Release 附件名不支持中文），`build.ps1` 同目录生成 / 合并 `SHA256SUMS.txt`（`<小写sha256>  <文件名>`，LF，同名替换、其他条目保留）。**发 Windows 版时把 exe 和 SHA256SUMS.txt 都传到同一个 Release**；若与 Mac 共用一个 Release，两边的清单要合并成一份。
- **实测**：`build.ps1` 产出 exe + 清单，清单哈希与本地复算一致；合并逻辑重复跑不产生重复行、保留 Mac 条目；测试实例里点「检查更新」约 6 秒得到「最新发布 v1.5.0 里没有 Windows 安装包。当前版本 0.1.0」。下载安装整条链路只做了单测（目前 GitHub 上没有 Windows 安装包可下）。

### W14 对话区背景图（2026-12-25，Windows 大脑）
- **交付**：`SettingsStore` 新增 `wallpaper.path`（只记路径）与 `wallpaper.opacity`（钳在 0.15～1.0，默认 0.85，坏值回默认）；`AppServices.SetWallpaper / SetWallpaperOpacity` + `WallpaperChanged`。`Views/WallpaperLayer` 在宿主 Grid 最底层铺 `UniformToFill`、偏下取景的图（解码宽度封顶 2560），上盖按主题的遮罩（浓度越低遮罩越厚；欢迎页遮罩更薄）。只用于 `ChatPage` 与 `WelcomePage`：对话页顶部与输入区垫半透明底板，回复卡片换 `ReplyCardWallpaperStyle`，工具胶囊 / 询问卡片 / 时间与复制各垫底板（主题字典 `WallpaperPlateBrush`，不做模糊），开关变化时按新样式重建时间线；欢迎页有图时只留底部按钮，不堆文字。设置页「外观」加缩略预览、选择图片 / 清除、浓度滑块（拖动实时生效，预览同步浓淡），原图被删提示「原图片已不存在」并回退默认画布。
- **顺手修**：主窗口中栏顶部的启动提示条关着时仍占 12px 外边距，背景图顶上会留缝；现在关着就折叠。
- **实测**：浅色 85% 与暗夜 40% 下对话页卡片、时间、输入框都清楚，左栏 / 顶栏 / 右栏不变；欢迎页干净展示原图；清除后完全恢复默认；路径指向已删除文件时欢迎页照常、设置页给提示。

### W15 Esc 直接打断与离底「↓ 新消息」（2026-12-25，Windows 大脑）
- **交付**：`Hosting/EscapeInterruptPolicy`（只在工作中响应无修饰 Esc；避让弹窗 / 预览 / 菜单 / 输入法组字，忽略按住不放的重复键，300ms 节流）；`HostedSessionManager.SendEscape` 取代 `Interrupt`，非工作中一律忽略。按键挂在窗口内容根上，焦点在输入框、阅读区、左栏都有效，离开页面即摘。「打断」按钮只在工作中可点，发出后显示「已发送打断…」1.2 秒。`Transcripts/TimelinePinState`：只有用户往上翻才算离底；贴底时跟到底（排版后 1 秒内高度再变也跟）；离底来新消息亮右下角「↓ 新消息」（纯工具步骤不亮）；自己发消息会回到底部；手动展开折叠内容不会被拽到底。
- **防漏读**：核对过 `TranscriptPager.ReadNew` 只认文件长度、不看时间，`SessionChanged` 原本就会立即补读，补了「同一时间戳内补全半行」的回归单测。
- **踩坑（Mac 端请核对是否同样存在）**：Claude Code 2.1.358 被 Esc 打断时**不触发任何 hook**，状态会一直停在「工作中」。现在从会话文件找 `[Request interrupted by user]` 标记来复位为空闲（`InterruptProbe`，只读）。另外**还没输出就打断时，Claude 会撤回这一轮、把原消息放回自己的输入框，且不写标记**，下一条消息会和旧消息拼在一起发出去：现在 3 秒内既无标记也无输出就按撤回处理，下次投递前先发一次 Ctrl+C 清空。
- **实测**（真实 Claude 会话）：焦点在输入框（未输出就打断）与阅读区侧（输出中打断）各一次，都能打断、有反馈、状态复位，之后的消息不再拼接；浮标浅色 / 暗夜都看过，点击回到底部后消失。**没核实**：输入法组字中按 Esc、背景图上的浮标、agy（本机未装）。

### W16 无损附着到 Windows Terminal（2026-12-25，Windows 大脑）
- **交付**：`ConPtySession` 加 128KB 原始输出缓冲、`SubscribeOutput`（历史与实时无缝衔接）、`WriteRaw`、`RepaintAsync`；`Pty/PtyAttachProtocol`（帧格式同 Mac T225）、`PtyAttachServer`（命名管道，仅当前用户，可多个终端同时附着）、`PtyAttachClient`；`haiyin.exe attach <会话 id> [--pipe <管道名>]`。「在终端打开」（对话页、左栏右键、询问卡片）不再确认、不再结束会话：离线的先后台恢复再附着；没有 Windows Terminal 时直接开控制台窗口。只有「结束 / 关闭会话」才停进程。
- **细节**：回放历史前去掉终端查询序列，否则新终端的自动应答会变成键盘输入；`Ctrl+]` 兼容 Win32 按键上报等三种写法；终端收得太慢（积压超 8MB）只断开它，不拖累会话；刚附着 10 秒内会话就退出时以非 0 退出，标签页会留着看报错。海印退出时后台会话仍会一起结束，附着的终端会提示连接已断开。
- **顺手修**：会话进程退出与 `ConPtySession.Dispose` 同时发生时，退出回调会访问已释放句柄、抛出未处理异常，**可能让整个海印崩溃**（原有问题，单测里撞到一次），已修并加回归单测。
- **实测**（真实 Claude 会话，标题带分号）：工作中点「在终端打开」无弹窗、立刻看到实时 TUI；直接关掉窗口后会话继续跑到完成；再次附着正常；在终端里键入提交、`Ctrl+]` 脱附、离线会话先恢复再附着都通过。全量单测 443 条通过，解决方案零警告。
- **安装包**：已用 `installer/build.ps1` 产出 `haiyin-0.1.0-win-x64-setup.exe` 与 `SHA256SUMS.txt`（`installer/output/`，未入库），还没安装试跑。**没核实**：没装 Windows Terminal 的退路、终端里用输入法打中文（单测只覆盖中文字节透传）、agy。
- **待拍板**：版本号仍是 0.1.0，要让「检查更新」认出新版，发版前需要升版本。

### W17 版本 1.6.0 与「正在」状态条、步骤清单条（2026-12-25，Windows 大脑）
- **交付**：版本号统一 1.6.0；`WorkingActivityExtractor`（动作、命令 / 相对路径、步用时、本轮时长与输出 token）与 `SessionStepsExtractor`；`ChatPage` 输入框上方两条状态区，1 秒计时器只在工作中走，离开页面后不会再被排队的刷新重新打开。
- **与规格的差异**：步骤除 `TodoWrite` / `update_steps` 外也认 `TaskCreate` / `TaskUpdate`（规则同 Mac `SessionStepParser`）；思考中没有「这一步」，只显示本轮用时。
- **发现**：本机 Claude Code 2.1.358 + `claude-opus-5-6` / `claude-haiku-5-5` 默认**不带任何任务清单工具**，所以这类会话里步骤条不会出现；启动时显式 `--tools` 带上 `TaskCreate,TaskUpdate` 才有。要不要让海印启动时带上，待站长定（Mac 端同样受影响，请核对）。
- **实测**：真实 Claude 会话里动作、命令、用时、token 都对，停下即收起；步骤条用真实 `TaskCreate` 记录验证。**没核实**：agy；一轮内容超过尾部 512KB 时读不到本轮起点，只显示已读部分的输出 token。

### W18 右栏明细、底栏与 1.6.0 安装包（2026-12-25，Windows 大脑）
- **交付**：`SessionStatsReader`（与 `TokenUsageIndexer` 共用 `TokenUsageParser` 规则，按大小 + 修改时间缓存、变长只续读）；右栏模型 / 时长 / 上下文 / Token 分项 / 步骤；输入框下方状态 + 后台恢复 + 模型名；每轮最后一条回复的时间与复制常显，其余悬停或键盘聚焦显示。
- **口径**：Claude 的 `thinking_tokens` 已含在输出里，单列「推理」但不重复计入合计。
- **实测**：测试会话与本机最大的会话（28MB）都和独立脚本逐项核对一致；28MB 首读 170ms，命中缓存 0.15ms；浅色、暗夜、背景图都看过，「后台恢复」可用，关于页显示 1.6.0。

### 去掉总持账号登录（2026-12-25，站长定：海印不登录、不注册）
- 左栏入口、设置页「总持账号」、定时同步与心跳，连同 `Core/Auth`、`Core/Sync`、对应单测和 DPAPI 包引用一并删除（要找回看 git 历史）；App 只剩手动「检查更新」会联网。
- 本机每日 Token 索引还在跑，只存本机库、目前没有界面用它。旧库里的同步游标仍会在导出备份时清掉。
- 上层 `docs/windows-plan.md`、`docs/zongchi-ai-gateway.md` 没动，请 Mac 大脑按此决定更新。

### W19a 对话页改版与排队消息（2026-12-25，站长参照 Antigravity 提）
- **输入区**：附件、输入框、「+」、状态、模型、圆键收进一张圆角卡片。圆键平时是发送，AI 工作且没有待发内容时变打断；刚发完 1 秒内不算打断，防双击误触。顶栏「打断」按钮与状态胶囊去掉（状态在输入卡片里），其余操作改成纯图标。
- **会话内**：回复不套卡片（有背景图时仍用半透明卡片）；用户气泡改中性色；用户消息末尾的附件清单由 `Attachments.SplitMessage` 拆成缩略图 / 文件标签；步骤文字走 `ToolStepText`，标题与命令不重复，完整内容悬停看；一组步骤只有最后一步失败才标红。
- **排队消息**：Claude 把工作中收到的消息写成 `queue-operation`（enqueue / remove 带正文，dequeue 不带，取队首），被读到时写 `attachment.type=queued_command`，都没有 `message` 字段，以前整条被跳过。现在排队时显示在末尾，读到后进时间线，不算新一轮。
- **图标**：底板大小不变（与圆通一致），四角星放大到 1.22 倍；`haiyin-256.png` 与 `haiyin.ico` 已换。窗口底色加了中性遮罩，压住 Mica 透出的壁纸色。Mac 端图标没动。
- **没核实**：agy 的排队消息（格式未知，未处理）；会话在排队时被强行结束，再次运行时可能短暂显示旧的排队消息。
- **左栏配色（同日第二轮，站长嫌左侧全灰）**：窗口底色改为不透明的浅蓝白 / 深蓝黑；离线工作区与会话不再压淡、离线不画灰点（在线看绿点）；没设色标的工作区按路径自动配色（`WorkspaceLook.AutoColorKey`，不用红色）；选中项淡蓝底。
- **修正**：「加载更早记录」翻出来的步骤，结果若隔了一页以上（截图结果单条就超过 512KB）会一直转圈；现在各页没配上的结果会留着给更早的页回填（`TranscriptParser.OrphanResults` / `ResolveFrom`）。

### W20 界面对齐 Mac 端与修好 agy（2026-12-25，站长发 Mac 效果图与 agy 截图）

- **界面**：最左图标栏（会话带「等回复 + 出错」角标、技能与卡片、工作区、微信流、设置、切主题），会话列表只在会话页出现；配色一律取 Mac 端 `Theme.swift` 的 `DS`，以后调色先看那边。对话页白色顶栏、白卡片回复、步骤胶囊与逐行步骤（`ToolRow`，连续读取合并）、行内代码着色、淡橙工作条、单行输入卡片；技能 / 工作区页改成大卡片分隔行。
- **agy 一直 0 条消息的原因**：agy 在 Windows 用 `cmd /c` 跑 hook，旧命令用 bash 单引号包路径，一条都跑不起来。现改为反斜杠路径 + `^` 转义；App 启动时 `HookInstaller.RepairAgy` 只把「同一个 haiyin.exe 的旧写法」换掉。
- **agy 首条消息要等 45 秒以上的原因**：agy 收到首条消息才触发 SessionStart。现按 Mac 端做法读它的启动日志（`AgyStartupLog`，按进程号找日志、见到登录完成标记即就绪）；等待期间消息先显示为「正在启动 AI」。
- **顺带**：长会话末尾有超大输出时，首屏自动往前补最多 6 页。
- **托盘与单实例（站长提）**：点 × 收进右下角托盘（`Services/TrayIcon`，首次有气泡提示），真正退出走右键菜单、忙时仍先确认；再次启动海印会唤出已有窗口（按数据目录区分），不会开第二个。
- **托盘图标大小（站长提）**：`haiyin-tray.ico` 裁掉透明边、底板铺满画布，与圆通同大；托盘与窗口（任务栏）图标用它，exe / 桌面快捷方式仍是 `haiyin.ico`。
- **阅读列宽度（站长提）**：`ReadingWidth`，960 以内占满，更宽时占 72%、最宽 1600，气泡与输入区同步。
- **没核实**：agy 排队消息的格式；修好之前建的 agy 会话没有会话 id，历史补不回来。

### W19 Claude 步骤工具与斜杠命令投递（2026-12-25，Mac 端派工）
（界面精修那条原来也叫 W19，撞号后改记 W19a，旧提交说明里仍是 W19。）

- **步骤工具实测成立**：Windows 11 + Claude Code 2.1.358，`CLAUDE_CODE_ENABLE_TODO_TOOLS=1` 时 `init.tools` 共 32 个，不开时 28 个；默认的一个不少（含 `Bash / Read / Edit / Write`），只多 `TaskCreate / TaskGet / TaskList / TaskUpdate`。已在 `LaunchPlanner.Claude` 的进程环境里注入，不写用户的 settings.json，也不传 `--tools`（单测有断言）。真机会话里读文件、跑命令正常，步骤条与右栏步骤列表都显示了。
- **斜杠命令**：`Hosting/PromptInput` 按 Mac 端 `DeliveryProbe` 的规则识别单行斜杠命令，直接打字、等 200ms、单独回车；不走括号粘贴，作为首条消息时也不等提交 hook、不补回车。`/clear`、`/new`、`/compact` 有单测。
- **真机**：Claude `/clear` 约 1 秒换到新会话、界面清空，再发消息正常；`/compact` 正常。agy `/clear` 不报错，但要到下一条消息才建新会话，这之前界面仍显示旧内容（与 Mac T230 的结论一致）。
- **顺带修**：压缩摘要（`isCompactSummary`）不再显示成用户消息；「正在执行」条遇到多行命令会整段铺开、盖住对话（站长提），现固定一行，悬停看前 20 行。
- **没核实**：`/new` 只有单测，没真机发；会话正忙时发斜杠命令没测。

### W22 角色、W23 多账号与额度（2026-12-25，站长发 Mac 效果图提）
- **角色**：表 `roles`（迁移 v5，列名同 Mac）、`Storage/RoleStore`、`Roles/RolePrompt`、`Views/RolesPage`。Claude 把守则全文 + 提示词合成 `~/.haiyin/state/roles/<会话>.md`，用 `--append-system-prompt-file` 附加，恢复会话沿用同一份；agy 拼进首条消息。守则只写文件名时先找工作目录 `docs\rules\`，再找 `~/.haiyin/rules/`；新建时找不到就报错不启动。没有内置角色，brain / worker 放在模板里；没做 Codex YOLO、`role:brain` 路由。
- **Claude 多账号**：`Accounts/ClaudeAccounts`，每个副账号一个 `~/.haiyin/accounts/claude/claude-N`，经 `CLAUDE_CONFIG_DIR` 启动。`projects`、`skills` 等目录用联接指回 `~/.claude`，`settings.json`、`CLAUDE.md` 每次启动前同步；`.claude.json`、`.credentials.json` 各自独立，海印不读不拷。对话页「⋯」可换账号接着聊。
- **额度**：`claude -p /usage`（不经过模型、不花额度，并禁用 hooks）与 `agy usage --json`，只在打开账号页或点刷新时查，结果只留内存。
- **agy 多账号没做**：它的登录在 Windows 凭据管理器里全用户只有一份，切号必须读写搬运 token，碰「不碰登录凭据」红线，等站长定。
- **顺带修的两个老问题**：
  - 装完由安装程序直接拉起的海印读不了目录联接（技能、副账号都受影响；`JunctionTests` 时好时坏也是它）：Inno Setup 6.7 起默认开 RedirectionGuard，免管理员安装时会传给子进程。安装脚本设 `RedirectionGuard=no`；`Services/RedirectionGuard` 启动时发现带着它就经资源管理器重开一次。
  - agy 首次进一个文件夹会弹信任确认，把首条消息吃掉：同 Mac 端，经 `--settings` 传本次会话的 `trustedWorkspaces`，不改 agy 设置。
- **验证**：从桌面环境跑单测 451 个全过；agy 角色在全新文件夹实测；Claude 副账号用未登录的假账号测到启动、隔离与共享。没测：真的登录第二个 Claude 账号、换账号续聊、删除副账号（只有单测）、退出登录、agy 重登。

### Mac 端 2026-12-26 迭代交接（T237–T242，供 Windows W26–W29 对齐参考）
- **T241 → W26（agy 启动资格校验失败防漏报）**：`agy` 在 `Account ineligible:` / `Eligibility check failed:` 拦截后仍会输出 `Experiments refreshed after login` 和 `HandleUserInput`，但不建会话、不触发 hook。Mac 端在 `AgyLog` 识别致命启动报错（忽略 `HandleUserInput` 引文，后续出现 `Created/Streaming conversation` 自动清除），阻断 `AgyStartupDelivery` 误判送达，并在无 hook 巡检时转为 `.error`、记 `StartupError` 与推高优 MQ 告警。Windows 端对应改造点为 `Hosting/AgyStartupLog.cs` 及启动投递 / 在线状态检测。
- **T237 / T238a–c / T242 → W27（Antigravity 极简主骨架、双模式与直聊页）**：取消最左细图标栏，改可折叠单左栏（约 256pt）+ 右侧悬浮圆角主画布；居中圆角设置浮窗内置「知识工作 / 软件工程」双模式卡片；点 `+ 新建对话` 直接进入主画布直聊页（底部一体化输入框与单会话阅读列等宽，零切页宽度跳动；直聊与技能卡片启动首帧即渲染开场气泡消除空白等待）。
- **T239 → W28（黑白极简基础控件与单左栏精修）**：统一封装黑白极简反色主按钮（浅色深炭黑底白字 / 暗夜纯白底黑字）、扁平细边框次按钮、30pt 紧凑分段条替换原生控件；左栏工作区统一单色线性图标、移除行尾截断备注（保留在悬停与管理页）、收敛在线亮绿厚胶囊为轻量微点、去掉非选中会话整行彩底与左竖线；统一弹窗选中态规范。
- **T240 → W29（CLI 模型与思考强度二级选择器）**：支持 `agy`（解析 `agy models` 输出，按基名合并 `Low/Medium/High/XHigh` 变体，单选保留 `Orchestrator`，内置列表兜底 + 手动调本机 CLI 刷新缓存）与 `claude`（`Opus/Sonnet/Haiku` + `--effort`），`agy` 已含强度后缀的 `--model` 不重复加 `--effort`；直聊底栏、新建会话与卡片弹窗共用双栏「模型 + 思考强度」弹窗并按工具记住偏好。
- **版本约定**：Mac 端本轮本地发版同步升至 `1.6.0`（构建号 `14`），与 Windows 端版本号保持一致。
