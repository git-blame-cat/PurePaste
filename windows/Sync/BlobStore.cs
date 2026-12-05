using System.Collections.Concurrent;
using System.IO.Compression;
using System.IO;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record BlobChunkManifest(int Index,long Length,string Sha256);
public sealed record BlobCompleteRequest(int ProtocolVersion,string SpaceId,long KeyEpoch,int ChunkCount,IReadOnlyList<BlobChunkManifest> Chunks,long CiphertextTotalBytes);
public sealed record StoredBlobHead(bool Exists,bool Frozen,string Ranges,long Total,int Count,string? ManifestHash,long KeyEpoch);

public sealed class BlobStore
{
    public const int ChunkPlaintextBytes=4*1024*1024;
    private readonly string _root,_connectionString;private readonly DiskQuotaLeaseManager _quota;private readonly ConcurrentDictionary<string,SemaphoreSlim> _blobGates=new(StringComparer.Ordinal);
    public BlobStore(string dataRoot,PurePasteDatabase database,DiskQuotaLeaseManager quota){_root=Path.Combine(dataRoot,"blobs");_connectionString=database.ConnectionString;_quota=quota;Directory.CreateDirectory(_root);}

    public async Task PutChunkAsync(string spaceId,long keyEpoch,string blobId,int index,int count,long expectedLength,string expectedHash,Stream body,CancellationToken ct)
    {
        Validate(blobId,index,count);ValidateHash(expectedHash);if(expectedLength is < 30 or > ChunkPlaintextBytes+30)throw new InvalidDataException("invalid_chunk_length");
        var dir=DirectoryFor(blobId);await EnsureInboundLeaseAsync(spaceId,keyEpoch,blobId,count,dir,ct);Directory.CreateDirectory(dir);if(File.Exists(Path.Combine(dir,"frozen.json")))throw new InvalidOperationException("blob_frozen");
        var target=Path.Combine(dir,index+".chunk");var metadata=target+".json";
        if(File.Exists(target)&&File.Exists(metadata))
        {
            var current=JsonSerializer.Deserialize<BlobChunkManifest>(await File.ReadAllTextAsync(metadata,ct));
            if(current?.Length==expectedLength&&current.Sha256==expectedHash)return;throw new InvalidOperationException("chunk_conflict");
        }
        var temp=target+"."+Guid.NewGuid().ToString("N")+".tmp";long length=0;using var hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);using var linked=CancellationTokenSource.CreateLinkedTokenSource(ct);var activity=new ActivityClock();var monitor=MonitorActivityAsync(activity,linked);
        try{await using(var output=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None,81920,FileOptions.Asynchronous))
        {
            var buffer=new byte[81920];while(true){var read=await body.ReadAsync(buffer,linked.Token);if(read==0)break;activity.Touch();length+=read;if(length>expectedLength){output.Close();File.Delete(temp);throw new InvalidDataException("chunk_too_large");}hash.AppendData(buffer,0,read);await output.WriteAsync(buffer.AsMemory(0,read),linked.Token);activity.Touch();}
        }}catch{if(File.Exists(temp))File.Delete(temp);throw;}finally{linked.Cancel();await monitor;}
        var actual=Convert.ToHexStringLower(hash.GetHashAndReset());if(length!=expectedLength||actual!=expectedHash){File.Delete(temp);throw new InvalidDataException("chunk_digest_mismatch");}
        File.Move(temp,target,true);var metaTemp=metadata+".tmp";await File.WriteAllTextAsync(metaTemp,JsonSerializer.Serialize(new BlobChunkManifest(index,length,actual)),ct);File.Move(metaTemp,metadata,true);
    }

    public async Task<StoredBlobHead> HeadAsync(string spaceId,long keyEpoch,string blobId,CancellationToken ct)
    {
        ValidateBlobId(blobId);var dir=DirectoryFor(blobId);if(!Directory.Exists(dir))return new(false,false,"",0,0,null,keyEpoch);
        await using var connection=new SqliteConnection(_connectionString);await connection.OpenAsync(ct);await using var command=connection.CreateCommand();command.CommandText="SELECT chunk_count FROM sync_blob_transfers WHERE space_id=$space AND key_epoch=$epoch AND blob_id=$blob ORDER BY updated_at DESC LIMIT 1";command.Parameters.AddWithValue("$space",spaceId);command.Parameters.AddWithValue("$epoch",keyEpoch);command.Parameters.AddWithValue("$blob",blobId);var storedCount=await command.ExecuteScalarAsync(ct);if(storedCount is null)return new(false,false,"",0,0,null,keyEpoch);var count=Convert.ToInt32(storedCount);
        var frozen=Path.Combine(dir,"frozen.json");if(File.Exists(frozen)){var m=JsonSerializer.Deserialize<FrozenManifest>(await File.ReadAllTextAsync(frozen,ct))??throw new InvalidDataException("invalid_blob_manifest");if(m.Chunks.Count!=count)throw new InvalidDataException("chunk_count_mismatch");return new(true,true,CompressRanges(m.Chunks.Select(c=>c.Index)),m.Total,count,m.Hash,keyEpoch);}
        var chunks=Directory.EnumerateFiles(dir,"*.chunk.json").Select(path=>JsonSerializer.Deserialize<BlobChunkManifest>(File.ReadAllText(path))).Where(value=>value is not null).Cast<BlobChunkManifest>().ToArray();return new(true,false,CompressRanges(chunks.Select(c=>c.Index)),chunks.Sum(c=>c.Length),count,null,keyEpoch);
    }

    public (FileStream Stream,BlobChunkManifest Manifest) OpenChunk(string blobId,int index){ValidateBlobId(blobId);var path=Path.Combine(DirectoryFor(blobId),index+".chunk");var metadata=JsonSerializer.Deserialize<BlobChunkManifest>(File.ReadAllText(path+".json"))??throw new InvalidDataException("invalid_blob_manifest");if(metadata.Index!=index||metadata.Length!=new FileInfo(path).Length){throw new InvalidDataException("invalid_blob_manifest");}ValidateHash(metadata.Sha256);return(new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read,81920,FileOptions.Asynchronous),metadata);}

    public async Task CompleteAsync(string authenticatedSpaceId,long authenticatedKeyEpoch,string blobId,BlobCompleteRequest request,CancellationToken ct)
    {
        ValidateBlobId(blobId);if(request.ProtocolVersion!=2||request.SpaceId!=authenticatedSpaceId||request.KeyEpoch!=authenticatedKeyEpoch||request.ChunkCount<1||request.ChunkCount!=request.Chunks.Count||request.Chunks.Select(x=>x.Index).Order().Where((x,i)=>x!=i).Any())throw new InvalidDataException("invalid_manifest");
        var dir=DirectoryFor(blobId);Directory.CreateDirectory(dir);long total=0;foreach(var expected in request.Chunks.OrderBy(x=>x.Index))
        {
            ValidateHash(expected.Sha256);if(expected.Length<30)throw new InvalidDataException("invalid_manifest");
            var path=Path.Combine(dir,expected.Index+".chunk");if(!File.Exists(path)||new FileInfo(path).Length!=expected.Length)throw new InvalidDataException("missing_chunk");
            await using var stream=File.OpenRead(path);var hash=Convert.ToHexStringLower(await SHA256.HashDataAsync(stream,ct));if(hash!=expected.Sha256)throw new InvalidDataException("chunk_digest_mismatch");total+=expected.Length;
        }
        if(total!=request.CiphertextTotalBytes)throw new InvalidDataException("ciphertext_length_mismatch");
        var canonical=JsonSerializer.SerializeToUtf8Bytes(request.Chunks.OrderBy(x=>x.Index));var manifestHash=Convert.ToHexStringLower(SHA256.HashData(canonical));
        var destination=Path.Combine(dir,"frozen.json");if(File.Exists(destination)){var existing=JsonSerializer.Deserialize<FrozenManifest>(await File.ReadAllTextAsync(destination,ct));if(existing?.Hash==manifestHash&&existing.Total==total)return;throw new InvalidOperationException("blob_frozen");}var temp=destination+".tmp";await File.WriteAllTextAsync(temp,JsonSerializer.Serialize(new FrozenManifest(manifestHash,total,request.Chunks.OrderBy(x=>x.Index).ToArray())),ct);File.Move(temp,destination,false);
    }

    private async Task EnsureInboundLeaseAsync(string spaceId,long keyEpoch,string blobId,int count,string directory,CancellationToken ct)
    {
        var gate=_blobGates.GetOrAdd(spaceId+":"+blobId,_=>new SemaphoreSlim(1,1));await gate.WaitAsync(ct);try
        {
            await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var read=c.CreateCommand();read.CommandText="SELECT transfer_id,quota_lease_id,plaintext_bytes,ciphertext_bytes,chunk_count FROM sync_blob_transfers WHERE space_id=$space AND key_epoch=$epoch AND blob_id=$blob AND direction='download' AND state IN ('pending','running','paused') ORDER BY updated_at DESC LIMIT 1";read.Parameters.AddWithValue("$space",spaceId);read.Parameters.AddWithValue("$epoch",keyEpoch);read.Parameters.AddWithValue("$blob",blobId);await using var row=await read.ExecuteReaderAsync(ct);if(!await row.ReadAsync(ct))throw new InvalidOperationException("blob_transfer_missing");var transferId=row.GetString(0);var prior=row.IsDBNull(1)?null:row.GetString(1);var plaintext=row.GetInt64(2);var ciphertext=row.GetInt64(3);var expectedCount=row.GetInt32(4);await row.DisposeAsync();if(expectedCount!=count)throw new InvalidDataException("chunk_count_mismatch");if(_quota.TryRead(prior) is not null)return;
            var reservation=checked(Math.Max(ciphertext,(long)count*(ChunkPlaintextBytes+30L))+plaintext*2+1024*1024);var owned=Directory.Exists(directory)?Array.Empty<string>():[directory];var lease=await _quota.ReserveAsync("lan_blob_receive",reservation,owned,ct);try
            {
                await using var attach=c.CreateCommand();attach.CommandText="UPDATE sync_blob_transfers SET quota_lease_id=$lease,updated_at=$now WHERE transfer_id=$id AND ((quota_lease_id IS NULL AND $prior IS NULL) OR quota_lease_id=$prior)";attach.Parameters.AddWithValue("$lease",lease.Id);attach.Parameters.AddWithValue("$now",Rfc3339Milliseconds.Now());attach.Parameters.AddWithValue("$id",transferId);attach.Parameters.AddWithValue("$prior",(object?)prior??DBNull.Value);if(await attach.ExecuteNonQueryAsync(ct)!=1)throw new InvalidOperationException("blob_transfer_lease_conflict");
            }
            catch{await _quota.RollbackAsync(lease,CancellationToken.None);throw;}
        }
        finally{gate.Release();}
    }

    private sealed record FrozenManifest(string Hash,long Total,IReadOnlyList<BlobChunkManifest> Chunks);
    private static async Task MonitorActivityAsync(ActivityClock activity,CancellationTokenSource linked){try{while(!linked.IsCancellationRequested){await Task.Delay(1000,linked.Token);if(activity.Idle>TimeSpan.FromSeconds(30)){linked.Cancel();break;}}}catch(OperationCanceledException){}}
    private string DirectoryFor(string id)=>Path.Combine(_root,id);
    private static void Validate(string id,int index,int count){ValidateBlobId(id);if(index<0||count<1||index>=count)throw new InvalidDataException("invalid_chunk_index");}
    private static void ValidateBlobId(string id){if(id.Length!=64||id.Any(c=>!(c is >= '0' and <= '9' or >= 'a' and <= 'f')))throw new InvalidDataException("invalid_blob_id");}
    private static void ValidateHash(string hash){if(hash.Length!=64||hash.Any(c=>!(c is >= '0' and <= '9' or >= 'a' and <= 'f')))throw new InvalidDataException("invalid_chunk_sha256");}
    public static string CompressRanges(IEnumerable<int> values){var sorted=values.Distinct().Order().ToArray();if(sorted.Length==0)return"";var parts=new List<string>();for(var i=0;i<sorted.Length;){var start=sorted[i];var end=start;while(++i<sorted.Length&&sorted[i]==end+1)end=sorted[i];parts.Add(start==end?$"{start}":$"{start}-{end}");}return string.Join(',',parts);}
}

public static class SafeZipSnapshot
{
    public static async Task CreateAsync(IEnumerable<string> sources,string destination,long quotaBytes,CancellationToken ct)
    {
        var root=Path.GetDirectoryName(Path.GetFullPath(destination))!;Directory.CreateDirectory(root);var temp=destination+".tmp";
        await using var file=new FileStream(temp,FileMode.Create,FileAccess.ReadWrite,FileShare.None,81920,FileOptions.Asynchronous);using var zip=new ZipArchive(file,ZipArchiveMode.Create,true,Encoding.UTF8);var names=new HashSet<string>(StringComparer.OrdinalIgnoreCase);long total=0;
        foreach(var source in sources)
        {
            var full=Path.GetFullPath(source);if(File.GetAttributes(full).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");
            if(File.Exists(full)){total+=new FileInfo(full).Length;if(total>quotaBytes)throw new IOException("quota_exceeded");await AddFile(zip,full,Path.GetFileName(full),names,ct);}
            else if(Directory.Exists(full))total=await AddDirectory(zip,full,Path.GetFileName(full),names,total,quotaBytes,ct);
        }
        zip.Dispose();file.Close();File.Move(temp,destination,true);
    }

    public static async Task ExtractAsync(string zipFile,string destination,long quotaBytes,int maxEntries=10000,CancellationToken ct=default)
    {
        var temp=destination+"."+Guid.NewGuid().ToString("N")+".tmp";Directory.CreateDirectory(temp);var root=Path.GetFullPath(temp)+Path.DirectorySeparatorChar;long total=0;var names=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try{using var zip=ZipFile.OpenRead(zipFile);if(zip.Entries.Count>maxEntries)throw new InvalidDataException("too_many_entries");foreach(var entry in zip.Entries){ValidateEntry(entry.FullName);var unixType=(entry.ExternalAttributes>>16)&0xF000;if(unixType==0xA000||(((FileAttributes)entry.ExternalAttributes)&FileAttributes.ReparsePoint)!=0)throw new InvalidDataException("reparse_point_not_allowed");if(!names.Add(entry.FullName))throw new InvalidDataException("duplicate_entry");if(entry.Length>quotaBytes||entry.CompressedLength>0&&entry.Length/Math.Max(1,entry.CompressedLength)>1000)throw new InvalidDataException("zip_bomb");total+=entry.Length;if(total>quotaBytes)throw new IOException("quota_exceeded");var target=Path.GetFullPath(Path.Combine(temp,entry.FullName.Replace('/',Path.DirectorySeparatorChar)));if(!target.StartsWith(root,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("path_traversal");if(entry.FullName.EndsWith('/')){Directory.CreateDirectory(target);continue;}Directory.CreateDirectory(Path.GetDirectoryName(target)!);await using var input=entry.Open();await using var output=new FileStream(target,FileMode.CreateNew,FileAccess.Write,FileShare.None,81920,true);await input.CopyToAsync(output,ct);}Directory.Move(temp,destination);}catch{if(Directory.Exists(temp))Directory.Delete(temp,true);throw;}
    }

    private static async Task AddFile(ZipArchive zip,string source,string name,HashSet<string> names,CancellationToken ct){ValidateEntry(name);if(!names.Add(name))throw new InvalidDataException("duplicate_entry");var entry=zip.CreateEntry(name,CompressionLevel.Fastest);await using var input=new FileStream(source,FileMode.Open,FileAccess.Read,FileShare.Read,81920,true);await using var output=entry.Open();await input.CopyToAsync(output,ct);}
    private static async Task<long> AddDirectory(ZipArchive zip,string directory,string relative,HashSet<string> names,long total,long quotaBytes,CancellationToken ct){ct.ThrowIfCancellationRequested();if(File.GetAttributes(directory).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");var entryName=relative.Replace('\\','/').TrimEnd('/')+"/";ValidateEntry(entryName);if(!names.Add(entryName))throw new InvalidDataException("duplicate_entry");zip.CreateEntry(entryName,CompressionLevel.NoCompression);foreach(var file in Directory.EnumerateFiles(directory)){if(File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");total+=new FileInfo(file).Length;if(total>quotaBytes)throw new IOException("quota_exceeded");await AddFile(zip,file,entryName+Path.GetFileName(file),names,ct);}foreach(var child in Directory.EnumerateDirectories(directory)){if(File.GetAttributes(child).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");total=await AddDirectory(zip,child,entryName+Path.GetFileName(child),names,total,quotaBytes,ct);}return total;}
    private static void ValidateEntry(string name){if(string.IsNullOrEmpty(name)||name.Contains('\0')||Path.IsPathRooted(name)||name.StartsWith("//")||name.StartsWith("\\\\")||name.Length>1&&name[1]==':'||name.Split('/').Any(p=>p==".."))throw new InvalidDataException("invalid_zip_path");}
}
