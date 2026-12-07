using System.Globalization;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;

namespace PurePaste.Storage;

public sealed record DiskQuotaLease(
    string Id, long ReservedBytes, string Purpose, string CreatedAt, IReadOnlyList<string> OwnedPaths);

/// <summary>Protocol Suite v3 crash-safe pre-write reservation and quota/retention eviction manager.</summary>
public sealed class DiskQuotaLeaseManager
{
    private static readonly string[] ManagedFolders =
        ["content", "thumbnails", "received", "app-icons", "cloud-preview"];

    private readonly string _root;
    private readonly string _leaseRoot;
    private readonly PurePasteDatabase _database;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly SemaphoreSlim _evictGate = new(1, 1);
    private readonly object _scheduleLock = new();

    private CancellationToken _shutdownToken;
    private Action? _onEvicted;
    private CancellationTokenSource? _debounceCts;
    private CancellationTokenSource? _retentionSweepCts;
    private long? _cachedManagedBytes;
    private long _pendingAddedBytes;
    private bool _pendingForceMeasure;

    private long _quotaBytes;
    private double _triggerPercent;
    private double _targetPercent;
    private int _maxCount;
    private int _retentionValue;
    private string _retentionUnit;

    public DiskQuotaLeaseManager(string dataRoot, PurePasteDatabase database, RuntimeSettings settings)
    {
        _root = Path.GetFullPath(dataRoot);
        _leaseRoot = Path.Combine(_root, "quota-leases");
        Directory.CreateDirectory(_leaseRoot);
        _database = database;
        _retentionUnit = "永久";
        UpdatePolicy(settings);
    }

    public void UpdatePolicy(RuntimeSettings settings)
    {
        _quotaBytes = Math.Max(0, settings.LocalQuotaBytes);
        _triggerPercent = Math.Clamp(settings.QuotaTriggerPercent, 10, 100);
        _targetPercent = Math.Clamp(settings.QuotaTargetPercent, 5, Math.Max(5, _triggerPercent - 1));
        _maxCount = Math.Max(0, settings.MaxCount);
        _retentionValue = Math.Max(0, settings.RetentionValue);
        _retentionUnit = settings.RetentionUnit;
        ConfigureRetentionSweep();
    }

    /// <summary>绑定应用生命周期与淘汰后的列表刷新回调，并按保留策略启停内置低频过期巡检。</summary>
    public void BindLifecycle(CancellationToken shutdownToken, Action onEvicted)
    {
        lock (_scheduleLock)
        {
            _shutdownToken = shutdownToken;
            _onEvicted = onEvicted;
        }
        ConfigureRetentionSweep();
    }

    /// <summary>3 秒合并防抖：连续写入或远端同步落盘时合并为一次后台检查，避免高频小写入反复扫盘。</summary>
    public void ScheduleCleanup(long addedBytes = 0, bool forceMeasure = false)
    {
        CancellationTokenSource nextCts;
        CancellationToken shutdown;
        lock (_scheduleLock)
        {
            if (_shutdownToken.IsCancellationRequested) return;
            _pendingAddedBytes += Math.Max(0, addedBytes);
            _pendingForceMeasure = _pendingForceMeasure || forceMeasure;
            _debounceCts?.Cancel();
            _debounceCts?.Dispose();
            nextCts = CancellationTokenSource.CreateLinkedTokenSource(_shutdownToken);
            _debounceCts = nextCts;
            shutdown = _shutdownToken;
        }
        var token = nextCts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(3), token);
                bool shouldForce;
                Action? callback;
                lock (_scheduleLock)
                {
                    if (!ReferenceEquals(_debounceCts, nextCts)) return;
                    shouldForce = _pendingForceMeasure;
                    _pendingForceMeasure = false;
                    callback = _onEvicted;
                }
                var evicted = await EvictOverQuotaAsync(shutdown, includeOrphanScan: false, forceMeasure: shouldForce);
                if (evicted > 0) callback?.Invoke();
            }
            catch (OperationCanceledException) { }
            catch { }
        }, token);
    }

    private void ConfigureRetentionSweep()
    {
        CancellationTokenSource? nextCts = null;
        Action? callback;
        lock (_scheduleLock)
        {
            _retentionSweepCts?.Cancel();
            _retentionSweepCts?.Dispose();
            _retentionSweepCts = null;
            callback = _onEvicted;
            // 仅在设置了非永久保留时长且已绑定生命周期时运行内置 1 小时纯 SQL 过期检查；永久保留零空转
            if (_onEvicted is null || _shutdownToken.IsCancellationRequested
                || string.Equals(_retentionUnit, "永久", StringComparison.Ordinal) || _retentionValue <= 0)
            {
                return;
            }
            nextCts = CancellationTokenSource.CreateLinkedTokenSource(_shutdownToken);
            _retentionSweepCts = nextCts;
        }
        var token = nextCts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                while (!token.IsCancellationRequested)
                {
                    await Task.Delay(TimeSpan.FromHours(1), token);
                    var evicted = await EvictOverQuotaAsync(token, includeOrphanScan: false, forceMeasure: false);
                    if (evicted > 0) callback?.Invoke();
                }
            }
            catch (OperationCanceledException) { }
            catch { }
        }, token);
    }

    public async Task<DiskQuotaLease> ReserveAsync(
        string purpose, long bytes, IReadOnlyList<string> ownedPaths, CancellationToken ct)
    {
        if (bytes < 0) throw new ArgumentOutOfRangeException(nameof(bytes));
        var normalized = ownedPaths.Select(RequireOwnedPath).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
        await _gate.WaitAsync(ct);
        try
        {
            var leases = ReadAll();
            var reserved = leases.Sum(x => x.ReservedBytes);
            var available = new DriveInfo(Path.GetPathRoot(_root)!).AvailableFreeSpace;
            if (bytes > available - 32L * 1024 * 1024)
                throw new IOException("disk_space_exhausted");

            if (_quotaBytes > 0)
            {
                var used = MeasureManagedBytes(leases.SelectMany(x => x.OwnedPaths));
                if (used + reserved + bytes > _quotaBytes)
                    throw new IOException("quota_reservation_failed");
            }

            var lease = new DiskQuotaLease(
                Uuid7.NewString(), bytes, purpose, Rfc3339Milliseconds.Now(), normalized);
            Write(lease);
            return lease;
        }
        finally
        {
            _gate.Release();
        }
    }

    public async Task ReleaseAsync(string leaseId, bool _, CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try
        {
            var path = PathFor(leaseId);
            if (File.Exists(path)) File.Delete(path);
        }
        finally
        {
            _gate.Release();
        }
    }

    public async Task RollbackAsync(DiskQuotaLease lease, CancellationToken ct)
    {
        await _gate.WaitAsync(ct);
        try
        {
            var current = TryRead(lease.Id) ?? lease;
            foreach (var path in current.OwnedPaths.OrderByDescending(x => x.Length))
            {
                if (File.Exists(path)) File.Delete(path);
                else if (Directory.Exists(path)) Directory.Delete(path, true);
            }
            var file = PathFor(lease.Id);
            if (File.Exists(file)) File.Delete(file);
        }
        finally
        {
            _gate.Release();
        }
    }

    public async Task ReconcileAsync(CancellationToken ct)
    {
        foreach (var lease in ReadAll())
        {
            ct.ThrowIfCancellationRequested();
            var hasDurable = await _database.ReadAsync(c => HasDurableReferenceAsync(c, lease, ct), ct);
            if (hasDurable)
            {
                await ReleaseAsync(lease.Id, false, ct);
                continue;
            }
            var created = DateTimeOffset.ParseExact(
                lease.CreatedAt, Rfc3339Milliseconds.Format, CultureInfo.InvariantCulture);
            if (DateTimeOffset.UtcNow - created > TimeSpan.FromHours(24))
                await RollbackAsync(lease, ct);
        }
    }

    public long ActualManagedBytes()
    {
        var leases = ReadAll();
        var total = checked(MeasureManagedBytes(leases.SelectMany(x => x.OwnedPaths)) + leases.Sum(x => x.ReservedBytes));
        lock (_scheduleLock)
        {
            _cachedManagedBytes = total;
            _pendingAddedBytes = 0;
        }
        return total;
    }

    public async Task<int> EvictOverQuotaAsync(CancellationToken ct, bool includeOrphanScan = true, bool forceMeasure = true)
    {
        await _evictGate.WaitAsync(ct);
        try
        {
            var evicted = 0;
            if (includeOrphanScan)
                await CleanupOrphansAsync(ct);

            var cutoff = ComputeRetentionCutoff();
            if (cutoff is not null)
            {
                while (true)
                {
                    ct.ThrowIfCancellationRequested();
                    var expired = await ReadEvictionCandidateAsync(cutoff, ct);
                    if (expired is null) break;
                    await EvictCandidateAsync(expired, ct);
                    evicted++;
                }
            }

            if (_maxCount > 0)
            {
                var activeCount = await CountActiveItemsAsync(ct);
                while (activeCount > _maxCount)
                {
                    ct.ThrowIfCancellationRequested();
                    var candidate = await ReadEvictionCandidateAsync(null, ct);
                    if (candidate is null) break;
                    await EvictCandidateAsync(candidate, ct);
                    activeCount--;
                    evicted++;
                }
            }

            var updatedQuotaCache = false;
            if (_quotaBytes > 0)
            {
                var triggerBytes = (long)(_quotaBytes * (_triggerPercent / 100.0));
                var targetBytes = (long)(_quotaBytes * (_targetPercent / 100.0));
                bool shouldMeasure;
                lock (_scheduleLock)
                {
                    shouldMeasure = forceMeasure || includeOrphanScan
                        || _cachedManagedBytes is not { } cached
                        || cached + _pendingAddedBytes >= (long)(triggerBytes * 0.85);
                }
                if (shouldMeasure)
                {
                    var currentBytes = ActualManagedBytes();
                    updatedQuotaCache = true;
                    if (currentBytes > triggerBytes)
                    {
                        while (currentBytes > targetBytes)
                        {
                            ct.ThrowIfCancellationRequested();
                            var candidate = await ReadEvictionCandidateAsync(null, ct);
                            if (candidate is null) break;
                            var freed = await EvictCandidateAsync(candidate, ct);
                            currentBytes = Math.Max(0, currentBytes - freed);
                            evicted++;
                        }
                        lock (_scheduleLock)
                        {
                            _cachedManagedBytes = currentBytes;
                            _pendingAddedBytes = 0;
                        }
                    }
                }
            }

            if (evicted > 0)
            {
                if (!includeOrphanScan)
                    await CleanupOrphansAsync(ct);
                if (!updatedQuotaCache)
                {
                    lock (_scheduleLock) { _cachedManagedBytes = null; }
                }
            }

            return evicted;
        }
        finally
        {
            _evictGate.Release();
        }
    }

    private sealed record EvictionCandidate(string SyncKey, string Kind, string? Content, string? Thumbnail, IReadOnlyList<string> LocalPaths);

    private async Task<long> EvictCandidateAsync(EvictionCandidate candidate, CancellationToken ct)
    {
        await _database.WriteAsync(async (c, tx) =>
        {
            await using (var del = c.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM clipboard_items WHERE sync_key = $key";
                PurePasteDatabase.Add(del, "$key", candidate.SyncKey);
                await del.ExecuteNonQueryAsync(ct);
            }
            // 本地保留期/配额淘汰直接物理删 sync_items（不写墓碑、不发远端删除），级联清理 payloads/item_blobs/targets 与孤立 sync_blobs
            await using (var delSync = c.CreateCommand())
            {
                delSync.Transaction = tx;
                delSync.CommandText = "DELETE FROM sync_items WHERE sync_key = $key";
                PurePasteDatabase.Add(delSync, "$key", candidate.SyncKey);
                await delSync.ExecuteNonQueryAsync(ct);
            }
            await PurePasteDatabase.ExecuteAsync(
                c, tx,
                "DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id);",
                ct);
        }, ct);

        long freed = 0;
        var iconsPrefix = Path.GetFullPath(Path.Combine(_root, "app-icons")) + Path.DirectorySeparatorChar;
        if (!string.IsNullOrWhiteSpace(candidate.Thumbnail))
            freed += DeleteOwned(NormalizeManaged(candidate.Thumbnail));
        if (candidate.Kind == "image" && !string.IsNullOrWhiteSpace(candidate.Content))
            freed += DeleteOwned(NormalizeManaged(candidate.Content));
        foreach (var path in candidate.LocalPaths)
        {
            var full = Path.GetFullPath(path);
            // 保护共享来源应用图标目录，不因淘汰单条剪贴板记录误删其他条目共用的 app-icons
            if (full.StartsWith(iconsPrefix, StringComparison.OrdinalIgnoreCase)) continue;
            freed += DeleteOwned(full);
        }
        freed += DeleteOwned(Path.Combine(_root, "received", candidate.SyncKey));
        return freed;
    }

    private string? ComputeRetentionCutoff()
    {
        if (_retentionValue <= 0 || _retentionUnit == "永久") return null;
        var span = _retentionUnit switch
        {
            "小时" => TimeSpan.FromHours(_retentionValue),
            "天" => TimeSpan.FromDays(_retentionValue),
            "周" => TimeSpan.FromDays(_retentionValue * 7),
            "月" => TimeSpan.FromDays(_retentionValue * 30),
            _ => TimeSpan.Zero
        };
        if (span <= TimeSpan.Zero) return null;
        return DateTimeOffset.UtcNow.Subtract(span).ToString(Rfc3339Milliseconds.Format);
    }

    private Task<int> CountActiveItemsAsync(CancellationToken ct) => _database.ReadAsync(async c =>
    {
        await using var command = c.CreateCommand();
        command.CommandText = "SELECT COUNT(*) FROM clipboard_items";
        return Convert.ToInt32(await command.ExecuteScalarAsync(ct));
    }, ct);

    public DiskQuotaLease? TryRead(string? id)
    {
        if (string.IsNullOrWhiteSpace(id)) return null;
        var path = PathFor(id);
        if (!File.Exists(path)) return null;
        try { return JsonSerializer.Deserialize<DiskQuotaLease>(File.ReadAllText(path)); }
        catch { return null; }
    }

    private IReadOnlyList<DiskQuotaLease> ReadAll()
    {
        var result = new List<DiskQuotaLease>();
        foreach (var path in Directory.EnumerateFiles(_leaseRoot, "*.json"))
        {
            try
            {
                var lease = JsonSerializer.Deserialize<DiskQuotaLease>(File.ReadAllText(path));
                if (lease is not null) result.Add(lease);
            }
            catch { }
        }
        return result;
    }

    private void Write(DiskQuotaLease lease)
    {
        var destination = PathFor(lease.Id);
        var temp = destination + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(lease));
        File.Move(temp, destination, true);
    }

    private string PathFor(string id) => Path.Combine(_leaseRoot, id + ".json");

    private string RequireOwnedPath(string value)
    {
        var full = Path.GetFullPath(value);
        if (!full.StartsWith(_root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
            || full == _leaseRoot
            || full.StartsWith(_leaseRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("invalid_lease_path");
        return full;
    }

    private long MeasureManagedBytes(IEnumerable<string> excludedRoots)
    {
        var excluded = excludedRoots.Select(Path.GetFullPath).ToArray();
        long total = 0;
        foreach (var name in ManagedFolders)
        {
            var directory = Path.Combine(_root, name);
            if (!Directory.Exists(directory)) continue;
            foreach (var path in Directory.EnumerateFiles(directory, "*", SearchOption.AllDirectories))
            {
                var full = Path.GetFullPath(path);
                if (excluded.Any(root => full == root || full.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)))
                    continue;
                try { total = checked(total + new FileInfo(full).Length); }
                catch { }
            }
        }
        return total;
    }

    private Task<EvictionCandidate?> ReadEvictionCandidateAsync(string? olderThanCutoff, CancellationToken ct) =>
        _database.ReadAsync(async c =>
        {
            await using var command = c.CreateCommand();
            var cutoffClause = olderThanCutoff is null ? string.Empty : "AND i.updated_at < $cutoff";
            command.CommandText = $"""
                SELECT i.sync_key, i.kind, i.content, i.thumbnail_file
                FROM clipboard_items i
                LEFT JOIN sync_items si ON si.sync_key = i.sync_key
                WHERE i.is_pinned = 0 AND i.is_favorite = 0
                  {cutoffClause}
                  AND (si.sync_key IS NULL OR si.local_state = 'managed')
                  AND (si.sync_key IS NULL OR si.prep_state = 'failed' OR i.updated_at < $grace OR EXISTS(
                      SELECT 1 FROM sync_item_targets t WHERE t.sync_key = i.sync_key AND t.confirmed_content <> 'none'
                  ))
                ORDER BY i.updated_at ASC, i.id ASC LIMIT 1;
                """;
            PurePasteDatabase.Add(command, "$grace", DateTimeOffset.UtcNow.AddHours(-24).ToString(Rfc3339Milliseconds.Format));
            if (olderThanCutoff is not null) PurePasteDatabase.Add(command, "$cutoff", olderThanCutoff);

            string key, kind;
            string? content, thumbnail;
            await using (var reader = await command.ExecuteReaderAsync(ct))
            {
                if (!await reader.ReadAsync(ct)) return null;
                key = reader.GetString(0);
                kind = reader.GetString(1);
                content = reader.IsDBNull(2) ? null : reader.GetString(2);
                thumbnail = reader.IsDBNull(3) ? null : reader.GetString(3);
            }
            var paths = new List<string>();
            await using (var blobs = c.CreateCommand())
            {
                blobs.CommandText = "SELECT local_path FROM sync_item_blobs WHERE sync_key = $key AND optional = 0 AND local_path IS NOT NULL";
                PurePasteDatabase.Add(blobs, "$key", key);
                await using var r = await blobs.ExecuteReaderAsync(ct);
                while (await r.ReadAsync(ct)) paths.Add(r.GetString(0));
            }
            return new EvictionCandidate(key, kind, content, thumbnail, paths);
        }, ct);

    private long DeleteOwned(string path)
    {
        var full = Path.GetFullPath(path);
        if (!full.StartsWith(_root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
            || full.StartsWith(_leaseRoot + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            return 0;
        try
        {
            if (File.Exists(full))
            {
                var length = new FileInfo(full).Length;
                File.Delete(full);
                return length;
            }
            if (Directory.Exists(full))
            {
                var size = Directory.EnumerateFiles(full, "*", SearchOption.AllDirectories)
                    .Sum(f => { try { return new FileInfo(f).Length; } catch { return 0L; } });
                Directory.Delete(full, true);
                return size;
            }
        }
        catch { }
        return 0;
    }

    private async Task CleanupOrphansAsync(CancellationToken ct)
    {
        var activeLeases = ReadAll().SelectMany(x => x.OwnedPaths).Select(Path.GetFullPath).ToArray();
        bool Leased(string path)
        {
            var full = Path.GetFullPath(path);
            return activeLeases.Any(root => full == root || full.StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase));
        }

        var content = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var thumbnails = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var syncKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        await _database.ReadAsync(async c =>
        {
            await using var items = c.CreateCommand();
            items.CommandText = "SELECT sync_key, kind, content, thumbnail_file FROM clipboard_items";
            await using var rows = await items.ExecuteReaderAsync(ct);
            while (await rows.ReadAsync(ct))
            {
                syncKeys.Add(rows.GetString(0));
                if (rows.GetString(1) == "image" && !rows.IsDBNull(2)) content.Add(NormalizeManaged(rows.GetString(2)));
                if (!rows.IsDBNull(3)) thumbnails.Add(NormalizeManaged(rows.GetString(3)));
            }
            await using var blobCmd = c.CreateCommand();
            blobCmd.CommandText = "SELECT local_path FROM sync_item_blobs WHERE local_path IS NOT NULL";
            await using var blobRows = await blobCmd.ExecuteReaderAsync(ct);
            while (await blobRows.ReadAsync(ct))
                content.Add(NormalizeManaged(blobRows.GetString(0)));
            return true;
        }, ct);

        CleanFiles("content", path => content.Contains(Path.GetFullPath(path)), Leased);
        CleanFiles("thumbnails", path => thumbnails.Contains(Path.GetFullPath(path)), Leased);
        CleanDirectories("received", path => syncKeys.Contains(Path.GetFileName(path)), Leased);
    }

    private string NormalizeManaged(string value)
    {
        var path = Path.IsPathRooted(value) ? value : Path.Combine(_root, value);
        return Path.GetFullPath(path);
    }

    private async Task<bool> HasDurableReferenceAsync(SqliteConnection c, DiskQuotaLease lease, CancellationToken ct)
    {
        var owned = lease.OwnedPaths.Select(Path.GetFullPath).ToHashSet(StringComparer.OrdinalIgnoreCase);
        await using var command = c.CreateCommand();
        command.CommandText = "SELECT kind, content, thumbnail_file FROM clipboard_items WHERE kind = 'image' OR thumbnail_file IS NOT NULL";
        await using var rows = await command.ExecuteReaderAsync(ct);
        while (await rows.ReadAsync(ct))
        {
            if (rows.GetString(0) == "image" && !rows.IsDBNull(1) && owned.Contains(NormalizeManaged(rows.GetString(1)))) return true;
            if (!rows.IsDBNull(2) && owned.Contains(NormalizeManaged(rows.GetString(2)))) return true;
        }
        await using var blobCmd = c.CreateCommand();
        blobCmd.CommandText = "SELECT local_path FROM sync_item_blobs WHERE local_path IS NOT NULL";
        await using var blobRows = await blobCmd.ExecuteReaderAsync(ct);
        while (await blobRows.ReadAsync(ct))
        {
            if (owned.Contains(NormalizeManaged(blobRows.GetString(0)))) return true;
        }
        return false;
    }

    private void CleanFiles(string relative, Func<string, bool> keep, Func<string, bool> leased)
    {
        var root = Path.Combine(_root, relative);
        if (!Directory.Exists(root)) return;
        foreach (var path in Directory.EnumerateFiles(root, "*", SearchOption.TopDirectoryOnly))
            if (!keep(path) && !leased(path)) DeleteOwned(path);
    }

    private void CleanDirectories(string relative, Func<string, bool> keep, Func<string, bool> leased)
    {
        var root = Path.Combine(_root, relative);
        if (!Directory.Exists(root)) return;
        foreach (var path in Directory.EnumerateDirectories(root, "*", SearchOption.TopDirectoryOnly))
            if (!keep(path) && !leased(path)) DeleteOwned(path);
    }
}
