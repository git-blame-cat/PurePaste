using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;

namespace PurePaste.Storage;

public sealed record DiskQuotaLease(string Id,long ReservedBytes,string Purpose,string CreatedAt,IReadOnlyList<string> OwnedPaths);

/// <summary>Crash-safe pre-write reservation. Lease metadata contains no key material and only task-owned paths.</summary>
public sealed class DiskQuotaLeaseManager
{
    private readonly string _root,_leaseRoot,_connectionString;private readonly long _quota;private readonly SemaphoreSlim _gate=new(1,1);
    public DiskQuotaLeaseManager(string dataRoot,PurePasteDatabase database,long quotaBytes){_root=Path.GetFullPath(dataRoot);_leaseRoot=Path.Combine(_root,"quota-leases");Directory.CreateDirectory(_leaseRoot);_connectionString=database.ConnectionString;_quota=Math.Max(64L*1024*1024,quotaBytes);}

    public async Task<DiskQuotaLease> ReserveAsync(string purpose,long bytes,IReadOnlyList<string> ownedPaths,CancellationToken ct)
    {
        if(bytes<0)throw new ArgumentOutOfRangeException(nameof(bytes));var normalized=ownedPaths.Select(RequireOwnedPath).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();await _gate.WaitAsync(ct);try{var leases=ReadAll();var reserved=leases.Sum(x=>x.ReservedBytes);var used=MeasureManagedBytes(leases.SelectMany(x=>x.OwnedPaths));var available=new DriveInfo(Path.GetPathRoot(_root)!).AvailableFreeSpace;if(bytes>available-32L*1024*1024||used+reserved+bytes>_quota)throw new IOException("quota_reservation_failed");var lease=new DiskQuotaLease(Uuid7.NewString(),bytes,purpose,Rfc3339Milliseconds.Now(),normalized);Write(lease);return lease;}finally{_gate.Release();}
    }

    public async Task ReleaseAsync(string leaseId,bool clearTransferReference,CancellationToken ct)
    {
        await _gate.WaitAsync(ct);try{if(clearTransferReference){await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE sync_blob_transfers SET quota_lease_id=NULL WHERE quota_lease_id=$id";command.Parameters.AddWithValue("$id",leaseId);await command.ExecuteNonQueryAsync(ct);}var path=PathFor(leaseId);if(File.Exists(path))File.Delete(path);}finally{_gate.Release();}
    }

    public async Task RollbackAsync(DiskQuotaLease lease,CancellationToken ct)
    {
        await _gate.WaitAsync(ct);try{var current=TryRead(lease.Id)??lease;foreach(var path in current.OwnedPaths.OrderByDescending(x=>x.Length)){if(File.Exists(path))File.Delete(path);else if(Directory.Exists(path))Directory.Delete(path,true);}var file=PathFor(lease.Id);if(File.Exists(file))File.Delete(file);}finally{_gate.Release();}
    }

    public async Task AddOwnedPathsAsync(string leaseId,IReadOnlyList<string> paths,CancellationToken ct)
    {
        await _gate.WaitAsync(ct);try{var current=TryRead(leaseId)??throw new InvalidOperationException("quota_lease_missing");var merged=current.OwnedPaths.Concat(paths.Select(RequireOwnedPath)).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();Write(current with{OwnedPaths=merged});}finally{_gate.Release();}
    }

    public async Task ReconcileAsync(CancellationToken ct)
    {
        foreach(var lease in ReadAll()){ct.ThrowIfCancellationRequested();await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT COUNT(*) FROM sync_blob_transfers WHERE quota_lease_id=$id";command.Parameters.AddWithValue("$id",lease.Id);if(Convert.ToInt64(await command.ExecuteScalarAsync(ct))>0)continue;if(await HasDurableReferenceAsync(c,lease,ct)){await ReleaseAsync(lease.Id,false,ct);continue;}var created=DateTimeOffset.ParseExact(lease.CreatedAt,Rfc3339Milliseconds.Format,System.Globalization.CultureInfo.InvariantCulture);if(DateTimeOffset.UtcNow-created>TimeSpan.FromHours(24))await RollbackAsync(lease,ct);}
    }

    public long ActualManagedBytes(){var leases=ReadAll();return checked(MeasureManagedBytes(leases.SelectMany(x=>x.OwnedPaths))+leases.Sum(x=>x.ReservedBytes));}

    public async Task<int> EvictOverQuotaAsync(CancellationToken ct)
    {
        var evicted=0;await CleanupOrphansAsync(ct);while(ActualManagedBytes()>_quota)
        {
            ct.ThrowIfCancellationRequested();var candidate=await ReadEvictionCandidateAsync(ct);if(candidate is null)break;foreach(var transfer in candidate.Transfers)if(TryRead(transfer.LeaseId) is{} lease)await ReleaseAsync(lease.Id,false,ct);await MarkDeletedAndPruneRowsAsync(candidate,ct);DeleteCandidateResources(candidate);evicted++;
        }
        return evicted;
    }

    public DiskQuotaLease? TryRead(string? id){if(string.IsNullOrWhiteSpace(id))return null;var path=PathFor(id);if(!File.Exists(path))return null;try{return JsonSerializer.Deserialize<DiskQuotaLease>(File.ReadAllText(path));}catch{return null;}}
    private IReadOnlyList<DiskQuotaLease> ReadAll(){var result=new List<DiskQuotaLease>();foreach(var path in Directory.EnumerateFiles(_leaseRoot,"*.json"))try{var lease=JsonSerializer.Deserialize<DiskQuotaLease>(File.ReadAllText(path));if(lease is not null)result.Add(lease);}catch{}return result;}
    private void Write(DiskQuotaLease lease){var destination=PathFor(lease.Id);var temp=destination+".tmp";File.WriteAllText(temp,JsonSerializer.Serialize(lease));File.Move(temp,destination,true);}
    private string PathFor(string id)=>Path.Combine(_leaseRoot,id+".json");
    private string RequireOwnedPath(string value){var full=Path.GetFullPath(value);if(!full.StartsWith(_root+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase)||full==_leaseRoot||full.StartsWith(_leaseRoot+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("invalid_lease_path");return full;}

    private sealed record TransferResource(string TransferId,string? Snapshot,string? LeaseId);
    private sealed record EvictionCandidate(string SyncKey,string Kind,string? Content,string? Thumbnail,string? BlobId,IReadOnlyList<TransferResource> Transfers);
    private long MeasureManagedBytes(IEnumerable<string> excludedRoots)
    {
        var excluded=excludedRoots.Select(Path.GetFullPath).ToArray();long total=0;foreach(var name in new[]{"content","thumbnails","blob-snapshots","blob-transfers","blobs","received","app-icons"}){var directory=Path.Combine(_root,name);if(!Directory.Exists(directory))continue;foreach(var path in Directory.EnumerateFiles(directory,"*",SearchOption.AllDirectories)){var full=Path.GetFullPath(path);if(excluded.Any(root=>full==root||full.StartsWith(root+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase)))continue;try{total=checked(total+new FileInfo(full).Length);}catch(IOException){}catch(UnauthorizedAccessException){}}}return total;
    }

    private async Task<EvictionCandidate?> ReadEvictionCandidateAsync(CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="""
          SELECT sync_key,kind,content,thumbnail_file,blob_id FROM clipboard_items i
          WHERE deleted_at IS NULL AND is_pinned=0 AND is_favorite=0
            AND NOT (created_at >= $grace AND (
              EXISTS(SELECT 1 FROM sync_outbox o JOIN sync_outbox_deliveries d ON d.outbox_id=o.id WHERE o.sync_key=i.sync_key AND d.state IN ('pending','in_flight')) OR
              EXISTS(SELECT 1 FROM sync_blob_transfers b WHERE b.sync_key=i.sync_key AND b.state IN ('pending','running','paused'))))
          ORDER BY updated_at,id LIMIT 1;
          """;command.Parameters.AddWithValue("$grace",DateTimeOffset.UtcNow.AddHours(-24).ToString(Rfc3339Milliseconds.Format));await using var reader=await command.ExecuteReaderAsync(ct);if(!await reader.ReadAsync(ct))return null;var key=reader.GetString(0);var kind=reader.GetString(1);var content=reader.IsDBNull(2)?null:reader.GetString(2);var thumbnail=reader.IsDBNull(3)?null:reader.GetString(3);var blob=reader.IsDBNull(4)?null:reader.GetString(4);await reader.DisposeAsync();await using var transfers=c.CreateCommand();transfers.CommandText="SELECT transfer_id,snapshot_file,quota_lease_id FROM sync_blob_transfers WHERE sync_key=$key";transfers.Parameters.AddWithValue("$key",key);var values=new List<TransferResource>();await using var rows=await transfers.ExecuteReaderAsync(ct);while(await rows.ReadAsync(ct))values.Add(new(rows.GetString(0),rows.IsDBNull(1)?null:rows.GetString(1),rows.IsDBNull(2)?null:rows.GetString(2)));return new(key,kind,content,thumbnail,blob,values);
    }

    private async Task MarkDeletedAndPruneRowsAsync(EvictionCandidate candidate,CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);await using(var item=c.CreateCommand()){item.Transaction=(SqliteTransaction)tx;item.CommandText="UPDATE clipboard_items SET deleted_at=$now,meta_updated_at=$now,remote_file_state=CASE WHEN blob_id IS NULL THEN remote_file_state ELSE 'failed' END WHERE sync_key=$key AND deleted_at IS NULL";item.Parameters.AddWithValue("$now",Rfc3339Milliseconds.Now());item.Parameters.AddWithValue("$key",candidate.SyncKey);await item.ExecuteNonQueryAsync(ct);}await using(var transfers=c.CreateCommand()){transfers.Transaction=(SqliteTransaction)tx;transfers.CommandText="DELETE FROM sync_blob_transfers WHERE sync_key=$key";transfers.Parameters.AddWithValue("$key",candidate.SyncKey);await transfers.ExecuteNonQueryAsync(ct);}await tx.CommitAsync(ct);
    }

    private void DeleteCandidateResources(EvictionCandidate candidate)
    {
        DeleteRelativeIfUnreferenced(candidate.Thumbnail,candidate.SyncKey,"thumbnail_file");if(candidate.Kind=="image")DeleteRelativeIfUnreferenced(candidate.Content,candidate.SyncKey,"content");DeleteOwned(Path.Combine(_root,"received",candidate.SyncKey));var snapshots=Path.Combine(_root,"blob-snapshots");if(Directory.Exists(snapshots))foreach(var snapshot in Directory.EnumerateFiles(snapshots,candidate.SyncKey+".*",SearchOption.TopDirectoryOnly))DeleteOwned(snapshot);foreach(var transfer in candidate.Transfers){DeleteOwned(Path.Combine(_root,"blob-transfers",transfer.TransferId));if(transfer.Snapshot is not null&&IsPathUnreferenced(transfer.Snapshot,candidate.SyncKey,"snapshot_file"))DeleteOwned(transfer.Snapshot);}if(candidate.BlobId is not null&&IsBlobUnreferenced(candidate.BlobId,candidate.SyncKey))DeleteOwned(Path.Combine(_root,"blobs",candidate.BlobId));
    }

    private void DeleteRelativeIfUnreferenced(string? value,string key,string column){if(string.IsNullOrWhiteSpace(value)||!IsPathUnreferenced(value,key,column))return;var path=Path.IsPathRooted(value)?value:Path.Combine(_root,value);DeleteOwned(path);}
    private bool IsPathUnreferenced(string value,string key,string column){if(column is not("content" or "thumbnail_file" or "snapshot_file"))return false;using var c=new SqliteConnection(_connectionString);c.Open();using var command=c.CreateCommand();command.CommandText=column=="snapshot_file"?"SELECT COUNT(*) FROM sync_blob_transfers WHERE snapshot_file=$value AND sync_key<>$key":"SELECT COUNT(*) FROM clipboard_items WHERE "+column+"=$value AND sync_key<>$key AND deleted_at IS NULL";command.Parameters.AddWithValue("$value",value);command.Parameters.AddWithValue("$key",key);return Convert.ToInt64(command.ExecuteScalar())==0;}
    private bool IsBlobUnreferenced(string blobId,string key){using var c=new SqliteConnection(_connectionString);c.Open();using var command=c.CreateCommand();command.CommandText="SELECT (SELECT COUNT(*) FROM clipboard_items WHERE blob_id=$blob AND sync_key<>$key AND deleted_at IS NULL)+(SELECT COUNT(*) FROM sync_blob_transfers WHERE blob_id=$blob AND sync_key<>$key)";command.Parameters.AddWithValue("$blob",blobId);command.Parameters.AddWithValue("$key",key);return Convert.ToInt64(command.ExecuteScalar())==0;}
    private void DeleteOwned(string path){var full=Path.GetFullPath(path);if(!full.StartsWith(_root+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase)||full.StartsWith(_leaseRoot+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))return;try{if(File.Exists(full))File.Delete(full);else if(Directory.Exists(full))Directory.Delete(full,true);}catch(IOException){}catch(UnauthorizedAccessException){}}
    private async Task CleanupOrphansAsync(CancellationToken ct)
    {
        var activeLeases=ReadAll().SelectMany(x=>x.OwnedPaths).Select(Path.GetFullPath).ToArray();bool Leased(string path){var full=Path.GetFullPath(path);return activeLeases.Any(root=>full==root||full.StartsWith(root+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase));}
        var transferIds=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var blobIds=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var snapshots=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var content=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var thumbnails=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var syncKeys=new HashSet<string>(StringComparer.OrdinalIgnoreCase);var iconHashes=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        await using(var c=new SqliteConnection(_connectionString)){await c.OpenAsync(ct);await using(var items=c.CreateCommand()){items.CommandText="SELECT sync_key,kind,content,thumbnail_file,blob_id FROM clipboard_items WHERE deleted_at IS NULL";await using var rows=await items.ExecuteReaderAsync(ct);while(await rows.ReadAsync(ct)){syncKeys.Add(rows.GetString(0));if(rows.GetString(1)=="image"&&!rows.IsDBNull(2))content.Add(NormalizeManaged(rows.GetString(2)));if(!rows.IsDBNull(3))thumbnails.Add(NormalizeManaged(rows.GetString(3)));if(!rows.IsDBNull(4))blobIds.Add(rows.GetString(4));}}await using(var transfers=c.CreateCommand()){transfers.CommandText="SELECT transfer_id,blob_id,snapshot_file FROM sync_blob_transfers";await using var rows=await transfers.ExecuteReaderAsync(ct);while(await rows.ReadAsync(ct)){transferIds.Add(rows.GetString(0));blobIds.Add(rows.GetString(1));if(!rows.IsDBNull(2))snapshots.Add(NormalizeManaged(rows.GetString(2)));}}await using(var icons=c.CreateCommand()){icons.CommandText="SELECT icon_hash FROM clipboard_apps WHERE icon_hash IS NOT NULL";await using var rows=await icons.ExecuteReaderAsync(ct);while(await rows.ReadAsync(ct))iconHashes.Add(rows.GetString(0));}}
        CleanFiles("content",path=>content.Contains(Path.GetFullPath(path)),Leased);CleanFiles("thumbnails",path=>thumbnails.Contains(Path.GetFullPath(path)),Leased);CleanFiles("blob-snapshots",path=>snapshots.Contains(Path.GetFullPath(path)),Leased);CleanDirectories("blob-transfers",path=>transferIds.Contains(Path.GetFileName(path)),Leased);CleanDirectories("blobs",path=>blobIds.Contains(Path.GetFileName(path)),Leased);CleanDirectories("received",path=>syncKeys.Contains(Path.GetFileName(path)),Leased);
        var iconRoot=Path.Combine(_root,"app-icons");if(Directory.Exists(iconRoot))foreach(var path in Directory.EnumerateFiles(iconRoot,"*",SearchOption.TopDirectoryOnly)){ct.ThrowIfCancellationRequested();var stem=Path.GetFileNameWithoutExtension(path);if(stem.Length==64&&stem.All(c=>c is >= '0' and <= '9' or >= 'a' and <= 'f')&&!iconHashes.Contains(stem)&&!Leased(path))DeleteOwned(path);}
        foreach(var root in new[]{"content","thumbnails","blob-snapshots","blob-transfers","blobs","received","app-icons"}.Select(x=>Path.Combine(_root,x)).Where(Directory.Exists))foreach(var temp in Directory.EnumerateFiles(root,"*.tmp",SearchOption.AllDirectories)){ct.ThrowIfCancellationRequested();try{if(!Leased(temp)&&DateTime.UtcNow-File.GetLastWriteTimeUtc(temp)>TimeSpan.FromHours(24))DeleteOwned(temp);}catch(IOException){}}
    }
    private string NormalizeManaged(string value){var path=Path.IsPathRooted(value)?value:Path.Combine(_root,value);return Path.GetFullPath(path);}
    private async Task<bool> HasDurableReferenceAsync(SqliteConnection c,DiskQuotaLease lease,CancellationToken ct)
    {
        var owned=lease.OwnedPaths.Select(Path.GetFullPath).ToHashSet(StringComparer.OrdinalIgnoreCase);await using var command=c.CreateCommand();command.CommandText="SELECT kind,content,thumbnail_file FROM clipboard_items WHERE deleted_at IS NULL AND (kind='image' OR thumbnail_file IS NOT NULL)";await using var rows=await command.ExecuteReaderAsync(ct);while(await rows.ReadAsync(ct)){if(rows.GetString(0)=="image"&&!rows.IsDBNull(1)&&owned.Contains(NormalizeManaged(rows.GetString(1))))return true;if(!rows.IsDBNull(2)&&owned.Contains(NormalizeManaged(rows.GetString(2))))return true;}return false;
    }
    private void CleanFiles(string relative,Func<string,bool> keep,Func<string,bool> leased){var root=Path.Combine(_root,relative);if(!Directory.Exists(root))return;foreach(var path in Directory.EnumerateFiles(root,"*",SearchOption.TopDirectoryOnly))if(!keep(path)&&!leased(path))DeleteOwned(path);}
    private void CleanDirectories(string relative,Func<string,bool> keep,Func<string,bool> leased){var root=Path.Combine(_root,relative);if(!Directory.Exists(root))return;foreach(var path in Directory.EnumerateDirectories(root,"*",SearchOption.TopDirectoryOnly))if(!keep(path)&&!leased(path))DeleteOwned(path);}
}
