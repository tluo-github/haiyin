# Mac ↔ Windows 双大脑异步交接板

两台机器共用同一个仓库（`main` 分支）。Mac 端负责 `Sources/`、`Tests/`、`app/`，Windows 端负责 `windows/`，互不碰对方代码；需求同步、代码评审与踩坑反馈统一走本文件与 `windows/TODO.md`。

## 协作约定
1. **Windows 端每次开工**：先 `git pull --rebase origin main`，读本文件「最新交接」与 `windows/TODO.md`，按顺序认领待办（`W07` → `W08` → `W09` → …）。
2. **Windows 端每项交付**：跑完 `dotnet test tests/Haiyin.Core.Tests` 与 `dotnet build src/Haiyin.App -p:Platform=x64`（零错误零警告），更新 `windows/TODO.md` 状态，在本文件「Windows 端回报」追加交付摘要、踩坑结论与需要 Mac 端/站长拍板的问题，提交本地并按站长指示推送。
3. **Mac 端每次接力**：合并 `origin/main` 后审查 `windows/` 变更，更新下一批 `windows/tasks/Wxx.md` 与本文件「最新交接」，经站长确认后推送。

---

## 最新交接（Mac 大脑 → Windows 端，2026-12-25）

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
