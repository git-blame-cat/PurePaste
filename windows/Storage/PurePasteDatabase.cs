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

    public Task<T> ReadAsync<T>(Func<SqliteConnection, Task<T>> action, CancellationToken ct = default) =>
        // Microsoft.Data.Sqlite 内部为同步阻塞执行，统一切至线程池避免卡死 WPF UI 线程
        Task.Run(async () =>
        {
            await using var connection = await OpenAsync(ct).ConfigureAwait(false);
            return await action(connection).ConfigureAwait(false);
        }, ct);

    public Task<T> WriteAsync<T>(
        Func<SqliteConnection, SqliteTransaction, Task<T>> action,
        CancellationToken ct = default) =>
        Task.Run(async () =>
        {
            await _writer.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                await using var connection = await OpenAsync(ct).ConfigureAwait(false);
                await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct).ConfigureAwait(false);
                var result = await action(connection, tx).ConfigureAwait(false);
                await tx.CommitAsync(ct).ConfigureAwait(false);
                return result;
            }
            finally
            {
                _writer.Release();
            }
        }, ct);

    public Task WriteAsync(Func<SqliteConnection, SqliteTransaction, Task> action, CancellationToken ct = default) =>
        WriteAsync(async (conn, tx) => { await action(conn, tx).ConfigureAwait(false); return true; }, ct);

    public Task InitializeAsync(CancellationToken ct = default) =>
        Task.Run(async () =>
        {
            SQLitePCL.Batteries_V2.Init();
            await _writer.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                await using var connection = await OpenAsync(ct).ConfigureAwait(false);
                // journal_mode = WAL 为数据库文件级持久属性，仅在库初始化时执行一次
                await ExecAsync(connection, null, "PRAGMA journal_mode = WAL;", ct).ConfigureAwait(false);
                await using var resource = Assembly.GetExecutingAssembly()
                    .GetManifestResourceStream("PurePaste.Storage.schema.sql")
                    ?? throw new InvalidOperationException("缺少嵌入的权威 schema.sql");
                using var reader = new StreamReader(resource, Encoding.UTF8, true);
                var schema = await reader.ReadToEndAsync(ct).ConfigureAwait(false);

                await ExecAsync(connection, null, schema, ct).ConfigureAwait(false);
                await MigrateSchemaIfNeededAsync(connection, ct).ConfigureAwait(false);
                await ExecAsync(connection, null, """
                    INSERT INTO sync_state(singleton_id, updated_at)
                    VALUES (1, $now)
                    ON CONFLICT(singleton_id) DO NOTHING;
                    """, ct, ("$now", Rfc3339Milliseconds.Now())).ConfigureAwait(false);

                await SeedMissingSyncItemsAsync(connection, ct).ConfigureAwait(false);
            }
            finally
            {
                _writer.Release();
            }
        }, ct);

    private async Task SeedMissingSyncItemsAsync(SqliteConnection connection, CancellationToken ct)
    {
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);

        var (localSeq, lamport) = (await QueryOneStructAsync(
            connection, tx,
            "SELECT local_seq_high_water, lamport_high_water FROM sync_state WHERE singleton_id = 1",
            r => (r.GetInt64(0), r.GetInt64(1)), ct)) ?? (0L, 0L);

        var missingItems = await QueryListAsync(connection, tx, """
            SELECT i.sync_key, i.id, i.content_device_id, i.is_sensitive,
                   (i.is_favorite = 1 OR i.is_pinned = 1)
            FROM clipboard_items i
            LEFT JOIN sync_items si ON si.sync_key = i.sync_key
            WHERE si.sync_key IS NULL
            ORDER BY i.updated_at ASC, i.id ASC
            """,
            r => (SyncKey: r.GetString(0), Id: r.GetString(1), DeviceId: r.GetString(2),
                IsSensitive: r.GetBoolean(3), IsProtected: r.GetBoolean(4)), ct);

        foreach (var item in missingItems)
        {
            localSeq++;
            lamport++;
            await ExecAsync(connection, tx, """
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
                """, ct,
                ("$sk", item.SyncKey), ("$id", item.Id), ("$sens", item.IsSensitive ? 1 : 0),
                ("$prot", item.IsProtected ? 1 : 0), ("$lam", lamport), ("$dev", item.DeviceId),
                ("$seq", localSeq), ("$ms", nowMs), ("$elig", item.IsSensitive ? 0 : 1), ("$now", now));
        }

        var missingGroups = await QueryListAsync(connection, tx,
            "SELECT g.id FROM clipboard_groups g LEFT JOIN sync_items si ON si.sync_key = g.id WHERE si.sync_key IS NULL",
            r => r.GetString(0), ct);

        foreach (var gid in missingGroups)
        {
            localSeq++;
            lamport++;
            await ExecAsync(connection, tx, """
                INSERT OR IGNORE INTO sync_items(
                  sync_key, entity_kind, item_id, origin, is_present, is_sensitive, is_protected,
                  content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
                  local_seq, hub_rev, payload_updated_at_ms, prep_state, history_backfill, sync_eligible, cloud_blob_policy, local_state, updated_at)
                VALUES($sk, 'group', $sk, 'local', 1, 0, 1, $lam, '', $lam, '', $seq, 0, $ms, 'pending_state', 0, 1, 'auto', 'managed', $now)
                """, ct, ("$sk", gid), ("$lam", lamport), ("$seq", localSeq), ("$ms", nowMs), ("$now", now));
        }

        if (missingItems.Count > 0 || missingGroups.Count > 0)
        {
            await ExecAsync(connection, tx,
                "UPDATE sync_state SET local_seq_high_water = $seq, lamport_high_water = $lam, updated_at = $now WHERE singleton_id = 1",
                ct, ("$seq", localSeq), ("$lam", lamport), ("$now", now));
        }

        if (missingItems.Count > 0)
            await ExecAsync(connection, tx, "INSERT INTO clipboard_items_fts(clipboard_items_fts) VALUES('rebuild');", ct);

        await tx.CommitAsync(ct);
    }

    private static async Task MigrateSchemaIfNeededAsync(SqliteConnection connection, CancellationToken ct)
    {
        var stateSql = await ScalarAsync<string>(connection, null,
            "SELECT COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' AND name = 'sync_state'", ct) ?? string.Empty;
        if (!stateSql.Contains("admission_ticket", StringComparison.OrdinalIgnoreCase))
        {
            try { await ExecAsync(connection, null, "ALTER TABLE sync_state ADD COLUMN admission_ticket TEXT;", ct); }
            catch (SqliteException ex) when (ex.Message.Contains("duplicate column", StringComparison.OrdinalIgnoreCase)) { }
        }

        var itemsSql = await ScalarAsync<string>(connection, null,
            "SELECT COALESCE(sql, '') FROM sqlite_master WHERE type = 'table' AND name = 'sync_items'", ct) ?? string.Empty;
        if (!itemsSql.Contains("'member'", StringComparison.OrdinalIgnoreCase))
        {
            await ExecAsync(connection, null, "PRAGMA foreign_keys = OFF;", ct);
            try
            {
                await using var tx = (SqliteTransaction)await connection.BeginTransactionAsync(ct);
                await ExecAsync(connection, tx, """
                    CREATE TABLE sync_items_new (
                        sync_key               TEXT PRIMARY KEY,
                        entity_kind            TEXT NOT NULL CHECK (entity_kind IN ('item', 'group', 'space', 'member')),
                        item_id                TEXT,
                        item_key               TEXT UNIQUE,
                        origin                 TEXT NOT NULL CHECK (origin IN ('local', 'remote')),
                        is_present             INTEGER NOT NULL DEFAULT 1 CHECK (is_present IN (0, 1)),
                        is_sensitive           INTEGER NOT NULL DEFAULT 0 CHECK (is_sensitive IN (0, 1)),
                        is_protected           INTEGER NOT NULL DEFAULT 0 CHECK (is_protected IN (0, 1)),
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
                        sync_eligible          INTEGER NOT NULL DEFAULT 1 CHECK (sync_eligible IN (0, 1)),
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
                    INSERT INTO sync_items_new SELECT * FROM sync_items;
                    DROP TABLE sync_items;
                    ALTER TABLE sync_items_new RENAME TO sync_items;
                    CREATE INDEX IF NOT EXISTS idx_sync_items_local_seq ON sync_items (prep_state, history_backfill, local_seq);
                    CREATE INDEX IF NOT EXISTS idx_sync_items_item_id ON sync_items (entity_kind, item_id);
                    CREATE INDEX IF NOT EXISTS idx_sync_items_needs_blob_pull ON sync_items (updated_at) WHERE is_present = 1 AND needs_blob_pull = 1;
                    """, ct);
                await tx.CommitAsync(ct);
            }
            finally
            {
                await ExecAsync(connection, null, "PRAGMA foreign_keys = ON;", ct);
            }
        }
    }

    public Task<SyncState> GetSyncStateAsync(CancellationToken ct = default) => ReadAsync(async c =>
        await QueryOneAsync(c, null, """
            SELECT space_id, space_name, key_epoch, lamport_high_water,
                   local_seq_high_water, space_reset_generation, storage_generation, admission_ticket
            FROM sync_state WHERE singleton_id = 1
            """,
            r => new SyncState(r.GetString(0), r.GetString(1), r.GetInt64(2), r.GetInt64(3), r.GetInt64(4), r.GetInt64(5), r.GetInt64(6), NullableStr(r, 7)),
            ct) ?? throw new InvalidOperationException("sync_state missing"), ct);

    public Task SetAdmissionTicketAsync(string? ticketJson, CancellationToken ct = default) =>
        WriteAsync((c, tx) => ExecAsync(c, tx,
            "UPDATE sync_state SET admission_ticket = $t, updated_at = $now WHERE singleton_id = 1",
            ct, ("$t", ticketJson), ("$now", Rfc3339Milliseconds.Now())), ct);

    public Task AtomicSwitchSpaceAsync(string spaceId, string spaceName, long keyEpoch, DerivedKeys newKeys, CancellationToken ct = default, string? admissionTicket = null) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await ExecAsync(c, tx, """
                DELETE FROM sync_items WHERE entity_kind IN ('space', 'member');
                DELETE FROM sync_peers;
                DELETE FROM sync_removed_peers;
                """, ct);
            await RebuildSpaceIndexTxAsync(c, tx, newKeys, now, ct);
            await ExecAsync(c, tx, """
                UPDATE sync_state
                SET space_id = $sid, space_name = $sname, key_epoch = $epoch,
                    space_reset_generation = 0, storage_generation = storage_generation + 1,
                    admission_ticket = $ticket, updated_at = $now
                WHERE singleton_id = 1
                """, ct, ("$sid", spaceId.ToLowerInvariant()), ("$sname", spaceName), ("$epoch", keyEpoch), ("$ticket", admissionTicket), ("$now", now));
        }, ct);

    public Task RotateEpochAsync(long fromEpoch, long toEpoch, DerivedKeys newKeys, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var changed = await ExecAsync(c, tx, """
                UPDATE sync_state
                SET key_epoch = $to, storage_generation = storage_generation + 1,
                    admission_ticket = NULL, updated_at = $now
                WHERE singleton_id = 1 AND key_epoch = $from
                """, ct, ("$from", fromEpoch), ("$to", toEpoch), ("$now", now));
            if (changed != 1) throw new InvalidOperationException("key_epoch_conflict");

            await ExecAsync(c, tx, "DELETE FROM sync_items WHERE entity_kind = 'member';", ct);
            await ExecAsync(c, tx,
                "UPDATE sync_peers SET authenticated_epoch = $to WHERE authenticated_epoch = $from",
                ct, ("$from", fromEpoch), ("$to", toEpoch));
            await RebuildSpaceIndexTxAsync(c, tx, newKeys, now, ct);
        }, ct);

    /// <summary>单事务原子重建新空间/新纪元的 item_key 与 sync_blobs/sync_item_blobs 并清空旧目标与墓碑。</summary>
    private static async Task RebuildSpaceIndexTxAsync(
        SqliteConnection c, SqliteTransaction tx, DerivedKeys newKeys, string now, CancellationToken ct)
    {
        await ExecAsync(c, tx, """
            DELETE FROM sync_item_targets;
            DELETE FROM sync_target_cursors;
            DELETE FROM sync_item_payloads;
            DELETE FROM sync_items WHERE is_present = 0;
            """, ct);

        // 重算所有存活条目的 item_key，保留尚未定型的 pending_content 或无 item_key 的失败草稿
        var presentItems = await QueryListAsync(c, tx,
            "SELECT sync_key, entity_kind, prep_state, item_key FROM sync_items WHERE is_present = 1",
            r => (SyncKey: r.GetString(0), EntityKind: r.GetString(1), PrepState: r.GetString(2), ItemKey: NullableStr(r, 3)), ct);

        await ExecAsync(c, tx, "UPDATE sync_items SET item_key = NULL;", ct);
        foreach (var (syncKey, entityKind, prepState, oldItemKey) in presentItems)
        {
            if (prepState == "pending_content" || (prepState == "failed" && string.IsNullOrEmpty(oldItemKey)))
                continue;

            await ExecAsync(c, tx, """
                UPDATE sync_items
                SET item_key = $ik,
                    prep_state = 'pending_state',
                    hub_rev = 0,
                    prep_error = NULL,
                    history_backfill = $hb,
                    updated_at = $now
                WHERE sync_key = $sk
                """, ct,
                ("$ik", SyncCrypto.ItemKey(syncKey, newKeys.ItemKeySecret)),
                ("$hb", entityKind == "item" ? 1 : 0), ("$now", now), ("$sk", syncKey));
        }

        // 重算所有 Blob 的新纪元 blob_id：先写 sync_blobs（父表），再写 sync_item_blobs（子表），最后清除旧代次孤立 sync_blobs
        var existingBlobs = await QueryListAsync(c, tx, """
            SELECT b.sync_key, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
                   sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name,
                   b.local_path, b.local_available
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            """,
            r => (SyncKey: r.GetString(0), Role: r.GetString(1), Optional: r.GetBoolean(2),
                PlaintextSha256: r.GetString(3), ChunkHashesJson: r.GetString(4),
                PlaintextBytes: r.GetInt64(5), CiphertextBytes: r.GetInt64(6),
                ChunkSize: r.GetInt32(7), ChunkCount: r.GetInt32(8), IsZip: r.GetBoolean(9),
                FileName: NullableStr(r, 10), LocalPath: NullableStr(r, 11), LocalAvailable: r.GetBoolean(12)), ct);

        await ExecAsync(c, tx, "DELETE FROM sync_item_blobs;", ct);
        foreach (var b in existingBlobs)
        {
            var newBlobId = SyncCrypto.BlobId(newKeys.BlobIdKey, b.PlaintextSha256);
            await ExecAsync(c, tx, """
                INSERT INTO sync_blobs(
                  blob_id, plaintext_sha256, chunk_hashes_json, plaintext_bytes, ciphertext_bytes,
                  chunk_size, chunk_count, cloud_available, updated_at)
                VALUES($bid, $sha, $ch, $pb, $cb, $cs, $cc, 0, $now)
                ON CONFLICT(blob_id) DO UPDATE SET
                  chunk_hashes_json = CASE WHEN excluded.chunk_hashes_json <> '[]' THEN excluded.chunk_hashes_json ELSE sync_blobs.chunk_hashes_json END,
                  cloud_available = 0,
                  updated_at = excluded.updated_at
                """, ct,
                ("$bid", newBlobId), ("$sha", b.PlaintextSha256), ("$ch", b.ChunkHashesJson),
                ("$pb", b.PlaintextBytes), ("$cb", b.CiphertextBytes), ("$cs", b.ChunkSize),
                ("$cc", b.ChunkCount), ("$now", now));

            await ExecAsync(c, tx, """
                INSERT OR REPLACE INTO sync_item_blobs(
                  sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at)
                VALUES($sk, $bid, $role, $opt, $zip, $fn, $lp, $la, $now)
                """, ct,
                ("$sk", b.SyncKey), ("$bid", newBlobId), ("$role", b.Role), ("$opt", b.Optional ? 1 : 0),
                ("$zip", b.IsZip ? 1 : 0), ("$fn", b.FileName), ("$lp", b.LocalPath),
                ("$la", b.LocalAvailable ? 1 : 0), ("$now", now));
        }
        await PruneUnreferencedBlobsTxAsync(c, tx, ct);
    }

    public Task ApplyCloudSpaceResetAsync(long newResetGeneration, long latestSeq = 0, long prunedThroughSeq = 0, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var baselineSeq = Math.Max(0, Math.Max(latestSeq, prunedThroughSeq));
            await ExecAsync(c, tx,
                "UPDATE sync_state SET space_reset_generation = MAX(space_reset_generation, $gen), updated_at = $now WHERE singleton_id = 1",
                ct, ("$gen", newResetGeneration), ("$now", now));
            await ExecAsync(c, tx, "UPDATE sync_items SET hub_rev = 0", ct);
            await ExecAsync(c, tx, """
                INSERT INTO sync_item_targets(sync_key, target_id, confirmed_content, pushed_local_seq, remote_seq, pending_complete_ack, last_error, attempts, next_retry_at, updated_at)
                SELECT si.sync_key, 'hub', 'none',
                       CASE WHEN si.entity_kind IN ('space', 'member') THEN 0 ELSE si.local_seq END,
                       0, 0, NULL, 0, NULL, $now FROM sync_items si
                ON CONFLICT(sync_key, target_id) DO UPDATE SET
                  confirmed_content = 'none',
                  pushed_local_seq = excluded.pushed_local_seq,
                  remote_seq = 0,
                  pending_complete_ack = 0,
                  last_error = NULL,
                  attempts = 0,
                  next_retry_at = NULL,
                  updated_at = excluded.updated_at
                """, ct, ("$now", now));
            await ExecAsync(c, tx, "UPDATE sync_blobs SET cloud_available = 0, updated_at = $now", ct, ("$now", now));
            // 将 Hub 拉取基线推进至 max(latest_seq, pruned_through_seq)，避免清空后重复全量拉取
            await ExecAsync(c, tx, """
                INSERT INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
                VALUES('hub', $seq, $seq, NULL, $now)
                ON CONFLICT(target_id) DO UPDATE SET
                  synced_seq = MAX(sync_target_cursors.synced_seq, excluded.synced_seq),
                  window_high = MAX(sync_target_cursors.window_high, excluded.window_high),
                  catchup_before = NULL,
                  updated_at = excluded.updated_at
                """, ct, ("$seq", baselineSeq), ("$now", now));
        }, ct);

    public Task<bool> CommitThumbnailAsync(
        string syncKey, string sourceRevision, string relativePath, int width, int height, CancellationToken ct = default) =>
        WriteAsync(async (c, tx) => await ExecAsync(c, tx, """
            UPDATE clipboard_items
            SET thumbnail_file = $file, width = $w, height = $h
            WHERE (sync_key = $key OR id = $key) AND source_revision = $rev
            """, ct, ("$file", relativePath), ("$w", width), ("$h", height), ("$key", syncKey), ("$rev", sourceRevision)) >= 1, ct);

    internal static Task<long> NextLamportAsync(SqliteConnection c, SqliteTransaction tx, string now, CancellationToken ct) =>
        ScalarAsync<long>(c, tx,
            "UPDATE sync_state SET lamport_high_water = lamport_high_water + 1, updated_at = $now WHERE singleton_id = 1 RETURNING lamport_high_water",
            ct, ("$now", now));

    internal static Task<long> NextLocalSeqAsync(SqliteConnection c, SqliteTransaction tx, string now, CancellationToken ct) =>
        ScalarAsync<long>(c, tx,
            "UPDATE sync_state SET local_seq_high_water = local_seq_high_water + 1, updated_at = $now WHERE singleton_id = 1 RETURNING local_seq_high_water",
            ct, ("$now", now));

    internal static Task ObserveLamportAsync(SqliteConnection c, SqliteTransaction tx, long value, string now, CancellationToken ct) =>
        ExecAsync(c, tx,
            "UPDATE sync_state SET lamport_high_water = MAX(lamport_high_water, $v), updated_at = $now WHERE singleton_id = 1",
            ct, ("$v", value), ("$now", now));

    internal static Task PruneUnreferencedBlobsTxAsync(SqliteConnection c, SqliteTransaction tx, CancellationToken ct) =>
        ExecAsync(c, tx, "DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id)", ct);

    // --- 零依赖精简 ADO.NET SQLite 执行辅助 ---

    private static SqliteCommand BuildCommand(
        SqliteConnection c, SqliteTransaction? tx, string sql, (string Name, object? Value)[] parameters)
    {
        var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = sql;
        foreach (var (name, value) in parameters)
            cmd.Parameters.AddWithValue(name, value ?? DBNull.Value);
        return cmd;
    }

    internal static async Task<int> ExecAsync(
        SqliteConnection c, SqliteTransaction? tx, string sql, CancellationToken ct,
        params (string Name, object? Value)[] parameters)
    {
        await using var cmd = BuildCommand(c, tx, sql, parameters);
        return await cmd.ExecuteNonQueryAsync(ct);
    }

    internal static async Task<T?> ScalarAsync<T>(
        SqliteConnection c, SqliteTransaction? tx, string sql, CancellationToken ct,
        params (string Name, object? Value)[] parameters)
    {
        await using var cmd = BuildCommand(c, tx, sql, parameters);
        var value = await cmd.ExecuteScalarAsync(ct);
        if (value is null or DBNull) return default;
        if (value is T typed) return typed;
        var target = Nullable.GetUnderlyingType(typeof(T)) ?? typeof(T);
        return (T)Convert.ChangeType(value, target);
    }

    internal static async Task<List<T>> QueryListAsync<T>(
        SqliteConnection c, SqliteTransaction? tx, string sql, Func<SqliteDataReader, T> map, CancellationToken ct,
        params (string Name, object? Value)[] parameters)
    {
        await using var cmd = BuildCommand(c, tx, sql, parameters);
        await using var reader = await cmd.ExecuteReaderAsync(ct);
        var list = new List<T>();
        while (await reader.ReadAsync(ct)) list.Add(map(reader));
        return list;
    }

    internal static async Task<T?> QueryOneAsync<T>(
        SqliteConnection c, SqliteTransaction? tx, string sql, Func<SqliteDataReader, T> map, CancellationToken ct,
        params (string Name, object? Value)[] parameters) where T : class
    {
        await using var cmd = BuildCommand(c, tx, sql, parameters);
        await using var reader = await cmd.ExecuteReaderAsync(ct);
        return await reader.ReadAsync(ct) ? map(reader) : null;
    }

    /// <summary>值类型单行查询专用入口：强制返回真实 Nullable&lt;T&gt;，从编译期杜绝无约束泛型 T? 对 struct 返回 default 误判非空。</summary>
    internal static async Task<T?> QueryOneStructAsync<T>(
        SqliteConnection c, SqliteTransaction? tx, string sql, Func<SqliteDataReader, T> map, CancellationToken ct,
        params (string Name, object? Value)[] parameters) where T : struct
    {
        await using var cmd = BuildCommand(c, tx, sql, parameters);
        await using var reader = await cmd.ExecuteReaderAsync(ct);
        return await reader.ReadAsync(ct) ? map(reader) : null;
    }

    internal static string? NullableStr(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetString(ordinal);
    internal static int? NullableInt(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetInt32(ordinal);
    internal static long? NullableLong(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetInt64(ordinal);

    private async Task<SqliteConnection> OpenAsync(CancellationToken ct)
    {
        var connection = new SqliteConnection(_connectionString);
        await connection.OpenAsync(ct);
        await ExecAsync(connection, null, "PRAGMA foreign_keys = ON; PRAGMA busy_timeout = 5000;", ct);
        return connection;
    }

    public ValueTask DisposeAsync()
    {
        _writer.Dispose();
        return ValueTask.CompletedTask;
    }
}
