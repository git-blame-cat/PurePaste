using System.Collections.Concurrent;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record AppIconJob(string Id,string Direction,string Hash,string? SourcePath,string? SenderDeviceId,string SourceKind,string SpaceId,long KeyEpoch,int Attempts,string? NextRetryAt,IReadOnlyList<string> CompletedTargets,string? EnvelopePath=null,string? TargetScope=null,string? LastError=null,string State="pending");

/// <summary>Persistent app-icon queue. Every upload/download route owns its own retry state.</summary>
public sealed class SourceAppIconService:IAsyncDisposable
{
    private static readonly int[] RetrySeconds=[2,5,15,30,60,300];
    private readonly ConcurrentDictionary<string,SourceAppPayload> _cache=new(StringComparer.OrdinalIgnoreCase);
    private readonly PurePasteDatabase _database;private readonly SyncStore _store;private readonly DpapiSecretVault _vault;private readonly LocalIdentity _identity;private readonly X509Certificate2 _certificate;private readonly HubConfiguration? _hub;private readonly Func<int> _localPort;
    private readonly string _root,_jobs;private readonly SemaphoreSlim _wake=new(0,1);private readonly CancellationTokenSource _shutdown=new();private readonly Task _worker;

    public SourceAppIconService(string dataRoot,PurePasteDatabase database,SyncStore store,DpapiSecretVault vault,LocalIdentity identity,X509Certificate2 certificate,HubConfiguration? hub,Func<int> localPort)
    {_database=database;_store=store;_vault=vault;_identity=identity;_certificate=certificate;_hub=hub;_localPort=localPort;_root=Path.Combine(dataRoot,"app-icons");_jobs=Path.Combine(_root,"jobs");Directory.CreateDirectory(_jobs);_worker=Task.Run(()=>RunAsync(_shutdown.Token));_=Task.Run(()=>QueueKnownSourcesAsync(_shutdown.Token));Signal();}

    public SourceAppPayload? TryGet(string? path)=>path is not null&&_cache.TryGetValue(path,out var value)?value:null;
    public void Queue(string? path){if(!string.IsNullOrWhiteSpace(path)&&File.Exists(path))_=PrepareUploadAsync(path,_shutdown.Token);}
    public void QueueInbound(SourceAppPayload? app,string senderDeviceId,string sourceKind,string spaceId,long epoch)
    {
        if(app?.IconHash is null||File.Exists(Path.Combine(_root,app.IconHash+".png")))return;var id=$"download-{spaceId}-{epoch}-{app.IconHash}";if(!File.Exists(JobPath(id)))Persist(new AppIconJob(id,"download_seed",app.IconHash,null,senderDeviceId,sourceKind,spaceId,epoch,0,null,[],State:"seed"));Signal();
    }
    public void Signal(){try{_wake.Release();}catch(SemaphoreFullException){}}

    private async Task PrepareUploadAsync(string path,CancellationToken ct)
    {
        try
        {
            if(_cache.TryGetValue(path,out var cached)){var cachedPng=Path.Combine(_root,cached.IconHash+".png");if(File.Exists(cachedPng))await CreateUploadSeedAsync(path,cached.IconHash!,await File.ReadAllBytesAsync(cachedPng,ct),ct);return;}
            var png=await Application.Current.Dispatcher.InvokeAsync(()=>Extract(path));if(png is null)return;var hash=Convert.ToHexStringLower(SHA256.HashData(png));var target=Path.Combine(_root,hash+".png");if(!File.Exists(target))await AtomicWriteAsync(target,png,ct);var payload=new SourceAppPayload("windows:"+Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(path))),Path.GetFileNameWithoutExtension(path),hash,null,null);_cache[path]=payload;await UpdateDatabaseAsync(path,hash,ct);await CreateUploadSeedAsync(path,hash,png,ct);
        }
        catch(OperationCanceledException)when(ct.IsCancellationRequested){}catch{}
    }

    private async Task CreateUploadSeedAsync(string path,string hash,byte[] png,CancellationToken ct)
    {
        var state=await _database.GetSyncStateAsync(ct);var enc=_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key");if(enc is null)return;var id=$"upload-{state.SpaceId}-{state.KeyEpoch}-{hash}";if(File.Exists(JobPath(id))){Signal();return;}var envelope=SyncCrypto.SealAppIconEnvelope(png,enc,state.SpaceId,state.KeyEpoch,hash);var encrypted=EnvelopeCachePath(state.SpaceId,state.KeyEpoch,hash);await AtomicWriteAsync(encrypted,envelope,ct);Persist(new AppIconJob(id,"upload_seed",hash,path,null,"local",state.SpaceId,state.KeyEpoch,0,null,[],encrypted,State:"seed"));Signal();
    }

    private async Task RunAsync(CancellationToken ct)
    {
        while(!ct.IsCancellationRequested)
        {
            await _wake.WaitAsync(ct);await NormalizeAndCleanupAsync(ct);var seeds=ReadJobs().Where(j=>j.State=="seed").ToArray();foreach(var seed in seeds)if(seed.Direction=="upload_seed")await ExpandUploadRoutesAsync(seed,ct);else if(seed.Direction=="download_seed")await ExpandDownloadRoutesAsync(seed,ct);
            var uploads=ReadJobs().Where(j=>j.Direction=="upload_route"&&j.State=="pending"&&IsDue(j)).ToArray();var downloads=ReadJobs().Where(j=>j.Direction=="download_seed"&&j.State=="seed").ToArray();await Task.WhenAll(uploads.Select(j=>ProcessUploadRouteAsync(j,ct)).Concat(downloads.Select(j=>ProcessDownloadSeedAsync(j,ct))));
        }
    }

    private async Task NormalizeAndCleanupAsync(CancellationToken ct)
    {
        var state=await _database.GetSyncStateAsync(ct);var jobs=ReadJobs().ToArray();foreach(var legacy in jobs.Where(j=>(j.Direction is "upload" or "download")&&j.TargetScope is null)){Persist(legacy with{Direction=legacy.Direction=="upload"?"upload_seed":"download_seed",State="seed",LastError=null});}
        jobs=ReadJobs().ToArray();foreach(var stale in jobs.Where(j=>j.SpaceId!=state.SpaceId||j.KeyEpoch!=state.KeyEpoch).OrderBy(j=>j.Direction.EndsWith("seed",StringComparison.Ordinal)?1:0))Delete(stale.Id,stale.Direction=="upload_seed"?stale.EnvelopePath:null);
    }

    private async Task ExpandUploadRoutesAsync(AppIconJob seed,CancellationToken ct)
    {
        var routes=await _store.GetPeerRoutesAsync(ct);foreach(var peer in routes)EnsureRoute(seed,"upload_route","peer:"+peer.DeviceId,seed.CompletedTargets.Contains("peer:"+peer.DeviceId,StringComparer.Ordinal));if(_hub is not null)EnsureRoute(seed,"upload_route","hub",seed.CompletedTargets.Contains("hub",StringComparer.Ordinal));
    }

    private async Task ExpandDownloadRoutesAsync(AppIconJob seed,CancellationToken ct)
    {
        if(seed.SenderDeviceId is not null)EnsureRoute(seed,"download_route","peer:"+seed.SenderDeviceId,false);if(_hub is not null)EnsureRoute(seed,"download_route","hub",false);await Task.CompletedTask;
    }

    private void EnsureRoute(AppIconJob seed,string direction,string target,bool completed)
    {
        var id=RouteId(direction,seed.Id,target);if(File.Exists(JobPath(id)))return;Persist(new AppIconJob(id,direction,seed.Hash,seed.SourcePath,seed.SenderDeviceId,seed.SourceKind,seed.SpaceId,seed.KeyEpoch,0,null,[],seed.EnvelopePath,target,null,completed?"completed":"pending"));
    }

    private async Task ProcessUploadRouteAsync(AppIconJob route,CancellationToken ct)
    {
        try
        {
            var envelope=await File.ReadAllBytesAsync(route.EnvelopePath??throw new InvalidDataException("icon_envelope_missing"),ct);if(route.TargetScope=="hub")
            {
                if(_hub is null)throw new IOException("hub_not_configured");using var client=new HttpClient(SecureEndpoint.NoRedirectHandler()){BaseAddress=_hub.BaseUri};await PutAsync(client,new HubRequestAuthenticator(_identity,route.SpaceId,_hub.Token),route.Hash,envelope,route.KeyEpoch,ct);
            }
            else
            {
                var peerId=RequirePeer(route.TargetScope);var peer=await _store.FindPeerAsync(peerId,ct)??throw new IOException("peer_route_missing");var localPort=_localPort();if(localPort<=0)throw new IOException("lan_disabled");using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);using var client=new HttpClient(handler){BaseAddress=new Uri($"https://{FormatHost(peer.Host)}:{peer.Port}")};var key=_vault.TryGet(route.SpaceId,route.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");await PutAsync(client,new LanRequestAuthenticator(_identity,route.SpaceId,key,localPort),route.Hash,envelope,route.KeyEpoch,ct);
            }
            Persist(route with{State="completed",Attempts=0,NextRetryAt=null,LastError=null});
        }
        catch(OperationCanceledException)when(ct.IsCancellationRequested){throw;}catch(Exception ex){FailRoute(route,ex,ct);}
    }

    private async Task ProcessDownloadSeedAsync(AppIconJob seed,CancellationToken ct)
    {
        if(File.Exists(Path.Combine(_root,seed.Hash+".png"))){CompleteDownloadRoutes(seed,"cache");Delete(seed.Id);return;}var routes=ReadJobs().Where(j=>j.Direction=="download_route"&&j.Id.StartsWith(RoutePrefix("download_route",seed.Id),StringComparison.Ordinal)&&j.State=="pending").OrderBy(j=>j.TargetScope=="hub"?1:0).ToArray();
        foreach(var route in routes.Where(IsDue))
        {
            try
            {
                var envelope=await DownloadRouteAsync(route,ct);await CommitDownloadedIconAsync(seed,envelope,ct);Persist(route with{State="completed",Attempts=0,NextRetryAt=null,LastError=null});CompleteDownloadRoutes(seed,route.TargetScope??"unknown");Delete(seed.Id);return;
            }
            catch(OperationCanceledException)when(ct.IsCancellationRequested){throw;}catch(Exception ex){FailRoute(route,ex,ct);}
        }
        var next=routes.Where(j=>j.State=="pending").Select(DueAt).Where(t=>t is not null).Order().FirstOrDefault();if(next is not null)Schedule(Max(TimeSpan.FromMilliseconds(100),next.Value-DateTimeOffset.UtcNow),ct);
    }

    private async Task<byte[]> DownloadRouteAsync(AppIconJob route,CancellationToken ct)
    {
        if(route.TargetScope=="hub")
        {
            if(_hub is null)throw new IOException("hub_not_configured");using var hubClient=new HttpClient(SecureEndpoint.NoRedirectHandler()){BaseAddress=_hub.BaseUri};return await GetAsync(hubClient,new HubRequestAuthenticator(_identity,route.SpaceId,_hub.Token),route.Hash,route.KeyEpoch,ct);
        }
        var peerId=RequirePeer(route.TargetScope);var peer=await _store.FindPeerAsync(peerId,ct)??throw new IOException("peer_route_missing");var localPort=_localPort();if(localPort<=0)throw new IOException("lan_disabled");using var handler=DeviceCertificateStore.CreatePinnedHandler(_certificate,peer.SpkiPin);using var client=new HttpClient(handler){BaseAddress=new Uri($"https://{FormatHost(peer.Host)}:{peer.Port}")};var key=_vault.TryGet(route.SpaceId,route.KeyEpoch,"lan_auth_key")??throw new InvalidDataException("missing_lan_key");return await GetAsync(client,new LanRequestAuthenticator(_identity,route.SpaceId,key,localPort),route.Hash,route.KeyEpoch,ct);
    }

    private async Task CommitDownloadedIconAsync(AppIconJob seed,byte[] envelope,CancellationToken ct)
    {
        var enc=_vault.TryGet(seed.SpaceId,seed.KeyEpoch,"enc_key")??throw new InvalidDataException("missing_epoch_key");var plaintext=SyncCrypto.OpenAppIconEnvelope(envelope,enc,seed.SpaceId,seed.KeyEpoch,seed.Hash);if(Convert.ToHexStringLower(SHA256.HashData(plaintext))!=seed.Hash)throw new InvalidDataException("icon_hash_mismatch");await AtomicWriteAsync(EnvelopeCachePath(seed.SpaceId,seed.KeyEpoch,seed.Hash),envelope,ct);await AtomicWriteAsync(Path.Combine(_root,seed.Hash+".png"),plaintext,ct);
    }

    private void CompleteDownloadRoutes(AppIconJob seed,string satisfiedBy)
    {
        foreach(var route in ReadJobs().Where(j=>j.Direction=="download_route"&&j.Id.StartsWith(RoutePrefix("download_route",seed.Id),StringComparison.Ordinal)))Persist(route with{State="completed",Attempts=route.TargetScope==satisfiedBy?0:route.Attempts,NextRetryAt=null,LastError=route.TargetScope==satisfiedBy?null:"satisfied_by:"+satisfiedBy});
    }

    private void FailRoute(AppIconJob route,Exception error,CancellationToken ct)
    {
        var latest=TryRead(JobPath(route.Id))??route;var attempts=latest.Attempts+1;var delay=TimeSpan.FromSeconds(RetrySeconds[Math.Min(attempts-1,RetrySeconds.Length-1)]);Persist(latest with{State="pending",Attempts=attempts,NextRetryAt=DateTimeOffset.UtcNow.Add(delay).ToString(Rfc3339Milliseconds.Format),LastError=error.GetType().Name+":"+error.Message});Schedule(delay,ct);
    }

    private void Schedule(TimeSpan delay,CancellationToken ct)=>_=Task.Run(async()=>{try{await Task.Delay(delay,ct);Signal();}catch(OperationCanceledException){}},ct);
    private static async Task PutAsync(HttpClient client,IRequestAuthenticator auth,string hash,byte[] envelope,long epoch,CancellationToken ct){var path=$"/v2/assets/app-icon/{hash}";using var content=new ByteArrayContent(envelope);content.Headers.ContentType=new MediaTypeHeaderValue("application/octet-stream");using var request=new HttpRequestMessage(HttpMethod.Put,path){Content=content};await auth.ApplyAsync(request,path,epoch,ct);using var response=await client.SendAsync(request,ct);response.EnsureSuccessStatusCode();}
    private static async Task<byte[]> GetAsync(HttpClient client,IRequestAuthenticator auth,string hash,long epoch,CancellationToken ct){var path=$"/v2/assets/app-icon/{hash}";using var request=new HttpRequestMessage(HttpMethod.Get,path);await auth.ApplyAsync(request,path,epoch,ct);using var response=await client.SendAsync(request,ct);response.EnsureSuccessStatusCode();if(!response.Headers.TryGetValues("X-Key-Epoch",out var epochs)||epochs.SingleOrDefault()!=epoch.ToString())throw new InvalidDataException("key_epoch_mismatch");if(response.Content.Headers.ContentType?.MediaType!="application/octet-stream")throw new InvalidDataException("invalid_icon_content_type");var bytes=await response.Content.ReadAsByteArrayAsync(ct);if(bytes.Length is <34 or >131072)throw new InvalidDataException("invalid_icon_length");return bytes;}

    private static byte[]? Extract(string path){var info=new Win32Native.SHFILEINFO();if(Win32Native.SHGetFileInfo(path,0,ref info,(uint)System.Runtime.InteropServices.Marshal.SizeOf<Win32Native.SHFILEINFO>(),Win32Native.SHGFI_ICON|Win32Native.SHGFI_LARGEICON)==IntPtr.Zero||info.hIcon==IntPtr.Zero)return null;try{var image=Imaging.CreateBitmapSourceFromHIcon(info.hIcon,Int32Rect.Empty,BitmapSizeOptions.FromWidthAndHeight(64,64));image.Freeze();var encoder=new PngBitmapEncoder();encoder.Frames.Add(BitmapFrame.Create(image));using var stream=new MemoryStream();encoder.Save(stream);return stream.ToArray();}finally{Win32Native.DestroyIcon(info.hIcon);}}
    private async Task UpdateDatabaseAsync(string path,string hash,CancellationToken ct){await using var c=new SqliteConnection(_database.ConnectionString);await c.OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="UPDATE clipboard_apps SET icon_hash=$hash,updated_at=$now WHERE id=$id";command.Parameters.AddWithValue("$hash",hash);command.Parameters.AddWithValue("$now",Rfc3339Milliseconds.Now());command.Parameters.AddWithValue("$id",path);await command.ExecuteNonQueryAsync(ct);}
    private async Task QueueKnownSourcesAsync(CancellationToken ct){try{var known=new List<(string Id,string Hash)>();await using(var c=new SqliteConnection(_database.ConnectionString)){await c.OpenAsync(ct);await using var command=c.CreateCommand();command.CommandText="SELECT id,icon_hash FROM clipboard_apps WHERE icon_hash IS NOT NULL";await using var reader=await command.ExecuteReaderAsync(ct);while(await reader.ReadAsync(ct))known.Add((reader.GetString(0),reader.GetString(1)));}foreach(var source in known){var pngPath=Path.Combine(_root,source.Hash+".png");if(File.Exists(pngPath)){_cache[source.Id]=new SourceAppPayload("windows:"+Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(source.Id))),Path.GetFileNameWithoutExtension(source.Id),source.Hash,null,null);await CreateUploadSeedAsync(source.Id,source.Hash,await File.ReadAllBytesAsync(pngPath,ct),ct);}else Queue(source.Id);}}catch(OperationCanceledException)when(ct.IsCancellationRequested){}catch{}}

    private IEnumerable<AppIconJob> ReadJobs(){foreach(var path in Directory.EnumerateFiles(_jobs,"*.json"))if(TryRead(path) is{} job)yield return job;}
    private static bool IsDue(AppIconJob job){var due=DueAt(job);return due is null||due<=DateTimeOffset.UtcNow;}
    private static DateTimeOffset? DueAt(AppIconJob job){if(job.NextRetryAt is null)return null;return DateTimeOffset.TryParseExact(job.NextRetryAt,Rfc3339Milliseconds.Format,System.Globalization.CultureInfo.InvariantCulture,System.Globalization.DateTimeStyles.None,out var value)?value:null;}
    private AppIconJob? TryRead(string path){try{return JsonSerializer.Deserialize<AppIconJob>(File.ReadAllText(path));}catch{return null;}}
    private void Persist(AppIconJob job){var destination=JobPath(job.Id);var temp=destination+".tmp";File.WriteAllText(temp,JsonSerializer.Serialize(job));File.Move(temp,destination,true);}
    private void Delete(string id,string? envelopePath=null){var path=JobPath(id);if(File.Exists(path))File.Delete(path);if(envelopePath is not null&&File.Exists(envelopePath))File.Delete(envelopePath);}
    private string JobPath(string id)=>Path.Combine(_jobs,id+".json");
    private static string RouteId(string direction,string seedId,string target)=>RoutePrefix(direction,seedId)+Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(target)))[..16];
    private static string RoutePrefix(string direction,string seedId)=>direction+"-"+seedId+"-";
    private static string RequirePeer(string? target)=>target is not null&&target.StartsWith("peer:",StringComparison.Ordinal)&&target.Length>5?target[5..]:throw new InvalidDataException("invalid_icon_route");
    private static TimeSpan Max(TimeSpan left,TimeSpan right)=>left>=right?left:right;
    private static async Task AtomicWriteAsync(string path,byte[] bytes,CancellationToken ct){var temp=path+".tmp";await File.WriteAllBytesAsync(temp,bytes,ct);File.Move(temp,path,true);}
    private string EnvelopeCachePath(string spaceId,long epoch,string hash){var directory=Path.Combine(_root,"envelopes",spaceId,epoch.ToString());Directory.CreateDirectory(directory);return Path.Combine(directory,hash+".bin");}
    private static string FormatHost(string host)=>host.Contains(':')?$"[{host}]":host;
    public async ValueTask DisposeAsync(){_shutdown.Cancel();Signal();try{await _worker;}catch(OperationCanceledException){} _wake.Dispose();_shutdown.Dispose();}
}
