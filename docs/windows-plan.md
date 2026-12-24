# 海印 Windows 版（haiyin-win）架构与实施规划

- 日期：2026-12-23（定案重写：从开发者 CLI 调度版转为面向普通用户的纯 API 桌面版）
- 状态：**已定案（待在 Windows 11 开仓实施）**
- 定位：面向**不懂命令行的 Windows 11 普通用户**的原生桌面 AI 工作台。**零黑框、零 AI CLI、零代理配置**，登录**总持（zongchi）**账号即可使用「对话 + 技能/卡片 + 拖入本地文档/文件夹处理 + 微信流」。

---

## 1. 产品定位与边界

1. **彻底去掉 AI CLI 与终端依赖**
   - 普通用户不需要装 Git Bash、Node、Claude Code / agy CLI，也不需要配代理、懂终端或管理 git worktree。
   - **不做**：Windows Terminal 驱动、`haiyin wrap` ConPTY、hooks、进程扫描、多工 MQ、脑图、多账号切换。
2. **总持统一鉴权与模型供给**
   - 不跨设备搬运个人 AI CLI 订阅 token（会互踢且违背订阅条款）。
   - 客户端接入海印家族统一后端 **总持（`~/Code/zongchi`，`app.quotlet.com`）**：用户只登录总持账号，由总持持有官方上游 API Key 做鉴权、额度管理与流式转发；换台电脑登录同一账号即用。
3. **本地文件隐私边界**
   - 会话记录、技能、微信流材料一律存于本机（`%USERPROFILE%\.haiyin\` 与用户授权目录）。
   - AI 仅能访问用户**主动拖入或明确授权**的文件与文件夹，绝不私自扫描全盘；写文件前弹出清晰确认卡片。
4. **与 Mac 版海印的分工与互通**
   - Mac 版 `haiyin` 仍是面向开发者的本地多 AI CLI 调度台（绝不联网）。
   - Windows 版 `haiyin-win` 面向普通用户，与 Mac 版共享**技能包规范（`SKILL.md`）**、**快捷卡片 JSON** 以及 **微信流文件目录约定**。

---

## 2. 总体架构与技术栈

### 客户端（同仓子目录 `windows/`，与 Mac Swift 代码零干扰）
- **仓库布局**：直接放在 `haiyin` 仓库的 `windows/` 目录下（Mac 端 `Package.swift` 显式指向 `Sources/` 与 `Tests/`，与 `windows/` 互不影响）。在 Windows 11 上只需 `git clone https://github.com/tluo-github/haiyin.git`，即可同时获得文档、总持接口契约、任务单（`windows/TODO.md` 与 `windows/tasks/`）与全部源码。
- **语言与框架**：C# / .NET 9 + **WinUI 3（Windows App SDK）**（原生 Mica 材质、浅色/暗夜双主题、高 DPI、系统托盘）。
- **本地存储**：`Microsoft.Data.Sqlite`（SQLite WAL，存会话、消息、工作区授权、技能登记、微信流聊天记忆与增量偏移）。
- **凭据安全**：Windows Credential Manager / DPAPI 存储总持登录令牌。
- **文档本地解析**：纯本地提取文本/图片后再按需发给模型（`.pdf` 用 `PdfPig`，`.docx`/`.xlsx`/`.pptx` 用 `DocumentFormat.OpenXml`，文本/Markdown/CSV/JSON 直读，图片多模态直传）。
- **分发**：Self-Contained + Inno Setup 安装包（按需评估代码签名与 GitHub Releases 更新检查）。

### 工程结构

| 模块 | 职责 |
|---|---|
| `Haiyin.Core` | SQLite 存储、总持客户端（登录/刷新/额度）、SSE 流式对话与 Tool Calling 引擎、技能/卡片加载器、微信流增量收件、授权目录安全文件工具 |
| `Haiyin.DocParser` | PDF / Word / Excel / PPT / Markdown / 图片的本地解析与分块摘要预处理 |
| `Haiyin.App` | WinUI 3 原生桌面端（对话工作台、技能与卡片、微信流收件、设置与总持账号） |
| `Haiyin.Cli`（轻量） | 可选小入口 `haiyin-win.exe inbox ...`（或注册 `haiyin://inbox` 协议），供 Windows 版微信流一键唤起收件 |

### 后端扩展（`~/Code/zongchi/cloud`，Cloudflare Workers + Hono + D1）
详细接口与数据表契约见 `docs/zongchi-ai-gateway.md`。复用总持现有的 `/api/auth/*`（已内置 Windows `127.0.0.1` 回环 PKCE 登录）、`daily_tokens` 统计表、D1 数据库与 Admin 后台，新增 AI 网关路由：
- `GET /api/ai/models`：返回面向普通用户的模型档位（如「快速 / 均衡 / 深度」，隐藏底层复杂模型 ID）与当前账号剩余额度/套餐。
- `POST /api/ai/v1/chat/completions`：OpenAI 兼容 SSE 流式转发接口（支持多模态图片与 Tool Calling）；校验总持 Bearer Token → 检查套餐/额度 → 用服务端官方 API Key 转发上游模型 → 流结束后将输入/输出 token 与费用计入 D1。
- **管理后台（`admin`）**：配置上游供应商与 Key、模型档位映射、用户额度配额与用量看板。
- **可选进阶项**：设置里可保留 BYOK（用户自带兼容 API Key 或连本机 Ollama/LM Studio）折叠开关，默认隐藏不打扰普通用户。

---

## 3. 四大核心能力

### 1. 原生对话工作台
- **左栏**：微信流会话 + 普通对话/文件夹任务 + 技能与卡片入口 + 底部总持账号与额度条 + 设置。
- **中栏**：Markdown 富文本（表格、代码块、复制）、图片粘贴/拖入预览、流式输出与随时停止、可折叠的「正在读取/处理文件」工具调用胶囊（过程透明但不见命令行）。
- **模型选择**：简洁档位切换（由总持下发，自动适配免费/付费额度）。

### 2. 技能（`SKILL.md`）与快捷卡片
- 兼容海印的 `SKILL.md`（frontmatter + 提示词说明）与快捷卡片 JSON；由 App 直接读取注入系统提示词，**不需要符号链接或开发者模式**。
- 开箱自带普通用户高频卡片（文档总结、会议纪要、表格整理、改写润色、双语翻译、微信群聊整理等），支持一键导入技能文件夹。

### 3. 拖入本地文档 / 文件夹处理（安全 Agent 工具层）
- 支持直接往输入框或工作区拖入单个文件、多文件或整个文件夹。
- 内置受控 Tool Calling（**严格限制在用户本次授权的目录白名单内，且不开放任意 Shell 命令执行**）：
  - 只读工具：`list_files`、`read_document`（自动调用 `Haiyin.DocParser`）、`search_text`、`inspect_image`。
  - 写入工具：`write_file` / `export_document`（先在对话里展示变更摘要与目标路径，用户点「确认保存」才落盘，并支持一键打开文件所在文件夹）。

### 4. 微信流联动
- 沿用「材料留在原处不复制」原则，默认识别 `%USERPROFILE%\Documents\微信流\<聊天名>\` 目录（支持直接拖入微信流导出的文件夹或 `.md` + 附件）。
- 若 Windows 端安装了微信流，提供 `haiyin-win.exe inbox --source wechatflow --chat "<群名>" [--skill <id>] -- <文件...>` 或 `haiyin://inbox` 协议一键转入海印并自动弹出选技能/续聊。
- **同聊天增量续聊**：按聊天名记住上次使用的技能与对应的海印会话；再次转入同一聊天时，自动对比上次已处理的文本偏移与附件清单，只把新增消息段与新附件送入原会话续办，避免重复消耗额度。

---

## 4. 分阶段实施路线（预估 4 ~ 6 周）

### M1：总持 AI 网关 + WinUI 3 对话骨架（1.5 周）
- `zongchi/cloud` 实现 `/api/ai/models`、`/api/ai/v1/chat/completions`（SSE + Tool Calling + 多模态 + D1 额度计费）及 Admin 配置页。
- `haiyin-win` 搭好 WinUI 3 主框架（Mica、浅色/暗夜、总持登录与 DPAPI 存 token）、SQLite 会话库、流式对话与 Markdown 渲染。
- **里程碑验收**：安装打开 → 登录总持账号 → 选档位直接流式对话，总持后台准确记录用量与剩余额度。

### M2：拖入文档/文件夹 + 安全文件工具（1.5 周）
- 完成 `Haiyin.DocParser`（PDF / DOCX / XLSX / PPTX / Markdown / TXT / 图片）。
- 跑通授权目录白名单 + Tool Calling 循环（读/搜/列目录自动执行，写文件弹窗确认）。
- **里程碑验收**：拖入一个混合 PDF + Excel + Word 的文件夹，AI 自动读完并按要求输出汇总文档保存到本地。

### M3：技能/卡片 + 微信流联动（1 ~ 1.5 周）
- 接入 `SKILL.md` 与卡片 JSON，做出「技能与卡片」页及对话内一键选用。
- 打通 `%USERPROFILE%\Documents\微信流\` 识别、拖入导入、`inbox` 唤起、群名技能记忆与增量续聊。
- **里程碑验收**：转入微信流某群聊天 `.md` + 截图，按技能生成整理稿；次日追加新聊天后自动增量续办。

### M4：打包分发与体验打磨（0.5 ~ 1 周）
- Inno Setup 安装包、首次启动新手引导、异常中文提示（断网、额度不足、超大文件分片提示）、GitHub Releases 检查更新。

---

## 5. 已定案事项与启动入口（2026-12-23 / 12-24 站长拍板）

1. **产品定位**：面向不懂命令行的 Windows 普通用户，采用**纯图形化 + 标准 API 驱动**，放弃 Windows Terminal / ConPTY / AI CLI 路线。
2. **账号与模型供给**：接入 **总持（`zongchi`）** 统一账号、鉴权、token 同步与官方模型 API 流式代理（详见 `docs/zongchi-ai-gateway.md`）。
3. **首版核心场景**：**对话 + 技能/卡片 + 拖入本地文档/文件夹处理 + 微信流联动**。
4. **Windows 启动任务单**：已拆为 `W01`–`W06`，见 `windows/AGENTS.md`、`windows/TODO.md` 及 `windows/tasks/W01.md`～`W06.md`。Windows 11 克隆本仓库后直接从 `W01` 依次开工。
