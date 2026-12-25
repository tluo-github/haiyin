# 总持（zongchi）与海印 Windows 版对接契约（已停用归档）

> **状态说明（2026-12-25 站长定案）**：海印（Mac / Windows 双端）均**不登录、不注册、不接入总持账号与 Token 上报**；Windows 端对应代码（W02）、单测与 DPAPI 依赖已全部移除，保持 100% 本地独立运行（仅手动「检查更新」连 GitHub Releases）。总持后端（`https://app.quotlet.com`）继续服务知量，本文仅作历史设计归档，不再作为海印开发依据。

---

以下为原设计存档：

供 `~/Code/haiyin/windows` 对接已上线的总持后端 `https://app.quotlet.com`（`~/Code/zongchi/cloud`）。
**本文涉及的登录、设备管理与每日 Token 同步接口均已在总持线上就绪，Windows 端可直接联调，无需等待后端改动。**

- 线上基地址：`https://app.quotlet.com`（本地开发可配置覆盖，如 `http://127.0.0.1:8787`）
- 账号体系：**知量（Quotlet）与海印共用同一套总持账号系统，完全互通**（同一用户登录，Windows 海印上报的每日 Token 消耗在知量 Mac / iOS / Android / Web 各端直接可见）。
- 鉴权方式：设备 Bearer Token（`Authorization: Bearer <token>`），由 `requireAuth` 中间件校验。
- 定位边界（2026-12-24 定案）：海印 Windows 版坚持**本机官方 AI CLI 订阅路线**，不抽取或中转个人订阅 token，也不依赖按量 API Key 转发（总持的 `/api/ai/*` 网关保留为可选静默路由，未配置上游 Key 时不启用）。

---

## 1. Windows PKCE 回环登录（线上已就绪）

已在 `zongchi/cloud/src/auth.ts` 实现，支持 `client=windows` + `http://127.0.0.1:<port>/callback` 回环回调（免注册 URL scheme、无浏览器拦截弹窗）：

1. Windows 客户端起一次性本地 `HttpListener`：`http://127.0.0.1:<随机空闲端口>/callback`。
2. 生成随机 `state`（8–128 位 `^[\w-]+$`）与 PKCE `code_verifier`（32 字节 Base64Url），计算 `code_challenge = Base64Url(SHA256(code_verifier))`（严格 43 位）。
3. 打开系统默认浏览器：
   ```
   https://app.quotlet.com/login?client=windows&state=<state>&code_challenge=<code_challenge>&redirect_uri=http://127.0.0.1:<port>/callback&lang=zh
   ```
4. 用户完成邮箱验证码或 GitHub 登录后，服务端 302 重定向到：
   ```
   http://127.0.0.1:<port>/callback?code=<code>&state=<state>
   ```
5. 客户端校验 `state` 一致，用一次性 `code` 换持久设备 token：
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
   响应 `200`：
   ```json
   {
     "token": "<设备持久 Bearer Token>",
     "user": { "id": "...", "email": "user@example.com", "name": "..." }
   }
   ```
   - **同机防互踢要点**：`zongchi/cloud/src/auth.ts` 按 `(user_id, kind, machine_id)` 复用并吊销旧 token（校验正则 `^[\w:-]{8,128}$`）。海印 Windows 端 `machine_id` 必须带 `haiyin:` 前缀，确保同一台 Windows 同时登录**知量**与**海印**（同一总持账号）时互不顶号。
   - 客户端必须使用 Windows DPAPI（`ProtectedData.Protect`，`DataProtectionScope.CurrentUser`）加密保存 `token`，绝不明文落盘或写日志。

---

## 2. 登录态校验与登出（线上已就绪）

- `GET /api/me` → 返回 `{ user, device }`；仅在收到 `401` 或 `403 (account_disabled)` 时清除本地令牌并引导重新登录，断网时保留本地凭据。
- `POST /api/auth/logout` → 吊销当前设备 token；无论网络是否可达均清理本地凭据。

---

## 3. 每日 Token 统计同步与设备心跳（线上已就绪）

`zongchi/cloud/src/ingest.ts` 已对 `kind = 'windows'` 放行 `/api/ingest/*`：

### 3.1 每日 Token 上报：`PUT /api/ingest/daily`
海印 Windows 端解析本机 Claude Code / agy 会话 JSONL 统计各日各项目的 token 消耗（只上报项目短名，**绝不上传完整本机路径或聊天正文**），定期或会话结束后批量同步给总持：

```http
PUT /api/ingest/daily
Authorization: Bearer <token>
Content-Type: application/json

{
  "full": false,
  "rows": [
    {
      "day": "2026-12-24",
      "project": "haiyin",
      "model": "gemini-4-neon-high",
      "source": "gemini",
      "session_id": "f179b46d-7866-486c-9cb7-aa27f476350e",
      "tokens_in": 12000,
      "tokens_out": 3400,
      "tokens_cache_read": 80000,
      "tokens_cache_write": 0,
      "requests": 8
    }
  ]
}
```
- `source` 支持 `'claude'` / `'gemini'`（agy 归为 `'gemini'`）；`day` 为客户端本机时区 `YYYY-MM-DD`；单次最多 3000 行。
- 响应 `200`：`{ "ok": true, "count": 1 }`。
- 上报后知量 Mac / iOS / Android / Web 的 `/api/stats` 直接合并展示该 Windows 设备消耗。

### 3.2 设备心跳：`POST /api/ingest/heartbeat`
可选（用于总持设备页显示该 Windows 设备在线时间与海印版本号）：
```json
{ "app_version": "0.1.0" }
```

---

## 4. 后续可选扩展（暂不进首版）
- 如后续 Mac 版海印也要接入总持登录，只需在 `zongchi/cloud/src/auth.ts` 放开 `client=mac` 支持 `127.0.0.1` 回环回调（防与本机知量抢 `quotlet://` 协议）。
- 后续配置/技能/角色跨机漫游待 Windows MVP 稳定后再单独设计同步表。
