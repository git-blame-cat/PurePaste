using System.Collections.Concurrent;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Media.Imaging;
using Microsoft.Win32;
using PurePaste.Clipboard;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;
using PurePaste.Update;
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
    private WindowsUiStore? _uiStore;
    private SettingsWindow? _settingsWindow;
    private TrayIconService? _trayIcon;
    private string _localSpkiPin=string.Empty;
    private readonly ConcurrentDictionary<string,DiscoveredPeer> _nearby=new();

    public LocalIdentity Identity{get;private set;}=null!;
    public string DataRoot{get;private set;}=null!;
    public LocalMutationService Mutations{get;private set;}=null!;
    public WindowsUiStore UiStore=>_uiStore??throw new InvalidOperationException("UI 数据存储尚未初始化");
    public RuntimeSettings CurrentSettings=>_settings;
    public WindowsUpdateClient UpdateClient{get;private set;}=null!;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        try
        {
            DataRoot=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"PurePaste");Directory.CreateDirectory(DataRoot);
            Identity=LocalIdentityStore.LoadOrCreate(DataRoot);_settings=RuntimeSettingsStore.Load(DataRoot);if(_settings.RunAsAdmin&&!Win32Native.IsCurrentProcessElevated()&&!e.Args.Contains("--elevated-handoff",StringComparer.OrdinalIgnoreCase)&&UacHandoffService.RestartElevated()){Shutdown();return;}if(_settings.HubUrl is not null){if(!Uri.TryCreate(_settings.HubUrl,UriKind.Absolute,out var configuredHub))throw new InvalidDataException("invalid_hub_url");SecureEndpoint.RequireHttps(configuredHub,"hub_url");}
            var policy=CreateClipboardPolicy(_settings);
            _database=new PurePasteDatabase(Path.Combine(DataRoot,"purepaste.sqlite3"));await _database.InitializeAsync(_shutdown.Token);
            _uiStore=new WindowsUiStore(_database,DataRoot);UpdateClient=new WindowsUpdateClient(DataRoot);
            _quota=new DiskQuotaLeaseManager(DataRoot,_database,_settings.LocalQuotaBytes);await _quota.ReconcileAsync(_shutdown.Token);await _quota.EvictOverQuotaAsync(_shutdown.Token);
            var state=await _database.GetSyncStateAsync(_shutdown.Token);_vault=new DpapiSecretVault(DataRoot);
            if(string.IsNullOrEmpty(state.SpaceId)){var id=Guid.NewGuid().ToString("D");_vault.PutEpoch(id,1,SyncCrypto.GenerateGroupKey());await _database.AtomicSwitchSpaceAsync(id,"我的空间",1,_shutdown.Token);state=await _database.GetSyncStateAsync(_shutdown.Token);}

            var store=new SyncStore(_database);var routes=new LanRouteGenerations();var certificateStore=new DeviceCertificateStore(_vault,Identity.DeviceId);_certificate=certificateStore.LoadOrCreate();var pin=DeviceCertificateStore.SpkiPin(_certificate);_localSpkiPin=pin;_thumbnails=new ThumbnailService(_database,DataRoot,_quota);var loopGuard=new ClipboardLoopGuard();ClipboardCaptureService? capture=null;SyncRuntimeCoordinator? runtime=null;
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
            _pairing=new PairingService(_vault,Identity,pin,Bootstrap,store);_pairing.ApprovalRequested+=OnIncomingPairApproval;_pairingClient=new PairingClient(Identity,_certificate,_database,store,_vault);
            runtime=new SyncRuntimeCoordinator(DataRoot,_database,store,_vault,Identity,_certificate,routes,materializer,_pairing,rotation,new BlobStore(DataRoot,_database,_quota),_quota,AutoWrite,BlobAutoWrite);_runtime=runtime;
            runtime.PeerDiscovered+=peer=>_nearby[peer.DeviceId]=peer;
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
            SystemEvents.PowerModeChanged+=OnPowerModeChanged;_dockWindow=new DockWindow(UiStore,_capture,Mutations,_settings,DataRoot);
            _trayIcon=new TrayIconService(_dockWindow.ShowDock,ShowSettings,ShowTransferCenter,ExitApplication){Visible=_settings.ShowTrayIcon};
            StartupRegistrationService.Apply(_settings.RunAtStartup);
            if(!_settings.OnboardingCompleted)await ShowOnboardingAsync();
            if(!e.Args.Contains("--background",StringComparer.OrdinalIgnoreCase))_dockWindow.ShowDock();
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
        _settings=_settings with{HubUrl=outcome.HubUrl,HubEnabled=outcome.HubUrl is not null};RuntimeSettingsStore.Save(DataRoot,_settings);if(_runtime is not null)await _runtime.RebuildAsync(_settings,ct);
    }

    public async Task SetLanEnabledAsync(bool enabled,CancellationToken ct=default)
    {
        if(_runtime is null)throw new InvalidOperationException("同步引擎未初始化");_settings=_settings with{LanEnabled=enabled};RuntimeSettingsStore.Save(DataRoot,_settings);await _runtime.SetLanEnabledAsync(enabled,ct);
    }
    public void ConfirmIncomingPair(string requestId,bool accepted)=>_pairing?.ConfirmLocally(requestId,accepted);
    public Task<long> RotateKeysAsync(string? newHubToken,CancellationToken ct=default)=>_runtime?.RotateAsync(newHubToken,ct)??throw new InvalidOperationException("同步引擎未初始化");
    public Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct=default)=>RequireRuntime().ReadHubTokenHandoffAsync(ct);
    public void ClearHubTokenHandoff()=>RequireRuntime().ClearHubTokenHandoff();
    public Task CopyHubTokenAsync(string token,CancellationToken ct=default)=>_capture?.WriteTextAsync(token,"hub-token-handoff",ct)??throw new InvalidOperationException("剪贴板服务尚未初始化");
    public async Task ConfigureHubAsync(Uri baseUri,string hubToken,CancellationToken ct=default)
    {
        var secure=SecureEndpoint.RequireHttps(baseUri,"hub_url");if(string.IsNullOrWhiteSpace(hubToken)||_database is null||_vault is null)throw new ArgumentException("hub_token_required",nameof(hubToken));var state=await _database.GetSyncStateAsync(ct);_vault.Put(state.SpaceId,state.KeyEpoch,"hub_token",Encoding.UTF8.GetBytes(hubToken));_settings=_settings with{HubUrl=secure.AbsoluteUri,HubEnabled=true};RuntimeSettingsStore.Save(DataRoot,_settings);await RequireRuntime().RebuildAsync(_settings,ct);
    }
    public Task ValidateHubHealthAsync(CancellationToken ct=default)=>RequireRuntime().ValidateHubHealthAsync(ct);
    public Task<JsonDocument> ListHubDevicesAsync(CancellationToken ct=default)=>RequireRuntime().ListHubDevicesAsync(ct);
    public Task<JsonDocument> ListCloudRecordsAsync(long? before=null,int limit=100,CancellationToken ct=default)=>RequireRuntime().ListCloudRecordsAsync(before,limit,ct);
    public Task RegisterHubDeviceAsync(string appVersion,CancellationToken ct=default)=>RequireRuntime().RegisterHubDeviceAsync(appVersion,ct);
    public Task RevokeHubDeviceAsync(string deviceId,CancellationToken ct=default)=>RequireRuntime().RevokeHubDeviceAsync(deviceId,ct);
    public Task DeleteCloudRecordAsync(long sequence,CancellationToken ct=default)=>RequireRuntime().DeleteCloudRecordAsync(sequence,ct);
    public Task<JsonDocument> ClearCloudRecordsAsync(long through,string spaceId,bool deleteBlobs,CancellationToken ct=default)=>RequireRuntime().ClearCloudRecordsAsync(through,spaceId,deleteBlobs,ct);

    public Task<SyncState> GetSyncStateAsync(CancellationToken ct=default)=>_database?.GetSyncStateAsync(ct)??throw new InvalidOperationException("数据库尚未初始化");
    public IReadOnlyList<DiscoveredPeer> GetNearbyPeers()=>_nearby.Values.OrderBy(peer=>peer.Name,StringComparer.CurrentCultureIgnoreCase).ToArray();

    public async Task ApplySettingsAsync(RuntimeSettings settings,CancellationToken ct=default)
    {
        var previous=_settings;_settings=settings;RuntimeSettingsStore.Save(DataRoot,settings);StartupRegistrationService.Apply(settings.RunAtStartup);
        _capture?.UpdatePolicy(CreateClipboardPolicy(settings));_dockWindow?.ApplySettings(settings);
        if(_trayIcon is not null)_trayIcon.Visible=settings.ShowTrayIcon;
        if(_runtime is not null&&(previous.LanEnabled!=settings.LanEnabled||previous.HubEnabled!=settings.HubEnabled||previous.HubUrl!=settings.HubUrl))await _runtime.RebuildAsync(settings,ct);
    }

    public void ShowSettings()
    {
        if(_settingsWindow is {IsVisible:true}){_settingsWindow.Activate();return;}
        _settingsWindow=new SettingsWindow(this,UiStore,_settings);_settingsWindow.Closed+=(_,_)=>_settingsWindow=null;_settingsWindow.Show();
    }

    public void ShowTransferCenter()=>ManagementWindows.ShowTransferCenter(this,_dockWindow?.IsVisible==true?_dockWindow:null);
    public void ShowLanStatus()=>ShowLanStatus(_dockWindow?.IsVisible==true?_dockWindow:null);
    public void ShowLanStatus(Window? owner)=>ManagementWindows.ShowLanStatus(this,owner);
    public void ShowCloudStatus()=>ShowCloudStatus(_dockWindow?.IsVisible==true?_dockWindow:null);
    public void ShowCloudStatus(Window? owner)=>ManagementWindows.ShowCloudStatus(this,owner);
    public void ShowGroupManager()=>ManagementWindows.ShowGroupManager(this,_dockWindow?.IsVisible==true?_dockWindow:null);
    public Task ShowPreviewAsync(string id,Window owner)=>ManagementWindows.ShowPreviewAsync(this,id,owner);
    public void SignalSync()=>_runtime?.Signal();
    public void ForceReconnect()=>_runtime?.ForceReconnect();
    public void SaveDockHeight(double height){_settings=_settings with{DockHeight=Math.Clamp(height,260,720)};RuntimeSettingsStore.Save(DataRoot,_settings);}
    public void ExitApplication()=>Shutdown();

    public async Task ShowOnboardingAsync(Window? owner=null)
    {
        var window=new OnboardingWindow(_settings);if(owner is not null)window.Owner=owner;
        if(window.ShowDialog()==true&&window.Result is{} result)await ApplySettingsAsync(result);
    }

    public async Task<string> CreatePairingPayloadAsync(CancellationToken ct=default)
    {
        var state=await GetSyncStateAsync(ct);var port=RequireRuntime().LocalPort;if(port<=0)throw new InvalidOperationException("局域网同步未运行，无法生成可达配对二维码。");var host=LanInterfaces.ValidIpv4().FirstOrDefault()?.ToString()??throw new InvalidOperationException("未找到可用的局域网 IPv4 地址。");
        var payload=JsonSerializer.SerializeToUtf8Bytes(new{protocol_version=2,request_id=Guid.NewGuid().ToString("D"),device_id=Identity.DeviceId,tls_spki_sha256=_localSpkiPin,host,port,space_id=state.SpaceId,hub_url=_settings.HubEnabled?_settings.HubUrl:null});
        return "purepaste://pair?data="+SyncCrypto.Base64Url(payload);
    }

    public PairTarget ParsePairTarget(string value)
    {
        if(string.IsNullOrWhiteSpace(value))throw new InvalidDataException("配对载荷为空。");var text=value.Trim();
        if(Uri.TryCreate(text,UriKind.Absolute,out var link)&&link.Scheme.Equals("purepaste",StringComparison.OrdinalIgnoreCase))
        {
            var query=System.Web.HttpUtility.ParseQueryString(link.Query);var encoded=query["data"]??throw new InvalidDataException("配对链接缺少 data。");text=Encoding.UTF8.GetString(SyncCrypto.FromBase64Url(encoded));
        }
        using var document=JsonDocument.Parse(text);var root=document.RootElement;if(root.GetProperty("protocol_version").GetInt32()!=2)throw new InvalidDataException("仅支持 protocol_version=2 的配对载荷。");var host=root.GetProperty("host").GetString()??throw new InvalidDataException("配对载荷缺少地址。");var port=root.GetProperty("port").GetInt32();var device=root.GetProperty("device_id").GetString()??string.Empty;var pin=root.GetProperty("tls_spki_sha256").GetString()??string.Empty;var request=root.GetProperty("request_id").GetString();return new PairTarget(new Uri($"https://{(host.Contains(':')?$"[{host}]":host)}:{port}"),device,pin,request);
    }

    public async Task<PairTarget> ResolvePairTargetAsync(DiscoveredPeer peer,CancellationToken ct=default)
    {
        using var tcp=new TcpClient();await tcp.ConnectAsync(peer.Host,peer.Port,ct);X509Certificate2? remote=null;
        using var tls=new SslStream(tcp.GetStream(),false,(_,certificate,_,_)=>{if(certificate is not null)remote=new X509Certificate2(certificate);return true;});
        await tls.AuthenticateAsClientAsync(new SslClientAuthenticationOptions{TargetHost=peer.Host,EnabledSslProtocols=SslProtocols.Tls12|SslProtocols.Tls13,CertificateRevocationCheckMode=X509RevocationMode.NoCheck},ct);
        using(remote){if(remote is null)throw new AuthenticationException("目标设备未提供证书。");return new PairTarget(new Uri($"https://{(peer.Host.Contains(':')?$"[{peer.Host}]":peer.Host)}:{peer.Port}"),peer.DeviceId,DeviceCertificateStore.SpkiPin(remote));}
    }

    private SyncRuntimeCoordinator RequireRuntime()=>_runtime??throw new InvalidOperationException("同步引擎未初始化");
    private static ClipboardPolicy CreateClipboardPolicy(RuntimeSettings settings)=>new(IgnorePasswordManagers:settings.IgnorePasswordManagers,IgnoreSystemSensitiveMarkers:!settings.CollectSecrets,MaskSensitiveItems:settings.RedactSecrets,SyncSensitiveItems:settings.SyncSensitive,DeleteFavoriteItems:settings.DeleteFavoriteItems,DeleteFavoriteItemsOnlyInFavoriteGroup:settings.DeleteFavoriteItemsOnlyInFavoriteGroup,CaptureText:settings.CaptureText,CaptureHtml:settings.CaptureHtml,CaptureRtf:settings.CaptureRtf,CaptureImage:settings.CaptureImage,CaptureFiles:settings.CaptureFiles,TextLimitMb:settings.TextLimitMb,ImageLimitMb:settings.ImageLimitMb,CaptureOrder:settings.CaptureOrder,IgnoredApplications:settings.IgnoredApplications);
    private string ResolveDataPath(string relative){var path=Path.GetFullPath(Path.Combine(DataRoot,relative));if(!path.StartsWith(Path.GetFullPath(DataRoot)+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException("path_escape");return path;}
    private void OnIncomingPairApproval(IncomingPairApproval request)=>Dispatcher.BeginInvoke(()=>{var accepted=MessageBox.Show($"设备“{request.DeviceName}”（{request.Platform}）请求加入当前空间。\n\n请在两台设备上核对六位码：\n\n{request.Sas}\n\n两端完全一致吗？","SAS 配对确认",MessageBoxButton.YesNo,MessageBoxImage.Question)==MessageBoxResult.Yes;try{ConfirmIncomingPair(request.RequestId,accepted);}catch(InvalidOperationException)when(!accepted){}});
    private void OnPowerModeChanged(object sender,PowerModeChangedEventArgs e){if(e.Mode!=PowerModes.Resume)return;_runtime?.ForceReconnect();if(_quota is not null)_=Task.Run(async()=>{await _quota.ReconcileAsync(_shutdown.Token);await _quota.EvictOverQuotaAsync(_shutdown.Token);});}
    protected override async void OnExit(ExitEventArgs e){SystemEvents.PowerModeChanged-=OnPowerModeChanged;_shutdown.Cancel();_trayIcon?.Dispose();if(_pairing is not null)_pairing.ApprovalRequested-=OnIncomingPairApproval;if(_runtime is not null)await _runtime.DisposeAsync();if(_capture is not null)await _capture.DisposeAsync();if(_thumbnails is not null)await _thumbnails.DisposeAsync();if(_database is not null)await _database.DisposeAsync();_certificate?.Dispose();_shutdown.Dispose();base.OnExit(e);}
}
