using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Media.Imaging;
using Microsoft.Win32;
using PurePaste.Clipboard;
using PurePaste.Crypto;
using PurePaste.Storage;
using PurePaste.Sync;
using PurePaste.Views;

namespace PurePaste;

public partial class App : Application
{
    private DockWindow? _dockWindow;
    private PurePasteDatabase? _database;
    private ClipboardCaptureService? _capture;
    private ThumbnailService? _thumbnails;
    private System.Security.Cryptography.X509Certificates.X509Certificate2? _certificate;
    private readonly CancellationTokenSource _shutdown=new();
    private RuntimeSettings _settings=new();
    private PairingService? _pairing;
    private PairingClient? _pairingClient;
    private SyncRuntimeCoordinator? _runtime;
    private DiskQuotaLeaseManager? _quota;
    private DpapiSecretVault? _vault;

    public LocalIdentity Identity{get;private set;}=null!;
    public string DataRoot{get;private set;}=null!;
    public LocalMutationService Mutations{get;private set;}=null!;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        try
        {
            DataRoot=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"PurePaste");Directory.CreateDirectory(DataRoot);
            Identity=LocalIdentityStore.LoadOrCreate(DataRoot);_settings=RuntimeSettingsStore.Load(DataRoot);if(_settings.HubUrl is not null){if(!Uri.TryCreate(_settings.HubUrl,UriKind.Absolute,out var configuredHub))throw new InvalidDataException("invalid_hub_url");SecureEndpoint.RequireHttps(configuredHub,"hub_url");}
            var policy=new ClipboardPolicy(_settings.IgnorePasswordManagers,!_settings.CollectSecrets,_settings.RedactSecrets,_settings.SyncSensitive,_settings.DeleteFavoriteItems,_settings.DeleteFavoriteItemsOnlyInFavoriteGroup);
            _database=new PurePasteDatabase(Path.Combine(DataRoot,"purepaste.sqlite3"));await _database.InitializeAsync(_shutdown.Token);
            _quota=new DiskQuotaLeaseManager(DataRoot,_database,_settings.LocalQuotaBytes);await _quota.ReconcileAsync(_shutdown.Token);await _quota.EvictOverQuotaAsync(_shutdown.Token);
            var state=await _database.GetSyncStateAsync(_shutdown.Token);_vault=new DpapiSecretVault(DataRoot);
            if(string.IsNullOrEmpty(state.SpaceId)){var id=Guid.NewGuid().ToString("D");_vault.PutEpoch(id,1,SyncCrypto.GenerateGroupKey());await _database.AtomicSwitchSpaceAsync(id,"我的空间",1,_shutdown.Token);state=await _database.GetSyncStateAsync(_shutdown.Token);}

            var store=new SyncStore(_database);var routes=new LanRouteGenerations();var certificateStore=new DeviceCertificateStore(_vault,Identity.DeviceId);_certificate=certificateStore.LoadOrCreate();var pin=DeviceCertificateStore.SpkiPin(_certificate);_thumbnails=new ThumbnailService(_database,DataRoot,_quota);var loopGuard=new ClipboardLoopGuard();ClipboardCaptureService? capture=null;SyncRuntimeCoordinator? runtime=null;
            var materializer=new InboundPayloadMaterializer(DataRoot,(app,sender,source,space,epoch)=>runtime?.QueueInboundIcon(app,sender,source,space,epoch));
            async Task AutoWrite(ItemPayload item)
            {
                if(!_settings.AutoWriteClipboard||capture is null)return;
                switch(item.Kind)
                {
                    case "text":capture.RegisterInboundCandidate(item.Content,null);await capture.WriteTextAsync(item.Content,item.Id,_shutdown.Token);break;
                    case "image" when item.Blob is null:
                        var path=ResolveDataPath(item.Content);if(File.Exists(path)){using var stream=File.OpenRead(path);var image=BitmapFrame.Create(stream,BitmapCreateOptions.PreservePixelFormat,BitmapCacheOption.OnLoad);image.Freeze();capture.RegisterInboundCandidate(null,image);await capture.WriteImageAsync(image,_shutdown.Token);}break;
                    case "files" when item.Blob is null:
                        var files=JsonSerializer.Deserialize<string[]>(item.Content);if(files is not null&&files.All(path=>File.Exists(path)||Directory.Exists(path)))await capture.WriteFilesAsync(files,_shutdown.Token);break;
                }
            }
            async Task BlobAutoWrite(string kind,string content)
            {
                if(!_settings.AutoWriteClipboard||capture is null)return;
                if(kind=="image"){var path=ResolveDataPath(content);using var stream=File.OpenRead(path);var image=BitmapFrame.Create(stream,BitmapCreateOptions.PreservePixelFormat,BitmapCacheOption.OnLoad);image.Freeze();capture.RegisterInboundCandidate(null,image);await capture.WriteImageAsync(image,_shutdown.Token);}
                else if(kind=="files"){var files=JsonSerializer.Deserialize<string[]>(content);if(files is not null)await capture.WriteFilesAsync(files,_shutdown.Token);}
            }

            var rotation=new KeyRotationService(_database,_vault,Identity.DeviceId);
            PairBootstrap Bootstrap(){var current=_database.GetSyncStateAsync().GetAwaiter().GetResult();var group=_vault.TryGet(current.SpaceId,current.KeyEpoch,"group_key")??throw new InvalidOperationException("missing_group_key");var token=_vault.TryGet(current.SpaceId,current.KeyEpoch,"hub_token");return new PairBootstrap(current.SpaceId,current.SpaceName,current.KeyEpoch,group,_settings.HubUrl,token is null?null:Encoding.UTF8.GetString(token),Identity.DeviceId,Identity.DeviceName,pin);}
            _pairing=new PairingService(_vault,Identity,pin,Bootstrap,store);_pairingClient=new PairingClient(Identity,_certificate,_database,store,_vault);
            runtime=new SyncRuntimeCoordinator(DataRoot,_database,store,_vault,Identity,_certificate,routes,materializer,_pairing,rotation,new BlobStore(DataRoot,_database,_quota),_quota,AutoWrite,BlobAutoWrite);_runtime=runtime;
            var preparer=new OutboundPayloadPreparer(DataRoot,_quota,path=>runtime.TryGetIcon(path));
            async Task OnCapture(ClipboardItemDraft item)
            {
                runtime.QueueIcon(item.SourceAppId);var current=await _database.GetSyncStateAsync(_shutdown.Token);var enc=_vault.TryGet(current.SpaceId,current.KeyEpoch,"enc_key")??throw new InvalidOperationException("missing_epoch_key");var blobKey=_vault.TryGet(current.SpaceId,current.KeyEpoch,"blob_id_key")??throw new InvalidOperationException("missing_blob_id_key");var targets=(await store.GetPeerRoutesAsync(_shutdown.Token)).Select(p=>"peer:"+p.DeviceId).ToList();if(runtime.HubConfigured)targets.Add("hub");PreparedOutboundPayload? prepared=null;
                try
                {
                    if(!item.IsSensitive||_settings.SyncSensitive)prepared=await preparer.PrepareAsync(item,current,enc,blobKey,_shutdown.Token);Func<long,PendingOutboxEvent?>? factory=prepared is null?null:seq=>EventEnvelopeFactory.Create(prepared.Payload,"upsert_item",item.Id,item.SourceRevision,item.CreatedAt,current,Identity.DeviceId,seq,enc,targets);
                    var stored=await _database.StoreCaptureAsync(item,factory,prepared?.BlobTransfer,_settings.SyncSensitive,_shutdown.Token);if(prepared?.BlobTransfer?.QuotaLeaseId is{} leaseId){if(stored)await _quota.ReleaseAsync(leaseId,true,_shutdown.Token);else if(_quota.TryRead(leaseId) is{} lease)await _quota.RollbackAsync(lease,_shutdown.Token);}if(!stored)return;
                }
                catch
                {
                    if(prepared?.BlobTransfer?.QuotaLeaseId is{} leaseId&&_quota.TryRead(leaseId) is{} lease)await _quota.RollbackAsync(lease,CancellationToken.None);throw;
                }
                if(item.Kind=="image")_thumbnails.Queue(new ThumbnailWork(item.Id,item.SourceRevision,ResolveDataPath(item.Content)));runtime.Signal();if(_dockWindow is not null)await _dockWindow.ReloadAsync();await _quota.EvictOverQuotaAsync(_shutdown.Token);
            }
            capture=new ClipboardCaptureService(Identity.DeviceId,Identity.DeviceName,DataRoot,policy,loopGuard,OnCapture);_capture=capture;
            await runtime.StartAsync(_settings,_shutdown.Token);
            Mutations=new LocalMutationService(_database,store,_vault,Identity,()=>runtime.HubConfigured,runtime.Signal,()=>_settings.SyncSensitive);
            try{await _pairingClient.ResumePendingConfirmAsync(runtime.SuspendAsync,ApplyPairingOutcomeAsync,_shutdown.Token);}catch(OperationCanceledException)when(_shutdown.IsCancellationRequested){throw;}catch{await runtime.RebuildAsync(_settings,_shutdown.Token);}
            SystemEvents.PowerModeChanged+=OnPowerModeChanged;_dockWindow=new DockWindow(_database,_capture,policy,Mutations);_dockWindow.Show();
        }
        catch(Exception ex){MessageBox.Show($"PurePaste 初始化失败：{ex.Message}","PurePaste",MessageBoxButton.OK,MessageBoxImage.Error);Shutdown(-1);}
    }

    public async Task<PairingOutcome> PairAsync(PairTarget target,Func<string,CancellationToken,Task<bool>> confirmSas,bool replaceExistingSpace,CancellationToken ct=default)
    {
        if(_pairingClient is null||_runtime is null)throw new InvalidOperationException("同步引擎未初始化");
        try{return await _pairingClient.PairAsync(target,confirmSas,replaceExistingSpace,_runtime.SuspendAsync,ApplyPairingOutcomeAsync,ct);}
        catch{await _runtime.RebuildAsync(_settings,CancellationToken.None);throw;}
    }

    private async Task ApplyPairingOutcomeAsync(PairingOutcome outcome,CancellationToken ct)
    {
        _settings=_settings with{HubUrl=outcome.HubUrl};RuntimeSettingsStore.Save(DataRoot,_settings);if(_runtime is not null)await _runtime.RebuildAsync(_settings,ct);
    }

    public async Task SetLanEnabledAsync(bool enabled,CancellationToken ct=default)
    {
        if(_runtime is null)throw new InvalidOperationException("同步引擎未初始化");_settings=_settings with{LanEnabled=enabled};RuntimeSettingsStore.Save(DataRoot,_settings);await _runtime.SetLanEnabledAsync(enabled,ct);
    }
    public void ConfirmIncomingPair(string requestId,bool accepted)=>_pairing?.ConfirmLocally(requestId,accepted);
    public Task<long> RotateKeysAsync(string? newHubToken,CancellationToken ct=default)=>_runtime?.RotateAsync(newHubToken,ct)??throw new InvalidOperationException("同步引擎未初始化");
    public async Task ConfigureHubAsync(Uri baseUri,string hubToken,CancellationToken ct=default)
    {
        var secure=SecureEndpoint.RequireHttps(baseUri,"hub_url");if(string.IsNullOrWhiteSpace(hubToken)||_database is null||_vault is null)throw new ArgumentException("hub_token_required",nameof(hubToken));var state=await _database.GetSyncStateAsync(ct);_vault.Put(state.SpaceId,state.KeyEpoch,"hub_token",Encoding.UTF8.GetBytes(hubToken));_settings=_settings with{HubUrl=secure.AbsoluteUri};RuntimeSettingsStore.Save(DataRoot,_settings);await RequireRuntime().RebuildAsync(_settings,ct);
    }
    public Task ValidateHubHealthAsync(CancellationToken ct=default)=>RequireRuntime().ValidateHubHealthAsync(ct);
    public Task<JsonDocument> ListHubDevicesAsync(CancellationToken ct=default)=>RequireRuntime().ListHubDevicesAsync(ct);
    public Task<JsonDocument> ListCloudRecordsAsync(long? before=null,int limit=100,CancellationToken ct=default)=>RequireRuntime().ListCloudRecordsAsync(before,limit,ct);
    public Task RegisterHubDeviceAsync(string appVersion,CancellationToken ct=default)=>RequireRuntime().RegisterHubDeviceAsync(appVersion,ct);
    public Task RevokeHubDeviceAsync(string deviceId,CancellationToken ct=default)=>RequireRuntime().RevokeHubDeviceAsync(deviceId,ct);
    public Task DeleteCloudRecordAsync(long sequence,CancellationToken ct=default)=>RequireRuntime().DeleteCloudRecordAsync(sequence,ct);
    public Task<JsonDocument> ClearCloudRecordsAsync(long through,string spaceId,bool deleteBlobs,CancellationToken ct=default)=>RequireRuntime().ClearCloudRecordsAsync(through,spaceId,deleteBlobs,ct);

    private SyncRuntimeCoordinator RequireRuntime()=>_runtime??throw new InvalidOperationException("同步引擎未初始化");
    private string ResolveDataPath(string relative){var path=Path.GetFullPath(Path.Combine(DataRoot,relative));if(!path.StartsWith(Path.GetFullPath(DataRoot)+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("path_escape");return path;}
    private void OnPowerModeChanged(object sender,PowerModeChangedEventArgs e){if(e.Mode!=PowerModes.Resume)return;_runtime?.ForceReconnect();if(_quota is not null)_=Task.Run(async()=>{await _quota.ReconcileAsync(_shutdown.Token);await _quota.EvictOverQuotaAsync(_shutdown.Token);});}
    protected override async void OnExit(ExitEventArgs e){SystemEvents.PowerModeChanged-=OnPowerModeChanged;_shutdown.Cancel();if(_runtime is not null)await _runtime.DisposeAsync();if(_capture is not null)await _capture.DisposeAsync();if(_thumbnails is not null)await _thumbnails.DisposeAsync();if(_database is not null)await _database.DisposeAsync();_certificate?.Dispose();_shutdown.Dispose();base.OnExit(e);}
}
