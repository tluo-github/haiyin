namespace Haiyin.Core.Storage;

/// <summary>版本化迁移：只追加新版本，已发布的版本永不修改。</summary>
internal static class HaiyinSchema
{
    public sealed record Migration(int Version, string Sql);

    public static readonly IReadOnlyList<Migration> Migrations =
    [
        new(1, """
            CREATE TABLE workspaces (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              path TEXT NOT NULL,
              icon TEXT,
              color TEXT,
              note TEXT,
              sort_order INTEGER NOT NULL DEFAULT 0,
              hidden INTEGER NOT NULL DEFAULT 0,
              updated_at TEXT NOT NULL
            );
            CREATE UNIQUE INDEX idx_workspaces_path ON workspaces(path COLLATE NOCASE);

            CREATE TABLE sessions (
              id TEXT PRIMARY KEY,
              title TEXT NOT NULL DEFAULT '',
              tool TEXT NOT NULL CHECK (tool IN ('claude', 'agy')),
              workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
              cwd TEXT NOT NULL,
              cli_session_id TEXT,
              transcript_path TEXT,
              status TEXT NOT NULL DEFAULT 'offline',
              wechat_chat_name TEXT,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL
            );
            CREATE INDEX idx_sessions_workspace ON sessions(workspace_id);
            CREATE INDEX idx_sessions_updated ON sessions(updated_at);

            CREATE TABLE skills (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              path TEXT NOT NULL,
              description TEXT NOT NULL DEFAULT '',
              enabled INTEGER NOT NULL DEFAULT 1,
              updated_at TEXT NOT NULL
            );

            CREATE TABLE wechat_memories (
              chat_name TEXT PRIMARY KEY,
              skill_id TEXT REFERENCES skills(id) ON DELETE SET NULL,
              session_id TEXT REFERENCES sessions(id) ON DELETE SET NULL,
              last_file_offset INTEGER NOT NULL DEFAULT 0,
              last_files_json TEXT NOT NULL DEFAULT '[]',
              updated_at TEXT NOT NULL
            );

            CREATE TABLE session_daily_tokens (
              session_file TEXT NOT NULL,
              day TEXT NOT NULL,
              project TEXT NOT NULL DEFAULT '',
              model TEXT NOT NULL DEFAULT '',
              source TEXT NOT NULL,
              tokens_in INTEGER NOT NULL DEFAULT 0,
              tokens_out INTEGER NOT NULL DEFAULT 0,
              tokens_cache_read INTEGER NOT NULL DEFAULT 0,
              tokens_cache_write INTEGER NOT NULL DEFAULT 0,
              requests INTEGER NOT NULL DEFAULT 0,
              updated_at TEXT NOT NULL,
              PRIMARY KEY (session_file, day, model)
            );
            CREATE INDEX idx_session_daily_tokens_day ON session_daily_tokens(day);

            CREATE TABLE settings (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            );
            """),
        // v2：微信流增量改按「已交付消息条数」切片（md 前部的 front matter / 红包金额会变，字节偏移不可靠）。
        new(2, """
            ALTER TABLE wechat_memories ADD COLUMN last_message_count INTEGER;
            """),
        // v3：工作区设置（W08）——默认 AI 工具（空 = 跟随全局）与最近一次新建会话用的工具。
        new(3, """
            ALTER TABLE workspaces ADD COLUMN preferred_tool TEXT;
            ALTER TABLE workspaces ADD COLUMN last_tool TEXT;
            """),
        // v4：token 统计按字节偏移增量续读（W11）——记住每个会话文件读到哪、当时的大小与修改时间、最后一条用量。
        new(4, """
            CREATE TABLE session_file_offsets (
              file_path TEXT PRIMARY KEY,
              offset INTEGER NOT NULL,
              file_size INTEGER NOT NULL,
              mtime_ticks INTEGER NOT NULL,
              tail_json TEXT,
              project TEXT,
              updated_at TEXT NOT NULL
            );
            """),
        // v5：角色（W22，列与 Mac 端 roles 表同名）；会话记住用的角色与 Claude 账号（W23，空 = 主账号）。
        new(5, """
            CREATE TABLE roles (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              summary TEXT NOT NULL DEFAULT '',
              project TEXT,
              color TEXT NOT NULL DEFAULT 'cyan',
              is_brain INTEGER NOT NULL DEFAULT 0,
              rule_files_json TEXT NOT NULL DEFAULT '[]',
              prompt TEXT NOT NULL DEFAULT '',
              tools_json TEXT NOT NULL DEFAULT '["claude","agy"]',
              enabled INTEGER NOT NULL DEFAULT 1,
              sort_order INTEGER NOT NULL DEFAULT 0,
              updated_at TEXT NOT NULL
            );
            ALTER TABLE sessions ADD COLUMN role_id TEXT;
            ALTER TABLE sessions ADD COLUMN account TEXT;
            """),
    ];

    public static int LatestVersion => Migrations[^1].Version;
}
