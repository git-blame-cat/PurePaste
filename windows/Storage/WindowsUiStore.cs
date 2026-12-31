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
    string? LanLastError,
    string HubConfirmedContent,
    bool HubPushedUpToDate,
    string? HubLastError,
    int TextCharCount = 0,
    string ContentDeviceId = "",
    string? GroupId = null,
    string? FilesJson = null);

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
            var parameters = new List<(string Name, object? Value)>();

            if (query.Scope == "文本") filters.Add("i.kind = 'text'");
            else if (query.Scope == "图片") filters.Add("i.kind = 'image'");
            else if (query.Scope == "文件") filters.Add("i.kind = 'files'");
            else if (query.Scope == "收藏") filters.Add("i.is_favorite = 1");

            if (!string.IsNullOrWhiteSpace(query.SourceAppId))
            {
                filters.Add("i.source_app_id = $source");
                parameters.Add(("$source", query.SourceAppId));
            }
            if (!string.IsNullOrWhiteSpace(query.GroupId))
            {
                filters.Add("i.group_id = $group");
                parameters.Add(("$group", query.GroupId));
            }

            var joinFts = string.Empty;
            if (tokens.Count > 0 && useFts)
            {
                joinFts = " JOIN clipboard_items_fts ON clipboard_items_fts.sync_key = i.sync_key";
                filters.Add("clipboard_items_fts MATCH $query");
                parameters.Add(("$query", string.Join(" AND ", tokens.Select(t => $"\"{t.Replace("\"", "\"\"")}\""))));
            }
            else if (tokens.Count > 0)
            {
                for (var idx = 0; idx < tokens.Count; idx++)
                {
                    var param = $"$tok{idx}";
                    filters.Add($"(COALESCE(i.search_text,'') LIKE {param} ESCAPE '\\' OR COALESCE(i.note,'') LIKE {param} ESCAPE '\\' OR COALESCE(i.summary,'') LIKE {param} ESCAPE '\\')");
                    parameters.Add((param, "%" + EscapeLike(tokens[idx]) + "%"));
                }
            }

            var order = query.Sort switch
            {
                "创建时间" => "i.is_pinned DESC, i.created_at DESC, i.id DESC",
                "使用次数" => "i.is_pinned DESC, i.use_count DESC, i.updated_at DESC, i.id DESC",
                _ => "i.is_pinned DESC, i.updated_at DESC, i.id DESC"
            };
            parameters.Add(("$limit", Math.Clamp(query.Limit, 1, 500)));

            var sql = $"""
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
                       COALESCE(ht.confirmed_content, 'none'),
                       CASE WHEN ht.pushed_local_seq IS NOT NULL AND ht.pushed_local_seq >= COALESCE(si.local_seq, 0) THEN 1 ELSE 0 END,
                       ht.last_error,
                       COALESCE(i.text_char_count, 0),
                       i.content_device_id,
                       i.group_id,
                       CASE WHEN i.kind = 'files' THEN i.content ELSE NULL END
                  FROM clipboard_items i
                  LEFT JOIN clipboard_apps a ON a.id = i.source_app_id
                  LEFT JOIN sync_items si ON si.sync_key = i.sync_key
                  LEFT JOIN sync_item_targets ht ON ht.sync_key = i.sync_key AND ht.target_id = 'hub'
                  {joinFts}
                 WHERE {string.Join(" AND ", filters)}
                 ORDER BY {order}
                 LIMIT $limit
                """;

            var rawRows = await PurePasteDatabase.QueryListAsync(connection, null, sql, r => (
                BaseRow: new ClipboardCardRow(
                    r.GetString(0), r.GetString(1), r.GetString(2), PurePasteDatabase.NullableStr(r, 3), r.GetString(4),
                    PurePasteDatabase.NullableStr(r, 5), PurePasteDatabase.NullableStr(r, 6), r.GetString(7), PurePasteDatabase.NullableStr(r, 8),
                    r.GetString(9), PurePasteDatabase.NullableLong(r, 10), PurePasteDatabase.NullableInt(r, 11), PurePasteDatabase.NullableInt(r, 12),
                    PurePasteDatabase.NullableStr(r, 13), r.GetInt32(14), r.GetBoolean(15), r.GetBoolean(16),
                    r.GetBoolean(17), PurePasteDatabase.NullableStr(r, 18), PurePasteDatabase.NullableStr(r, 19), r.GetString(20),
                    PurePasteDatabase.NullableStr(r, 21), PurePasteDatabase.NullableStr(r, 22),
                    r.GetString(23), r.GetString(24), PurePasteDatabase.NullableStr(r, 25), r.GetString(26),
                    r.GetString(27), r.GetBoolean(28), false, true, false,
                    "none", false, null,
                    r.GetString(30), r.GetBoolean(31), PurePasteDatabase.NullableStr(r, 32),
                    r.GetInt32(33), r.GetString(34), PurePasteDatabase.NullableStr(r, 35), PurePasteDatabase.NullableStr(r, 36)),
                LocalSeq: r.GetInt64(29)), ct, parameters.ToArray());

            if (rawRows.Count == 0) return [];

            // 单次批量读取当前结果集的必选 Blob 聚合状态与未撤销 peer:* 目标，避免 3×N 按行相关子查询
            var placeholders = new string[rawRows.Count];
            var targetParams = new (string Name, object? Value)[rawRows.Count];
            for (var i = 0; i < rawRows.Count; i++)
            {
                placeholders[i] = $"$sk{i}";
                targetParams[i] = (placeholders[i], rawRows[i].BaseRow.SyncKey);
            }
            var inClause = string.Join(',', placeholders);
            var blobRows = await PurePasteDatabase.QueryListAsync(connection, null, $"""
                SELECT b.sync_key, MIN(b.local_available), MIN(sb.cloud_available)
                FROM sync_item_blobs b
                JOIN sync_blobs sb ON sb.blob_id = b.blob_id
                WHERE b.optional = 0
                  AND b.sync_key IN ({inClause})
                GROUP BY b.sync_key
                """,
                br => (SyncKey: br.GetString(0), LocalAvailable: br.GetInt32(1) != 0, CloudAvailable: br.GetInt32(2) != 0),
                ct, targetParams);

            var blobStateByKey = new Dictionary<string, (bool LocalAvailable, bool CloudAvailable)>(blobRows.Count, StringComparer.Ordinal);
            foreach (var br in blobRows)
                blobStateByKey[br.SyncKey] = (br.LocalAvailable, br.CloudAvailable);

            var targetRows = await PurePasteDatabase.QueryListAsync(connection, null, $"""
                SELECT t.sync_key, substr(t.target_id, 6) AS peer_id, t.confirmed_content, t.pushed_local_seq, t.last_error, t.updated_at
                FROM sync_item_targets t
                LEFT JOIN sync_removed_peers r ON r.device_id = substr(t.target_id, 6)
                WHERE t.target_id LIKE 'peer:%'
                  AND t.sync_key IN ({inClause})
                  AND (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
                """,
                tr => (SyncKey: tr.GetString(0), PeerId: tr.GetString(1), Confirmed: tr.GetString(2),
                    PushedSeq: tr.GetInt64(3), LastError: PurePasteDatabase.NullableStr(tr, 4), UpdatedAt: tr.GetString(5)),
                ct, targetParams);

            var peerTargetsByKey = new Dictionary<string, List<(string PeerId, string Confirmed, long PushedSeq, string? LastError, string UpdatedAt)>>(StringComparer.Ordinal);
            foreach (var tr in targetRows)
            {
                if (!peerTargetsByKey.TryGetValue(tr.SyncKey, out var list))
                    peerTargetsByKey[tr.SyncKey] = list = [];
                list.Add((tr.PeerId, tr.Confirmed, tr.PushedSeq, tr.LastError, tr.UpdatedAt));
            }

            var online = onlinePeerIds ?? new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var result = new List<ClipboardCardRow>(rawRows.Count);
            foreach (var (baseRow, localSeq) in rawRows)
            {
                var hasRequiredBlob = blobStateByKey.TryGetValue(baseRow.SyncKey, out var blobState);
                var blobLocalAvailable = !hasRequiredBlob || blobState.LocalAvailable;
                var blobCloudAvailable = hasRequiredBlob && blobState.CloudAvailable;

                peerTargetsByKey.TryGetValue(baseRow.SyncKey, out var allTargets);
                allTargets ??= [];

                string lanConfirmed;
                bool lanPushed;
                string? lanError = null;
                string? latestErrAt = null;

                // 远端未下载大文件仅检查当前在线对端是否持源，确保可点击下载态真实有效
                if (baseRow.SyncOrigin == "remote" && hasRequiredBlob && !blobLocalAvailable)
                {
                    var maxRank = 0;
                    foreach (var t in allTargets)
                    {
                        if (!online.Contains(t.PeerId)) continue;
                        var rank = t.Confirmed == "complete" ? 2 : t.Confirmed == "metadata" ? 1 : 0;
                        if (rank > maxRank) maxRank = rank;
                        if (!string.IsNullOrEmpty(t.LastError)
                            && (latestErrAt is null || string.CompareOrdinal(t.UpdatedAt, latestErrAt) > 0))
                        {
                            lanError = t.LastError;
                            latestErrAt = t.UpdatedAt;
                        }
                    }
                    lanConfirmed = maxRank == 2 ? "complete" : maxRank == 1 ? "metadata" : "none";
                    lanPushed = false;
                }
                else
                {
                    // 单条事实 ANY 聚合：任一未撤销对端已确认 complete 且追平 localSeq 即常绿，不受新上线设备补拉影响
                    var anyCompleteUpToDate = allTargets.Any(t => t.Confirmed == "complete" && t.PushedSeq >= localSeq);
                    if (anyCompleteUpToDate)
                    {
                        lanConfirmed = "complete";
                        lanPushed = true;
                    }
                    else
                    {
                        var maxRank = 0;
                        var anyPushed = false;
                        foreach (var t in allTargets)
                        {
                            var rank = t.Confirmed == "complete" ? 2 : t.Confirmed == "metadata" ? 1 : 0;
                            if (rank > maxRank) maxRank = rank;
                            if (t.PushedSeq >= localSeq) anyPushed = true;
                            if (online.Contains(t.PeerId)
                                && !string.IsNullOrEmpty(t.LastError)
                                && (latestErrAt is null || string.CompareOrdinal(t.UpdatedAt, latestErrAt) > 0))
                            {
                                lanError = t.LastError;
                                latestErrAt = t.UpdatedAt;
                            }
                        }
                        lanConfirmed = maxRank == 2 ? "complete" : maxRank == 1 ? "metadata" : "none";
                        lanPushed = anyPushed;
                    }
                }

                result.Add(baseRow with
                {
                    HasRequiredBlob = hasRequiredBlob,
                    BlobLocalAvailable = blobLocalAvailable,
                    BlobCloudAvailable = blobCloudAvailable,
                    LanConfirmedContent = lanConfirmed,
                    LanPushedUpToDate = lanPushed,
                    LanLastError = lanError,
                });
            }
            return result;
        }, ct);

    public Task<ClipboardDetailRow?> GetDetailAsync(string id, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null, """
            SELECT id, sync_key, kind, sub_kind, content, rich_content, note, remote_file_state, is_sensitive
            FROM clipboard_items WHERE id = $id
            """,
            r => new ClipboardDetailRow(
                r.GetString(0), r.GetString(1), r.GetString(2), PurePasteDatabase.NullableStr(r, 3), r.GetString(4),
                PurePasteDatabase.NullableStr(r, 5), PurePasteDatabase.NullableStr(r, 6), PurePasteDatabase.NullableStr(r, 7), r.GetBoolean(8)),
            ct, ("$id", id)), ct);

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
            r.GetString(0), r.GetString(1), r.GetString(2), PurePasteDatabase.NullableStr(r, 3),
            PurePasteDatabase.NullableInt(r, 4), PurePasteDatabase.NullableStr(r, 5), r.GetBoolean(6)),
        ct);

    public Task<StorageSnapshot> GetStorageSnapshotAsync(CancellationToken ct = default) =>
        _database.ReadAsync(async connection =>
        {
            var itemCount = await PurePasteDatabase.ScalarAsync<int>(connection, null, "SELECT COUNT(*) FROM clipboard_items", ct);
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
        await _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(
            c, tx, "UPDATE clipboard_items SET thumbnail_file = NULL WHERE thumbnail_file IS NOT NULL", ct), ct);
        return removed;
    }

    private Task<IReadOnlyList<T>> ReadListAsync<T>(string sql, Func<SqliteDataReader, T> map, CancellationToken ct) =>
        _database.ReadAsync<IReadOnlyList<T>>(async c => await PurePasteDatabase.QueryListAsync(c, null, sql, map, ct), ct);

    private static List<string> Tokenize(string? query) =>
        string.IsNullOrWhiteSpace(query)
            ? []
            : query.Normalize().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();

    private static string EscapeLike(string value) =>
        value.Replace("\\", "\\\\").Replace("%", "\\%").Replace("_", "\\_");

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
