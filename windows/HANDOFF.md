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
