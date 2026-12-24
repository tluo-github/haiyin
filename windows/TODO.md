# 海印 Windows 版任务单

定位与总架构见 `../docs/windows-plan.md`，总持接口契约见 `../docs/zongchi-ai-gateway.md`，工程红线见 `AGENTS.md`。
**每个任务对应 `tasks/<编号>.md`，按顺序依次推进。**

## 启动阶段（M1–M3）

| 编号 | 内容 | 依赖 | 状态 | 规格 |
|---|---|---|---|---|
| W01 | 搭 WinUI 3 + .NET 9 工程骨架、Mica 双主题三栏壳与本地 SQLite 底座 | 无 | 待办 | `tasks/W01.md` |
| W02 | 接入总持（zongchi）Windows PKCE 登录、DPAPI 凭据存储与 `/api/me` 登录态管理 | W01 | 待办 | `tasks/W02.md` |
| W03 | 流式对话引擎（对接 `/api/ai/models` 与 `/api/ai/v1/chat/completions` SSE + Mock 模式）、会话持久化与 Markdown 渲染 | W02 | 待办 | `tasks/W03.md` |
| W04 | 拖入本地文档/文件夹解析（`Haiyin.DocParser`）与白名单目录安全 Tool Calling（写前确认） | W03 | 待办 | `tasks/W04.md` |
| W05 | 兼容 `SKILL.md` 与快捷卡片 JSON 加载、内置高频卡片与「技能与卡片」页 | W03 | 待办 | `tasks/W05.md` |
| W06 | 微信流联动（`Documents\微信流\` 识别、拖入导入、`inbox` 唤起、群名技能记忆、增量续聊） | W04, W05 | 待办 | `tasks/W06.md` |

## 后端并行任务（在 `~/Code/zongchi` 仓库）
- 按 `../docs/zongchi-ai-gateway.md` 实现：
  1. `GET /api/ai/models` 与 `POST /api/ai/v1/chat/completions`（SSE + Tool Calling + 多模态）
  2. D1 `ai_requests` 记账与 `daily_tokens` 自动同步
  3. 总持 Admin 后台配置上游供应商 Key、档位映射与用户额度开关
