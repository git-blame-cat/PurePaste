using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Sync;

namespace PurePaste.Storage;

public sealed record UiQuery(string? Text = null, string Scope = "全部", string? SourceAppId = null, string? GroupId = null, string Sort = "最近使用", int Limit = 200);
public sealed record ClipboardCardRow(
    string Id, string Kind, string? SubKind, string Summary, string? Note, string? SourceAppId, string SourceAppName,
    string ContentDeviceName, long? SizeBytes, int? Width, int? Height, string? ThumbnailFile, int UseCount,
    bool IsFavorite, bool IsPinned, bool IsSensitive, string? RemoteFileState, string? FileTypes, string UpdatedAt,
    string? AccentStart, string? AccentEnd, bool LanDelivered, bool HubAcknowledged, bool IsTransferring, string? LastError);
public sealed record ClipboardDetailRow(string Id, string Kind, string? SubKind, string Content, string? RichContent, string? Note, string? RemoteFileState, string? BlobId, bool IsSensitive);
public sealed record ClipboardGroupRow(string Id, string Name, string Icon, bool IsHidden, int SortOrder);
public sealed record SourceApplicationRow(string Id, string Name, int ItemCount);
public sealed record TransferRow(string TransferId, string SyncKey, string Direction, string SourceKind, long PlaintextBytes, int ChunkCount, string VerifiedRanges, string State, string? LastError, string UpdatedAt);
public sealed record PeerRow(string DeviceId, string DeviceName, string Platform, string? Host, int? Port, string? LastSeenAt, bool IsRevoked);
public sealed record StorageSnapshot(long DatabaseBytes, long ContentBytes, long ThumbnailBytes, long BlobBytes, long AppIconBytes, int ItemCount)
{
    public long TotalBytes => DatabaseBytes + ContentBytes + ThumbnailBytes + BlobBytes + AppIconBytes;
}

/// <summary>Windows UI read model. It deliberately projects summaries only for the Dock list.</summary>
public sealed class WindowsUiStore
{
    private readonly string _connectionString;
    private readonly string _dataRoot;

    public WindowsUiStore(PurePasteDatabase database, string dataRoot)
    {
        _connectionString = database.ConnectionString;
        _dataRoot = dataRoot;
    }

    public async Task<IReadOnlyList<ClipboardCardRow>> QueryCardsAsync(UiQuery query, CancellationToken ct = default)
    {
        var tokens = Tokenize(query.Text);
        var useFts = tokens.Count > 0 && tokens.All(token => token.EnumerateRunes().Count() >= 3);
        var filters = new List<string> { "i.deleted_at IS NULL" };
        await using var connection = await OpenAsync(ct);
        await using var command = connection.CreateCommand();
        if (query.Scope == "文本") filters.Add("i.kind='text'");
        else if (query.Scope == "图片") filters.Add("i.kind='image'");
        else if (query.Scope == "文件") filters.Add("i.kind='files'");
        else if (query.Scope == "收藏") filters.Add("i.is_favorite=1");
        if (!string.IsNullOrWhiteSpace(query.SourceAppId)) { filters.Add("i.source_app_id=$source"); command.Parameters.AddWithValue("$source", query.SourceAppId); }
        if (!string.IsNullOrWhiteSpace(query.GroupId)) { filters.Add("i.group_id=$group"); command.Parameters.AddWithValue("$group", query.GroupId); }
        var joinFts = string.Empty;
        if (tokens.Count > 0 && useFts)
        {
            joinFts = " JOIN clipboard_items_fts ON clipboard_items_fts.sync_key=i.sync_key";
            filters.Add("clipboard_items_fts MATCH $query");
            command.Parameters.AddWithValue("$query", string.Join(" AND ", tokens.Select(token => $"\"{token.Replace("\"", "\"\"")}\"")));
        }
        else if (tokens.Count > 0)
        {
            filters.Add("(COALESCE(i.search_text,'') LIKE $query ESCAPE '\\' OR COALESCE(i.note,'') LIKE $query ESCAPE '\\')");
            command.Parameters.AddWithValue("$query", "%" + EscapeLike(string.Join(' ', tokens)) + "%");
        }
        var order = query.Sort switch
        {
            "创建时间" => "i.is_pinned DESC,i.created_at DESC,i.id DESC",
            "使用次数" => "i.is_pinned DESC,i.use_count DESC,i.updated_at DESC,i.id DESC",
            _ => "i.is_pinned DESC,i.updated_at DESC,i.id DESC"
        };
        command.CommandText = $"""
            SELECT i.id,i.kind,i.sub_kind,COALESCE(i.summary,''),i.note,i.source_app_id,
                   COALESCE(a.name,'未知来源'),i.content_device_name,i.size_bytes,i.width,i.height,i.thumbnail_file,
                   i.use_count,i.is_favorite,i.is_pinned,i.is_sensitive,i.remote_file_state,i.file_types,i.updated_at,
                   a.accent_start,a.accent_end,
                   EXISTS(SELECT 1 FROM sync_item_peer_facts p WHERE p.sync_key=i.sync_key AND p.lan_acked_sender_seq IS NOT NULL),
                   EXISTS(SELECT 1 FROM sync_item_facts sf WHERE sf.sync_key=i.sync_key AND sf.hub_acked_seq IS NOT NULL),
                   EXISTS(SELECT 1 FROM sync_blob_transfers bt WHERE bt.sync_key=i.sync_key AND bt.state IN ('pending','running')),
                   (SELECT sf.last_error FROM sync_item_facts sf WHERE sf.sync_key=i.sync_key ORDER BY sf.updated_at DESC LIMIT 1)
              FROM clipboard_items i
              LEFT JOIN clipboard_apps a ON a.id=i.source_app_id
              {joinFts}
             WHERE {string.Join(" AND ", filters)}
             ORDER BY {order}
             LIMIT $limit
            """;
        command.Parameters.AddWithValue("$limit", Math.Clamp(query.Limit, 1, 500));
        var result = new List<ClipboardCardRow>();
        await using var reader = await command.ExecuteReaderAsync(ct);
        while (await reader.ReadAsync(ct))
        {
            result.Add(new ClipboardCardRow(reader.GetString(0), reader.GetString(1), NullableText(reader, 2), reader.GetString(3), NullableText(reader, 4), NullableText(reader, 5), reader.GetString(6), reader.GetString(7), NullableLong(reader, 8), NullableInt(reader, 9), NullableInt(reader, 10), NullableText(reader, 11), reader.GetInt32(12), reader.GetBoolean(13), reader.GetBoolean(14), reader.GetBoolean(15), NullableText(reader, 16), NullableText(reader, 17), reader.GetString(18), NullableText(reader, 19), NullableText(reader, 20), reader.GetBoolean(21), reader.GetBoolean(22), reader.GetBoolean(23), NullableText(reader, 24)));
        }
        return result;
    }

    public async Task<ClipboardDetailRow?> GetDetailAsync(string id, CancellationToken ct = default)
    {
        await using var connection = await OpenAsync(ct);
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT id,kind,sub_kind,content,rich_content,note,remote_file_state,blob_id,is_sensitive FROM clipboard_items WHERE id=$id AND deleted_at IS NULL";
        command.Parameters.AddWithValue("$id", id);
        await using var reader = await command.ExecuteReaderAsync(ct);
        if (!await reader.ReadAsync(ct)) return null;
        return new ClipboardDetailRow(reader.GetString(0), reader.GetString(1), NullableText(reader, 2), reader.GetString(3), NullableText(reader, 4), NullableText(reader, 5), NullableText(reader, 6), NullableText(reader, 7), reader.GetBoolean(8));
    }

    public Task<IReadOnlyList<ClipboardGroupRow>> GetGroupsAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT id,name,icon,is_hidden,sort_order FROM clipboard_groups WHERE deleted_at IS NULL ORDER BY sort_order,name",
        reader => new ClipboardGroupRow(reader.GetString(0), reader.GetString(1), reader.GetString(2), reader.GetBoolean(3), reader.GetInt32(4)), ct);

    public Task<IReadOnlyList<SourceApplicationRow>> GetSourceApplicationsAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT a.id,a.name,COUNT(i.id) FROM clipboard_apps a JOIN clipboard_items i ON i.source_app_id=a.id AND i.deleted_at IS NULL GROUP BY a.id,a.name ORDER BY COUNT(i.id) DESC,a.name",
        reader => new SourceApplicationRow(reader.GetString(0), reader.GetString(1), reader.GetInt32(2)), ct);

    public Task<IReadOnlyList<TransferRow>> GetTransfersAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT transfer_id,sync_key,direction,source_kind,plaintext_bytes,chunk_count,verified_ranges,state,last_error,updated_at FROM sync_blob_transfers ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'pending' THEN 1 WHEN 'failed' THEN 2 ELSE 3 END,updated_at DESC LIMIT 300",
        reader => new TransferRow(reader.GetString(0), reader.GetString(1), reader.GetString(2), reader.GetString(3), reader.GetInt64(4), reader.GetInt32(5), reader.GetString(6), reader.GetString(7), NullableText(reader, 8), reader.GetString(9)), ct);

    public Task<IReadOnlyList<PeerRow>> GetPeersAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT device_id,device_name,platform,lan_host,lan_port,last_seen_at,revoked_at IS NOT NULL FROM sync_peers ORDER BY revoked_at IS NOT NULL,last_seen_at DESC,device_name",
        reader => new PeerRow(reader.GetString(0), reader.GetString(1), reader.GetString(2), NullableText(reader, 3), NullableInt(reader, 4), NullableText(reader, 5), reader.GetBoolean(6)), ct);

    public async Task SetTransferStateAsync(string transferId, string state, CancellationToken ct = default)
    {
        if (state is not ("pending" or "paused")) throw new ArgumentOutOfRangeException(nameof(state));
        await using var connection = await OpenAsync(ct);
        await using var command = connection.CreateCommand();
        command.CommandText = "UPDATE sync_blob_transfers SET state=$state,last_error=NULL,attempt_generation=attempt_generation+CASE WHEN $state='pending' THEN 1 ELSE 0 END,updated_at=$now WHERE transfer_id=$id AND state<>'completed'";
        command.Parameters.AddWithValue("$state", state);
        command.Parameters.AddWithValue("$now", Rfc3339Milliseconds.Now());
        command.Parameters.AddWithValue("$id", transferId);
        await command.ExecuteNonQueryAsync(ct);
    }

    public async Task RequestItemDownloadAsync(string syncKey, CancellationToken ct = default)
    {
        await using var connection = await OpenAsync(ct);
        await using var transaction = await connection.BeginTransactionAsync(ct);
        await using (var transfer = connection.CreateCommand())
        {
            transfer.Transaction = (SqliteTransaction)transaction;
            transfer.CommandText = "UPDATE sync_blob_transfers SET state='pending',last_error=NULL,attempt_generation=attempt_generation+1,updated_at=$now WHERE sync_key=$key AND direction='download' AND state IN ('paused','failed','pending')";
            transfer.Parameters.AddWithValue("$now", Rfc3339Milliseconds.Now());
            transfer.Parameters.AddWithValue("$key", syncKey);
            await transfer.ExecuteNonQueryAsync(ct);
        }
        await using (var item = connection.CreateCommand())
        {
            item.Transaction = (SqliteTransaction)transaction;
            item.CommandText = "UPDATE clipboard_items SET remote_file_state='downloading' WHERE sync_key=$key AND blob_id IS NOT NULL AND deleted_at IS NULL";
            item.Parameters.AddWithValue("$key", syncKey);
            await item.ExecuteNonQueryAsync(ct);
        }
        await transaction.CommitAsync(ct);
    }

    public async Task RevokePeerAsync(string deviceId, CancellationToken ct = default)
    {
        await using var connection = await OpenAsync(ct);
        await using var transaction = await connection.BeginTransactionAsync(ct);
        var now = Rfc3339Milliseconds.Now();
        await using (var peer = connection.CreateCommand())
        {
            peer.Transaction = (SqliteTransaction)transaction;
            peer.CommandText = "UPDATE sync_peers SET revoked_at=$now,lan_host=NULL,lan_port=NULL WHERE device_id=$id AND revoked_at IS NULL";
            peer.Parameters.AddWithValue("$now", now);
            peer.Parameters.AddWithValue("$id", deviceId);
            await peer.ExecuteNonQueryAsync(ct);
        }
        await using (var deliveries = connection.CreateCommand())
        {
            deliveries.Transaction = (SqliteTransaction)transaction;
            deliveries.CommandText = "UPDATE sync_outbox_deliveries SET state='cancelled',updated_at=$now WHERE target_scope=$target AND state IN ('pending','in_flight')";
            deliveries.Parameters.AddWithValue("$now", now);
            deliveries.Parameters.AddWithValue("$target", "peer:" + deviceId);
            await deliveries.ExecuteNonQueryAsync(ct);
        }
        await transaction.CommitAsync(ct);
    }

    public async Task<StorageSnapshot> GetStorageSnapshotAsync(CancellationToken ct = default)
    {
        await using var connection = await OpenAsync(ct);
        await using var count = connection.CreateCommand();
        count.CommandText = "SELECT COUNT(*) FROM clipboard_items WHERE deleted_at IS NULL";
        var itemCount = Convert.ToInt32(await count.ExecuteScalarAsync(ct));
        var databasePath = new SqliteConnectionStringBuilder(_connectionString).DataSource;
        return new StorageSnapshot(FileSize(databasePath) + FileSize(databasePath + "-wal") + FileSize(databasePath + "-shm"), DirectorySize(Path.Combine(_dataRoot, "content")), DirectorySize(Path.Combine(_dataRoot, "thumbnails")), DirectorySize(Path.Combine(_dataRoot, "blobs")) + DirectorySize(Path.Combine(_dataRoot, "blob-transfers")), DirectorySize(Path.Combine(_dataRoot, "app-icons")), itemCount);
    }

    public async Task<int> CleanLocalCachesAsync(CancellationToken ct = default)
    {
        var removed = 0;
        foreach (var directory in new[] { Path.Combine(_dataRoot, "thumbnails"), Path.Combine(_dataRoot, "app-icons") })
        {
            if (!Directory.Exists(directory)) continue;
            foreach (var file in Directory.EnumerateFiles(directory))
            {
                ct.ThrowIfCancellationRequested();
                try { File.Delete(file); removed++; } catch (IOException) { }
            }
        }
        await using var connection = await OpenAsync(ct);
        await using var command = connection.CreateCommand();
        command.CommandText = "UPDATE clipboard_items SET thumbnail_file=NULL WHERE thumbnail_file IS NOT NULL";
        await command.ExecuteNonQueryAsync(ct);
        return removed;
    }

    private async Task<IReadOnlyList<T>> ReadListAsync<T>(string sql, Func<SqliteDataReader, T> map, CancellationToken ct)
    {
        await using var connection = await OpenAsync(ct);
        await using var command = connection.CreateCommand();
        command.CommandText = sql;
        var result = new List<T>();
        await using var reader = await command.ExecuteReaderAsync(ct);
        while (await reader.ReadAsync(ct)) result.Add(map(reader));
        return result;
    }

    private async Task<SqliteConnection> OpenAsync(CancellationToken ct)
    {
        var connection = new SqliteConnection(_connectionString);
        await connection.OpenAsync(ct);
        return connection;
    }

    private static List<string> Tokenize(string? query) => string.IsNullOrWhiteSpace(query) ? [] : query.Normalize().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
    private static string EscapeLike(string value) => value.Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_");
    private static string? NullableText(SqliteDataReader reader, int ordinal) => reader.IsDBNull(ordinal) ? null : reader.GetString(ordinal);
    private static int? NullableInt(SqliteDataReader reader, int ordinal) => reader.IsDBNull(ordinal) ? null : reader.GetInt32(ordinal);
    private static long? NullableLong(SqliteDataReader reader, int ordinal) => reader.IsDBNull(ordinal) ? null : reader.GetInt64(ordinal);
    private static long FileSize(string path) { try { return File.Exists(path) ? new FileInfo(path).Length : 0; } catch { return 0; } }
    private static long DirectorySize(string path)
    {
        if (!Directory.Exists(path)) return 0;
        try { return Directory.EnumerateFiles(path, "*", SearchOption.AllDirectories).Sum(FileSize); }
        catch { return 0; }
    }
}
