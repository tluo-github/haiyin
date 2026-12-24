# 总持（zongchi）AI 转发与 Token 同步接口契约

供 `~/Code/zongchi/cloud`（Cloudflare Workers + Hono + D1）与 `~/Code/haiyin/windows`（海印 Windows 版）双端对齐。两端据此并行开发，Windows 端可先用本地 Mock 联调，后端上线后无缝切换。

- 线上基地址：`https://app.quotlet.com`（本地开发可配置覆盖，如 `http://127.0.0.1:8787`）
- 账号体系：**知量（Quotlet）与海印共用同一套总持账号系统，完全互通**（同一用户登录、共用额度/套餐与 `daily_tokens` 用量统计，在知量各端可直接查看海印 Windows 端的每日 token 消耗）。
- 鉴权方式：沿用总持现有设备 Bearer Token（`Authorization: Bearer <token>`），由 `requireAuth` 中间件校验。

---

## 1. 已有接口（Windows 端直接复用，后端无需改动）

### 1.1 Windows PKCE 登录（已在 `zongchi/cloud/src/auth.ts` 实现）
1. Windows 客户端在本地起一次性 `HttpListener`：`http://127.0.0.1:<随机空闲端口>/callback`。
2. 生成随机 `state`（8–128 位 `[\w-]`）与 PKCE `code_verifier`（32 字节 Base64Url），计算 `code_challenge = Base64Url(SHA256(code_verifier))`（43 位）。
3. 打开系统默认浏览器：
   ```
   https://app.quotlet.com/login?client=windows&state=<state>&code_challenge=<code_challenge>&redirect_uri=http://127.0.0.1:<port>/callback&lang=zh
   ```
4. 用户在浏览器通过邮箱验证码或 GitHub 登录后，服务端 302 重定向到：
   ```
   http://127.0.0.1:<port>/callback?code=<code>&state=<state>
   ```
5. 客户端校验 `state` 一致，用 `code` 换持久设备 token：
   ```http
   POST /api/auth/exchange
   Content-Type: application/json

   {
     "code": "<code>",
     "code_verifier": "<code_verifier>",
     "lang": "zh",
     "device": {
       "name": "海印 · DESKTOP-XXXX",
       "machine_id": "haiyin:<SHA256(MachineGuid)前32位>"
     }
   }
   ```
   > **同机防互踢要点**：`zongchi/cloud/src/auth.ts` 按 `(user_id, kind, machine_id)` 复用并吊销旧 token（允许正则 `^[\w:-]{8,128}$`）。海印 Windows 端 `machine_id` 必须带 `haiyin:` 前缀，确保同一台 Windows 电脑同时登录知量与海印（同一总持账号）时互不顶号。
   响应 `200`：
   ```json
   {
     "token": "<设备持久 Bearer Token>",
     "user": { "id": "...", "email": "user@example.com", "name": "..." }
   }
   ```
   客户端使用 Windows DPAPI（`ProtectedData.Protect`，`DataProtectionScope.CurrentUser`）加密保存 `token`。

### 1.2 登录态校验与登出（已有）
- `GET /api/me` → 返回 `{ user, device }`；收到 `401` 或 `403 (account_disabled)` 时清除本地令牌并引导重新登录。
- `POST /api/auth/logout` → 吊销当前设备 token。

---

## 2. 总持后端待新增：AI 模型与流式转发网关

### 2.1 模型档位与额度查询：`GET /api/ai/models`
需要 `requireAuth`。返回对普通用户友好的档位列表（隐藏上游 Key 和复杂路由）与当前账号额度：

```json
{
  "models": [
    {
      "id": "fast",
      "label": "快速",
      "summary": "日常问答、翻译、短文档整理",
      "context_window": 128000,
      "supports_vision": true,
      "supports_tools": true,
      "default": true
    },
    {
      "id": "deep",
      "label": "深度",
      "summary": "长文档分析、复杂推理与写作",
      "context_window": 200000,
      "supports_vision": true,
      "supports_tools": true,
      "default": false
    }
  ],
  "quota": {
    "plan": "beta",
    "period": "monthly",
    "used_tokens": 125000,
    "limit_tokens": 2000000,
    "resets_at": 1738368000000
  }
}
```
- 账号被停用或无 AI 权限时返回 `403`：`{ "error": "ai_not_enabled", "message": "当前账号暂未开通 AI 对话额度" }`。

### 2.2 OpenAI 兼容流式对话转发：`POST /api/ai/v1/chat/completions`
需要 `requireAuth`。兼容 OpenAI Chat Completions 协议（SSE 流式 + 多模态 `image_url` + `tools` / `tool_calls`）：

- **请求体**：
  - `model`：`/api/ai/models` 返回的档位 ID（如 `"fast"` / `"deep"`）。
  - `messages`：标准 OpenAI 格式（`system` / `user` / `assistant` / `tool`，支持 `content` 为文本或多模态数组 `{ type: "text" | "image_url" }`）。
  - `tools` / `tool_choice`：可选，用于海印 Windows 端安全文件工具调用。
  - `stream`：`true`（SSE，逐块返回 `data: {...}\n\n`，末尾带 `usage` 与 `data: [DONE]\n\n`）或 `false`。
  - 可选扩展请求头：`X-Haiyin-Project`（工作区/项目短名，仅用于 token 统计归类，**不传完整本机路径**）、`X-Haiyin-Day`（客户端本地日期 `YYYY-MM-DD`，用于按本地时区写入 `daily_tokens`）。
- **错误码约定**（客户端直接据此出中文友好提示）：
  - `401`：`unauthorized`（令牌失效，提示重新登录）
  - `402` / `429`：`quota_exceeded` / `rate_limited`（额度用尽或触发频率限制，附可读 `message`）
  - `400`：`context_too_long` / `bad_request`
  - `502` / `504`：`upstream_error` / `upstream_timeout`

### 2.3 自动记账与 Token 数据同步
每次 `/api/ai/v1/chat/completions` 结束后，总持后端在 `c.executionCtx.waitUntil(...)` 内自动完成双写入，**Windows 客户端无需额外二次上报**：
1. 写入明细表 `ai_requests`（记录 `user_id`、`device_id`、`tier_id`、`upstream_provider`、`upstream_model`、`tokens_in`、`tokens_out`、`tokens_cache_read`、`cost_microusd`、`status`、`created_at`）。
2. 增量 upsert 进总持已有的 **`daily_tokens`** 表（按 `device_id`、`day`、`project`、`model` 汇总），这样站长在总持管理后台和知量统计页就能直接看到 Windows 端的每日 token 消耗。

---

## 3. 总持管理后台（`zongchi/cloud/src/admin.ts`）待补项
1. **上游供应商配置**：在 Cloudflare Secrets / D1 配置上游 API Key（如 Gemini / DeepSeek / Anthropic / OpenAI 兼容网关）与档位映射表（`fast` / `deep` → 实际 provider + model）。
2. **用户额度管理**：在现有用户管理页增加「AI 权限开关」与「月度/每日 token 上限（及已用量、一键重置）」。
3. **用量总览**：展示按用户、按档位、按日的调用次数与 token 消耗。
