using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Sync;

namespace PurePaste.Storage;

public sealed record UiQuery(
    string? Text = null,
    string Scope = "全部",
    string? SourceAppId = null,
    string? GroupId = null,
    string Sort = "最近使用",
    int Limit = 200);

public sealed record ClipboardCardRow(
    string Id,
    string SyncKey,
    string Kind,
    string? SubKind,
    string Summary,
    string? Note,
    string? SourceAppId,
    string SourceAppName,
    string? SourceAppIconHash,
    string ContentDeviceName,
    long? SizeBytes,
    int? Width,
    int? Height,
    string? ThumbnailFile,
    int UseCount,
    bool IsFavorite,
    bool IsPinned,
    bool IsSensitive,
    string? RemoteFileState,
    string? FileTypes,
    string UpdatedAt,
    string? AccentStart,
    string? AccentEnd,
    // Stage 1 SQLite 持久同步事实
    string SyncOrigin,
    string PrepState,
    string? PrepError,
    string LocalState,
    string CloudBlobPolicy,
    bool SyncEligible,
    bool HasRequiredBlob,
    bool BlobLocalAvailable,
    bool BlobCloudAvailable,
    string LanConfirmedContent,
    bool LanPushedUpToDate,
    bool LanAllComplete,
    string? LanLastError,
    string HubConfirmedContent,
    bool HubPushedUpToDate,
    string? HubLastError);

public sealed record ClipboardDetailRow(
    string Id,
    string SyncKey,
    string Kind,
    string? SubKind,
    string Content,
    string? RichContent,
    string? Note,
    string? RemoteFileState,
    bool IsSensitive);

public sealed record ClipboardGroupRow(
    string Id,
    string Name,
    string Icon,
    bool IsHidden,
    int SortOrder,
    string CreatedAt);

public sealed record SourceApplicationRow(string Id, string Name, int ItemCount);

public sealed record PeerRow(
    string DeviceId,
    string DeviceName,
    string Platform,
    string? Host,
    int? Port,
    string? LastSeenAt,
    bool IsRevoked);

public sealed record StorageSnapshot(
    long DatabaseBytes,
    long ContentBytes,
    long ThumbnailBytes,
    long CloudPreviewBytes,
    long AppIconBytes,
    int ItemCount)
{
    public long TotalBytes => DatabaseBytes + ContentBytes + ThumbnailBytes + CloudPreviewBytes + AppIconBytes;
}

/// <summary>Windows UI read/write model (Protocol Suite v3). Projects summaries + Stage 1 sync facts only.</summary>
public sealed class WindowsUiStore
{
    private readonly PurePasteDatabase _database;
    private readonly string _dataRoot;

    public WindowsUiStore(PurePasteDatabase database, string dataRoot)
    {
        _database = database;
        _dataRoot = dataRoot;
    }

    public Task<IReadOnlyList<ClipboardCardRow>> QueryCardsAsync(
        UiQuery query,
        IReadOnlySet<string>? onlinePeerIds = null,
        CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<ClipboardCardRow>>(async connection =>
        {
            var tokens = Tokenize(query.Text);
            var useFts = tokens.Count > 0 && tokens.All(token => token.EnumerateRunes().Count() >= 3);
            var filters = new List<string> { "1=1" };

            await using var command = connection.CreateCommand();
            if (query.Scope == "文本") filters.Add("i.kind = 'text'");
            else if (query.Scope == "图片") filters.Add("i.kind = 'image'");
            else if (query.Scope == "文件") filters.Add("i.kind = 'files'");
            else if (query.Scope == "收藏") filters.Add("i.is_favorite = 1");

            if (!string.IsNullOrWhiteSpace(query.SourceAppId))
            {
                filters.Add("i.source_app_id = $source");
                command.Parameters.AddWithValue("$source", query.SourceAppId);
            }
            if (!string.IsNullOrWhiteSpace(query.GroupId))
            {
                filters.Add("i.group_id = $group");
                command.Parameters.AddWithValue("$group", query.GroupId);
            }

            var joinFts = string.Empty;
            if (tokens.Count > 0 && useFts)
            {
                joinFts = " JOIN clipboard_items_fts ON clipboard_items_fts.sync_key = i.sync_key";
                filters.Add("clipboard_items_fts MATCH $query");
                command.Parameters.AddWithValue(
                    "$query",
                    string.Join(" AND ", tokens.Select(t => $"\"{t.Replace("\"", "\"\"")}\"")));
            }
            else if (tokens.Count > 0)
            {
                for (var idx = 0; idx < tokens.Count; idx++)
                {
                    var param = $"$tok{idx}";
                    filters.Add($"(COALESCE(i.search_text,'') LIKE {param} ESCAPE '\\' OR COALESCE(i.note,'') LIKE {param} ESCAPE '\\' OR COALESCE(i.summary,'') LIKE {param} ESCAPE '\\')");
                    command.Parameters.AddWithValue(param, "%" + EscapeLike(tokens[idx]) + "%");
                }
            }

            var order = query.Sort switch
            {
                "创建时间" => "i.is_pinned DESC, i.created_at DESC, i.id DESC",
                "使用次数" => "i.is_pinned DESC, i.use_count DESC, i.updated_at DESC, i.id DESC",
                _ => "i.is_pinned DESC, i.updated_at DESC, i.id DESC"
            };

            command.CommandText = $"""
                SELECT i.id, i.sync_key, i.kind, i.sub_kind, COALESCE(i.summary,''), i.note, i.source_app_id,
                       COALESCE(a.name,'未知来源'), a.icon_hash, i.content_device_name,
                       i.size_bytes, i.width, i.height, i.thumbnail_file,
                       i.use_count, i.is_favorite, i.is_pinned, i.is_sensitive,
                       i.remote_file_state, i.file_types, i.updated_at,
                       a.accent_start, a.accent_end,
                       COALESCE(si.origin, 'local'),
                       COALESCE(si.prep_state, 'ready'),
                       si.prep_error,
                       COALESCE(si.local_state, 'managed'),
                       COALESCE(si.cloud_blob_policy, 'auto'),
                       COALESCE(si.sync_eligible, 1),
                       COALESCE(si.local_seq, 0),
                       EXISTS(SELECT 1 FROM sync_item_blobs b WHERE b.sync_key = i.sync_key AND b.optional = 0),
                       COALESCE((SELECT MIN(b.local_available) FROM sync_item_blobs b WHERE b.sync_key = i.sync_key AND b.optional = 0), 1),
                       COALESCE((SELECT MIN(sb.cloud_available) FROM sync_item_blobs b JOIN sync_blobs sb ON sb.blob_id = b.blob_id WHERE b.sync_key = i.sync_key AND b.optional = 0), 0),
                       COALESCE(ht.confirmed_content, 'none'),
                       CASE WHEN ht.pushed_local_seq IS NOT NULL AND ht.pushed_local_seq >= COALESCE(si.local_seq, 0) THEN 1 ELSE 0 END,
                       ht.last_error
                  FROM clipboard_items i
                  LEFT JOIN clipboard_apps a ON a.id = i.source_app_id
                  LEFT JOIN sync_items si ON si.sync_key = i.sync_key
                  LEFT JOIN sync_item_targets ht ON ht.sync_key = i.sync_key AND ht.target_id = 'hub'
                  {joinFts}
                 WHERE {string.Join(" AND ", filters)}
                 ORDER BY {order}
                 LIMIT $limit
                """;
            command.Parameters.AddWithValue("$limit", Math.Clamp(query.Limit, 1, 500));

            var rawRows = new List<(ClipboardCardRow BaseRow, long LocalSeq)>();
            await using (var r = await command.ExecuteReaderAsync(ct))
            {
                while (await r.ReadAsync(ct))
                {
                    var localSeq = r.GetInt64(29);
                    rawRows.Add((new ClipboardCardRow(
                        r.GetString(0), r.GetString(1), r.GetString(2), NullableText(r, 3), r.GetString(4),
                        NullableText(r, 5), NullableText(r, 6), r.GetString(7), NullableText(r, 8),
                        r.GetString(9), NullableLong(r, 10), NullableInt(r, 11), NullableInt(r, 12),
                        NullableText(r, 13), r.GetInt32(14), r.GetBoolean(15), r.GetBoolean(16),
                        r.GetBoolean(17), NullableText(r, 18), NullableText(r, 19), r.GetString(20),
                        NullableText(r, 21), NullableText(r, 22),
                        r.GetString(23), r.GetString(24), NullableText(r, 25), r.GetString(26),
                        r.GetString(27), r.GetBoolean(28), r.GetBoolean(30), r.GetBoolean(31), r.GetBoolean(32),
                        "none", false, false, null,
                        r.GetString(33), r.GetBoolean(34), NullableText(r, 35)), localSeq));
                }
            }

            if (rawRows.Count == 0) return [];

            // 单次批量读取未撤销 peer:* 目标并在内存中严格按 onlinePeerIds 投影 LAN 状态
            var peerTargetsByKey = new Dictionary<string, List<(string PeerId, string Confirmed, long PushedSeq, string? LastError, string UpdatedAt)>>(StringComparer.Ordinal);
            await using (var tCmd = connection.CreateCommand())
            {
                var placeholders = new string[rawRows.Count];
                for (var i = 0; i < rawRows.Count; i++)
                {
                    var pName = $"$sk{i}";
                    placeholders[i] = pName;
                    tCmd.Parameters.AddWithValue(pName, rawRows[i].BaseRow.SyncKey);
                }
                tCmd.CommandText = $"""
                    SELECT t.sync_key, substr(t.target_id, 6) AS peer_id, t.confirmed_content, t.pushed_local_seq, t.last_error, t.updated_at
                    FROM sync_item_targets t
                    LEFT JOIN sync_removed_peers r ON r.device_id = substr(t.target_id, 6)
                    WHERE t.target_id LIKE 'peer:%'
                      AND t.sync_key IN ({string.Join(',', placeholders)})
                      AND (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
                    """;
                await using var tr = await tCmd.ExecuteReaderAsync(ct);
                while (await tr.ReadAsync(ct))
                {
                    var sk = tr.GetString(0);
                    if (!peerTargetsByKey.TryGetValue(sk, out var list))
                    {
                        list = [];
                        peerTargetsByKey[sk] = list;
                    }
                    list.Add((tr.GetString(1), tr.GetString(2), tr.GetInt64(3), NullableText(tr, 4), tr.GetString(5)));
                }
            }

            var online = onlinePeerIds ?? new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var result = new List<ClipboardCardRow>(rawRows.Count);
            foreach (var (baseRow, localSeq) in rawRows)
            {
                peerTargetsByKey.TryGetValue(baseRow.SyncKey, out var allTargets);
                allTargets ??= [];

                string lanConfirmed;
                bool lanPushed;
                bool lanAllComplete;
                string? lanError;

                if (online.Count > 0)
                {
                    var byPeer = allTargets.ToDictionary(x => x.PeerId, StringComparer.OrdinalIgnoreCase);
                    var maxRank = 0;
                    var allPushed = true;
                    var allComplete = true;
                    string? latestErr = null;
                    string? latestErrAt = null;

                    foreach (var pid in online)
                    {
                        if (!byPeer.TryGetValue(pid, out var t))
                        {
                            allPushed = false;
                            allComplete = false;
                            continue;
                        }
                        var rank = t.Confirmed == "complete" ? 2 : t.Confirmed == "metadata" ? 1 : 0;
                        if (rank > maxRank) maxRank = rank;
                        if (t.PushedSeq < localSeq) allPushed = false;
                        if (t.Confirmed != "complete") allComplete = false;
                        if (!string.IsNullOrEmpty(t.LastError)
                            && (latestErrAt is null || string.CompareOrdinal(t.UpdatedAt, latestErrAt) > 0))
                        {
                            latestErr = t.LastError;
                            latestErrAt = t.UpdatedAt;
                        }
                    }

                    lanConfirmed = maxRank == 2 ? "complete" : maxRank == 1 ? "metadata" : "none";
                    lanPushed = allPushed;
                    lanAllComplete = allComplete;
                    lanError = latestErr;
                }
                else
                {
                    var maxRank = 0;
                    foreach (var t in allTargets)
                    {
                        var rank = t.Confirmed == "complete" ? 2 : t.Confirmed == "metadata" ? 1 : 0;
                        if (rank > maxRank) maxRank = rank;
                    }
                    lanConfirmed = maxRank == 2 ? "complete" : maxRank == 1 ? "metadata" : "none";
                    lanPushed = allTargets.Any(t => t.Confirmed == "complete" && t.PushedSeq >= localSeq);
                    lanAllComplete = false;
                    lanError = null;
                }

                result.Add(baseRow with
                {
                    LanConfirmedContent = lanConfirmed,
                    LanPushedUpToDate = lanPushed,
                    LanAllComplete = lanAllComplete,
                    LanLastError = lanError,
                });
            }
            return result;
        }, ct);

    public Task<ClipboardDetailRow?> GetDetailAsync(string id, CancellationToken ct = default) =>
        _database.ReadAsync(async connection =>
        {
            await using var command = connection.CreateCommand();
            command.CommandText = """
                SELECT id, sync_key, kind, sub_kind, content, rich_content, note, remote_file_state, is_sensitive
                FROM clipboard_items WHERE id = $id
                """;
            command.Parameters.AddWithValue("$id", id);
            await using var r = await command.ExecuteReaderAsync(ct);
            if (!await r.ReadAsync(ct)) return null;
            return new ClipboardDetailRow(
                r.GetString(0), r.GetString(1), r.GetString(2), NullableText(r, 3), r.GetString(4),
                NullableText(r, 5), NullableText(r, 6), NullableText(r, 7), r.GetBoolean(8));
        }, ct);

    public Task<IReadOnlyList<ClipboardGroupRow>> GetGroupsAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT id, name, icon, is_hidden, sort_order, created_at FROM clipboard_groups ORDER BY sort_order, name",
        r => new ClipboardGroupRow(r.GetString(0), r.GetString(1), r.GetString(2), r.GetBoolean(3), r.GetInt32(4), r.GetString(5)),
        ct);

    public Task<IReadOnlyList<SourceApplicationRow>> GetSourceApplicationsAsync(CancellationToken ct = default) => ReadListAsync(
        "SELECT a.id, a.name, COUNT(i.id) FROM clipboard_apps a JOIN clipboard_items i ON i.source_app_id = a.id GROUP BY a.id, a.name ORDER BY COUNT(i.id) DESC, a.name",
        r => new SourceApplicationRow(r.GetString(0), r.GetString(1), r.GetInt32(2)),
        ct);

    public Task<IReadOnlyList<PeerRow>> GetPeersAsync(CancellationToken ct = default) => ReadListAsync(
        """
        SELECT p.device_id, p.device_name, p.platform, p.lan_host, p.lan_port, p.last_seen_at,
               CASE WHEN r.device_id IS NOT NULL AND (r.restored_at_ms IS NULL OR r.removed_at_ms > r.restored_at_ms) THEN 1 ELSE 0 END AS is_revoked
        FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        ORDER BY is_revoked, p.last_seen_at DESC, p.device_name
        """,
        r => new PeerRow(
            r.GetString(0), r.GetString(1), r.GetString(2), NullableText(r, 3),
            NullableInt(r, 4), NullableText(r, 5), r.GetBoolean(6)),
        ct);

    public Task RecordReuseAsync(string id, bool refreshUpdatedAt, CancellationToken ct = default) =>
        _database.RecordReuseAsync(id, refreshUpdatedAt, ct);

    public Task<StorageSnapshot> GetStorageSnapshotAsync(CancellationToken ct = default) =>
        _database.ReadAsync(async connection =>
        {
            await using var count = connection.CreateCommand();
            count.CommandText = "SELECT COUNT(*) FROM clipboard_items";
            var itemCount = Convert.ToInt32(await count.ExecuteScalarAsync(ct));
            var databasePath = new SqliteConnectionStringBuilder(_database.ConnectionString).DataSource;
            return new StorageSnapshot(
                FileSize(databasePath) + FileSize(databasePath + "-wal") + FileSize(databasePath + "-shm"),
                DirectorySize(Path.Combine(_dataRoot, "content")) + DirectorySize(Path.Combine(_dataRoot, "received")),
                DirectorySize(Path.Combine(_dataRoot, "thumbnails")),
                DirectorySize(Path.Combine(_dataRoot, "cloud-preview")),
                DirectorySize(Path.Combine(_dataRoot, "app-icons")),
                itemCount);
        }, ct);

    public async Task<int> CleanLocalCachesAsync(CancellationToken ct = default)
    {
        var removed = 0;
        foreach (var directory in new[]
        {
            Path.Combine(_dataRoot, "thumbnails"),
            Path.Combine(_dataRoot, "app-icons"),
            Path.Combine(_dataRoot, "cloud-preview"),
        })
        {
            if (!Directory.Exists(directory)) continue;
            foreach (var file in Directory.EnumerateFiles(directory))
            {
                ct.ThrowIfCancellationRequested();
                try { File.Delete(file); removed++; }
                catch (IOException) { }
            }
        }
        await _database.WriteAsync(async (connection, tx) =>
        {
            await using var command = connection.CreateCommand();
            command.Transaction = tx;
            command.CommandText = "UPDATE clipboard_items SET thumbnail_file = NULL WHERE thumbnail_file IS NOT NULL";
            await command.ExecuteNonQueryAsync(ct);
        }, ct);
        return removed;
    }

    private Task<IReadOnlyList<T>> ReadListAsync<T>(string sql, Func<SqliteDataReader, T> map, CancellationToken ct) =>
        _database.ReadAsync<IReadOnlyList<T>>(async connection =>
        {
            await using var command = connection.CreateCommand();
            command.CommandText = sql;
            var result = new List<T>();
            await using var reader = await command.ExecuteReaderAsync(ct);
            while (await reader.ReadAsync(ct)) result.Add(map(reader));
            return result;
        }, ct);

    private static List<string> Tokenize(string? query) =>
        string.IsNullOrWhiteSpace(query)
            ? []
            : query.Normalize().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();

    private static string EscapeLike(string value) =>
        value.Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_");

    private static string? NullableText(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetString(ordinal);
    private static int? NullableInt(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetInt32(ordinal);
    private static long? NullableLong(SqliteDataReader r, int ordinal) => r.IsDBNull(ordinal) ? null : r.GetInt64(ordinal);

    private static long FileSize(string path)
    {
        try { return File.Exists(path) ? new FileInfo(path).Length : 0; }
        catch { return 0; }
    }

    private static long DirectorySize(string path)
    {
        if (!Directory.Exists(path)) return 0;
        long total = 0;
        foreach (var file in Directory.EnumerateFiles(path, "*", SearchOption.AllDirectories))
        {
            try { total += new FileInfo(file).Length; }
            catch { }
        }
        return total;
    }
}
