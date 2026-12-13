-- PurePaste 权威本地 SQLite Schema（Protocol Suite v3 · Per-Item State）
-- macOS (GRDB) / Windows (Microsoft.Data.Sqlite) / Android
-- (Room + androidx.sqlite:sqlite-bundled) 共用本结构。
--
-- 时间契约：全部 *_at TEXT 均为 UTC RFC3339 毫秒格式：
-- YYYY-MM-DDTHH:MM:SS.sssZ（固定 24 字节，不接受秒级、微秒级或时区偏移写法）。
-- 身份契约：
--   - 文本/图片/定型文件使用确定性 UUIDv5 sync_key（与本地行 id 解耦）；
--   - 大文件/目录采集瞬间允许临时 UUIDv7 本地草稿（item_key IS NULL, prep_state='pending_content'），
--     后台流式算完 tree_sha256 后单事务原子升级/合并为 UUIDv5；
--   - 删除即物理移除 clipboard_items / clipboard_groups 行，墓碑真相源统一由
--     sync_items(is_present = 0, item_id = NULL) 维护；
--   - clipboard_items.group_id 不设 SQLite 强外键，改用应用层 LEFT JOIN 避免 seq DESC 倒序拉取外键冲突。

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

-- 1. 来源应用表（macOS bundle_id / Windows 规范化应用标识 / Android package_name 作主键）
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

-- 2. 用户自定义分组表（物理删除，墓碑由 sync_items(entity_kind='group', is_present=0) 维护）
CREATE TABLE IF NOT EXISTS clipboard_groups (
    id            TEXT PRIMARY KEY,   -- UUIDv7，同 sync_items.sync_key
    name          TEXT NOT NULL,
    icon          TEXT NOT NULL,
    is_hidden     INTEGER NOT NULL DEFAULT 0 CHECK (is_hidden IN (0, 1)),
    sort_order    INTEGER NOT NULL DEFAULT 0,
    created_at    TEXT NOT NULL,
    updated_at    TEXT NOT NULL,
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 3. 剪贴板主表（仅存存活条目；删除即物理移除，彻底消除 UNIQUE(sync_key) 墓碑碰撞）
CREATE TABLE IF NOT EXISTS clipboard_items (
    id                    TEXT PRIMARY KEY,     -- 本地行 UUIDv7（与 sync_key 解耦）
    sync_key              TEXT NOT NULL UNIQUE, -- 确定性 UUIDv5（定型前草稿可为临时 UUIDv7）
    kind                  TEXT NOT NULL CHECK (kind IN ('text', 'image', 'files')),
    sub_kind              TEXT,                 -- rtf | html | url | email | color | path
    group_id              TEXT,                 -- 应用层 LEFT JOIN clipboard_groups（无 SQLite FK）
    source_app_id         TEXT REFERENCES clipboard_apps(id) ON DELETE SET NULL,
    source_revision       TEXT NOT NULL,        -- 内容版本；异步回填提交前必须复核
    content_device_id     TEXT NOT NULL,        -- 原始采集设备 ID（元数据修改不得覆盖）
    content_device_name   TEXT NOT NULL,
    updated_by_device_id  TEXT NOT NULL,
    content               TEXT NOT NULL,        -- 纯文本正文 / 图片相对路径 / 文件路径 JSON
    rich_content          TEXT,                 -- HTML/RTF 原始载荷
    content_hash          TEXT NOT NULL,        -- 三端统一内容 SHA-256（text:"text:"+plain / image:bytes / files:tree_sha256）
    perceptual_hash       TEXT,                 -- 图片 256-bit dHash，64 位小写 hex
    summary               TEXT,                 -- 列表摘要，<= 256 Unicode 字符
    text_char_count       INTEGER NOT NULL DEFAULT 0 CHECK (text_char_count >= 0),
    search_text           TEXT,                 -- FTS5 正文源
    file_types            TEXT,
    size_bytes            INTEGER NOT NULL DEFAULT 0 CHECK (size_bytes >= 0),
    width                 INTEGER,
    height                INTEGER,
    thumbnail_file        TEXT,                 -- <=480px；macOS/Windows JPEG/透明 PNG，Android WebP
    use_count             INTEGER NOT NULL DEFAULT 0 CHECK (use_count >= 0),
    is_favorite           INTEGER NOT NULL DEFAULT 0 CHECK (is_favorite IN (0, 1)),
    is_pinned             INTEGER NOT NULL DEFAULT 0 CHECK (is_pinned IN (0, 1)),
    is_sensitive          INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
    note                  TEXT,
    remote_file_state     TEXT CHECK (remote_file_state IS NULL OR remote_file_state IN ('available', 'failed')),
    platform              TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
    created_at            TEXT NOT NULL,
    updated_at            TEXT NOT NULL,        -- 仅内容重用时间；元数据修改不刷新
    meta_updated_at       TEXT NOT NULL,
    CHECK (
        (kind = 'text' AND sub_kind IN ('html', 'rtf') AND rich_content IS NOT NULL AND length(rich_content) > 0)
        OR
        ((kind <> 'text' OR sub_kind IS NULL OR sub_kind NOT IN ('html', 'rtf')) AND rich_content IS NULL)
    ),
    CHECK (length(created_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', created_at) IS NOT NULL AND created_at = strftime('%Y-%m-%dT%H:%M:%fZ', created_at)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at)),
    CHECK (length(meta_updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', meta_updated_at) IS NOT NULL AND meta_updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', meta_updated_at))
);

CREATE INDEX IF NOT EXISTS idx_items_active_updated
    ON clipboard_items (is_pinned DESC, updated_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_created
    ON clipboard_items (is_pinned DESC, created_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_active_use_count
    ON clipboard_items (is_pinned DESC, use_count DESC, id DESC);
CREATE INDEX IF NOT EXISTS idx_items_kind_fav
    ON clipboard_items (kind, is_favorite);
CREATE INDEX IF NOT EXISTS idx_items_group
    ON clipboard_items (group_id);
CREATE INDEX IF NOT EXISTS idx_items_content_hash
    ON clipboard_items (content_hash);

-- 4. FTS5 中文子串检索。查询按进入 MATCH 的 Unicode token 判断：
-- 任一 token 少于 3 字符时整次查询回退转义后的 LIKE，而非按整串长度判断。
CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_items_fts USING fts5(
    sync_key UNINDEXED,
    search_text,
    note,
    tokenize = 'trigram'
);

CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ai
AFTER INSERT ON clipboard_items
BEGIN
    INSERT INTO clipboard_items_fts (sync_key, search_text, note)
    VALUES (NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, ''));
END;

CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_au
AFTER UPDATE OF sync_key, search_text, note ON clipboard_items
BEGIN
    DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
    INSERT INTO clipboard_items_fts (sync_key, search_text, note)
    VALUES (NEW.sync_key, COALESCE(NEW.search_text, ''), COALESCE(NEW.note, ''));
END;

CREATE TRIGGER IF NOT EXISTS trg_clipboard_items_fts_ad
AFTER DELETE ON clipboard_items
BEGIN
    DELETE FROM clipboard_items_fts WHERE sync_key = OLD.sync_key;
END;

-- 供从旧结构迁移后的一次性幂等回填
INSERT INTO clipboard_items_fts (sync_key, search_text, note)
SELECT i.sync_key, COALESCE(i.search_text, ''), COALESCE(i.note, '')
FROM clipboard_items AS i
WHERE NOT EXISTS (
    SELECT 1 FROM clipboard_items_fts AS f WHERE f.sync_key = i.sync_key
);

-- 5. 活动同步空间与单调时钟（单例行）
-- group_key / hub_token 不得入表，必须由 macOS 硬件绑定密文库 vault.enc / Windows DPAPI / Android Keystore 托管。
-- lamport_high_water 与 local_seq_high_water 属于设备单调高水位，切空间/轮换/清理均不得归零。
CREATE TABLE IF NOT EXISTS sync_state (
    singleton_id             INTEGER PRIMARY KEY CHECK (singleton_id = 1),
    space_id                 TEXT NOT NULL DEFAULT '', -- 固定随机 UUID；未初始化时为空串
    space_name               TEXT NOT NULL DEFAULT '',
    key_epoch                INTEGER NOT NULL DEFAULT 0 CHECK (key_epoch >= 0),
    lamport_high_water       INTEGER NOT NULL DEFAULT 0 CHECK (lamport_high_water >= 0),
    local_seq_high_water     INTEGER NOT NULL DEFAULT 0 CHECK (local_seq_high_water >= 0),
    space_reset_generation   INTEGER NOT NULL DEFAULT 0 CHECK (space_reset_generation >= 0),
    storage_generation       INTEGER NOT NULL DEFAULT 1 CHECK (storage_generation >= 1),
    admission_ticket         TEXT, -- 批准方签发的本机 SignedMemberRecord JSON（供无 Hub 且批准端离线时首次 LAN 建连附带 X-Member-Ticket）；切空间或 Epoch Cutover 清空
    updated_at               TEXT NOT NULL,
    CHECK (
        (space_id = '' AND key_epoch = 0)
        OR
        (space_id <> '' AND key_epoch >= 1)
    ),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 6. 已配对设备（撤销态统一由 sync_removed_peers CRDT 表维护；游标统一由 sync_target_cursors 维护）
CREATE TABLE IF NOT EXISTS sync_peers (
    device_id            TEXT PRIMARY KEY,
    device_name          TEXT NOT NULL,
    platform             TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
    tls_spki_sha256      TEXT NOT NULL, -- Base64URL(SHA-256(SPKI DER))
    authenticated_epoch  INTEGER NOT NULL CHECK (authenticated_epoch >= 1),
    lan_host             TEXT,
    lan_port             INTEGER CHECK (lan_port IS NULL OR lan_port BETWEEN 1 AND 65535),
    last_seen_at         TEXT,
    CHECK (last_seen_at IS NULL OR (length(last_seen_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', last_seen_at) IS NOT NULL AND last_seen_at = strftime('%Y-%m-%dT%H:%M:%fZ', last_seen_at)))
);

-- ============================================================================
-- Protocol Suite v3 · 7 张权威同步事实表（三端同名同列，与 Hub 1:1 对称，零 Outbox）
-- ============================================================================

-- 7. Per-Item 同步状态热表（每条剪贴板、分组、空间元数据或成员背书仅 1 行，含 7 组独立 CRDT 向量）
CREATE TABLE IF NOT EXISTS sync_items (
    sync_key               TEXT PRIMARY KEY,
    entity_kind            TEXT NOT NULL CHECK (entity_kind IN ('item', 'group', 'space', 'member')),
    item_id                TEXT,            -- 关联 clipboard_items.id、clipboard_groups.id、sync_state.space_id 或 sync_peers.device_id；墓碑为 NULL
    item_key               TEXT UNIQUE,     -- Base64URL(HMAC-SHA256(item_key_secret, sync_key))；草稿或未建空间前为 NULL
    origin                 TEXT NOT NULL CHECK (origin IN ('local', 'remote')),
    is_present             INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
    is_sensitive           INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
    is_protected           INTEGER NOT NULL DEFAULT 0 CHECK (is_protected IN (0, 1)),

    -- 7 组独立 Lamport CRDT 向量 (seq, device_id)；分组复用 content + presence
    content_ver_seq        INTEGER NOT NULL DEFAULT 0 CHECK (content_ver_seq >= 0),
    content_ver_device     TEXT NOT NULL DEFAULT '',
    presence_ver_seq       INTEGER NOT NULL DEFAULT 0 CHECK (presence_ver_seq >= 0),
    presence_ver_device    TEXT NOT NULL DEFAULT '',
    favorite_ver_seq       INTEGER NOT NULL DEFAULT 0 CHECK (favorite_ver_seq >= 0),
    favorite_ver_device    TEXT NOT NULL DEFAULT '',
    pinned_ver_seq         INTEGER NOT NULL DEFAULT 0 CHECK (pinned_ver_seq >= 0),
    pinned_ver_device      TEXT NOT NULL DEFAULT '',
    note_ver_seq           INTEGER NOT NULL DEFAULT 0 CHECK (note_ver_seq >= 0),
    note_ver_device        TEXT NOT NULL DEFAULT '',
    group_ref_ver_seq      INTEGER NOT NULL DEFAULT 0 CHECK (group_ref_ver_seq >= 0),
    group_ref_ver_device   TEXT NOT NULL DEFAULT '',
    sensitive_ver_seq      INTEGER NOT NULL DEFAULT 0 CHECK (sensitive_ver_seq >= 0),
    sensitive_ver_device   TEXT NOT NULL DEFAULT '',

    local_seq              INTEGER NOT NULL DEFAULT 0 CHECK (local_seq >= 0),
    hub_rev                INTEGER NOT NULL DEFAULT 0 CHECK (hub_rev >= 0),
    payload_updated_at_ms  INTEGER NOT NULL DEFAULT 0 CHECK (payload_updated_at_ms >= 0),
    prep_state             TEXT NOT NULL DEFAULT 'pending_state'
                           CHECK (prep_state IN ('pending_content', 'pending_state', 'ready', 'failed')),
    prep_error             TEXT,
    history_backfill       INTEGER NOT NULL DEFAULT 0 CHECK (history_backfill IN (0, 1)),
    sync_eligible          INTEGER NOT NULL DEFAULT 1 CHECK (sync_eligible IN (0, 1)), -- 关闭敏感同步期间本地采集或转敏的条目置 0，后续开启敏感同步永不追溯回推；手动同步置 1
    cloud_blob_policy      TEXT NOT NULL DEFAULT 'auto'
                           CHECK (cloud_blob_policy IN ('auto', 'defer', 'requested', 'canceled', 'blocked')),
    local_state            TEXT NOT NULL DEFAULT 'managed'
                           CHECK (local_state IN ('managed', 'metadata', 'external', 'external_missing')),
    needs_blob_pull        INTEGER NOT NULL DEFAULT 0 CHECK (needs_blob_pull IN (0, 1)),
    updated_at             TEXT NOT NULL,
    CHECK (
        (prep_state = 'failed' AND prep_error IS NOT NULL AND length(prep_error) > 0)
        OR
        (prep_state <> 'failed' AND prep_error IS NULL)
    ),
    CHECK (entity_kind = 'item' OR (is_protected = 1 AND history_backfill = 0)),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

CREATE INDEX IF NOT EXISTS idx_sync_items_local_seq
    ON sync_items (prep_state, history_backfill, local_seq);
CREATE INDEX IF NOT EXISTS idx_sync_items_item_id
    ON sync_items (entity_kind, item_id);
CREATE INDEX IF NOT EXISTS idx_sync_items_needs_blob_pull
    ON sync_items (updated_at)
    WHERE is_present = 1 AND needs_blob_pull = 1;

-- 8. 密文快照冷表（热冷分离；显式记录 sealed_deleted / sealed_protected 防 AAD 撕裂）
CREATE TABLE IF NOT EXISTS sync_item_payloads (
    sync_key          TEXT PRIMARY KEY REFERENCES sync_items(sync_key) ON DELETE CASCADE,
    key_epoch         INTEGER NOT NULL CHECK (key_epoch >= 1),
    sealed_deleted    INTEGER NOT NULL CHECK (sealed_deleted IN (0, 1)),
    sealed_protected  INTEGER NOT NULL CHECK (sealed_protected IN (0, 1)),
    envelope          BLOB NOT NULL,
    envelope_sha256   TEXT NOT NULL CHECK (length(envelope_sha256) = 64),
    updated_at        TEXT NOT NULL,
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 9. 全局去重 Blob 实体表（按 blob_id 唯一保存字节元信息与权威 cloud_available，仅 Hub 路径写 cloud_available）
CREATE TABLE IF NOT EXISTS sync_blobs (
    blob_id            TEXT PRIMARY KEY,
    plaintext_sha256   TEXT NOT NULL CHECK (length(plaintext_sha256) = 64),
    chunk_hashes_json  TEXT NOT NULL DEFAULT '[]', -- 每 4 MiB 分块明文 SHA-256 列表，流式直传前逐块复核防毒丸
    plaintext_bytes    INTEGER NOT NULL CHECK (plaintext_bytes >= 0),
    ciphertext_bytes   INTEGER NOT NULL DEFAULT 0 CHECK (ciphertext_bytes >= 0),
    chunk_size         INTEGER NOT NULL DEFAULT 4194304 CHECK (chunk_size > 0),
    chunk_count        INTEGER NOT NULL CHECK (chunk_count >= 1),
    cloud_available    INTEGER NOT NULL DEFAULT 0 CHECK (cloud_available IN (0, 1)),
    updated_at         TEXT NOT NULL,
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 10. 条目附件与来源应用图标关联表（单卡最多 1 个内容 Blob + 最多 1 个可选 source_icon Blob）
CREATE TABLE IF NOT EXISTS sync_item_blobs (
    sync_key           TEXT NOT NULL REFERENCES sync_items(sync_key) ON DELETE CASCADE,
    blob_id            TEXT NOT NULL REFERENCES sync_blobs(blob_id),
    role               TEXT NOT NULL CHECK (role IN ('image', 'file', 'source_icon')),
    optional           INTEGER NOT NULL DEFAULT 0 CHECK (optional IN (0, 1)),
    is_zip             INTEGER NOT NULL DEFAULT 0 CHECK (is_zip IN (0, 1)),
    file_name          TEXT,
    local_path         TEXT,
    local_available    INTEGER NOT NULL DEFAULT 0 CHECK (local_available IN (0, 1)),
    updated_at         TEXT NOT NULL,
    PRIMARY KEY (sync_key, blob_id),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

CREATE INDEX IF NOT EXISTS idx_sync_item_blobs_blob_id
    ON sync_item_blobs (blob_id);

-- 11. 目标已确认同步事实表（只存确认事实，待发队列由 SQL 谓词实时派生，零合成 Outbox）
CREATE TABLE IF NOT EXISTS sync_item_targets (
    sync_key              TEXT NOT NULL REFERENCES sync_items(sync_key) ON DELETE CASCADE,
    target_id             TEXT NOT NULL, -- 'hub' 或 'peer:<device_id>'
    confirmed_content     TEXT NOT NULL DEFAULT 'none'
                          CHECK (confirmed_content IN ('none', 'metadata', 'complete')),
    pushed_local_seq      INTEGER NOT NULL DEFAULT 0 CHECK (pushed_local_seq >= 0),
    remote_seq            INTEGER NOT NULL DEFAULT 0 CHECK (remote_seq >= 0),
    pending_complete_ack  INTEGER NOT NULL DEFAULT 0 CHECK (pending_complete_ack IN (0, 1)),
    last_error            TEXT,
    attempts              INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_retry_at         TEXT,
    updated_at            TEXT NOT NULL,
    PRIMARY KEY (sync_key, target_id),
    CHECK (target_id = 'hub' OR target_id GLOB 'peer:*'),
    CHECK (next_retry_at IS NULL OR (length(next_retry_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', next_retry_at) IS NOT NULL AND next_retry_at = strftime('%Y-%m-%dT%H:%M:%fZ', next_retry_at))),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

CREATE INDEX IF NOT EXISTS idx_sync_item_targets_target_seq
    ON sync_item_targets (target_id, pushed_local_seq);
CREATE INDEX IF NOT EXISTS idx_sync_item_targets_pending_ack
    ON sync_item_targets (target_id, pending_complete_ack)
    WHERE pending_complete_ack = 1;

-- 12. 各同步目标三元拉取滑动窗口
CREATE TABLE IF NOT EXISTS sync_target_cursors (
    target_id             TEXT PRIMARY KEY, -- 'hub' 或 'peer:<device_id>'
    synced_seq            INTEGER NOT NULL DEFAULT 0 CHECK (synced_seq >= 0),
    window_high           INTEGER NOT NULL DEFAULT 0 CHECK (window_high >= 0),
    catchup_before        INTEGER CHECK (catchup_before IS NULL OR catchup_before >= 0),
    updated_at            TEXT NOT NULL,
    CHECK (target_id = 'hub' OR target_id GLOB 'peer:*'),
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);

-- 13. 全空间设备撤销与重新批准恢复 CRDT
-- 活跃撤销判定：restored_at_ms IS NULL OR removed_at_ms > restored_at_ms
CREATE TABLE IF NOT EXISTS sync_removed_peers (
    device_id        TEXT PRIMARY KEY,
    tls_spki_sha256  TEXT,
    removed_at_ms    INTEGER NOT NULL CHECK (removed_at_ms >= 0),
    restored_at_ms   INTEGER CHECK (restored_at_ms IS NULL OR restored_at_ms >= 0),
    updated_at       TEXT NOT NULL,
    CHECK (length(updated_at) = 24 AND strftime('%Y-%m-%dT%H:%M:%fZ', updated_at) IS NOT NULL AND updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', updated_at))
);
