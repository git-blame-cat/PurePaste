using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record PreparedOutboundPayload(UpsertItemPayload Payload,PendingBlobTransfer? BlobTransfer);

public sealed class OutboundPayloadPreparer
{
    private readonly string _dataRoot;private readonly Func<string?,SourceAppPayload?>? _sourceApp;private readonly DiskQuotaLeaseManager _quota;public OutboundPayloadPreparer(string dataRoot,DiskQuotaLeaseManager quota,Func<string?,SourceAppPayload?>? sourceApp=null){_dataRoot=dataRoot;_quota=quota;_sourceApp=sourceApp;Directory.CreateDirectory(Path.Combine(dataRoot,"blob-snapshots"));Directory.CreateDirectory(Path.Combine(dataRoot,"blob-transfers"));}

    public async Task<PreparedOutboundPayload> PrepareAsync(ClipboardItemDraft draft,SyncState state,ReadOnlyMemory<byte> encKey,ReadOnlyMemory<byte> blobIdKey,CancellationToken ct)
    {
        string outboundContent=draft.Content;var outboundSearch=draft.SearchText;BlobPayload? blob=null;PendingBlobTransfer? transfer=null;var contentHash=draft.ContentHash;
        if(draft.Kind=="image")
        {
            var local=ResolveLocalContent(draft.Content);var bytes=await File.ReadAllBytesAsync(local,ct);contentHash=Convert.ToHexStringLower(SHA256.HashData(bytes));
            if(bytes.Length<=524288)outboundContent=SyncCrypto.Base64Url(bytes);else{outboundContent=JsonSerializer.Serialize(new[]{$"图片 {draft.Width}×{draft.Height}"});var transferId=Uuid7.NewString();var stable=Path.Combine(_dataRoot,"blob-snapshots",draft.Id+Path.GetExtension(local));var chunkDir=Path.Combine(_dataRoot,"blob-transfers",transferId);var lease=await _quota.ReserveAsync("blob_upload",checked(bytes.LongLength*3+1024*1024),[stable,chunkDir],ct);try{(blob,transfer)=await PrepareBlobAsync(draft.Id,state,local,false,local,transferId,lease,encKey,blobIdKey,ct);}catch{await _quota.RollbackAsync(lease,ct);throw;}}
        }
        else if(draft.Kind=="files")
        {
            var paths=JsonSerializer.Deserialize<string[]>(draft.Content)??throw new InvalidDataException("invalid_file_list");if(paths.Length==0)throw new InvalidDataException("invalid_file_list");var names=paths.Select(path=>Path.GetFileName(path.TrimEnd(Path.DirectorySeparatorChar,Path.AltDirectorySeparatorChar))).ToArray();outboundContent=JsonSerializer.Serialize(names);outboundSearch=string.Join('\n',names);var snapshot=Path.Combine(_dataRoot,"blob-snapshots",draft.Id+(paths.Length>1||paths.Any(Directory.Exists)?".zip":".bin"));var isZip=paths.Length>1||paths.Any(Directory.Exists);var estimated=EstimateSourceBytes(paths);var transferId=Uuid7.NewString();var chunkDir=Path.Combine(_dataRoot,"blob-transfers",transferId);var lease=await _quota.ReserveAsync("blob_upload",checked(estimated*3+1024*1024),[snapshot,chunkDir],ct);try{if(isZip)await SafeZipSnapshot.CreateAsync(paths,snapshot,10L*1024*1024*1024,ct);else{await using var input=new FileStream(paths[0],FileMode.Open,FileAccess.Read,FileShare.Read,81920,true);await using var output=new FileStream(snapshot,FileMode.Create,FileAccess.Write,FileShare.None,81920,true);await input.CopyToAsync(output,ct);} (blob,transfer)=await PrepareBlobAsync(draft.Id,state,snapshot,isZip,isZip?snapshot:paths[0],transferId,lease,encKey,blobIdKey,ct);contentHash=blob.PlaintextSha256Hex;}catch{await _quota.RollbackAsync(lease,ct);throw;}
        }
        var sourceApp=_sourceApp?.Invoke(draft.SourceAppId)??(draft.SourceAppId is null?null:new SourceAppPayload("windows:"+Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(draft.SourceAppId))),Path.GetFileNameWithoutExtension(draft.SourceAppId),null,null,null));
        if(sourceApp is not null)sourceApp=EventEnvelopeFactory.NormalizeSourceAppAccents(sourceApp);
        var sizeBytes=draft.Kind=="text"?Encoding.UTF8.GetByteCount(draft.Content):Math.Max(0,draft.SizeBytes??blob?.PlaintextBytes??0);
        var item=new ItemPayload(draft.Id,draft.Kind,draft.SubKind,null,sourceApp,draft.ContentDeviceId,draft.ContentDeviceName,draft.ContentDeviceId,outboundContent,outboundSearch,draft.RichContent,contentHash,draft.Summary,draft.Kind=="text"?draft.Content.EnumerateRunes().Count():0,draft.FileTypes,sizeBytes,draft.Width,draft.Height,blob,0,false,false,draft.IsSensitive,null,"windows",draft.CreatedAt,draft.CreatedAt,draft.CreatedAt,null);
        return new PreparedOutboundPayload(new UpsertItemPayload(item),transfer);
    }

    private async Task<(BlobPayload Payload,PendingBlobTransfer Transfer)> PrepareBlobAsync(string syncKey,SyncState state,string snapshot,bool isZip,string compressionHint,string transferId,DiskQuotaLease lease,ReadOnlyMemory<byte> encKey,ReadOnlyMemory<byte> blobIdKey,CancellationToken ct)
    {
        var stableSnapshot=Path.Combine(_dataRoot,"blob-snapshots",syncKey+Path.GetExtension(snapshot));if(!Path.GetFullPath(snapshot).Equals(Path.GetFullPath(stableSnapshot),StringComparison.OrdinalIgnoreCase)){await using var input=new FileStream(snapshot,FileMode.Open,FileAccess.Read,FileShare.Read,81920,true);await using var output=new FileStream(stableSnapshot,FileMode.Create,FileAccess.Write,FileShare.None,81920,true);await input.CopyToAsync(output,ct);}else stableSnapshot=snapshot;
        await using var stream=File.OpenRead(stableSnapshot);var digest=Convert.ToHexStringLower(await SHA256.HashDataAsync(stream,ct));var length=stream.Length;var blobId=SyncCrypto.BlobId(blobIdKey.Span,digest);var count=Math.Max(1,(int)((length+BlobStore.ChunkPlaintextBytes-1)/BlobStore.ChunkPlaintextBytes));var chunkDirectory=Path.Combine(_dataRoot,"blob-transfers",transferId);Directory.CreateDirectory(chunkDirectory);var localBlob=Path.Combine(_dataRoot,"blobs",blobId);var frozen=ReadFrozen(localBlob);if(length==0&&frozen is{Chunks.Length:0}){Directory.Delete(localBlob,true);frozen=null;}if(frozen is null&&Directory.Exists(localBlob))throw new InvalidDataException("local_blob_manifest_conflict");
        if(frozen is not null)
        {
            if(frozen.Chunks.Length!=count)throw new InvalidDataException("local_blob_manifest_conflict");foreach(var manifest in frozen.Chunks){var source=Path.Combine(localBlob,manifest.Index+".chunk");if(!File.Exists(source)||new FileInfo(source).Length!=manifest.Length)throw new InvalidDataException("local_blob_manifest_conflict");File.Copy(source,Path.Combine(chunkDirectory,manifest.Index+".chunk"),true);}var reusedJson=JsonSerializer.Serialize(frozen.Chunks);await File.WriteAllTextAsync(Path.Combine(chunkDirectory,"manifest.json"),reusedJson,ct);var reusedPayload=new BlobPayload(blobId,digest,length,BlobStore.ChunkPlaintextBytes,count,isZip);var reusedTransfer=new PendingBlobTransfer(transferId,state.SpaceId,state.KeyEpoch,syncKey,blobId,digest,stableSnapshot,chunkDirectory,length,frozen.Total,count,reusedJson,lease.Id);return(reusedPayload,reusedTransfer);
        }
        var manifests=new List<BlobChunkManifest>(count);long ciphertext=0;
        for(var index=0;index<count;index++){ct.ThrowIfCancellationRequested();var size=(int)Math.Min(BlobStore.ChunkPlaintextBytes,length-(long)index*BlobStore.ChunkPlaintextBytes);var plain=new byte[size];stream.Position=(long)index*BlobStore.ChunkPlaintextBytes;await stream.ReadExactlyAsync(plain,ct);var prepared=SyncCrypto.PrepareCompressiblePayload(plain,compressionHint,isZip);var envelope=SyncCrypto.SealEnvelope(prepared.Payload,encKey.Span,SyncCrypto.BlobAadBytes(state.SpaceId,state.KeyEpoch,blobId,index,count,prepared.Flags),prepared.Flags);var hash=Convert.ToHexStringLower(SHA256.HashData(envelope));var target=Path.Combine(chunkDirectory,index+".chunk");await File.WriteAllBytesAsync(target,envelope,ct);manifests.Add(new BlobChunkManifest(index,envelope.LongLength,hash));ciphertext+=envelope.LongLength;}
        var manifestJson=JsonSerializer.Serialize(manifests);await File.WriteAllTextAsync(Path.Combine(chunkDirectory,"manifest.json"),manifestJson,ct);
        // 本机同时是 LAN Blob 源：发布同一批持久 envelope，后续新 peer 可按 manifest 拉取，绝不重加密。
        var ownsLocalBlob=!Directory.Exists(localBlob);if(ownsLocalBlob)await _quota.AddOwnedPathsAsync(lease.Id,[localBlob],ct);try{Directory.CreateDirectory(localBlob);foreach(var manifest in manifests){var source=Path.Combine(chunkDirectory,manifest.Index+".chunk");var target=Path.Combine(localBlob,manifest.Index+".chunk");File.Copy(source,target,true);await File.WriteAllTextAsync(target+".json",JsonSerializer.Serialize(manifest),ct);}var canonical=JsonSerializer.SerializeToUtf8Bytes(manifests.OrderBy(x=>x.Index));var frozenBlob=new FrozenLocalBlob(Convert.ToHexStringLower(SHA256.HashData(canonical)),ciphertext,manifests.ToArray());await File.WriteAllTextAsync(Path.Combine(localBlob,"frozen.json"),JsonSerializer.Serialize(frozenBlob),ct);}catch{if(ownsLocalBlob&&Directory.Exists(localBlob))Directory.Delete(localBlob,true);throw;}
        var payload=new BlobPayload(blobId,digest,length,BlobStore.ChunkPlaintextBytes,count,isZip);var transfer=new PendingBlobTransfer(transferId,state.SpaceId,state.KeyEpoch,syncKey,blobId,digest,stableSnapshot,chunkDirectory,length,ciphertext,count,manifestJson,lease.Id);return(payload,transfer);
    }

    private string ResolveLocalContent(string relative){var full=Path.GetFullPath(Path.Combine(_dataRoot,relative));var root=Path.GetFullPath(_dataRoot)+Path.DirectorySeparatorChar;if(!full.StartsWith(root,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("content_path_escape");return full;}
    private static FrozenLocalBlob? ReadFrozen(string directory){var path=Path.Combine(directory,"frozen.json");if(!File.Exists(path))return null;try{return JsonSerializer.Deserialize<FrozenLocalBlob>(File.ReadAllText(path));}catch{return null;}}
    private sealed record FrozenLocalBlob(string Hash,long Total,BlobChunkManifest[] Chunks);
    private static long EstimateSourceBytes(IEnumerable<string> paths){long total=0;foreach(var source in paths){var full=Path.GetFullPath(source);if(File.GetAttributes(full).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");if(File.Exists(full)){total=checked(total+new FileInfo(full).Length);continue;}var pending=new Stack<string>();pending.Push(full);while(pending.Count>0){var directory=pending.Pop();foreach(var child in Directory.EnumerateDirectories(directory)){if(File.GetAttributes(child).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");pending.Push(child);}foreach(var file in Directory.EnumerateFiles(directory)){if(File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint))throw new InvalidDataException("reparse_point_not_allowed");total=checked(total+new FileInfo(file).Length);}}}return total;}
}
