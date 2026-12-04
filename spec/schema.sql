-- PurePaste 权威本地 SQLite Schema（Protocol Suite v2 baseline）
-- macOS (GRDB) / Windows (Microsoft.Data.Sqlite) / Android
-- (Room + androidx.sqlite:sqlite-bundled) 共用本结构。
--
-- 时间契约：全部 *_at TEXT 均为 UTC RFC3339 毫秒格式：
-- YYYY-MM-DDTHH:MM:SS.sssZ（固定 24 字节，不接受秒级、微秒级或时区偏移写法）。
-- 身份契约：新建 clipboard_items 时 id 与 sync_key 使用同一个 UUIDv7；
-- 历史 UUID 保留，space_id 是固定随机 UUIDv4/UUIDv7，不能从 group_key 派生。

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

-- 1. 来源应用表（macOS bundle_id / Windows exe 绝对路径 / Android package_name 作主键）
CREATE TABLE IF NOT EXISTS clipboard_apps (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    icon_hash     TEXT,               -- SHA-256，对应本地 app-icons/<hash>.png
    accent_start  TEXT,               -- 主色渐变起点 #RRGGBB
    accent_end    TEXT,               -- 主色渐变终点 #RRGGBB
    platform      TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 2. 用户自定义分组表
CREATE TABLE IF NOT EXISTS clipboard_groups (
    id            TEXT PRIMARY KEY,
    name          TEXT NOT NULL,
    icon          TEXT NOT NULL,
    is_hidden     INTEGER NOT NULL DEFAULT 0 CHECK (is_hidden IN (0, 1)),
    sort_order    INTEGER NOT NULL DEFAULT 0,
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    deleted_at    TEXT,
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at)),
    CHECK (deleted_at IS NULL OR (length(deleted_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', deleted_at) IS NOT NULL AND deleted_at = strftime('%Y-%m-%dT%H:%M:%fZ', deleted_at)))
);

-- 3. 剪贴板主表
CREATE TABLE IF NOT EXISTS clipboard_items (
    id                    TEXT PRIMARY KEY,     -- 新记录与 sync_key 相同，均为 UUIDv7
    sync_key              TEXT NOT NULL UNIQUE,
    kind                  TEXT NOT NULL CHECK (kind IN ('text', 'image', 'files')),
    sub_kind              TEXT,                 -- rtf | html | url | email | color | path
    group_id              TEXT REFERENCES clipboard_groups(id) ON DELETE SET NULL,
    source_app_id         TEXT REFERENCES clipboard_apps(id) ON DELETE SET NULL,
    source_revision       TEXT NOT NULL,        -- 内容版本；异步回填提交前必须复核
    content_device_id     TEXT NOT NULL,        -- 原始采集设备 ID（元数据修改不得覆盖）
    content_device_name   TEXT NOT NULL,
    updated_by_device_id  TEXT NOT NULL,
    content               TEXT NOT NULL,        -- 正文 / 图片相对路径 / 文件路径 JSON
    rich_content          TEXT,                 -- HTML/RTF 原始载荷
    content_hash          TEXT NOT NULL,        -- 仅本地去重 SHA-256，不是跨设备键
    perceptual_hash       TEXT,                 -- 图片 256-bit dHash，64 位小写 hex
    summary               TEXT,                 -- 列表摘要，<= 256 Unicode 字符
    text_char_count       INTEGER,
    search_text           TEXT,                 -- FTS5 正文源
    file_types            TEXT,
    size_bytes            INTEGER,
    width                 INTEGER,
    height                INTEGER,
    thumbnail_file        TEXT,                 -- <=480px；macOS/Windows JPEG/透明 PNG，Android WebP
    use_count             INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
    is_favorite           INTEGER NOT NULL DEFAULT 0 CHECK (is_favorite IN (0, 1)),
    is_pinned             INTEGER NOT NULL DEFAULT 0 CHECK (is_pinned IN (0, 1)),
    is_sensitive          INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
    note                  TEXT,
    blob_id               TEXT,                 -- HMAC-SHA256(blob_id_key, "blob-id:" + plaintext_sha256_hex)
    remote_file_state     TEXT,                 -- NULL | available | downloading | failed
    platform              TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
    created_at            TEXT NOT NULL,
    updated_at            TEXT NOT NULL,        -- 仅内容重用时间；元数据修改不刷新
    meta_updated_at       TEXT NOT NULL,
    deleted_at            TEXT,
    CHECK (
        (kind = 'text' AND sub_kind IN ('html', 'rtf') AND rich_content IS NOT NULL AND length(rich_content) > 0)
        OR
        ((kind <> 'text' OR sub_kind IS NULL OR sub_kind NOT IN ('html', 'rtf')) AND rich_content IS NULL)
    ),
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at)),
    CHECK (length(meta_updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', meta_updated_at) IS NOT NULL AND meta_updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', meta_updated_at)),
    CHECK (deleted_at IS NULL OR (length(deleted_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', deleted_at) IS NOT NULL AND deleted_at = strftime('%Y-%m-%dT%H:%M:%fZ', deleted_at)))
);

CREATE INDEX IF NOT EXISTS idx_items_active_updated
    ON clipboard_items (deleted_at, is_pinned DESC, updated_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_created
    ON clipboard_items (deleted_at, is_pinned DESC, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_use_count
    ON clipboard_items (deleted_at, is_pinned DESC, use_count DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_kind_fav
    ON clipboard_items (deleted_at, kind, is_favorite);
CREATE INDEX IF NOT EXISTS idx_items_group
    ON clipboard_items (deleted_at, group_id);
CREATE INDEX IF NOT EXISTS idx_items_content_hash
    ON clipboard_items (content_hash);
CREATE INDEX IF NOT EXISTS idx_items_blob_id
    ON clipboard_items (blob_id);

-- 4. FTS5 中文子串检索。查询按进入 MATCH 的 Unicode token 判断：
-- 任一 token 少于 3 字符时整次查询回退转义后的 LIKE，而非按整串长度判断。
CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(
    sync_key UNINDEXED,
    search_text,
    note,
    tokenize = 'trigram'
);

-- FTS 与主表在同一写事务内原子同步。软删移除，恢复重新写入；
-- 禁止应用层绕过触发器单独维护 FTS，也禁止用 REPLACE 依赖隐式删除。
CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ai
AFTER INSERT ON clipboard_items
WHEN NEW.deleted_at IS NULL
BEGIN
    INSERT INTO clipboard_items_fts (sync_key, search_text, note)
    VALUES (NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, ''));
END;

CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_au
AFTER UPDATE OF sync_key, search_text, note, deleted_at ON clipboard_items
BEGIN
    DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
    INSERT INTO clipboard_items_fts (sync_key, search_text, note)
    SELECT NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, '')
    WHERE NEW.deleted_at IS NULL;
END;

CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ad
AFTER DELETE ON clipboard_items
BEGIN
    DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
END;

-- 供从旧结构创建 FTS 后的一次性幂等回填；已有 sync_key 不重复插入。
INSERT INTO clipboard_items_fts (sync_key, search_text, note)
SELECT i.sync_key, COALESCE(i.search_text, ''), COALESCE(i.note, '')
FROM clipboard_items AS i
WHERE i.deleted_at IS NULL
  AND NOT EXISTS (
      SELECT 1 FROM clipboard_items_fts AS f WHERE f.sync_key = i.sync_key
  );

-- 5. 活动同步空间、Hub 游标与设备发送序号（单例行）
-- group_key / hub_token 不得入表，必须由 Keychain / DPAPI / Keystore 托管。
-- sender_seq_high_water 属于设备身份，切换 space_id、轮换 key_epoch、清理路由时均不得归零。
CREATE TABLE IF NOT EXISTS sync_state (
    singleton_id             INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    space_id                 TEXT NOT NULL DEFAULT '', -- 固定随机 UUID；未配对时为空串
    space_name               TEXT NOT NULL DEFAULT '',
    key_epoch                INTEGER NOT NULL DEFAULT 0 CHECK (key_epoch >= 0),
    sender_seq_high_water    INTEGER NOT NULL DEFAULT 0 CHECK (sender_seq_high_water >= 0),
    hub_observed_latest_seq  INTEGER NOT NULL DEFAULT 0 CHECK (hub_observed_latest_seq >= 0),
    hub_applied_seq          INTEGER NOT NULL DEFAULT 0 CHECK (hub_applied_seq >= 0),
    hub_min_available_seq    INTEGER NOT NULL DEFAULT 0 CHECK (hub_min_available_seq >= 0),
    storage_generation       INTEGER NOT NULL DEFAULT 1 CHECK (storage_generation >= 1),
    updated_at               TEXT NOT NULL,
    CHECK (
        (space_id = '' AND key_epoch = 0)
        OR
        (space_id <> '' AND key_epoch >= 1)
    ),
    CHECK (hub_applied_seq <= hub_observed_latest_seq),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 6. 已配对设备。tls_spki_sha256 是 Base64URL(SHA-256(SPKI DER))。
CREATE TABLE IF NOT EXISTS sync_peers (
    device_id            TEXT PRIMARY KEY,
    device_name          TEXT NOT NULL,
    platform             TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
    tls_spki_sha256      TEXT NOT NULL,
    authenticated_epoch  INTEGER NOT NULL CHECK (authenticated_epoch >= 1),
    lan_host             TEXT,
    lan_port             INTEGER CHECK (lan_port IS NULL OR lan_port BETWEEN 1 AND 65535),
    last_seen_at         TEXT,
    last_lan_cursor      INTEGER NOT NULL DEFAULT 0 CHECK (last_lan_cursor >= 0),
    revoked_at           TEXT,
    CHECK (last_seen_at IS NULL OR (length(last_seen_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', last_seen_at) IS NOT NULL AND last_seen_at = strftime('%Y-%m-%dT%H:%M:%fZ', last_seen_at))),
    CHECK (revoked_at IS NULL OR (length(revoked_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', revoked_at) IS NOT NULL AND revoked_at = strftime('%Y-%m-%dT%H:%M:%fZ', revoked_at)))
);

-- 7. 持久化 Outbox 逻辑事件。业务记录、逻辑事件及初始投递目标同事务提交。
-- 一个业务操作只分配一个 event_id/sender_seq，并只生成一份不可变 envelope；
-- Hub 与多个 peer 复用该 envelope，路线级重试/ACK 由子表独立承载。
CREATE TABLE IF NOT EXISTS sync_outbox (
    id               INTEGER PRIMARY KEY AUTOINCREMENT,
    event_id         TEXT NOT NULL UNIQUE, -- UUIDv7
    space_id         TEXT NOT NULL,
    key_epoch        INTEGER NOT NULL CHECK (key_epoch >= 1),
    sender_seq       INTEGER NOT NULL UNIQUE CHECK (sender_seq >= 1),
    sync_key         TEXT NOT NULL,
    lane             TEXT NOT NULL CHECK (lane IN ('realtime', 'backfill', 'meta')),
    op_type          TEXT NOT NULL,
    envelope         BLOB NOT NULL,        -- 完整 AES-GCM envelope，不因路线/重试改写
    envelope_sha256  TEXT NOT NULL,
    source_revision  TEXT NOT NULL,
    created_at       TEXT NOT NULL,
    CHECK (length(envelope_sha256) = 64),
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at))
);

CREATE INDEX IF NOT EXISTS idx_outbox_sync_key
    ON sync_outbox (space_id, sync_key, sender_seq);

-- 8. Outbox 路线投递与重试事实。一条逻辑事件可同时有 hub 与任意多个 peer 目标；
-- 每条路线独立退避、失败和 ACK，不使用 JSON 列表隐藏状态。
CREATE TABLE IF NOT EXISTS sync_outbox_deliveries (
    outbox_id        INTEGER NOT NULL REFERENCES sync_outbox(id) ON DELETE CASCADE,
    target_scope     TEXT NOT NULL,        -- hub | peer:<device_id>
    state            TEXT NOT NULL DEFAULT 'pending'
                     CHECK (state IN ('pending', 'in_flight', 'acked', 'permanent_failure', 'cancelled')),
    attempts         INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_retry_at    TEXT,
    last_attempt_at  TEXT,
    ack_reference    TEXT,                 -- Hub seq 或 LAN route ACK 标识
    acked_at         TEXT,
    last_error       TEXT,
    created_at       TEXT NOT NULL,
    updated_at       TEXT NOT NULL,
    PRIMARY KEY (outbox_id, target_scope),
    CHECK (target_scope = 'hub' OR target_scope GLOB 'peer:*'),
    CHECK (next_retry_at IS NULL OR (length(next_retry_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', next_retry_at) IS NOT NULL AND next_retry_at = strftime('%Y-%m-%dT%H:%M:%fZ', next_retry_at))),
    CHECK (last_attempt_at IS NULL OR (length(last_attempt_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', last_attempt_at) IS NOT NULL AND last_attempt_at = strftime('%Y-%m-%dT%H:%M:%fZ', last_attempt_at))),
    CHECK (acked_at IS NULL OR (length(acked_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', acked_at) IS NOT NULL AND acked_at = strftime('%Y-%m-%dT%H:%M:%fZ', acked_at))),
    CHECK ((state = 'acked' AND acked_at IS NOT NULL) OR (state <> 'acked' AND acked_at IS NULL)),
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

CREATE INDEX IF NOT EXISTS idx_outbox_deliveries_dispatch
    ON sync_outbox_deliveries (state, next_retry_at, outbox_id);

-- 9. 入站提交收据。仅在业务变更成功提交的同一事务中插入；
-- 用于重启后仍能区分同事件重放与同 sender_seq 异事件冲突。suite v2 不清理此小表，
-- 不随本地历史、Hub 事件或 Blob 清理删除。
CREATE TABLE IF NOT EXISTS sync_inbound_receipts (
    space_id          TEXT NOT NULL,
    sender_device_id  TEXT NOT NULL,
    sender_seq        INTEGER NOT NULL CHECK (sender_seq >= 1),
    key_epoch         INTEGER NOT NULL CHECK (key_epoch >= 1),
    event_id          TEXT NOT NULL,
    envelope_sha256   TEXT NOT NULL,
    committed_at      TEXT NOT NULL,
    PRIMARY KEY (space_id, sender_device_id, sender_seq),
    UNIQUE (space_id, event_id),
    CHECK (length(envelope_sha256) = 64),
    CHECK (length(committed_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', committed_at) IS NOT NULL AND committed_at = strftime('%Y-%m-%dT%H:%M:%fZ', committed_at))
);

-- 10. 正交同步事实（LAN、Hub、Blob 互不覆盖）
CREATE TABLE IF NOT EXISTS sync_item_facts (
    space_id            TEXT NOT NULL,
    key_epoch           INTEGER NOT NULL CHECK (key_epoch >= 1),
    sync_key            TEXT NOT NULL,
    hub_acked_seq       INTEGER CHECK (hub_acked_seq IS NULL OR hub_acked_seq >= 0),
    blob_local_ready    INTEGER NOT NULL DEFAULT 0 CHECK (blob_local_ready IN (0, 1)),
    blob_hub_ready      INTEGER NOT NULL DEFAULT 0 CHECK (blob_hub_ready IN (0, 1)),
    last_error          TEXT,
    updated_at          TEXT NOT NULL,
    PRIMARY KEY (space_id, key_epoch, sync_key),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 11. 每条目、每 peer 的 LAN / Hub apply 确认聚合事实；禁止把 peer 集合藏入 JSON。
CREATE TABLE IF NOT EXISTS sync_item_peer_facts (
    space_id              TEXT NOT NULL,
    key_epoch             INTEGER NOT NULL CHECK (key_epoch >= 1),
    sync_key              TEXT NOT NULL,
    peer_device_id        TEXT NOT NULL,
    lan_acked_sender_seq  INTEGER CHECK (lan_acked_sender_seq IS NULL OR lan_acked_sender_seq >= 1),
    hub_applied_sender_seq INTEGER CHECK (hub_applied_sender_seq IS NULL OR hub_applied_sender_seq >= 1),
    hub_applied_hub_seq   INTEGER CHECK (hub_applied_hub_seq IS NULL OR hub_applied_hub_seq >= 1),
    last_error            TEXT,
    updated_at            TEXT NOT NULL,
    PRIMARY KEY (space_id, key_epoch, sync_key, peer_device_id),
    FOREIGN KEY (space_id, key_epoch, sync_key)
        REFERENCES sync_item_facts(space_id, key_epoch, sync_key) ON DELETE CASCADE,
    CHECK (lan_acked_sender_seq IS NOT NULL OR hub_applied_sender_seq IS NOT NULL),
    CHECK ((hub_applied_sender_seq IS NULL) = (hub_applied_hub_seq IS NULL)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 12. 大文件分块传输。snapshot_file 指向完成摘要后冻结的同一明文/ZIP 快照。
CREATE TABLE IF NOT EXISTS sync_blob_transfers (
    transfer_id          TEXT PRIMARY KEY,      -- UUIDv7
    space_id             TEXT NOT NULL,
    key_epoch            INTEGER NOT NULL CHECK (key_epoch >= 1),
    sync_key             TEXT NOT NULL,
    blob_id              TEXT NOT NULL,
    plaintext_sha256     TEXT NOT NULL,
    direction            TEXT NOT NULL CHECK (direction IN ('upload', 'download')),
    source_kind          TEXT NOT NULL CHECK (source_kind IN ('lan', 'hub')),
    snapshot_file        TEXT,
    quota_lease_id       TEXT,
    plaintext_bytes      INTEGER NOT NULL CHECK (plaintext_bytes >= 0),
    ciphertext_bytes     INTEGER NOT NULL CHECK (ciphertext_bytes >= 0),
    chunk_size           INTEGER NOT NULL CHECK (chunk_size > 0),
    chunk_count          INTEGER NOT NULL CHECK (chunk_count >= 0),
    verified_ranges      TEXT NOT NULL DEFAULT '', -- 如 0-15,18；仅记录摘要/长度均验证的块
    attempt_generation   INTEGER NOT NULL DEFAULT 1 CHECK (attempt_generation >= 1),
    state                TEXT NOT NULL CHECK (state IN ('pending', 'running', 'paused', 'completed', 'failed')),
    last_error           TEXT,
    updated_at           TEXT NOT NULL,
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

CREATE INDEX IF NOT EXISTS idx_blob_transfers_sync_key
    ON sync_blob_transfers (space_id, key_epoch, sync_key, state);
CREATE INDEX IF NOT EXISTS idx_blob_transfers_blob_id
    ON sync_blob_transfers (space_id, key_epoch, blob_id, state);
