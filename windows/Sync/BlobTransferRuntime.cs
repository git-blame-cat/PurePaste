using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record PendingBlobRow(string TransferId,string SpaceId,long KeyEpoch,string SyncKey,string BlobId,string PlaintextSha256,string Direction,string SourceKind,string? SnapshotFile,long PlaintextBytes,int ChunkCount,long CiphertextBytes,string? QuotaLeaseId);
internal sealed record BlobHeadStatus(bool Frozen,HashSet<int> UploadedRanges);

public sealed class BlobTransferRuntime:IAsyncDisposable
{
    private readonly string _dataRoot,_connectionString;
    private readonly SyncStore _store;
    private readonly LocalIdentity _identity;
    private readonly X509Certificate2 _certificate;
    private readonly DpapiSecretVault _vault;
    private readonly HubConfiguration? _hub;
    private readonly DiskQuotaLeaseManager _quota;
    private readonly Func<int> _localPort;
    private readonly Func<string,string,Task>? _onDownloaded;
    private readonly SemaphoreSlim _wake=new(0,1);
    private readonly CancellationTokenSource _shutdown=new();
    private Task? _worker;

    public BlobTransferRuntime(string dataRoot,PurePasteDatabase database,SyncStore store,LocalIdentity identity,X509Certificate2 certificate,DpapiSecretVault vault,HubConfiguration? hub,DiskQuotaLeaseManager quota,Func<int> localPort,Func<string,string,Task>? onDownloaded=null)
    {_dataRoot=dataRoot;_connectionString=database.ConnectionString;_store=store;_identity=identity;_certificate=certificate;_vault=vault;_hub=hub;_quota=quota;_localPort=localPort;_onDownloaded=onDownloaded;}

    public void Start(){_worker??=Task.Run(()=>RunAsync(_shutdown.Token));Signal();}
    public void Signal(){try{_wake.Release();}catch(SemaphoreFullException){}}

    private async Task RunAsync(CancellationToken ct)
    {
        var attempt=0;
        while(!ct.IsCancellationRequested)
        {
            await _wake.WaitAsync(ct);
            var pending=await GetPendingAsync(ct);
            foreach(var transfer in pending)
            {
                try
                {
                    await SetStateAsync(transfer.TransferId,"running",null,ct);
                    if(transfer.Direction=="upload")await UploadAllRoutesAsync(transfer,ct);else await DownloadAsync(transfer,ct);
                    await SetStateAsync(transfer.TransferId,"completed",null,ct);
                    attempt=0;
                }
                catch(OperationCanceledException)when(ct.IsCancellationRequested){return;}
                catch(Exception ex)
                {
                    await SetStateAsync(transfer.TransferId,"pending",ex.GetType().Name+":"+ex.Message,ct);
                    var delay=new[]{2,5,15,30,60,300}[Math.Min(attempt++,5)];
                    _=Task.Run(async()=>{try{await Task.Delay(TimeSpan.FromSeconds(delay),ct);Signal();}catch(OperationCanceledException){}},ct);
                }
            }
        }
    }

    private async Task UploadAllRoutesAsync(PendingBlobRow transfer,CancellationToken ct)
    {
        var manifests=JsonSerializer.Deserialize<BlobChunkManifest[]>(await File.ReadAllTextAsync(Path.Combine(_dataRoot,"blob-transfers",transfer.TransferId,"manifest.json"),ct))??throw new InvalidDataException("blob_manifest_missing");
        ValidateManifest(manifests,transfer.ChunkCount);
        var peers=await _store.GetPeerRoutesAsync(ct);
        var failures=new List<Exception>();
        var localPort=_localPort();
        if(localPort>0)
        {
            foreach(var peer in peers)
            {
                try
                {
                    using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);
                    using var client=new HttpClient(handler){BaseAddress=new Uri($"https://{FormatHost(peer.Host)}:{peer.Port}")};
                    var key=_vault.TryGet(transfer.SpaceId,transfer.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");
                    await UploadDestinationAsync(client,new LanRequestAuthenticator(_identity,transfer.SpaceId,key,localPort),transfer,manifests,4,ct);
                }
                catch(Exception ex){failures.Add(ex);}
            }
        }
        if(_hub is not null)
        {
            using var client=new HttpClient(SecureEndpoint.NoRedirectHandler()){BaseAddress=_hub.BaseUri};
            await UploadDestinationAsync(client,new HubRequestAuthenticator(_identity,transfer.SpaceId,_hub.Token),transfer,manifests,2,ct);
            await MarkHubReadyAsync(transfer,ct);
            return;
        }
        if(localPort<=0||peers.Count==0)throw new IOException("blob_route_missing");
        if(failures.Count>0)throw new AggregateException(failures);
    }

    private async Task DownloadAsync(PendingBlobRow transfer,CancellationToken ct)
    {
        var directory=Path.Combine(_dataRoot,"blob-transfers",transfer.TransferId);
        var descriptor=JsonSerializer.Deserialize<InboundBlobDescriptor>(await File.ReadAllTextAsync(Path.Combine(directory,"inbound.json"),ct))??throw new InvalidDataException("inbound_blob_manifest_missing");
        var lease=_quota.TryRead(transfer.QuotaLeaseId);
        if(lease is null)
        {
            var ciphertextBudget=checked(transfer.PlaintextBytes+(long)transfer.ChunkCount*30);
            var reserve=checked(transfer.PlaintextBytes*2+ciphertextBudget+1024*1024);
            lease=await _quota.ReserveAsync("blob_download",reserve,[directory],ct);
            await AttachLeaseAsync(transfer.TransferId,lease.Id,ct);
        }

        IReadOnlyList<BlobChunkManifest>? manifests=null;
        Exception? lanFailure=null;
        var localPort=_localPort();
        if(localPort>0)
        {
            var peer=await _store.FindPeerAsync(descriptor.SenderDeviceId,ct);
            if(peer is not null&&peer.Port>0)
            {
                try
                {
                    using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);
                    using var client=new HttpClient(handler){BaseAddress=new Uri($"https://{FormatHost(peer.Host)}:{peer.Port}"),Timeout=Timeout.InfiniteTimeSpan};
                    var key=_vault.TryGet(transfer.SpaceId,transfer.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");
                    manifests=await DownloadChunksAsync(client,new LanRequestAuthenticator(_identity,transfer.SpaceId,key,localPort),transfer,directory,4,ct);
                }
                catch(OperationCanceledException)when(ct.IsCancellationRequested){throw;}
                catch(Exception ex){lanFailure=ex;}
            }
        }
        if(manifests is null&&_hub is not null)
        {
            using var client=new HttpClient(SecureEndpoint.NoRedirectHandler()){BaseAddress=_hub.BaseUri,Timeout=Timeout.InfiniteTimeSpan};
            manifests=await DownloadChunksAsync(client,new HubRequestAuthenticator(_identity,transfer.SpaceId,_hub.Token),transfer,directory,2,ct);
        }
        if(manifests is null&&transfer.ChunkCount==0)manifests=[];
        if(manifests is null)throw new IOException("blob_source_offline",lanFailure);

        ValidateManifest(manifests,transfer.ChunkCount);
        await PersistDownloadManifestAsync(transfer,directory,manifests,ct);
        var enc=_vault.TryGet(transfer.SpaceId,transfer.KeyEpoch,"enc_key")??throw new InvalidDataException("missing_epoch_key");
        var blobKey=_vault.TryGet(transfer.SpaceId,transfer.KeyEpoch,"blob_id_key")??throw new InvalidDataException("missing_blob_key");
        var snapshot=Path.Combine(directory,"plaintext.tmp");
        await using(var output=new FileStream(snapshot,FileMode.Create,FileAccess.Write,FileShare.None,81920,true))
        {
            foreach(var chunk in manifests.OrderBy(x=>x.Index))
            {
                var path=Path.Combine(directory,chunk.Index+".download");
                if(!await IsPersistedChunkValidAsync(path,chunk,ct))throw new InvalidDataException("persisted_chunk_digest_mismatch");
                var envelope=await File.ReadAllBytesAsync(path,ct);
                if(descriptor.Blob.IsZip&&envelope.Length>=2&&(envelope[1]&SyncCrypto.ZstdFlag)!=0)throw new InvalidDataException("zip_outer_compression_forbidden");
                var opened=SyncCrypto.OpenEnvelope(envelope,enc,flags=>SyncCrypto.BlobAadBytes(transfer.SpaceId,transfer.KeyEpoch,transfer.BlobId,chunk.Index,transfer.ChunkCount,flags),BlobStore.ChunkPlaintextBytes);
                var expectedPlaintext=(int)Math.Min(BlobStore.ChunkPlaintextBytes,transfer.PlaintextBytes-(long)chunk.Index*BlobStore.ChunkPlaintextBytes);
                if(opened.Plaintext.Length!=expectedPlaintext)throw new InvalidDataException("chunk_plaintext_length_mismatch");
                await output.WriteAsync(opened.Plaintext,ct);
            }
            await output.FlushAsync(ct);
        }
        await using(var verify=File.OpenRead(snapshot))
        {
            if(verify.Length!=transfer.PlaintextBytes||Convert.ToHexStringLower(await SHA256.HashDataAsync(verify,ct))!=transfer.PlaintextSha256)throw new InvalidDataException("plaintext_digest_mismatch");
        }
        if(SyncCrypto.BlobId(blobKey,transfer.PlaintextSha256)!=transfer.BlobId)throw new InvalidDataException("blob_id_mismatch");
        var publishTarget=descriptor.Kind=="image"?Path.Combine(_dataRoot,"content",transfer.SyncKey+".png"):Path.Combine(_dataRoot,"received",transfer.SyncKey);
        await _quota.AddOwnedPathsAsync(lease.Id,[publishTarget],ct);
        var published=await PublishDownloadAsync(transfer,descriptor,snapshot,ct);
        await MarkLocalReadyAsync(transfer,published,ct);
        await _quota.ReleaseAsync(lease.Id,true,ct);
        if(_onDownloaded is not null)await _onDownloaded(descriptor.Kind,published);
    }

    private async Task<IReadOnlyList<BlobChunkManifest>> DownloadChunksAsync(HttpClient client,IRequestAuthenticator auth,PendingBlobRow transfer,string directory,int concurrency,CancellationToken ct)
    {
        using var gate=new SemaphoreSlim(concurrency);
        var tasks=Enumerable.Range(0,transfer.ChunkCount).Select(async index=>
        {
            await gate.WaitAsync(ct);
            try
            {
                var target=Path.Combine(directory,index+".download");
                var metadata=target+".json";
                var persisted=await ReadPersistedManifestAsync(metadata,ct);
                if(persisted is not null&&persisted.Index==index&&await IsPersistedChunkValidAsync(target,persisted,ct))return persisted;
                return await DownloadChunkAsync(client,auth,transfer,index,target,metadata,ct);
            }
            finally{gate.Release();}
        }).ToArray();
        return await Task.WhenAll(tasks);
    }

    private static async Task<BlobChunkManifest?> ReadPersistedManifestAsync(string path,CancellationToken ct)
    {
        if(!File.Exists(path))return null;
        try{return JsonSerializer.Deserialize<BlobChunkManifest>(await File.ReadAllTextAsync(path,ct));}
        catch(JsonException){return null;}
    }

    private static async Task<bool> IsPersistedChunkValidAsync(string path,BlobChunkManifest chunk,CancellationToken ct)
    {
        if(chunk.Length<30||!IsLowerHex(chunk.Sha256,64)||!File.Exists(path)||new FileInfo(path).Length!=chunk.Length)return false;
        await using var stream=File.OpenRead(path);
        return Convert.ToHexStringLower(await SHA256.HashDataAsync(stream,ct))==chunk.Sha256;
    }

    private async Task<BlobChunkManifest> DownloadChunkAsync(HttpClient client,IRequestAuthenticator auth,PendingBlobRow transfer,int index,string target,string metadata,CancellationToken outer)
    {
        var path=$"/v2/blobs/{transfer.BlobId}/chunks/{index}";
        using var request=new HttpRequestMessage(HttpMethod.Get,path);
        await auth.ApplyAsync(request,path,transfer.KeyEpoch,outer);
        using var linked=CancellationTokenSource.CreateLinkedTokenSource(outer);
        var clock=new ActivityClock();
        var monitor=MonitorAsync(clock,linked);
        var temp=target+".tmp";
        try
        {
            using var response=await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,linked.Token);
            response.EnsureSuccessStatusCode();
            var length=RequireLongHeader(response,"X-Chunk-Length");
            var hash=RequireHeader(response,"X-Chunk-Sha256");
            if(!IsLowerHex(hash,64))throw new InvalidDataException("invalid_chunk_digest_header");
            var maxPlaintext=Math.Min(BlobStore.ChunkPlaintextBytes,transfer.PlaintextBytes-(long)index*BlobStore.ChunkPlaintextBytes);
            if(length<30||length>maxPlaintext+30)throw new InvalidDataException("invalid_chunk_length_header");
            if(response.Content.Headers.ContentLength is{} contentLength&&contentLength!=length)throw new InvalidDataException("chunk_content_length_mismatch");
            await using(var input=await response.Content.ReadAsStreamAsync(linked.Token))
            await using(var output=new FileStream(temp,FileMode.Create,FileAccess.Write,FileShare.None,65536,true))
            {
                var buffer=new byte[65536];
                long written=0;
                while(true)
                {
                    var read=await input.ReadAsync(buffer,linked.Token);
                    if(read==0)break;
                    clock.Touch();
                    written+=read;
                    if(written>length)throw new InvalidDataException("chunk_length_mismatch");
                    await output.WriteAsync(buffer.AsMemory(0,read),linked.Token);
                    clock.Touch();
                }
                await output.FlushAsync(linked.Token);
                if(written!=length)throw new InvalidDataException("chunk_length_mismatch");
            }
            string actual;
            await using(var file=File.OpenRead(temp))actual=Convert.ToHexStringLower(await SHA256.HashDataAsync(file,linked.Token));
            if(actual!=hash){File.Delete(temp);throw new InvalidDataException("chunk_digest_mismatch");}
            File.Move(temp,target,true);
            var manifest=new BlobChunkManifest(index,length,hash);
            var metadataTemp=metadata+".tmp";
            await File.WriteAllTextAsync(metadataTemp,JsonSerializer.Serialize(manifest),linked.Token);
            File.Move(metadataTemp,metadata,true);
            return manifest;
        }
        catch
        {
            if(File.Exists(temp))File.Delete(temp);
            throw;
        }
        finally{linked.Cancel();await monitor;}
    }

    private async Task<string> PublishDownloadAsync(PendingBlobRow transfer,InboundBlobDescriptor descriptor,string snapshot,CancellationToken ct)
    {
        if(descriptor.Kind=="image")
        {
            var relative=Path.Combine("content",transfer.SyncKey+".png");
            File.Move(snapshot,Path.Combine(_dataRoot,relative),true);
            return relative;
        }
        var received=Path.Combine(_dataRoot,"received",transfer.SyncKey);
        Directory.CreateDirectory(Path.GetDirectoryName(received)!);
        string[] paths;
        if(descriptor.Blob.IsZip)
        {
            var marker=Path.Combine(_dataRoot,"received","."+transfer.SyncKey+".transfer");
            var alreadyPublished=Directory.Exists(received)&&File.Exists(marker)&&await File.ReadAllTextAsync(marker,ct)==transfer.TransferId;
            if(!alreadyPublished)
            {
                if(Directory.Exists(received))Directory.Delete(received,true);
                await SafeZipSnapshot.ExtractAsync(snapshot,received,10L*1024*1024*1024,ct:ct);
                await File.WriteAllTextAsync(marker,transfer.TransferId,ct);
            }
            paths=Directory.EnumerateFileSystemEntries(received).ToArray();
        }
        else
        {
            Directory.CreateDirectory(received);
            var names=JsonSerializer.Deserialize<string[]>(descriptor.DisplayContent);
            var name=names?.FirstOrDefault()??"文件";
            var target=Path.Combine(received,Path.GetFileName(name));
            File.Move(snapshot,target,true);
            paths=[target];
        }
        return JsonSerializer.Serialize(paths);
    }

    private async Task UploadDestinationAsync(HttpClient client,IRequestAuthenticator auth,PendingBlobRow transfer,BlobChunkManifest[] manifests,int concurrency,CancellationToken ct)
    {
        var status=await HeadAsync(client,auth,transfer,ct);
        if(status.Frozen)return;
        using var gate=new SemaphoreSlim(concurrency);
        var tasks=manifests.Where(manifest=>!status.UploadedRanges.Contains(manifest.Index)).Select(async manifest=>
        {
            await gate.WaitAsync(ct);
            try
            {
                var path=$"/v2/blobs/{transfer.BlobId}/chunks/{manifest.Index}";
                await using var source=new FileStream(Path.Combine(_dataRoot,"blob-transfers",transfer.TransferId,manifest.Index+".chunk"),FileMode.Open,FileAccess.Read,FileShare.Read,81920,true);
                if(source.Length!=manifest.Length)throw new InvalidDataException("persisted_chunk_length_mismatch");
                using var content=new ActivityStreamContent(source);
                content.Headers.ContentType=new MediaTypeHeaderValue("application/octet-stream");
                using var request=new HttpRequestMessage(HttpMethod.Put,path){Content=content};
                request.Headers.Add("X-Chunk-Sha256",manifest.Sha256);
                request.Headers.Add("X-Chunk-Length",manifest.Length.ToString());
                request.Headers.Add("X-Chunk-Count",manifests.Length.ToString());
                await auth.ApplyAsync(request,path,transfer.KeyEpoch,ct);
                using var response=await SendActiveAsync(client,request,content,ct);
                response.EnsureSuccessStatusCode();
            }
            finally{gate.Release();}
        }).ToArray();
        await Task.WhenAll(tasks);
        var complete=new{protocol_version=2,space_id=transfer.SpaceId,key_epoch=transfer.KeyEpoch,chunk_count=manifests.Length,chunks=manifests,ciphertext_total_bytes=manifests.Sum(manifest=>manifest.Length)};
        var completePath=$"/v2/blobs/{transfer.BlobId}/complete";
        using var completeRequest=new HttpRequestMessage(HttpMethod.Post,completePath){Content=JsonContent.Create(complete)};
        await auth.ApplyAsync(completeRequest,completePath,transfer.KeyEpoch,ct);
        using var completeResponse=await SendActiveAsync(client,completeRequest,null,ct);
        completeResponse.EnsureSuccessStatusCode();
    }

    private static async Task<BlobHeadStatus> HeadAsync(HttpClient client,IRequestAuthenticator auth,PendingBlobRow transfer,CancellationToken ct)
    {
        var path=$"/v2/blobs/{transfer.BlobId}";
        using var request=new HttpRequestMessage(HttpMethod.Head,path);
        await auth.ApplyAsync(request,path,transfer.KeyEpoch,ct);
        using var response=await SendActiveAsync(client,request,null,ct);
        if(response.StatusCode==HttpStatusCode.NotFound)return new BlobHeadStatus(false,[]);
        if(response.StatusCode is not(HttpStatusCode.OK or HttpStatusCode.PartialContent)){response.EnsureSuccessStatusCode();throw new InvalidDataException("invalid_blob_head_status");}
        if(RequireLongHeader(response,"X-Key-Epoch")!=transfer.KeyEpoch)throw new InvalidDataException("key_epoch_mismatch");
        if(RequireLongHeader(response,"X-Chunk-Count")!=transfer.ChunkCount)throw new InvalidDataException("chunk_count_mismatch");
        if(response.StatusCode==HttpStatusCode.OK)
        {
            var manifestHash=RequireHeader(response,"X-Blob-Manifest-Sha256");
            if(!IsLowerHex(manifestHash,64)||RequireLongHeader(response,"X-Ciphertext-Total-Bytes")<0)throw new InvalidDataException("invalid_blob_head");
            return new BlobHeadStatus(true,[]);
        }
        var ranges=ParseRangesStrict(RequireHeader(response,"X-Uploaded-Ranges"),transfer.ChunkCount);
        return new BlobHeadStatus(false,ranges);
    }

    private static async Task<HttpResponseMessage> SendActiveAsync(HttpClient client,HttpRequestMessage request,ActivityStreamContent? content,CancellationToken outer)
    {
        using var linked=CancellationTokenSource.CreateLinkedTokenSource(outer);
        var activity=content?.Activity??new ActivityClock();
        var monitor=Task.Run(async()=>{try{while(!linked.IsCancellationRequested){await Task.Delay(1000,linked.Token);if(activity.Idle>TimeSpan.FromSeconds(30)){linked.Cancel();break;}}}catch(OperationCanceledException){}},linked.Token);
        try{activity.Touch();return await client.SendAsync(request,HttpCompletionOption.ResponseHeadersRead,linked.Token);}
        finally{linked.Cancel();await monitor;}
    }

    private async Task PersistDownloadManifestAsync(PendingBlobRow transfer,string directory,IReadOnlyList<BlobChunkManifest> manifests,CancellationToken ct)
    {
        var destination=Path.Combine(directory,"download-manifest.json");
        var temp=destination+".tmp";
        await File.WriteAllTextAsync(temp,JsonSerializer.Serialize(manifests.OrderBy(manifest=>manifest.Index)),ct);
        File.Move(temp,destination,true);
        await using var c=new SqliteConnection(_connectionString);
        await c.OpenAsync(ct);
        await using var command=c.CreateCommand();
        command.CommandText="UPDATE sync_blob_transfers SET ciphertext_bytes=$bytes,verified_ranges=$ranges,updated_at=$now WHERE transfer_id=$id";
        Add(command,"$bytes",manifests.Sum(manifest=>manifest.Length));
        Add(command,"$ranges",CompressRanges(manifests.Select(manifest=>manifest.Index)));
        Add(command,"$now",Rfc3339Milliseconds.Now());
        Add(command,"$id",transfer.TransferId);
        await command.ExecuteNonQueryAsync(ct);
    }

    private async Task<IReadOnlyList<PendingBlobRow>> GetPendingAsync(CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);
        await c.OpenAsync(ct);
        await using var command=c.CreateCommand();
        command.CommandText="SELECT transfer_id,space_id,key_epoch,sync_key,blob_id,plaintext_sha256,direction,source_kind,snapshot_file,plaintext_bytes,chunk_count,ciphertext_bytes,quota_lease_id FROM sync_blob_transfers WHERE state IN ('pending','paused','running') ORDER BY CASE direction WHEN 'download' THEN 0 ELSE 1 END,updated_at LIMIT 16";
        var result=new List<PendingBlobRow>();
        await using var r=await command.ExecuteReaderAsync(ct);
        while(await r.ReadAsync(ct))result.Add(new(r.GetString(0),r.GetString(1),r.GetInt64(2),r.GetString(3),r.GetString(4),r.GetString(5),r.GetString(6),r.GetString(7),r.IsDBNull(8)?null:r.GetString(8),r.GetInt64(9),r.GetInt32(10),r.GetInt64(11),r.IsDBNull(12)?null:r.GetString(12)));
        return result;
    }

    private async Task AttachLeaseAsync(string transferId,string leaseId,CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();
        command.CommandText="UPDATE sync_blob_transfers SET quota_lease_id=$lease,updated_at=$now WHERE transfer_id=$id";
        Add(command,"$lease",leaseId);Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$id",transferId);
        if(await command.ExecuteNonQueryAsync(ct)!=1)throw new InvalidOperationException("blob_transfer_missing");
    }

    private async Task SetStateAsync(string id,string state,string? error,CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();
        command.CommandText="UPDATE sync_blob_transfers SET state=$state,last_error=$error,updated_at=$now WHERE transfer_id=$id";
        Add(command,"$state",state);Add(command,"$error",error);Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$id",id);await command.ExecuteNonQueryAsync(ct);
    }

    private async Task MarkHubReadyAsync(PendingBlobRow row,CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();
        command.CommandText="UPDATE sync_item_facts SET blob_local_ready=1,blob_hub_ready=1,updated_at=$now WHERE space_id=$space AND key_epoch=$epoch AND sync_key=$key";
        Add(command,"$now",Rfc3339Milliseconds.Now());Add(command,"$space",row.SpaceId);Add(command,"$epoch",row.KeyEpoch);Add(command,"$key",row.SyncKey);await command.ExecuteNonQueryAsync(ct);
    }

    private async Task MarkLocalReadyAsync(PendingBlobRow row,string content,CancellationToken ct)
    {
        await using var c=new SqliteConnection(_connectionString);await c.OpenAsync(ct);await using var tx=await c.BeginTransactionAsync(ct);
        await using(var item=c.CreateCommand()){item.Transaction=(SqliteTransaction)tx;item.CommandText="UPDATE clipboard_items SET content=$content,remote_file_state='available' WHERE sync_key=$key";Add(item,"$content",content);Add(item,"$key",row.SyncKey);await item.ExecuteNonQueryAsync(ct);}
        await using(var fact=c.CreateCommand()){fact.Transaction=(SqliteTransaction)tx;fact.CommandText="UPDATE sync_item_facts SET blob_local_ready=1,updated_at=$now WHERE space_id=$space AND key_epoch=$epoch AND sync_key=$key";Add(fact,"$now",Rfc3339Milliseconds.Now());Add(fact,"$space",row.SpaceId);Add(fact,"$epoch",row.KeyEpoch);Add(fact,"$key",row.SyncKey);await fact.ExecuteNonQueryAsync(ct);}
        await tx.CommitAsync(ct);
    }

    private static void ValidateManifest(IReadOnlyList<BlobChunkManifest> manifests,int expectedCount)
    {
        if(manifests.Count!=expectedCount)throw new InvalidDataException("blob_manifest_count_mismatch");
        for(var index=0;index<manifests.Count;index++)if(manifests[index].Index!=index||manifests[index].Length<30||!IsLowerHex(manifests[index].Sha256,64))throw new InvalidDataException("invalid_blob_manifest");
    }

    private static string RequireHeader(HttpResponseMessage response,string name)
    {
        if(!response.Headers.TryGetValues(name,out var values))throw new InvalidDataException("missing_"+name.ToLowerInvariant());
        var all=values.ToArray();
        if(all.Length!=1||string.IsNullOrWhiteSpace(all[0]))throw new InvalidDataException("invalid_"+name.ToLowerInvariant());
        return all[0];
    }

    private static long RequireLongHeader(HttpResponseMessage response,string name)
    {
        var text=RequireHeader(response,name);
        return long.TryParse(text,System.Globalization.NumberStyles.None,System.Globalization.CultureInfo.InvariantCulture,out var value)&&value>=0&&value.ToString(System.Globalization.CultureInfo.InvariantCulture)==text?value:throw new InvalidDataException("invalid_"+name.ToLowerInvariant());
    }

    private static HashSet<int> ParseRangesStrict(string text,int count)
    {
        var result=new HashSet<int>();
        if(string.IsNullOrEmpty(text))return result;
        foreach(var part in text.Split(','))
        {
            var bounds=part.Split('-',2);
            if(!int.TryParse(bounds[0],out var start)||start<0||start>=count)throw new InvalidDataException("invalid_uploaded_ranges");
            var end=bounds.Length==1?start:int.TryParse(bounds[1],out var parsed)?parsed:throw new InvalidDataException("invalid_uploaded_ranges");
            if(end<start||end>=count)throw new InvalidDataException("invalid_uploaded_ranges");
            for(var index=start;index<=end;index++)if(!result.Add(index))throw new InvalidDataException("invalid_uploaded_ranges");
        }
        return result;
    }

    private static string CompressRanges(IEnumerable<int> indices)
    {
        var values=indices.Distinct().Order().ToArray();
        if(values.Length==0)return string.Empty;
        var parts=new List<string>();
        var start=values[0];
        var end=start;
        foreach(var value in values.Skip(1)){if(value==end+1){end=value;continue;}parts.Add(start==end?start.ToString():$"{start}-{end}");start=end=value;}
        parts.Add(start==end?start.ToString():$"{start}-{end}");
        return string.Join(',',parts);
    }

    private static bool IsLowerHex(string value,int length)=>value.Length==length&&value.All(character=>character is >= '0' and <= '9' or >= 'a' and <= 'f');
    private static async Task MonitorAsync(ActivityClock clock,CancellationTokenSource linked){try{while(!linked.IsCancellationRequested){await Task.Delay(1000,linked.Token);if(clock.Idle>TimeSpan.FromSeconds(30)){linked.Cancel();break;}}}catch(OperationCanceledException){}}
    private static string FormatHost(string host)=>host.Contains(':')?$"[{host}]":host;
    private static void Add(SqliteCommand command,string name,object? value)=>command.Parameters.AddWithValue(name,value??DBNull.Value);

    public async ValueTask DisposeAsync(){_shutdown.Cancel();Signal();if(_worker is not null)try{await _worker;}catch(OperationCanceledException){} _wake.Dispose();_shutdown.Dispose();}
}

public sealed class ActivityClock
{
    private long _ticks=DateTime.UtcNow.Ticks;
    public void Touch()=>Interlocked.Exchange(ref _ticks,DateTime.UtcNow.Ticks);
    public TimeSpan Idle=>DateTime.UtcNow-new DateTime(Interlocked.Read(ref _ticks),DateTimeKind.Utc);
}

public sealed class ActivityStreamContent:HttpContent
{
    private readonly Stream _source;
    public ActivityClock Activity{get;}=new();
    public ActivityStreamContent(Stream source)=>_source=source;
    protected override bool TryComputeLength(out long length){length=_source.Length;return true;}
    protected override Task SerializeToStreamAsync(Stream stream,System.Net.TransportContext? context)=>SerializeToStreamAsync(stream,context,CancellationToken.None);
    protected override async Task SerializeToStreamAsync(Stream stream,System.Net.TransportContext? context,CancellationToken cancellationToken)
    {
        var buffer=new byte[65536];
        while(true)
        {
            var read=await _source.ReadAsync(buffer,cancellationToken);
            if(read==0)break;
            Activity.Touch();
            await stream.WriteAsync(buffer.AsMemory(0,read),cancellationToken);
            Activity.Touch();
        }
    }
}
