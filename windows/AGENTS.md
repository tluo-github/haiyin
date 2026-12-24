# AGENTS.md — 海印 Windows 版（`windows/`）

站长是资深开发：全程中文、精简、照实汇报。先读总架构 `../docs/windows-plan.md`、总持接口契约 `../docs/zongchi-ai-gateway.md` 与任务单 `TODO.md`。

## 定位与红线
- **面向不懂命令行的 Windows 11 普通用户**：纯图形化原生桌面端（WinUI 3 + C# / .NET 9），**绝不引入** AI CLI、Windows Terminal 驱动、ConPTY、hooks、git worktree 或黑框终端。
- **鉴权与模型**：走总持（`https://app.quotlet.com`）Windows PKCE 登录与 AI 网关；总持令牌必须用 Windows DPAPI（`ProtectedData.Protect`）加密保存，绝不明文落盘或打印到日志。
- **本地文件安全边界**：
  - 所有对话、技能登记与运行数据存于 `%USERPROFILE%\.haiyin\`（SQLite WAL 模式）。
  - AI 仅能访问用户**主动拖入或明确授权**的文件与目录，绝不扫描全盘；不向模型开放任意 PowerShell/CMD 执行；写文件/导出文档前必须弹出预览确认。
  - 上传给总持的统计字段只传项目短名，不上传本机完整目录路径。
- **不碰 Mac 代码**：只改 `windows/` 目录（以及经确认的 `windows/TODO.md`），不改动上层 `Sources/`、`Tests/`、`Package.swift`、`app/`。
- **装新工具/新 NuGet 包先说明**；不擅自 `git push`。

## 技术栈与工程结构
- 解决方案：`windows/Haiyin.sln`（.NET 9，WinUI 3 / Windows App SDK 1.6+）
  - `src/Haiyin.Core`：SQLite 存储、总持客户端（PKCE 登录/DPAPI/额度）、SSE 流式对话与 Tool Calling 引擎、安全文件工具、技能/卡片加载、微信流增量收件。
  - `src/Haiyin.DocParser`：纯本地文档解析（PDF / DOCX / XLSX / PPTX / Markdown / TXT / CSV / 图片预处理）。
  - `src/Haiyin.App`：WinUI 3 原生桌面端（Mica 材质、浅色/暗夜双主题、对话、技能与卡片、微信流收件、设置）。
  - `tests/Haiyin.Core.Tests`：xUnit 单测（业务逻辑、SQLite、协议解析、安全路径校验、技能与微信流解析全部放这里，确保 `dotnet test` 零 GUI 依赖即可全跑）。

## 开发与自测约定
- 每个任务对应 `windows/tasks/Wxx.md`：开工先读对应规格，按验收标准写单测。
- 常用命令（在 `windows/` 下运行）：
  - `dotnet test tests/Haiyin.Core.Tests`（零错误零警告）
  - `dotnet build src/Haiyin.App -p:Platform=x64`（零错误零警告）
- 界面同时检查浅色与暗夜主题（使用 WinUI 主题资源 `ThemeResource`，不写死黑白颜色值）。
- 做完一项任务后更新 `windows/TODO.md` 状态并做本地提交。
