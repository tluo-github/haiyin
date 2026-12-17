# 海印运行时 SQLite 存储与全景性能优化设计

> 落盘路径：`~/.haiyin/haiyin.sqlite`（支持环境变量 `HAIYIN_BASE_DIR` 隔离）
> 实现模块：`HaiyinCore`（`HaiyinDatabase.swift`、`MemberStore.swift`、`TokenStats.swift`）+ `HaiyinApp`（`Collab.swift`、`ResultsModel.swift`、`ResultsView.swift`、`CompletedTaskCardsView.swift`）
> 依赖约束：直接使用 macOS 系统自带 `import SQLite3`，零第三方依赖，纯本地不联网。

---

## 1. 背景与存储边界

### 解决的问题
1. **7 天/多天全景卡顿**：旧方案每次切时间窗都要全量解码 `~/.haiyin/events.jsonl`、在循环里反复扫描 `~/.haiyin/hooks/state/`（单次聚合触发上万次 `stat`）、遍历几百个 Claude/Codex 会话文件读前 64KB 抽 `cwd`、并用 `Data.range` 扫全文 JSONL；重启 App 内存缓存清空后再次全量重扫。
2. **多进程并发覆写风险**：`haiyin` CLI 与 `HaiyinApp` 同时读写 `~/.haiyin/members.json` 依赖整文件 `atomicWrite`，存在读写空档。
3. **Token 统计口径与知量（Zhiliang）不一致**：旧口径未计入 `cache_read_tokens`，且 Claude 未合并 `subagents/*.jsonl`。

### 哪些进 SQLite、哪些保留文件
| 数据 | 存储方式 | 说明 |
| --- | --- | --- |
| 协作事件（原 `events.jsonl`） | **SQLite `events` 表** | 彻底切主存，首次自动导入旧 `events.jsonl`（原文件保留不动作为历史快照） |
| 成员登记（原 `members.json`） | **SQLite `members` 表** | 彻底切主存，`BEGIN IMMEDIATE` 事务更新；首次自动导入旧 `members.json`（损坏时仍保留 `.bad-*` 备份并拦截） |
| 会话文件索引与 Token 汇总 | **SQLite `session_files` 表** | 持久化缓存 `(mtime, size, subagent_sig, cwd)` 与全量 Token；删库可自动重建 |
| 会话按自然日 Token 切片 | **SQLite `session_daily_tokens` 表** | 单次 `memmem` 解析直接按日切片落库，支撑多天筛选与每日 Token 折线图 |
| 用户偏好配置（`config.json`） | 保留 JSON | 极小低频配置，且独立截图进程监听 `shotHotkey` 变动 |
| 群聊记录（`chat.jsonl`） | 保留 JSONL | 只增不改，符合架构红线 |

---

## 2. 数据库连接与并发策略

- **连接隔离**：`HaiyinDatabase` 按标准化路径缓存连接实例，遵循 `HAIYIN_BASE_DIR` 测试隔离；提供 `HaiyinDatabase.resetConnections()` 供单测清理。
- **并发与事务**：
  ```sql
  PRAGMA journal_mode = WAL;
  PRAGMA synchronous = NORMAL;
  PRAGMA busy_timeout = 5000;
  PRAGMA temp_store = MEMORY;
  ```
  - 写操作统一使用 `BEGIN IMMEDIATE ... COMMIT`（内部 `NSLock` + SQLite `FULLMUTEX` + 5 秒忙等），支持 CLI 与 App 多进程安全并发。
- **极轻量变更检测**：`changeStamp()` 融合跨进程 `PRAGMA data_version` 与本进程写计数，替代原先对 `events.jsonl` / `members.json` 的轮询 `stat`。

---

## 3. 完整表结构（Schema v1）

### 3.1 `meta`（元数据与迁移状态）
```sql
CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
```
关键键：
- `schema_version`：当前为 `"1"`
- `events_migrated`：`"1"` 表示已完成旧 `events.jsonl` 一次性导入
- `members_migrated`：`"1"` 表示已完成旧 `members.json` 导入或首次写入
- `members_migrated_skipped`：迁移 `members.json` 时跳过的无效记录数（>0 时 `MemberStore.loadForTab()` 仍拦截标签关闭操作，直到显式修复保存）

### 3.2 `events`（协作事件主表）
```sql
CREATE TABLE IF NOT EXISTS events (
  id          INTEGER PRIMARY KEY AUTOINCREMENT,
  ts          TEXT NOT NULL,
  ts_epoch    REAL NOT NULL,
  day         TEXT NOT NULL,
  kind        TEXT NOT NULL,
  project     TEXT,
  task        TEXT,
  agent       TEXT,
  by_name     TEXT,
  commit_hash TEXT,
  text        TEXT
);

CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts_epoch);
CREATE INDEX IF NOT EXISTS idx_events_kind_proj_task ON events(kind, project, task);
CREATE INDEX IF NOT EXISTS idx_events_day ON events(day);
```
- `id` 自增替代原 `events.jsonl` 行号 `line`。
- `HaiyinCoordinator.appendEvent` 直接 `INSERT INTO events`；`Collab.loadEvents` 与 `ResultsStore.loadEventsFromDisk` 直接从本表读取。

### 3.3 `members`（成员登记主表）
```sql
CREATE TABLE IF NOT EXISTS members (
  id              TEXT PRIMARY KEY,
  sort_order      INTEGER NOT NULL DEFAULT 0,
  name            TEXT NOT NULL,
  tool            TEXT NOT NULL,
  session_id      TEXT,
  session_file    TEXT,
  conversation_id TEXT,
  path            TEXT NOT NULL,
  project         TEXT,
  task            TEXT,
  role            TEXT NOT NULL,
  account         TEXT,
  model           TEXT,
  port            INTEGER,
  updated_at      TEXT NOT NULL,
  auto_named      INTEGER
);
```
- `sort_order` 保持登记顺序稳定；`MemberStore.update` 在单个 `BEGIN IMMEDIATE` 事务内完成读→改→写。

### 3.4 `session_files`（会话文件索引与全量 Token 缓存）
```sql
CREATE TABLE IF NOT EXISTS session_files (
  path              TEXT PRIMARY KEY,
  tool              TEXT NOT NULL,
  mtime             REAL NOT NULL,
  size              INTEGER NOT NULL,
  subagent_sig      TEXT NOT NULL DEFAULT '',
  cwd               TEXT,
  session_id        TEXT,
  input_tokens      INTEGER NOT NULL DEFAULT 0,
  output_tokens     INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
  turns             INTEGER NOT NULL DEFAULT 0,
  model             TEXT,
  has_usage         INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_session_files_tool_mtime ON session_files(tool, mtime);
```
- **缓存失效键**：`(tool, mtime, size, subagent_sig)`。只要未变，**零读盘、零 JSON 解析**。
- `subagent_sig`：
  - Claude 会话拼接同级 `<sessionId>/subagents/*.jsonl` 的 `name:size:mtime`；
  - 仅由 `discoverRecentSessions` 写入 `cwd` 的占位行标记为 `'__cwd_only__'`，避免被误判为已完成 Token 解析。

### 3.5 `session_daily_tokens`（单会话按自然日 Token 切片）
```sql
CREATE TABLE IF NOT EXISTS session_daily_tokens (
  path               TEXT NOT NULL,
  day                TEXT NOT NULL,
  input_tokens       INTEGER NOT NULL DEFAULT 0,
  output_tokens      INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens  INTEGER NOT NULL DEFAULT 0,
  cache_write_tokens INTEGER NOT NULL DEFAULT 0,
  turns              INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (path, day)
);

CREATE INDEX IF NOT EXISTS idx_session_daily_day ON session_daily_tokens(day);
```
- 整天窗口（今天 / 昨天 / 近 7 天 / 自定义多天）查询 `TokenStats.readUsage` 时，直接按 `path + day` 聚合，不再打开原始 JSONL。
- 成果页每日 Token 折线图通过 `TokenStats.readDailyUsage` 直接读本表聚合。

---

## 4. 四项核心改造清单（均已实现并验证）

### 4.1 SQLite 持久化索引 + 消灭循环万次 `stat`
- `HaiyinDatabase` 落库 `events` / `members` / `session_files` / `session_daily_tokens` 四张核心表（及 `meta`）。
- `SessionFileLocator.resolveFile(for:hookStates:)` 支持传入预加载的 `hookStates`；`ResultsAggregator.build` 每次聚合仅调用一次 `HookStore.shared.loadStates()` 并按 `member.id` 缓存解析结果。
- `SessionFileLocator.discoverRecentSessions` 优先命中 `session_files.cwd`，仅对新增/变更文件提取 `cwd` 并回写数据库。

### 4.2 Token 口径与知量（Zhiliang）100% 对齐
- 统一口径：`totalTokens = inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens`（含缓存读写）。
- 三家解析规则与知量一致：
  - **Claude**：按 `message.id|requestId` 去重取最大值，自动合并 `<sessionId>/subagents/*.jsonl`。
  - **Codex**：解析 `token_count`，`input = max(0, input_tokens - cached_input_tokens)`，`cacheRead = cached_input_tokens`，`cacheWrite = cache_write_input_tokens`，按 `total_token_usage` 跳过连续重复上报。
  - **agy**：按 `step_index` 去重，求和 `input_tokens + output_tokens + cache_read_tokens`。
- 扫描引擎改用 `memchr` + `memmem` 字节级零拷贝过滤，命中关键行才 `JSONSerialization`。
- 统计范围统一按海印任务关联会话（去重不重复累加）。

### 4.3 成果页多天 3 张每日折线图
- 选择多天（近 7 天 / 自定义最多 31 天 / 全部近 14 天）时，在 KPI 卡下方展示 3 张并排响应式柱线结合图（`DailyMetricLineCard`）：
  1. **每日任务数量**：每日完成正式任务数 + 日均虚线（悬停含发版数）。
  2. **每日任务耗时**：每日有效任务累计耗时 + 日均虚线（悬停含件数、平均耗时、剔除超 3h 数）。
  3. **每日 Token 消耗**：每日关联会话 Token 消耗 + 日均虚线（悬停含输入/输出/缓存读写明细）。
- 天数较多（>9 天）时自动稀疏横轴日期标签并隐藏内联数值，保证 14~31 天不重叠。

### 4.4 主线程 UI 去卡顿
- `CompletedTasksPage` 移除整页 `@State hoveredCardId`，下沉至 `CompletedTaskCardTile` 本地 `@State isHovered`。
- `AssistantResultsView` 移除整页 `@State hoveredEntryId`，抽离独立 `WorkEntryRowView` 管理本地 `@State isHovered`。
- `TokenFormat.exact` / `TokenFormat.timeLabel` 改用静态复用 `NumberFormatter` / `DateFormatter`（加锁保护），消除渲染循环内重复构造 Formatter。

---

## 5. 代码索引与验证

- 核心存储：[HaiyinDatabase.swift](../Sources/HaiyinCore/HaiyinDatabase.swift)、[MemberStore.swift](../Sources/HaiyinCore/MemberStore.swift)、[TokenStats.swift](../Sources/HaiyinCore/TokenStats.swift)
- 聚合与视图：[ResultsModel.swift](../Sources/HaiyinApp/ResultsModel.swift)、[ResultsView.swift](../Sources/HaiyinApp/ResultsView.swift)、[CompletedTaskCardsView.swift](../Sources/HaiyinApp/CompletedTaskCardsView.swift)
- 测试覆盖：[CollabRoleTests.swift](../Tests/HaiyinCoreTests/CollabRoleTests.swift)、[TokenStatsTests.swift](../Tests/HaiyinCoreTests/TokenStatsTests.swift)、[ResultsAggregatorTests.swift](../Tests/HaiyinAppTests/ResultsAggregatorTests.swift)
- 验证状态：`swift test --disable-sandbox` 全量零警告零错误通过。
