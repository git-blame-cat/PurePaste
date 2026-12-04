-- PurePaste 权威本地 SQLite Schema (v1)
-- macOS (GRDB) / Windows (Microsoft.Data.Sqlite) / Android (Room) 共用本结构。

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

-- 1. 来源应用表（macOS bundle_id / Windows exe 绝对路径 / Android package_name 作主键）
CREATE TABLE IF NOT EXISTS clipboard_apps (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    icon_hash     TEXT,               -- SHA-256，对应本地 app-icons/<hash>.png
    accent_start  TEXT,               -- 主色渐变起点 #RRGGBB
    accent_end    TEXT,               -- 主色渐变终点 #RRGGBB
    platform      TEXT NOT NULL,      -- macos | windows | android
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL
);

-- 2. 用户自定义分组表
CREATE TABLE IF NOT EXISTS clipboard_groups (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    icon          TEXT NOT NULL,
    is_hidden     INTEGER NOT NULL DEFAULT 0,
    sort_order    INTEGER NOT NULL DEFAULT 0,
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    deleted_at    TEXT
);

-- 3. 剪贴板主表
CREATE TABLE IF NOT EXISTS clipboard_items (
    id                    TEXT PRIMARY KEY,
    sync_key              TEXT NOT NULL UNIQUE,
    kind                  TEXT NOT NULL,        -- text | image | files
    sub_kind              TEXT,                 -- rtf | html | url | email | color | path
    group_id              TEXT REFERENCES clipboard_groups(id) ON DELETE SET NULL,
    source_app_id         TEXT REFERENCES clipboard_apps(id) ON DELETE SET NULL,
    source_revision       TEXT NOT NULL,
    content_device_id     TEXT NOT NULL,        -- 原始采集设备 ID（永不被元数据修改覆盖）
    content_device_name   TEXT NOT NULL,
    updated_by_device_id  TEXT NOT NULL,        -- 最后修改收藏/置顶/备注的设备 ID
    content               TEXT NOT NULL,        -- 纯文本正文 / 图片相对路径 / 文件路径 JSON
    rich_content          TEXT,                 -- HTML/RTF 原始载荷；仅 sub_kind=html|rtf 时非 NULL
    content_hash          TEXT NOT NULL,        -- 本地去重 SHA-256
    perceptual_hash       TEXT,                 -- 图片 64-bit dHash (16位 hex)
    summary               TEXT,                 -- 列表渲染纯文本摘要（<= 256 字符）
    text_char_count       INTEGER,              -- 纯文本字符数（避免主列表拉取大 content）
    search_text           TEXT,                 -- 供 FTS5 与纯文本粘贴的纯文本
    file_types            TEXT,                 -- Files 紧凑类型串，如 "d,f,f"
    size_bytes            INTEGER,              -- 原始内容/文件合计字节数
    width                 INTEGER,
    height                INTEGER,
    thumbnail_file        TEXT,                 -- 本地 WebP 缩略图相对路径（长边 <= 480px）
    use_count             INTEGER NOT NULL DEFAULT 0,
    is_favorite           INTEGER NOT NULL DEFAULT 0,
    is_pinned             INTEGER NOT NULL DEFAULT 0,
    is_sensitive          INTEGER NOT NULL DEFAULT 0,
    note                  TEXT,
    blob_id               TEXT,                 -- 关联大文件/图片 Blob 明文 SHA-256
    remote_file_state     TEXT,                 -- NULL(本地就绪) | available | downloading | failed
    platform              TEXT NOT NULL,        -- macos | windows | android
    created_at            TEXT NOT NULL,
    updated_at            TEXT NOT NULL,        -- 仅内容重用时间；收藏/置顶/备注不刷新此列
    meta_updated_at       TEXT NOT NULL,        -- 元数据 LWW 冲突合并时间戳
    deleted_at            TEXT,                 -- 墓碑软删时间戳
    CHECK (
        (kind = 'text' AND sub_kind IN ('html', 'rtf') AND rich_content IS NOT NULL AND length(rich_content) > 0)
        OR
        ((kind <> 'text' OR sub_kind IS NULL OR sub_kind NOT IN ('html', 'rtf')) AND rich_content IS NULL)
    )
);

CREATE INDEX IF NOT EXISTS idx_items_active_updated
    ON clipboard_items (deleted_at, is_pinned DESC, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_created
    ON clipboard_items (deleted_at, is_pinned DESC, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_use_count
    ON clipboard_items (deleted_at, is_pinned DESC, use_count DESC);
CREATE INDEX IF NOT EXISTS idx_items_kind_fav
    ON clipboard_items (deleted_at, kind, is_favorite);
CREATE INDEX IF NOT EXISTS idx_items_group
    ON clipboard_items (deleted_at, group_id);
CREATE INDEX IF NOT EXISTS idx_items_content_hash
    ON clipboard_items (content_hash);
CREATE INDEX IF NOT EXISTS idx_items_blob_id
    ON clipboard_items (blob_id);

-- 4. FTS5 中文子串全文检索虚拟表（SQLite 内置 trigram 分词器）
-- 说明：3 字符及以上走 MATCH 毫秒级命中；1~2 字符短中文关键词回退 LIKE '%kw%'。
CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(
    sync_key UNINDEXED,
    search_text,
    note,
    tokenize = 'trigram'
);

-- 5. 本地同步空间与 Hub 游标（单例行）
-- group_key / hub_token 不得写入本表，必须继续由 Keychain / DPAPI / Keystore 托管。
CREATE TABLE IF NOT EXISTS sync_state (
    singleton_id            INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    space_id                TEXT NOT NULL DEFAULT '', -- 非敏感 lan_space_id；未配对时为空串
    space_name              TEXT NOT NULL DEFAULT '',
    hub_last_seq            INTEGER NOT NULL DEFAULT 0 CHECK (hub_last_seq >= 0),
    hub_min_available_seq   INTEGER NOT NULL DEFAULT 0 CHECK (hub_min_available_seq >= 0),
    updated_at              TEXT NOT NULL
);

-- 6. 已配对设备表
CREATE TABLE IF NOT EXISTS sync_peers (
    device_id       TEXT PRIMARY KEY,
    device_name     TEXT NOT NULL,
    platform        TEXT NOT NULL,
    lan_host        TEXT,
    lan_port        INTEGER,
    last_seen_at    TEXT,
    last_lan_cursor INTEGER NOT NULL DEFAULT 0,
    revoked_at      TEXT
);

-- 7. 持久化 Outbox 待发队列表（按三通道隔离）
CREATE TABLE IF NOT EXISTS sync_outbox (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    sync_key        TEXT NOT NULL,
    lane            TEXT NOT NULL,      -- realtime | backfill | meta
    op_type         TEXT NOT NULL,      -- upsert_item | update_meta | delete_item | upsert_group
    target_scope    TEXT NOT NULL,      -- hub | peer:<device_id>
    payload_json    TEXT NOT NULL,
    attempts        INTEGER NOT NULL DEFAULT 0,
    next_retry_at   TEXT,
    last_error      TEXT,
    created_at      TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_outbox_dispatch
    ON sync_outbox (lane, next_retry_at, id);
CREATE INDEX IF NOT EXISTS idx_outbox_sync_key
    ON sync_outbox (sync_key);

-- 8. 正交同步状态表（LAN 与 Hub 确认状态严格隔离）
CREATE TABLE IF NOT EXISTS sync_item_facts (
    sync_key            TEXT PRIMARY KEY,
    lan_acked_peers     TEXT NOT NULL DEFAULT '[]',
    hub_acked_seq       INTEGER,
    blob_local_ready    INTEGER NOT NULL DEFAULT 0,
    blob_hub_ready      INTEGER NOT NULL DEFAULT 0,
    last_error          TEXT,
    updated_at          TEXT NOT NULL
);

-- 9. 大文件分块传输任务表（断点续传 & 任务归属绑定）
CREATE TABLE IF NOT EXISTS sync_blob_transfers (
    transfer_id         TEXT PRIMARY KEY,
    sync_key            TEXT NOT NULL,
    blob_id             TEXT NOT NULL,
    direction           TEXT NOT NULL,  -- upload | download
    source_kind         TEXT NOT NULL,  -- lan | hub
    total_bytes         INTEGER NOT NULL,
    chunk_size          INTEGER NOT NULL,
    completed_ranges    TEXT NOT NULL DEFAULT '', -- 紧凑区间串如 "0-15,18"
    state               TEXT NOT NULL,  -- pending | running | paused | completed | failed
    last_error          TEXT,
    updated_at          TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_blob_transfers_sync_key
    ON sync_blob_transfers (sync_key, state);
