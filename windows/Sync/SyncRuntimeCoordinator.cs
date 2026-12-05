using System.Security.Cryptography.X509Certificates;
using System.Text;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Owns exactly one transport generation. Space, epoch and token transitions replace the whole generation.</summary>
public sealed class SyncRuntimeCoordinator : IAsyncDisposable
{
    private readonly string _dataRoot;
    private readonly PurePasteDatabase _database;
    private readonly SyncStore _store;
    private readonly DpapiSecretVault _vault;
    private readonly LocalIdentity _identity;
    private readonly X509Certificate2 _certificate;
    private readonly LanRouteGenerations _routes;
    private readonly InboundPayloadMaterializer _materializer;
    private readonly PairingService _pairing;
    private readonly KeyRotationService _rotation;
    private readonly BlobStore _blobStore;
    private readonly DiskQuotaLeaseManager _quota;
    private readonly Func<ItemPayload,Task> _autoWrite;
    private readonly Func<string,string,Task> _blobAutoWrite;
    private readonly SemaphoreSlim _transition=new(1,1);
    private RuntimeSettings _settings=new();
    private long _generation;
    private LanSyncServer? _lanServer;
    private LanDiscoveryService? _discovery;
    private LanBackfillClient? _backfill;
    private HubClient? _hub;
    private OutboxDispatcher? _outbox;
    private BlobTransferRuntime? _blobs;
    private SourceAppIconService? _icons;
    public event Action<DiscoveredPeer>? PeerDiscovered;

    public SyncRuntimeCoordinator(string dataRoot,PurePasteDatabase database,SyncStore store,DpapiSecretVault vault,LocalIdentity identity,X509Certificate2 certificate,LanRouteGenerations routes,InboundPayloadMaterializer materializer,PairingService pairing,KeyRotationService rotation,BlobStore blobStore,DiskQuotaLeaseManager quota,Func<ItemPayload,Task> autoWrite,Func<string,string,Task> blobAutoWrite)
    {_dataRoot=dataRoot;_database=database;_store=store;_vault=vault;_identity=identity;_certificate=certificate;_routes=routes;_materializer=materializer;_pairing=pairing;_rotation=rotation;_blobStore=blobStore;_quota=quota;_autoWrite=autoWrite;_blobAutoWrite=blobAutoWrite;}

    public long Generation=>Interlocked.Read(ref _generation);
    public int LocalPort=>_lanServer?.Port??0;
    public bool HubConfigured=>_hub is not null;
    public SourceAppPayload? TryGetIcon(string? path)=>_icons?.TryGet(path);
    public void QueueIcon(string? path)=>_icons?.Queue(path);
    public void QueueInboundIcon(SourceAppPayload? app,string sender,string source,string space,long epoch)=>_icons?.QueueInbound(app,sender,source,space,epoch);
    public void Signal(){_outbox?.Signal();_blobs?.Signal();_icons?.Signal();}
    public void ForceReconnect(){_hub?.ForceReconnect();Signal();}
    public Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct=default)=>_rotation.ReadHubTokenHandoffAsync(ct);
    public void ClearHubTokenHandoff()=>_rotation.ClearHubTokenHandoff();
    public Task ValidateHubHealthAsync(CancellationToken ct)=>RequireHub().ValidateHealthAsync(ct);
    public Task<System.Text.Json.JsonDocument> ListHubDevicesAsync(CancellationToken ct)=>RequireHub().ListDevicesAsync(ct);
    public Task<System.Text.Json.JsonDocument> ListCloudRecordsAsync(long? before,int limit,CancellationToken ct)=>RequireHub().ListCloudRecordsAsync(before,limit,ct);
    public Task RegisterHubDeviceAsync(string appVersion,CancellationToken ct)=>RequireHub().RegisterCurrentDeviceAsync(appVersion,ct);
    public Task RevokeHubDeviceAsync(string deviceId,CancellationToken ct)=>RequireHub().RevokeDeviceAsync(deviceId,ct);
    public Task DeleteCloudRecordAsync(long sequence,CancellationToken ct)=>RequireHub().DeleteCloudRecordAsync(sequence,ct);
    public Task<System.Text.Json.JsonDocument> ClearCloudRecordsAsync(long through,string space,bool deleteBlobs,CancellationToken ct)=>RequireHub().ClearCloudRecordsAsync(through,space,deleteBlobs,ct);

    public async Task StartAsync(RuntimeSettings settings,CancellationToken ct)
    {
        _settings=settings;await _transition.WaitAsync(ct);try{await BuildLockedAsync(ct);}finally{_transition.Release();}
    }

    public async Task SuspendAsync(CancellationToken ct)
    {
        await _transition.WaitAsync(ct);try{Interlocked.Increment(ref _generation);await StopLockedAsync();}finally{_transition.Release();}
    }

    public async Task RebuildAsync(RuntimeSettings settings,CancellationToken ct)
    {
        _settings=settings;await _transition.WaitAsync(ct);try{Interlocked.Increment(ref _generation);await StopLockedAsync();await BuildLockedAsync(ct);}finally{_transition.Release();}
    }

    public Task SetLanEnabledAsync(bool enabled,CancellationToken ct)=>RebuildAsync(_settings with{LanEnabled=enabled},ct);

    public async Task<long> RotateAsync(string? newHubToken,CancellationToken ct)
    {
        await _transition.WaitAsync(ct);
        try
        {
            var oldPort=LocalPort;var hubConfigured=_settings.HubEnabled&&!string.IsNullOrWhiteSpace(_settings.HubUrl);Interlocked.Increment(ref _generation);
            await StopClientsLockedAsync();
            var epoch=await _rotation.RotateAndDistributeAsync(_store,_certificate,oldPort,hubConfigured,hubConfigured?_settings.HubUrl:null,newHubToken,ct);
            if(_lanServer is not null){await _lanServer.DisposeAsync();_lanServer=null;}
            await BuildLockedAsync(ct);return epoch;
        }
        catch
        {
            if(_lanServer is not null){await _lanServer.DisposeAsync();_lanServer=null;}await BuildLockedAsync(CancellationToken.None);
            throw;
        }
        finally{_transition.Release();}
    }
    private async Task BuildLockedAsync(CancellationToken ct)
    {
        try
        {
        var generation=Interlocked.Increment(ref _generation);var state=await _database.GetSyncStateAsync(ct);var hubConfiguration=CreateHub(state);
        _icons=new SourceAppIconService(_dataRoot,_database,_store,_vault,_identity,_certificate,hubConfiguration,()=>LocalPort);
        _blobs=new BlobTransferRuntime(_dataRoot,_database,_store,_identity,_certificate,_vault,hubConfiguration,_quota,()=>LocalPort,_blobAutoWrite);_blobs.Start();
        if(_settings.LanEnabled)
        {
            _lanServer=new LanSyncServer(_identity,_database,_store,_vault,_certificate,_pairing,_rotation,_blobStore,_dataRoot,_routes,_materializer,_autoWrite,()=>_blobs?.Signal(),hubUrl=>_ = Task.Run(()=>RebuildForEpochAsync(generation,hubUrl)));
            await _lanServer.StartAsync(ct);
        }
        if(hubConfiguration is not null)
        {
            _hub=new HubClient(hubConfiguration,_identity,_database,_store,_vault,_materializer,_autoWrite,()=>_blobs?.Signal());_hub.Start();await _store.AddPendingRouteAsync("hub",ct);
        }
        _outbox=new OutboxDispatcher(_store,_database,_identity,_certificate,_vault,_hub,_routes,()=>LocalPort,generation,()=>Generation,state.SpaceId);_outbox.Start();
        if(_lanServer is not null)
        {
            _backfill=new LanBackfillClient(_database,_store,_identity,_certificate,_vault,_materializer,_autoWrite,()=>_blobs?.Signal(),()=>LocalPort);
            _discovery=new LanDiscoveryService(_identity.DeviceId,state.SpaceId,_identity.DeviceName,_lanServer.Port,peer=>OnDiscovered(peer,state.SpaceId,generation));_discovery.Start();
        }
        _rotation.MarkRuntimeAdopted(state.KeyEpoch);
        }
        catch{await StopLockedAsync();throw;}
    }

    private async Task RebuildForEpochAsync(long originatingGeneration,string? hubUrl)
    {
        try{if(Generation!=originatingGeneration)return;if(hubUrl is not null){_settings=_settings with{HubUrl=hubUrl};RuntimeSettingsStore.Save(_dataRoot,_settings);}await RebuildAsync(_settings,CancellationToken.None);}catch{}
    }

    private void OnDiscovered(DiscoveredPeer peer,string spaceId,long generation)
    {
        if(Generation!=generation)return;
        PeerDiscovered?.Invoke(peer);
        if(peer.SpaceId!=spaceId)return;
        _=Task.Run(async()=>
        {
            try
            {
                var known=await _store.FindPeerAsync(peer.DeviceId,CancellationToken.None);if(known is null||Generation!=generation)return;
                await _store.RefreshInboundRouteAsync(peer.DeviceId,peer.Host,peer.Port,CancellationToken.None);await _store.AddPendingRouteAsync("peer:"+peer.DeviceId,CancellationToken.None);
                if(Generation!=generation)return;_outbox?.Signal();_blobs?.Signal();_icons?.Signal();_backfill?.Trigger(known with{Host=peer.Host,Port=peer.Port});
            }
            catch{}
        });
    }

    private HubConfiguration? CreateHub(SyncState state)
    {
        if(!_settings.HubEnabled)return null;var token=_vault.TryGet(state.SpaceId,state.KeyEpoch,"hub_token");if(token is null||!Uri.TryCreate(_settings.HubUrl,UriKind.Absolute,out var uri)||!string.Equals(uri.Scheme,Uri.UriSchemeHttps,StringComparison.OrdinalIgnoreCase))return null;return new HubConfiguration(uri,Encoding.UTF8.GetString(token));
    }
    private HubClient RequireHub()=>_hub??throw new InvalidOperationException("hub_not_configured");

    private async Task StopClientsLockedAsync()
    {
        if(_discovery is not null){await _discovery.DisposeAsync();_discovery=null;}
        if(_backfill is not null){await _backfill.DisposeAsync();_backfill=null;}
        if(_icons is not null){await _icons.DisposeAsync();_icons=null;}
        if(_blobs is not null){await _blobs.DisposeAsync();_blobs=null;}
        if(_outbox is not null){await _outbox.DisposeAsync();_outbox=null;}
        if(_hub is not null){await _hub.DisposeAsync();_hub=null;}
    }

    private async Task StopLockedAsync()
    {
        await StopClientsLockedAsync();if(_lanServer is not null){await _lanServer.DisposeAsync();_lanServer=null;}
    }

    public async ValueTask DisposeAsync()
    {
        await _transition.WaitAsync();try{Interlocked.Increment(ref _generation);await StopLockedAsync();}finally{_transition.Release();_transition.Dispose();}
    }
}
