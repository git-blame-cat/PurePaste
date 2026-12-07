using System.Reflection;
using System.Text;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;

namespace PurePaste.Storage;

public sealed class PurePasteDatabase : IAsyncDisposable
{
    private readonly string _connectionString;
    private readonly SemaphoreSlim _writer = new(1, 1);

    public PurePasteDatabase(string databasePath)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(databasePath)!);
        _connectionString = new SqliteConnectionStringBuilder
        {
            DataSource = databasePath,
            Mode = SqliteOpenMode.ReadWriteCreate,
            Cache = SqliteCacheMode.Default,
            Pooling = true,
            DefaultTimeout = 5
        }.ToString();
    }

    internal string ConnectionString => _connectionString;

    public async Task<T> ReadAsync<T>(Func<SqliteConnection, Task<T>> action, CancellationToken ct = default)
    {
        await using var connection = await OpenAsync(ct);
        return await action(connection);
    }

    public async Task<T> WriteAsync<T>(
        Func<SqliteConnection, SqliteTransaction, Task<T>> action,
        CancellationToken ct = default)
    {
        await _writer.WaitAsync(ct);
        try
        {
            await using var connection = await OpenAsync(ct);
            await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
            var result = await action(connection, tx);
            await tx.CommitAsync(ct);
            return result;
        }
        finally
        {
            _writer.Release();
        }
    }

    public Task WriteAsync(Func<SqliteConnection, SqliteTransaction, Task> action, CancellationToken ct = default) =>
        WriteAsync(async (conn, tx) => { await action(conn, tx); return true; }, ct);

    public async Task InitializeAsync(CancellationToken ct = default)
    {
        SQLitePCL.Batteries_V2.Init();
        await _writer.WaitAsync(ct);
        try
        {
            await using var connection = await OpenAsync(ct);
            await using var resource = Assembly.GetExecutingAssembly()
                .GetManifestResourceStream("PurePaste.Storage.schema.sql")
                ?? throw new InvalidOperationException("缺少嵌入的权威 schema.sql");
            using var reader = new StreamReader(resource, Encoding.UTF8, true);
            var schema = await reader.ReadToEndAsync(ct);

            await MigrateLegacyV2IfNeededAsync(connection, ct);
            await MigrateV3ToNormalized7TablesIfNeededAsync(connection, schema, ct);
            await MigrateSyncItemsEntityKindSpaceIfNeededAsync(connection, schema, ct);
            await ExecuteAsync(connection, null, schema, ct);
            await SanitizeLegacyWindowsAppIdsAsync(connection, ct);

            await using var command = connection.CreateCommand();
            command.CommandText = """
                INSERT INTO sync_state(singleton_id, updated_at)
                VALUES (1, $now)
                ON CONFLICT(singleton_id) DO NOTHING;
                """;
            Add(command, "$now", Rfc3339Milliseconds.Now());
            await command.ExecuteNonQueryAsync(ct);

            await SeedMissingSyncItemsAsync(connection, ct);
        }
        finally
        {
            _writer.Release();
        }
    }

    private async Task MigrateLegacyV2IfNeededAsync(SqliteConnection connection, CancellationToken ct)
    {
        var hasItems = await TableExistsAsync(connection, "clipboard_items", ct);
        if (!hasItems) return;

        var hasDeletedAt = await ColumnExistsAsync(connection, "clipboard_items", "deleted_at", ct);
        var hasSyncItems = await TableExistsAsync(connection, "sync_items", ct);
        if (!hasDeletedAt && hasSyncItems) return;

        var now = Rfc3339Milliseconds.Now();
        await ExecuteAsync(connection, null, "PRAGMA foreign_keys = OFF; PRAGMA legacy_alter_table = ON;", ct);
        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
        try
        {
            // 1. 保留旧空间状态（若有）
            var spaceId = string.Empty;
            var spaceName = "我的空间";
            long keyEpoch = 0;
            long lamport = 0;
            if (await TableExistsAsync(connection, "sync_state", ct))
            {
                await using var readState = connection.CreateCommand();
                readState.Transaction = tx;
                readState.CommandText = "SELECT space_id, space_name, key_epoch, sender_seq_high_water FROM sync_state WHERE singleton_id = 1";
                try
                {
                    await using var r = await readState.ExecuteReaderAsync(ct);
                    if (await r.ReadAsync(ct))
                    {
                        spaceId = r.IsDBNull(0) ? string.Empty : r.GetString(0);
                        spaceName = r.IsDBNull(1) ? "我的空间" : r.GetString(1);
                        keyEpoch = r.IsDBNull(2) ? 0 : r.GetInt64(2);
                        lamport = r.IsDBNull(3) ? 0 : r.GetInt64(3);
                    }
                }
                catch { }
            }

            // 2. 迁移 clipboard_groups（剔除 deleted_at）
            if (await ColumnExistsAsync(connection, "clipboard_groups", "deleted_at", ct))
            {
                await ExecuteAsync(connection, tx, """
                    ALTER TABLE clipboard_groups RENAME TO clipboard_groups_v2_old;
                    CREATE TABLE clipboard_groups (
                      id TEXT PRIMARY KEY,
                      name TEXT NOT NULL CHECK (length(name) BETWEEN 1 AND 80),
                      icon TEXT NOT NULL CHECK (length(icon) BETWEEN 1 AND 16),
                      is_hidden INTEGER NOT NULL DEFAULT 0 CHECK (is_hidden IN (0, 1)),
                      sort_order INTEGER NOT NULL DEFAULT 0,
                      created_at TEXT NOT NULL,
                      updated_at TEXT NOT NULL
                    );
                    INSERT INTO clipboard_groups(id, name, icon, is_hidden, sort_order, created_at, updated_at)
                    SELECT id, name, icon, is_hidden, sort_order, created_at, updated_at
                    FROM clipboard_groups_v2_old WHERE deleted_at IS NULL;
                    DROP TABLE clipboard_groups_v2_old;
                    """, ct);
            }

            // 3. 迁移 clipboard_items（100% 保留所有存活条目，剔除 deleted_at 与 group_id 外键）
            if (hasDeletedAt)
            {
                await ExecuteAsync(connection, tx, """
                    DROP TRIGGER IF EXISTS clipboard_items_ai;
                    DROP TRIGGER IF EXISTS clipboard_items_ad;
                    DROP TRIGGER IF EXISTS clipboard_items_au;
                    DROP TABLE IF EXISTS clipboard_items_fts;
                    ALTER TABLE clipboard_items RENAME TO clipboard_items_v2_old;
                    CREATE TABLE clipboard_items (
                      id TEXT PRIMARY KEY,
                      sync_key TEXT NOT NULL UNIQUE,
                      kind TEXT NOT NULL CHECK (kind IN ('text', 'image', 'files')),
                      sub_kind TEXT NULL CHECK (sub_kind IS NULL OR sub_kind IN ('plain', 'html', 'rtf', 'url', 'email', 'color', 'path')),
                      group_id TEXT NULL,
                      source_app_id TEXT NULL REFERENCES clipboard_apps(id) ON DELETE SET NULL,
                      source_revision TEXT NOT NULL,
                      content_device_id TEXT NOT NULL,
                      content_device_name TEXT NOT NULL,
                      updated_by_device_id TEXT NOT NULL,
                      content TEXT NOT NULL,
                      rich_content TEXT NULL,
                      content_hash TEXT NOT NULL,
                      perceptual_hash TEXT NULL,
                      summary TEXT NOT NULL DEFAULT '',
                      text_char_count INTEGER NOT NULL DEFAULT 0,
                      search_text TEXT NULL,
                      file_types TEXT NULL,
                      size_bytes INTEGER NOT NULL DEFAULT 0,
                      width INTEGER NULL,
                      height INTEGER NULL,
                      thumbnail_file TEXT NULL,
                      use_count INTEGER NOT NULL DEFAULT 0,
                      is_favorite INTEGER NOT NULL DEFAULT 0 CHECK (is_favorite IN (0, 1)),
                      is_pinned INTEGER NOT NULL DEFAULT 0 CHECK (is_pinned IN (0, 1)),
                      is_sensitive INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
                      note TEXT NULL,
                      remote_file_state TEXT NULL CHECK (remote_file_state IS NULL OR remote_file_state IN ('available', 'failed')),
                      platform TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
                      created_at TEXT NOT NULL,
                      updated_at TEXT NOT NULL,
                      meta_updated_at TEXT NOT NULL
                    );
                    INSERT INTO clipboard_items(
                      id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                      content_device_id, content_device_name, updated_by_device_id,
                      content, rich_content, content_hash, perceptual_hash, summary,
                      text_char_count, search_text, file_types, size_bytes, width, height,
                      thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive,
                      note, remote_file_state, platform, created_at, updated_at, meta_updated_at
                    )
                    SELECT
                      id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                      content_device_id, content_device_name, updated_by_device_id,
                      content, rich_content, content_hash, perceptual_hash, COALESCE(summary, ''),
                      COALESCE(text_char_count, 0), search_text, file_types, COALESCE(size_bytes, 0), width, height,
                      thumbnail_file, COALESCE(use_count, 0), COALESCE(is_favorite, 0), COALESCE(is_pinned, 0), COALESCE(is_sensitive, 0),
                      note, CASE WHEN remote_file_state = 'downloading' THEN 'available' ELSE remote_file_state END,
                      platform, created_at, updated_at, meta_updated_at
                    FROM clipboard_items_v2_old WHERE deleted_at IS NULL;
                    DROP TABLE clipboard_items_v2_old;
                    """, ct);
            }

            // 4. 迁移 sync_peers（将 revoked_at 非空项移入 sync_removed_peers）
            if (await ColumnExistsAsync(connection, "sync_peers", "revoked_at", ct))
            {
                await ExecuteAsync(connection, tx, $"""
                    CREATE TABLE IF NOT EXISTS sync_removed_peers (
                      device_id TEXT PRIMARY KEY,
                      tls_spki_sha256 TEXT NULL,
                      removed_at_ms INTEGER NOT NULL,
                      restored_at_ms INTEGER NULL,
                      updated_at TEXT NOT NULL
                    );
                    INSERT OR REPLACE INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
                    SELECT device_id, tls_spki_sha256, {DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}, NULL, '{now}'
                    FROM sync_peers WHERE revoked_at IS NOT NULL;
                    ALTER TABLE sync_peers RENAME TO sync_peers_v2_old;
                    CREATE TABLE sync_peers (
                      device_id TEXT PRIMARY KEY,
                      device_name TEXT NOT NULL,
                      platform TEXT NOT NULL CHECK (platform IN ('macos', 'windows', 'android')),
                      tls_spki_sha256 TEXT NOT NULL,
                      authenticated_epoch INTEGER NOT NULL,
                      lan_host TEXT NULL,
                      lan_port INTEGER NULL,
                      last_seen_at TEXT NULL
                    );
                    INSERT INTO sync_peers(device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, lan_host, lan_port, last_seen_at)
                    SELECT device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, lan_host, lan_port, last_seen_at
                    FROM sync_peers_v2_old;
                    DROP TABLE sync_peers_v2_old;
                    """, ct);
            }

            // 5. 重建 sync_state 并清理旧 v2 同步表
            await ExecuteAsync(connection, tx, """
                DROP TABLE IF EXISTS sync_outbox_deliveries;
                DROP TABLE IF EXISTS sync_outbox;
                DROP TABLE IF EXISTS sync_inbound_receipts;
                DROP TABLE IF EXISTS sync_item_facts;
                DROP TABLE IF EXISTS sync_item_peer_facts;
                DROP TABLE IF EXISTS sync_blob_routes;
                DROP TABLE IF EXISTS sync_blob_transfers;
                DROP TABLE IF EXISTS sync_state;
                CREATE TABLE sync_state (
                  singleton_id INTEGER PRIMARY KEY CHECK (singleton_id = 1),
                  space_id TEXT NOT NULL DEFAULT '',
                  space_name TEXT NOT NULL DEFAULT '',
                  key_epoch INTEGER NOT NULL DEFAULT 0,
                  lamport_high_water INTEGER NOT NULL DEFAULT 0,
                  local_seq_high_water INTEGER NOT NULL DEFAULT 0,
                  space_reset_generation INTEGER NOT NULL DEFAULT 0,
                  storage_generation INTEGER NOT NULL DEFAULT 1,
                  updated_at TEXT NOT NULL
                );
                """, ct);

            await using var insState = connection.CreateCommand();
            insState.Transaction = tx;
            insState.CommandText = """
                INSERT INTO sync_state(singleton_id, space_id, space_name, key_epoch, lamport_high_water, local_seq_high_water, space_reset_generation, storage_generation, updated_at)
                VALUES(1, $sid, $sname, $epoch, $lamport, 0, 0, 1, $now)
                """;
            Add(insState, "$sid", spaceId);
            Add(insState, "$sname", spaceName);
            Add(insState, "$epoch", keyEpoch);
            Add(insState, "$lamport", lamport);
            Add(insState, "$now", now);
            await insState.ExecuteNonQueryAsync(ct);

            await tx.CommitAsync(ct);
        }
        catch
        {
            await tx.RollbackAsync(ct);
            throw;
        }
        finally
        {
            await ExecuteAsync(connection, null, "PRAGMA legacy_alter_table = OFF; PRAGMA foreign_keys = ON;", ct);
        }
    }

    /// <summary>无损升级 sync_items 的 entity_kind CHECK 以支持统一空间元数据（entity_kind='space'）。</summary>
    private async Task MigrateSyncItemsEntityKindSpaceIfNeededAsync(SqliteConnection connection, string schema, CancellationToken ct)
    {
        if (!await TableExistsAsync(connection, "sync_items", ct)) return;

        string? tableSql = null;
        await using (var cmd = connection.CreateCommand())
        {
            cmd.CommandText = "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'sync_items'";
            tableSql = await cmd.ExecuteScalarAsync(ct) as string;
        }
        if (string.IsNullOrEmpty(tableSql) || tableSql.Contains("'space'", StringComparison.Ordinal)) return;

        var bodySchema = schema
            .Replace("PRAGMA foreign_keys = ON;", string.Empty, StringComparison.OrdinalIgnoreCase)
            .Replace("PRAGMA journal_mode = WAL;", string.Empty, StringComparison.OrdinalIgnoreCase);

        // 先关闭外键约束再重建 sync_items，防止 ON DELETE CASCADE 误清子表
        await ExecuteAsync(connection, null, "PRAGMA foreign_keys = OFF; PRAGMA legacy_alter_table = ON;", ct);
        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
        try
        {
            await ExecuteAsync(connection, tx, """
                DROP INDEX IF EXISTS idx_sync_items_local_seq;
                DROP INDEX IF EXISTS idx_sync_items_item_id;
                DROP INDEX IF EXISTS idx_sync_items_needs_blob_pull;
                ALTER TABLE sync_items RENAME TO sync_items_old_space_v3;
                """, ct);
            await ExecuteAsync(connection, tx, bodySchema, ct);
            await ExecuteAsync(connection, tx, """
                INSERT INTO sync_items(
                  sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                  note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                  sensitive_ver_seq, sensitive_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms, prep_state, prep_error,
                  history_backfill, sync_eligible, cloud_blob_policy, local_state, needs_blob_pull, updated_at)
                SELECT
                  sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                  note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                  sensitive_ver_seq, sensitive_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms, prep_state, prep_error,
                  history_backfill, sync_eligible, cloud_blob_policy, local_state, needs_blob_pull, updated_at
                FROM sync_items_old_space_v3;
                DROP TABLE sync_items_old_space_v3;
                """, ct);
            await tx.CommitAsync(ct);
        }
        catch
        {
            await tx.RollbackAsync(ct);
            throw;
        }
        finally
        {
            await ExecuteAsync(connection, null, "PRAGMA legacy_alter_table = OFF; PRAGMA foreign_keys = ON;", ct);
        }
    }

    /// <summary>已有 v3 库平滑升级至 7 表范式化 + 4 态 prep_state 双向 CHECK + 清理 6 个冗余/死列。</summary>
    private async Task MigrateV3ToNormalized7TablesIfNeededAsync(SqliteConnection connection, string schema, CancellationToken ct)
    {
        if (!await TableExistsAsync(connection, "sync_items", ct)) return;

        var hasSyncBlobs = await TableExistsAsync(connection, "sync_blobs", ct);
        var hasManualShare = await ColumnExistsAsync(connection, "sync_items", "manual_share", ct);
        var hasNeedsApply = await ColumnExistsAsync(connection, "sync_items", "needs_apply", ct);
        var hasItemBlobId = await ColumnExistsAsync(connection, "clipboard_items", "blob_id", ct);
        var hasRealtimeCursor = await ColumnExistsAsync(connection, "sync_target_cursors", "realtime_push_cursor", ct);
        if (hasSyncBlobs && !hasManualShare && !hasNeedsApply && !hasItemBlobId && !hasRealtimeCursor) return;

        var hasSyncEligible = await ColumnExistsAsync(connection, "sync_items", "sync_eligible", ct);
        var eligibleExpr = (hasSyncEligible, hasManualShare) switch
        {
            (true, true) => "CASE WHEN sync_eligible = 1 OR manual_share = 1 THEN 1 ELSE 0 END",
            (true, false) => "sync_eligible",
            _ => "CASE WHEN is_sensitive = 1 THEN 0 ELSE 1 END"
        };

        var bodySchema = schema
            .Replace("PRAGMA foreign_keys = ON;", string.Empty, StringComparison.OrdinalIgnoreCase)
            .Replace("PRAGMA journal_mode = WAL;", string.Empty, StringComparison.OrdinalIgnoreCase);

        await ExecuteAsync(connection, null, "PRAGMA foreign_keys = OFF; PRAGMA legacy_alter_table = ON;", ct);
        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
        try
        {
            if (hasItemBlobId)
            {
                await ExecuteAsync(connection, tx, """
                    DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ai;
                    DROP TRIGGER IF EXISTS trg_clipboard_items_fts_au;
                    DROP TRIGGER IF EXISTS trg_clipboard_items_fts_ad;
                    DROP TABLE IF EXISTS clipboard_items_fts;
                    DROP INDEX IF EXISTS idx_items_blob_id;
                    ALTER TABLE clipboard_items RENAME TO clipboard_items_old_v3;
                    """, ct);
            }

            await ExecuteAsync(connection, tx, """
                DROP INDEX IF EXISTS idx_sync_items_local_seq;
                DROP INDEX IF EXISTS idx_sync_items_item_id;
                DROP INDEX IF EXISTS idx_sync_items_needs_work;
                ALTER TABLE sync_items RENAME TO sync_items_old_v3;
                """, ct);

            var splitOldItemBlobs = await TableExistsAsync(connection, "sync_item_blobs", ct) && !hasSyncBlobs;
            if (splitOldItemBlobs)
            {
                await ExecuteAsync(connection, tx, """
                    DROP INDEX IF EXISTS idx_sync_item_blobs_blob_id;
                    ALTER TABLE sync_item_blobs RENAME TO sync_item_blobs_old_v3;
                    """, ct);
            }

            if (hasRealtimeCursor)
            {
                await ExecuteAsync(connection, tx, "ALTER TABLE sync_target_cursors RENAME TO sync_target_cursors_old_v3;", ct);
            }

            await ExecuteAsync(connection, tx, bodySchema, ct);

            if (hasItemBlobId)
            {
                await ExecuteAsync(connection, tx, """
                    INSERT INTO clipboard_items(
                      id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                      content_device_id, content_device_name, updated_by_device_id,
                      content, rich_content, content_hash, perceptual_hash, summary, text_char_count,
                      search_text, file_types, size_bytes, width, height, thumbnail_file, use_count,
                      is_favorite, is_pinned, is_sensitive, note, remote_file_state, platform,
                      created_at, updated_at, meta_updated_at)
                    SELECT
                      id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
                      content_device_id, content_device_name, updated_by_device_id,
                      content, rich_content, content_hash, perceptual_hash, summary, text_char_count,
                      search_text, file_types, size_bytes, width, height, thumbnail_file, use_count,
                      is_favorite, is_pinned, is_sensitive, note,
                      CASE WHEN remote_file_state = 'downloading' THEN 'available' ELSE remote_file_state END,
                      platform, created_at, updated_at, meta_updated_at
                    FROM clipboard_items_old_v3;
                    DROP TABLE clipboard_items_old_v3;
                    """, ct);
            }

            await ExecuteAsync(connection, tx, $"""
                INSERT INTO sync_items(
                  sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                  note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                  sensitive_ver_seq, sensitive_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms, prep_state, prep_error,
                  history_backfill, sync_eligible, cloud_blob_policy, local_state, needs_blob_pull, updated_at)
                SELECT
                  sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                  note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                  sensitive_ver_seq, sensitive_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms,
                  CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN 'failed' ELSE prep_state END,
                  CASE WHEN prep_error IS NOT NULL AND length(prep_error) > 0 THEN prep_error ELSE NULL END,
                  CASE WHEN entity_kind = 'group' THEN 0 ELSE history_backfill END,
                  {eligibleExpr},
                  cloud_blob_policy, local_state, needs_blob_pull, updated_at
                FROM sync_items_old_v3;
                DROP TABLE sync_items_old_v3;
                """, ct);

            if (splitOldItemBlobs)
            {
                await ExecuteAsync(connection, tx, """
                    INSERT OR IGNORE INTO sync_blobs(
                      blob_id, plaintext_sha256, chunk_hashes_json, plaintext_bytes, ciphertext_bytes,
                      chunk_size, chunk_count, cloud_available, updated_at)
                    SELECT
                      blob_id,
                      MIN(plaintext_sha256),
                      COALESCE(NULLIF(MAX(CASE WHEN chunk_hashes_json <> '[]' THEN chunk_hashes_json ELSE '' END), ''), '[]'),
                      MAX(plaintext_bytes),
                      MAX(ciphertext_bytes),
                      MAX(chunk_size),
                      MAX(chunk_count),
                      MAX(cloud_available),
                      MAX(updated_at)
                    FROM sync_item_blobs_old_v3
                    GROUP BY blob_id;

                    INSERT OR IGNORE INTO sync_item_blobs(
                      sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at)
                    SELECT
                      sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at
                    FROM sync_item_blobs_old_v3;
                    DROP TABLE sync_item_blobs_old_v3;
                    """, ct);
            }

            if (hasRealtimeCursor)
            {
                await ExecuteAsync(connection, tx, """
                    INSERT OR IGNORE INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
                    SELECT target_id, synced_seq, window_high, catchup_before, updated_at
                    FROM sync_target_cursors_old_v3;
                    DROP TABLE sync_target_cursors_old_v3;
                    """, ct);
            }

            await tx.CommitAsync(ct);
        }
        catch
        {
            await tx.RollbackAsync(ct);
            throw;
        }
        finally
        {
            await ExecuteAsync(connection, null, "PRAGMA legacy_alter_table = OFF; PRAGMA foreign_keys = ON;", ct);
        }
    }

    /// <summary>清洗旧版 Windows 写入 clipboard_apps.id 的本机完整路径（C:\Users\...\app.exe → win:app.exe），消除隐私泄露。</summary>
    private async Task SanitizeLegacyWindowsAppIdsAsync(SqliteConnection connection, CancellationToken ct)
    {
        var legacyApps = new List<(string OldId, string Name, string? IconHash, string? AccentStart, string? AccentEnd, string CreatedAt, string UpdatedAt)>();
        await using (var q = connection.CreateCommand())
        {
            q.CommandText = """
                SELECT id, name, icon_hash, accent_start, accent_end, created_at, updated_at
                FROM clipboard_apps
                WHERE platform = 'windows' AND (instr(id, '\') > 0 OR instr(id, ':') > 0) AND id NOT LIKE 'win:%'
                """;
            await using var r = await q.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
            {
                legacyApps.Add((
                    r.GetString(0), r.GetString(1),
                    r.IsDBNull(2) ? null : r.GetString(2),
                    r.IsDBNull(3) ? null : r.GetString(3),
                    r.IsDBNull(4) ? null : r.GetString(4),
                    r.GetString(5), r.GetString(6)));
            }
        }
        if (legacyApps.Count == 0) return;

        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
        try
        {
            foreach (var app in legacyApps)
            {
                var exe = Path.GetFileName(app.OldId.Trim());
                if (string.IsNullOrWhiteSpace(exe)) continue;
                var normalizedId = "win:" + exe.ToLowerInvariant();
                await using (var ins = connection.CreateCommand())
                {
                    ins.Transaction = tx;
                    ins.CommandText = """
                        INSERT INTO clipboard_apps(id, name, icon_hash, accent_start, accent_end, platform, created_at, updated_at)
                        VALUES($id, $name, $hash, $s, $e, 'windows', $cat, $uat)
                        ON CONFLICT(id) DO UPDATE SET
                          icon_hash = COALESCE(clipboard_apps.icon_hash, excluded.icon_hash),
                          updated_at = excluded.updated_at
                        """;
                    Add(ins, "$id", normalizedId);
                    Add(ins, "$name", app.Name);
                    Add(ins, "$hash", app.IconHash);
                    Add(ins, "$s", app.AccentStart);
                    Add(ins, "$e", app.AccentEnd);
                    Add(ins, "$cat", app.CreatedAt);
                    Add(ins, "$uat", app.UpdatedAt);
                    await ins.ExecuteNonQueryAsync(ct);
                }
                await using (var updItems = connection.CreateCommand())
                {
                    updItems.Transaction = tx;
                    updItems.CommandText = "UPDATE clipboard_items SET source_app_id = $newId WHERE source_app_id = $oldId";
                    Add(updItems, "$newId", normalizedId);
                    Add(updItems, "$oldId", app.OldId);
                    await updItems.ExecuteNonQueryAsync(ct);
                }
                await using (var delOld = connection.CreateCommand())
                {
                    delOld.Transaction = tx;
                    delOld.CommandText = "DELETE FROM clipboard_apps WHERE id = $oldId";
                    Add(delOld, "$oldId", app.OldId);
                    await delOld.ExecuteNonQueryAsync(ct);
                }
            }
            await tx.CommitAsync(ct);
        }
        catch
        {
            await tx.RollbackAsync(ct);
            throw;
        }
    }

    private async Task SeedMissingSyncItemsAsync(SqliteConnection connection, CancellationToken ct)
    {
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
        long localSeq;
        long lamport;
        await using (var s = connection.CreateCommand())
        {
            s.Transaction = tx;
            s.CommandText = "SELECT local_seq_high_water, lamport_high_water FROM sync_state WHERE singleton_id = 1";
            await using var r = await s.ExecuteReaderAsync(ct);
            await r.ReadAsync(ct);
            localSeq = r.GetInt64(0);
            lamport = r.GetInt64(1);
        }

        var missingItems = new List<(string SyncKey, string Id, string DeviceId, bool IsSensitive, bool IsProtected)>();
        await using (var q = connection.CreateCommand())
        {
            q.Transaction = tx;
            q.CommandText = """
                SELECT i.sync_key, i.id, i.content_device_id, i.is_sensitive,
                       (i.is_favorite = 1 OR i.is_pinned = 1)
                FROM clipboard_items i
                LEFT JOIN sync_items si ON si.sync_key = i.sync_key
                WHERE si.sync_key IS NULL
                ORDER BY i.updated_at ASC, i.id ASC
                """;
            await using var r = await q.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
                missingItems.Add((r.GetString(0), r.GetString(1), r.GetString(2), r.GetBoolean(3), r.GetBoolean(4)));
        }

        foreach (var item in missingItems)
        {
            localSeq++;
            lamport++;
            await using var ins = connection.CreateCommand();
            ins.Transaction = tx;
            ins.CommandText = """
                INSERT OR IGNORE INTO sync_items(
                  sync_key, entity_kind, item_id, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
                  note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
                  sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
                  prep_state, history_backfill, sync_eligible, cloud_blob_policy, local_state, updated_at)
                VALUES(
                  $sk, 'item', $id, 'local', 1, $sens, $prot,
                  $lam, $dev, $lam, $dev, $lam, $dev, $lam, $dev, $lam, $dev, $lam, $dev, $lam, $dev,
                  $seq, 0, $ms, 'pending_state', 1, $elig, 'auto', 'managed', $now)
                """;
            Add(ins, "$sk", item.SyncKey);
            Add(ins, "$id", item.Id);
            Add(ins, "$sens", item.IsSensitive ? 1 : 0);
            Add(ins, "$prot", item.IsProtected ? 1 : 0);
            Add(ins, "$lam", lamport);
            Add(ins, "$dev", item.DeviceId);
            Add(ins, "$seq", localSeq);
            Add(ins, "$ms", nowMs);
            Add(ins, "$elig", item.IsSensitive ? 0 : 1);
            Add(ins, "$now", now);
            await ins.ExecuteNonQueryAsync(ct);
        }

        var missingGroups = new List<string>();
        await using (var qg = connection.CreateCommand())
        {
            qg.Transaction = tx;
            qg.CommandText = "SELECT g.id FROM clipboard_groups g LEFT JOIN sync_items si ON si.sync_key = g.id WHERE si.sync_key IS NULL";
            await using var r = await qg.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) missingGroups.Add(r.GetString(0));
        }

        foreach (var gid in missingGroups)
        {
            localSeq++;
            lamport++;
            await using var ins = connection.CreateCommand();
            ins.Transaction = tx;
            ins.CommandText = """
                INSERT OR IGNORE INTO sync_items(
                  sync_key, entity_kind, item_id, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms, prep_state, history_backfill, sync_eligible, cloud_blob_policy, local_state, updated_at)
                VALUES($sk, 'group', $sk, 'local', 1, 0, 1, $lam, '', $lam, '', $seq, 0, $ms, 'pending_state', 0, 1, 'auto', 'managed', $now)
                """;
            Add(ins, "$sk", gid);
            Add(ins, "$lam", lamport);
            Add(ins, "$seq", localSeq);
            Add(ins, "$ms", nowMs);
            Add(ins, "$now", now);
            await ins.ExecuteNonQueryAsync(ct);
        }

        if (missingItems.Count > 0 || missingGroups.Count > 0)
        {
            await using var upd = connection.CreateCommand();
            upd.Transaction = tx;
            upd.CommandText = "UPDATE sync_state SET local_seq_high_water = $seq, lamport_high_water = $lam, updated_at = $now WHERE singleton_id = 1";
            Add(upd, "$seq", localSeq);
            Add(upd, "$lam", lamport);
            Add(upd, "$now", now);
            await upd.ExecuteNonQueryAsync(ct);
        }

        // 重建 FTS 索引（确保升级后搜索立即可用）
        if (missingItems.Count > 0)
        {
            await ExecuteAsync(connection, tx, "INSERT INTO clipboard_items_fts(clipboard_items_fts) VALUES('rebuild');", ct);
        }

        await tx.CommitAsync(ct);
    }

    public Task<SyncState> GetSyncStateAsync(CancellationToken ct = default) => ReadAsync(async connection =>
    {
        await using var command = connection.CreateCommand();
        command.CommandText = """
            SELECT space_id, space_name, key_epoch, lamport_high_water,
                   local_seq_high_water, space_reset_generation, storage_generation
            FROM sync_state WHERE singleton_id = 1
            """;
        await using var row = await command.ExecuteReaderAsync(ct);
        if (!await row.ReadAsync(ct)) throw new InvalidOperationException("sync_state missing");
        return new SyncState(
            row.GetString(0),
            row.GetString(1),
            row.GetInt64(2),
            row.GetInt64(3),
            row.GetInt64(4),
            row.GetInt64(5),
            row.GetInt64(6));
    }, ct);

    public Task AtomicSwitchSpaceAsync(string spaceId, string spaceName, long keyEpoch, DerivedKeys newKeys, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await ExecuteAsync(c, tx, """
                DELETE FROM sync_items WHERE entity_kind = 'space';
                DELETE FROM sync_peers;
                DELETE FROM sync_removed_peers;
                """, ct);
            await RebuildSpaceIndexTxAsync(c, tx, newKeys, now, ct);
            await using (var updState = c.CreateCommand())
            {
                updState.Transaction = tx;
                updState.CommandText = """
                    UPDATE sync_state
                    SET space_id = $sid, space_name = $sname, key_epoch = $epoch,
                        space_reset_generation = 0, storage_generation = storage_generation + 1, updated_at = $now
                    WHERE singleton_id = 1
                    """;
                Add(updState, "$sid", spaceId.ToLowerInvariant());
                Add(updState, "$sname", spaceName);
                Add(updState, "$epoch", keyEpoch);
                Add(updState, "$now", now);
                await updState.ExecuteNonQueryAsync(ct);
            }
        }, ct);

    public Task UpdateSpaceNameAsync(string spaceName, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_state SET space_name = $sname, updated_at = $now WHERE singleton_id = 1";
            Add(cmd, "$sname", spaceName);
            Add(cmd, "$now", now);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task RotateEpochAsync(long fromEpoch, long toEpoch, DerivedKeys newKeys, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await using (var updState = c.CreateCommand())
            {
                updState.Transaction = tx;
                updState.CommandText = """
                    UPDATE sync_state
                    SET key_epoch = $to, storage_generation = storage_generation + 1, updated_at = $now
                    WHERE singleton_id = 1 AND key_epoch = $from
                    """;
                Add(updState, "$from", fromEpoch);
                Add(updState, "$to", toEpoch);
                Add(updState, "$now", now);
                if (await updState.ExecuteNonQueryAsync(ct) != 1)
                    throw new InvalidOperationException("key_epoch_conflict");
            }
            await using (var peers = c.CreateCommand())
            {
                peers.Transaction = tx;
                peers.CommandText = "UPDATE sync_peers SET authenticated_epoch = $to WHERE authenticated_epoch = $from";
                Add(peers, "$from", fromEpoch);
                Add(peers, "$to", toEpoch);
                await peers.ExecuteNonQueryAsync(ct);
            }
            await RebuildSpaceIndexTxAsync(c, tx, newKeys, now, ct);
        }, ct);

    /// <summary>单事务原子重建新空间/新纪元的 item_key 与 sync_blobs/sync_item_blobs 并清空旧目标与墓碑。</summary>
    private static async Task RebuildSpaceIndexTxAsync(
        SqliteConnection c, SqliteTransaction tx, DerivedKeys newKeys, string now, CancellationToken ct)
    {
        await ExecuteAsync(c, tx, """
            DELETE FROM sync_item_targets;
            DELETE FROM sync_target_cursors;
            DELETE FROM sync_item_payloads;
            DELETE FROM sync_items WHERE is_present = 0;
            """, ct);

        // 重算所有存活条目的 item_key，保留尚未定型的 pending_content 或无 item_key 的失败草稿
        var presentItems = new List<(string SyncKey, string EntityKind, string PrepState, string? ItemKey)>();
        await using (var qItems = c.CreateCommand())
        {
            qItems.Transaction = tx;
            qItems.CommandText = "SELECT sync_key, entity_kind, prep_state, item_key FROM sync_items WHERE is_present = 1";
            await using var r = await qItems.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
                presentItems.Add((r.GetString(0), r.GetString(1), r.GetString(2), r.IsDBNull(3) ? null : r.GetString(3)));
        }

        await ExecuteAsync(c, tx, "UPDATE sync_items SET item_key = NULL;", ct);
        foreach (var (syncKey, entityKind, prepState, oldItemKey) in presentItems)
        {
            var isUnfinalizedDraft = prepState == "pending_content" || (prepState == "failed" && string.IsNullOrEmpty(oldItemKey));
            if (isUnfinalizedDraft) continue;

            await using var upd = c.CreateCommand();
            upd.Transaction = tx;
            upd.CommandText = """
                UPDATE sync_items
                SET item_key = $ik,
                    prep_state = 'pending_state',
                    hub_rev = 0,
                    prep_error = NULL,
                    history_backfill = $hb,
                    updated_at = $now
                WHERE sync_key = $sk
                """;
            Add(upd, "$ik", SyncCrypto.ItemKey(syncKey, newKeys.ItemKeySecret));
            Add(upd, "$hb", entityKind == "item" ? 1 : 0);
            Add(upd, "$now", now);
            Add(upd, "$sk", syncKey);
            await upd.ExecuteNonQueryAsync(ct);
        }

        // 重算所有 Blob 的新纪元 blob_id：先写 sync_blobs（父表），再写 sync_item_blobs（子表），最后清除旧代次孤立 sync_blobs
        var existingBlobs = new List<(string SyncKey, string Role, bool Optional, string PlaintextSha256, string ChunkHashesJson,
            long PlaintextBytes, long CiphertextBytes, int ChunkSize, int ChunkCount, bool IsZip, string? FileName,
            string? LocalPath, bool LocalAvailable)>();
        await using (var qBlobs = c.CreateCommand())
        {
            qBlobs.Transaction = tx;
            qBlobs.CommandText = """
                SELECT b.sync_key, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
                       sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name,
                       b.local_path, b.local_available
                FROM sync_item_blobs b
                JOIN sync_blobs sb ON sb.blob_id = b.blob_id
                """;
            await using var r = await qBlobs.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
            {
                existingBlobs.Add((
                    r.GetString(0), r.GetString(1), r.GetBoolean(2), r.GetString(3), r.GetString(4),
                    r.GetInt64(5), r.GetInt64(6), r.GetInt32(7), r.GetInt32(8), r.GetBoolean(9),
                    r.IsDBNull(10) ? null : r.GetString(10), r.IsDBNull(11) ? null : r.GetString(11), r.GetBoolean(12)));
            }
        }

        await ExecuteAsync(c, tx, "DELETE FROM sync_item_blobs;", ct);
        foreach (var b in existingBlobs)
        {
            var newBlobId = SyncCrypto.BlobId(newKeys.BlobIdKey, b.PlaintextSha256);
            await using (var insMeta = c.CreateCommand())
            {
                insMeta.Transaction = tx;
                insMeta.CommandText = """
                    INSERT INTO sync_blobs(
                      blob_id, plaintext_sha256, chunk_hashes_json, plaintext_bytes, ciphertext_bytes,
                      chunk_size, chunk_count, cloud_available, updated_at)
                    VALUES($bid, $sha, $ch, $pb, $cb, $cs, $cc, 0, $now)
                    ON CONFLICT(blob_id) DO UPDATE SET
                      chunk_hashes_json = CASE WHEN excluded.chunk_hashes_json <> '[]' THEN excluded.chunk_hashes_json ELSE sync_blobs.chunk_hashes_json END,
                      cloud_available = 0,
                      updated_at = excluded.updated_at
                    """;
                Add(insMeta, "$bid", newBlobId);
                Add(insMeta, "$sha", b.PlaintextSha256);
                Add(insMeta, "$ch", b.ChunkHashesJson);
                Add(insMeta, "$pb", b.PlaintextBytes);
                Add(insMeta, "$cb", b.CiphertextBytes);
                Add(insMeta, "$cs", b.ChunkSize);
                Add(insMeta, "$cc", b.ChunkCount);
                Add(insMeta, "$now", now);
                await insMeta.ExecuteNonQueryAsync(ct);
            }
            await using (var insRef = c.CreateCommand())
            {
                insRef.Transaction = tx;
                insRef.CommandText = """
                    INSERT OR REPLACE INTO sync_item_blobs(
                      sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at)
                    VALUES($sk, $bid, $role, $opt, $zip, $fn, $lp, $la, $now)
                    """;
                Add(insRef, "$sk", b.SyncKey);
                Add(insRef, "$bid", newBlobId);
                Add(insRef, "$role", b.Role);
                Add(insRef, "$opt", b.Optional ? 1 : 0);
                Add(insRef, "$zip", b.IsZip ? 1 : 0);
                Add(insRef, "$fn", b.FileName);
                Add(insRef, "$lp", b.LocalPath);
                Add(insRef, "$la", b.LocalAvailable ? 1 : 0);
                Add(insRef, "$now", now);
                await insRef.ExecuteNonQueryAsync(ct);
            }
        }
        await ExecuteAsync(c, tx, "DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id);", ct);
    }

    public Task ApplyCloudSpaceResetAsync(long newResetGeneration, long latestSeq = 0, long prunedThroughSeq = 0, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var baselineSeq = Math.Max(0, Math.Max(latestSeq, prunedThroughSeq));
            await using (var s = c.CreateCommand())
            {
                s.Transaction = tx;
                s.CommandText = "UPDATE sync_state SET space_reset_generation = MAX(space_reset_generation, $gen), updated_at = $now WHERE singleton_id = 1";
                Add(s, "$gen", newResetGeneration);
                Add(s, "$now", now);
                await s.ExecuteNonQueryAsync(ct);
            }
            await using (var rev = c.CreateCommand())
            {
                rev.Transaction = tx;
                rev.CommandText = "UPDATE sync_items SET hub_rev = 0";
                await rev.ExecuteNonQueryAsync(ct);
            }
            await using (var t = c.CreateCommand())
            {
                t.Transaction = tx;
                t.CommandText = """
                    INSERT INTO sync_item_targets(sync_key, target_id, confirmed_content, pushed_local_seq, remote_seq, pending_complete_ack, last_error, attempts, next_retry_at, updated_at)
                    SELECT si.sync_key, 'hub', 'none', si.local_seq, 0, 0, NULL, 0, NULL, $now FROM sync_items si
                    ON CONFLICT(sync_key, target_id) DO UPDATE SET
                      confirmed_content = 'none',
                      pushed_local_seq = excluded.pushed_local_seq,
                      remote_seq = 0,
                      pending_complete_ack = 0,
                      last_error = NULL,
                      attempts = 0,
                      next_retry_at = NULL,
                      updated_at = excluded.updated_at
                    """;
                Add(t, "$now", now);
                await t.ExecuteNonQueryAsync(ct);
            }
            await using (var b = c.CreateCommand())
            {
                b.Transaction = tx;
                b.CommandText = "UPDATE sync_blobs SET cloud_available = 0, updated_at = $now";
                Add(b, "$now", now);
                await b.ExecuteNonQueryAsync(ct);
            }
            // 将 Hub 拉取基线推进至 max(latest_seq, pruned_through_seq)，避免清空后重复全量拉取
            await using (var cur = c.CreateCommand())
            {
                cur.Transaction = tx;
                cur.CommandText = """
                    INSERT INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
                    VALUES('hub', $seq, $seq, NULL, $now)
                    ON CONFLICT(target_id) DO UPDATE SET
                      synced_seq = MAX(sync_target_cursors.synced_seq, excluded.synced_seq),
                      window_high = MAX(sync_target_cursors.window_high, excluded.window_high),
                      catchup_before = NULL,
                      updated_at = excluded.updated_at
                    """;
                Add(cur, "$seq", baselineSeq);
                Add(cur, "$now", now);
                await cur.ExecuteNonQueryAsync(ct);
            }
        }, ct);

    public Task RecordReuseAsync(string id, bool refreshUpdatedAt, CancellationToken ct = default) => WriteAsync(
        async (connection, transaction) =>
        {
            await using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = refreshUpdatedAt
                ? "UPDATE clipboard_items SET use_count = use_count + 1, updated_at = $now WHERE id = $id"
                : "UPDATE clipboard_items SET use_count = use_count + 1 WHERE id = $id";
            Add(command, "$now", Rfc3339Milliseconds.Now());
            Add(command, "$id", id);
            await command.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task<bool> CommitThumbnailAsync(
        string syncKey, string sourceRevision, string relativePath, int width, int height, CancellationToken ct = default) =>
        WriteAsync(async (connection, tx) =>
        {
            await using var command = connection.CreateCommand();
            command.Transaction = tx;
            command.CommandText = """
                UPDATE clipboard_items
                SET thumbnail_file = $file, width = $w, height = $h
                WHERE (sync_key = $key OR id = $key) AND source_revision = $rev
                """;
            Add(command, "$file", relativePath);
            Add(command, "$w", width);
            Add(command, "$h", height);
            Add(command, "$key", syncKey);
            Add(command, "$rev", sourceRevision);
            return await command.ExecuteNonQueryAsync(ct) >= 1;
        }, ct);

    public Task UpdateSourceAppMetadataAsync(
        string appId, string iconHash, string? accentStart, string? accentEnd, CancellationToken ct = default) =>
        WriteAsync(async (connection, transaction) =>
        {
            await using var command = connection.CreateCommand();
            command.Transaction = transaction;
            command.CommandText = """
                UPDATE clipboard_apps
                SET icon_hash = $hash,
                    accent_start = COALESCE($start, accent_start),
                    accent_end = COALESCE($end, accent_end),
                    updated_at = $now
                WHERE id = $id
                """;
            Add(command, "$hash", iconHash);
            Add(command, "$start", accentStart);
            Add(command, "$end", accentEnd);
            Add(command, "$now", Rfc3339Milliseconds.Now());
            Add(command, "$id", appId);
            await command.ExecuteNonQueryAsync(ct);
        }, ct);

    internal static async Task<long> NextLamportAsync(SqliteConnection c, SqliteTransaction tx, string now, CancellationToken ct)
    {
        await using var upd = c.CreateCommand();
        upd.Transaction = tx;
        upd.CommandText = "UPDATE sync_state SET lamport_high_water = lamport_high_water + 1, updated_at = $now WHERE singleton_id = 1 RETURNING lamport_high_water";
        Add(upd, "$now", now);
        return Convert.ToInt64(await upd.ExecuteScalarAsync(ct));
    }

    internal static async Task<long> NextLocalSeqAsync(SqliteConnection c, SqliteTransaction tx, string now, CancellationToken ct)
    {
        await using var upd = c.CreateCommand();
        upd.Transaction = tx;
        upd.CommandText = "UPDATE sync_state SET local_seq_high_water = local_seq_high_water + 1, updated_at = $now WHERE singleton_id = 1 RETURNING local_seq_high_water";
        Add(upd, "$now", now);
        return Convert.ToInt64(await upd.ExecuteScalarAsync(ct));
    }

    internal static async Task ObserveLamportAsync(SqliteConnection c, SqliteTransaction tx, long value, string now, CancellationToken ct)
    {
        await using var upd = c.CreateCommand();
        upd.Transaction = tx;
        upd.CommandText = "UPDATE sync_state SET lamport_high_water = MAX(lamport_high_water, $v), updated_at = $now WHERE singleton_id = 1";
        Add(upd, "$v", value);
        Add(upd, "$now", now);
        await upd.ExecuteNonQueryAsync(ct);
    }

    private async Task<SqliteConnection> OpenAsync(CancellationToken ct)
    {
        var connection = new SqliteConnection(_connectionString);
        await connection.OpenAsync(ct);
        await ExecuteAsync(connection, null, "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;", ct);
        return connection;
    }

    private static async Task<bool> TableExistsAsync(SqliteConnection c, string name, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.CommandText = "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = $name";
        Add(cmd, "$name", name);
        return Convert.ToInt64(await cmd.ExecuteScalarAsync(ct)) > 0;
    }

    private static async Task<bool> ColumnExistsAsync(SqliteConnection c, string table, string column, CancellationToken ct)
    {
        if (!await TableExistsAsync(c, table, ct)) return false;
        await using var cmd = c.CreateCommand();
        cmd.CommandText = $"PRAGMA table_info({table})";
        await using var r = await cmd.ExecuteReaderAsync(ct);
        while (await r.ReadAsync(ct))
        {
            if (string.Equals(r.GetString(1), column, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    internal static async Task ExecuteAsync(SqliteConnection connection, SqliteTransaction? transaction, string sql, CancellationToken ct)
    {
        await using var command = connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = sql;
        await command.ExecuteNonQueryAsync(ct);
    }

    internal static void Add(SqliteCommand command, string name, object? value) =>
        command.Parameters.AddWithValue(name, value ?? DBNull.Value);

    public ValueTask DisposeAsync()
    {
        _writer.Dispose();
        return ValueTask.CompletedTask;
    }
}
