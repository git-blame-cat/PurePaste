using System.Collections.Concurrent;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Markup;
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
    static App()
    {
        // 覆盖 WPF 默认硬编码的 en-US 语言元数据，避免英文系统或默认回退链把汉字混排成日文 Yu Gothic UI + 微软雅黑
        FrameworkElement.LanguageProperty.OverrideMetadata(
            typeof(FrameworkElement),
            new FrameworkPropertyMetadata(XmlLanguage.GetLanguage("zh-CN")));
    }

    private const string SingleInstanceMutexName = @"Local\PurePaste.SingleInstance";
    private const string ActivateEventName = @"Local\PurePaste.ActivateWindow";

    private Mutex? _singleInstanceMutex;
    private EventWaitHandle? _activateEvent;
    private RegisteredWaitHandle? _activateWaitRegistration;
    private DockWindow? _dockWindow;
    private PurePasteDatabase? _database;
    private ClipboardCaptureService? _capture;
    private ThumbnailService? _thumbnails;
    private X509Certificate2? _certificate;
    private readonly CancellationTokenSource _shutdown = new();
    private RuntimeSettings _settings = new();
    private PairingService? _pairing;
    private PairingClient? _pairingClient;
    private SyncRuntimeCoordinator? _runtime;
    private DiskQuotaLeaseManager? _quota;
    private DpapiSecretVault? _vault;
    private SyncStore? _store;
    private BlobTransferRuntime? _blobs;
    private WindowsUiStore? _uiStore;
    private SettingsWindow? _settingsWindow;
    private TrayIconService? _trayIcon;
    private CancellationTokenSource? _updateLoopCts;
    private readonly SemaphoreSlim _updateGate = new(1, 1);
    private string _localSpkiPin = string.Empty;
    private readonly ConcurrentDictionary<string, DiscoveredPeer> _nearby = new();

    public LocalIdentity Identity { get; private set; } = null!;
    public string DataRoot { get; private set; } = null!;
    public LocalMutationService Mutations { get; private set; } = null!;
    public WindowsUiStore UiStore => _uiStore ?? throw new InvalidOperationException("UI 数据存储尚未初始化");
    public RuntimeSettings CurrentSettings => _settings;
    public WindowsUpdateClient UpdateClient { get; private set; } = null!;
    public WindowsUpdateInfo? AvailableUpdate { get; private set; }
    public string? ReadyUpdateFilePath { get; private set; }
    public bool IsUpdateReady => AvailableUpdate is not null && !string.IsNullOrEmpty(ReadyUpdateFilePath);
    public bool IsUpdateBusy { get; private set; }
    public bool IsUpdateDownloading => UpdateDownloadPercent is not null;
    public double? UpdateDownloadPercent { get; private set; }
    private CancellationTokenSource? _updateDownloadCts;
    public string UpdateStatusMessage { get; private set; } = "尚未检查更新";
    public HubConnectionState HubConnectionState => _runtime?.HubConnectionState ?? HubConnectionState.Disconnected;
    public bool IsHubConnected => _runtime?.IsHubConnected == true;
    public string? HubServerVersion => _runtime?.HubServerVersion;
    public long HubAppliedSeq => _runtime?.HubAppliedSeq ?? 0;
    public long HubLatestSeq => _runtime?.HubLatestSeq ?? 0;
    public HubDevicesResponse? LastCloudDevices => _runtime?.LastCloudDevices;
    public string ActiveSpaceName => _runtime?.ActiveSpaceName ?? "我的同步空间";
    public int LocalPort => _runtime?.LocalPort ?? 0;
    public int OnlinePeerCount => _runtime?.OnlinePeerCount ?? 0;
    public IReadOnlySet<string> OnlinePeerIds => _runtime?.OnlinePeerIds ?? (IReadOnlySet<string>)new HashSet<string>(StringComparer.OrdinalIgnoreCase);

    public event Action? TransfersUpdated;
    public event Action? SyncStatusUpdated;
    public event Action? UpdateStateChanged;
    public event Action<RuntimeSettings>? SettingsChanged;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        try
        {
            DataRoot = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "PurePaste");
            Directory.CreateDirectory(DataRoot);
            AppLog.Initialize(DataRoot);

            Identity = LocalIdentityStore.LoadOrCreate(DataRoot);
            _settings = RuntimeSettingsStore.Load(DataRoot);

            // 冷启动自动提权传 --elevated-startup（无需等待旧进程退库），仅运行中权限交接传 --elevated-handoff
            var isElevatedHandoff = e.Args.Contains("--elevated-handoff", StringComparer.OrdinalIgnoreCase);
            var isElevatedStartup = e.Args.Contains("--elevated-startup", StringComparer.OrdinalIgnoreCase);
            if (_settings.RunAsAdmin
                && !Win32Native.IsCurrentProcessElevated()
                && !isElevatedHandoff
                && !isElevatedStartup
                && UacHandoffService.RestartElevated("--elevated-startup"))
            {
                Shutdown();
                return;
            }

            // 后台托盘驻留模式下强制单实例，重复双击图标直接唤起已有实例主面板而非争抢钩子与 SQLite
            if (!TryAcquireSingleInstance(isElevatedHandoff))
            {
                SignalExistingInstance();
                Shutdown(0);
                return;
            }

            if (_settings.HubUrl is not null)
            {
                if (!Uri.TryCreate(_settings.HubUrl, UriKind.Absolute, out var configuredHub))
                    throw new InvalidDataException("invalid_hub_url");
                SecureEndpoint.RequireHttps(configuredHub, "hub_url");
            }

            var policy = CreateClipboardPolicy(_settings);
            _database = new PurePasteDatabase(Path.Combine(DataRoot, "purepaste.sqlite3"));
            await _database.InitializeAsync(_shutdown.Token);

            _uiStore = new WindowsUiStore(_database, DataRoot);
            UpdateClient = new WindowsUpdateClient(DataRoot);
            _quota = new DiskQuotaLeaseManager(DataRoot, _database, _settings);

            var state = await _database.GetSyncStateAsync(_shutdown.Token);
            _vault = new DpapiSecretVault(DataRoot);
            if (string.IsNullOrEmpty(state.SpaceId))
            {
                var id = Uuid7.NewString();
                var groupKey = SyncCrypto.GenerateGroupKey();
                var derived = SyncCrypto.DeriveKeys(groupKey, id, 1);
                _vault.PutEpoch(id, 1, groupKey);
                await _database.AtomicSwitchSpaceAsync(id, "我的空间", 1, derived, _shutdown.Token);
                state = await _database.GetSyncStateAsync(_shutdown.Token);
            }
            else if (_vault.TryGet(state.SpaceId, state.KeyEpoch, "group_key") is null)
            {
                // 既有同步空间主密钥因重装/迁移导致 DPAPI 不可解密：100% 保留本地历史并切至全新独立空间
                AppLog.Warn("Sync", "检测到既有同步空间密钥丢失或不可解密，保留本地历史并重置为独立同步空间");
                _vault.ClearAllSecrets();
                if (_settings.HubEnabled || _settings.HubUrl is not null || _settings.HubTlsSpkiPin is not null)
                {
                    _settings = _settings with { HubEnabled = false, HubUrl = null, HubTlsSpkiPin = null };
                    RuntimeSettingsStore.Save(DataRoot, _settings);
                }
                var freshId = Uuid7.NewString();
                var freshGroupKey = SyncCrypto.GenerateGroupKey();
                var freshDerived = SyncCrypto.DeriveKeys(freshGroupKey, freshId, 1);
                _vault.PutEpoch(freshId, 1, freshGroupKey);
                await _database.AtomicSwitchSpaceAsync(freshId, $"{Identity.DeviceName} 的同步空间", 1, freshDerived, _shutdown.Token);
                state = await _database.GetSyncStateAsync(_shutdown.Token);
            }

            void NotifyDockChanged() => Dispatcher.BeginInvoke(() =>
            {
                _dockWindow?.ScheduleReload();
                TransfersUpdated?.Invoke();
                SyncStatusUpdated?.Invoke();
            });
            _quota.BindLifecycle(_shutdown.Token, NotifyDockChanged);
            void NotifyTransferProgress(string syncKey) => Dispatcher.BeginInvoke(() =>
            {
                _dockWindow?.UpdateCardTransferProgress(syncKey);
                TransfersUpdated?.Invoke();
            });

            _store = new SyncStore(_database, _vault, Identity.DeviceId, DataRoot);
            _blobs = new BlobTransferRuntime(DataRoot, _store, NotifyTransferProgress, NotifyDockChanged);

            var certificateStore = new DeviceCertificateStore(_vault, Identity.DeviceId);
            _certificate = await Task.Run(() => certificateStore.LoadOrCreate(), _shutdown.Token);
            _store.SetLocalCertificate(_certificate);
            var pin = DeviceCertificateStore.SpkiPin(_certificate);
            _localSpkiPin = pin;

            _thumbnails = new ThumbnailService(_database, DataRoot, _quota, NotifyDockChanged);
            var loopGuard = new ClipboardLoopGuard();
            ClipboardCaptureService? capture = null;

            bool IsFreshRemoteForAutoWrite(ClipboardItemRow? row) =>
                _settings.AutoWriteClipboard
                && capture is not null
                && row is not null
                && !string.Equals(string.IsNullOrWhiteSpace(row.UpdatedByDeviceId) ? row.ContentDeviceId : row.UpdatedByDeviceId, Identity.DeviceId, StringComparison.OrdinalIgnoreCase)
                && DateTimeOffset.TryParse(row.UpdatedAt, out var updatedAt)
                && Math.Abs((DateTimeOffset.UtcNow - updatedAt).TotalSeconds) <= 60;

            async Task AutoWriteImageAsync(string path, bool isSensitive)
            {
                var rawBytes = await File.ReadAllBytesAsync(path, _shutdown.Token);
                await capture!.WriteImageAsync(rawBytes, _shutdown.Token, isSensitive);
            }

            async Task OnAutoWriteItemAsync(ClipboardItemRow item)
            {
                if (item.Kind == "image" && item.RemoteFileState is null)
                {
                    var imgPath = ResolveDataPath(item.Content);
                    if (File.Exists(imgPath))
                        _thumbnails.Queue(new ThumbnailWork(item.SyncKey, item.SourceRevision, imgPath));
                }

                if (!IsFreshRemoteForAutoWrite(item)) return;
                switch (item.Kind)
                {
                    case "text":
                        if (item.SubKind is "html" or "rtf" && !string.IsNullOrWhiteSpace(item.RichContent))
                            await capture!.WriteRichTextAsync(item.Content, item.RichContent, item.SubKind, _shutdown.Token, item.IsSensitive);
                        else
                            await capture!.WriteTextAsync(item.Content, item.SyncKey, _shutdown.Token, item.IsSensitive);
                        break;
                    case "image" when item.RemoteFileState is null:
                        var path = ResolveDataPath(item.Content);
                        if (File.Exists(path)) await AutoWriteImageAsync(path, item.IsSensitive);
                        break;
                    case "files" when item.RemoteFileState is null:
                        var files = JsonSerializer.Deserialize<string[]>(item.Content);
                        if (files is not null && files.All(p => File.Exists(p) || Directory.Exists(p)))
                            await capture!.WriteFilesAsync(files, _shutdown.Token, item.ContentHash);
                        break;
                }
            }

            async Task OnBlobDownloadedAsync(string syncKey, string kind, string content, bool autoWriteEligible)
            {
                var itemRow = _store is not null ? await _store.GetItemBySyncKeyAsync(syncKey, _shutdown.Token) : null;
                // 仅 60 秒内由远端设备产生的新内容才允许自动写回系统剪贴板，防止历史回填覆盖当前剪贴板
                var canAutoWrite = autoWriteEligible && IsFreshRemoteForAutoWrite(itemRow);

                if (kind == "image")
                {
                    var path = ResolveDataPath(content);
                    if (File.Exists(path))
                    {
                        if (itemRow is not null)
                            _thumbnails.Queue(new ThumbnailWork(syncKey, itemRow.SourceRevision, path));
                        if (canAutoWrite)
                            await AutoWriteImageAsync(path, itemRow?.IsSensitive == true);
                    }
                }
                else if (kind == "files" && canAutoWrite)
                {
                    var files = JsonSerializer.Deserialize<string[]>(content);
                    if (files is not null) await capture!.WriteFilesAsync(files, _shutdown.Token, itemRow?.ContentHash);
                }
                NotifyDockChanged();
            }

            var rotation = new KeyRotationService(_database, _vault, Identity.DeviceId);
            PairBootstrap Bootstrap()
            {
                var current = _database.GetSyncStateAsync().GetAwaiter().GetResult();
                var group = _vault.TryGet(current.SpaceId, current.KeyEpoch, "group_key")
                    ?? throw new InvalidOperationException("missing_group_key");
                var hubActive = _settings.HubEnabled && !string.IsNullOrWhiteSpace(_settings.HubUrl);
                var token = hubActive ? _vault.TryGet(current.SpaceId, current.KeyEpoch, "hub_token") : null;
                return new PairBootstrap(
                    current.SpaceId, current.SpaceName, current.KeyEpoch, group,
                    hubActive ? _settings.HubUrl : null,
                    token is null ? null : Encoding.UTF8.GetString(token),
                    hubActive ? _settings.HubTlsSpkiPin : null,
                    Identity.DeviceId, Identity.DeviceName, pin);
            }

            _pairing = new PairingService(_vault, Identity, pin, Bootstrap, _store);
            _pairing.ApprovalRequested += OnIncomingPairApproval;
            _pairingClient = new PairingClient(Identity, _certificate, _database, _store, _vault);

            var runtime = new SyncRuntimeCoordinator(
                DataRoot, _database, _store, _vault, Identity, _certificate,
                _pairing, rotation, _blobs, _quota,
                OnAutoWriteItemAsync, OnBlobDownloadedAsync, NotifyDockChanged,
                updatedSettings => Dispatcher.BeginInvoke(() =>
                {
                    _settings = updatedSettings;
                    _dockWindow?.ApplySettings(updatedSettings);
                    SettingsChanged?.Invoke(updatedSettings);
                    SyncStatusUpdated?.Invoke();
                }));
            _runtime = runtime;
            runtime.PeerDiscovered += peer => _nearby[peer.DeviceId] = peer;

            async Task OnCaptureAsync(ClipboardItemDraft draft)
            {
                var saved = await _store.SaveLocalCaptureAsync(
                    draft, _blobs,
                    (long)_settings.AutoUploadMb * 1024 * 1024,
                    _settings.HubEnabled,
                    _settings.AutoFavorite,
                    _settings.SyncSensitive,
                    _shutdown.Token);

                if (saved.Kind == "image")
                    _thumbnails.Queue(new ThumbnailWork(saved.SyncKey, saved.SourceRevision, ResolveDataPath(saved.Content)));

                if (!draft.IsPendingContent) runtime.Signal();
                NotifyDockChanged();
                _quota.ScheduleCleanup(saved.SizeBytes);
            }

            async Task OnUpgradeDraftAsync(string draftSyncKey, ClipboardItemDraft finalDraft)
            {
                await _store.UpgradePendingContentDraftAsync(
                    draftSyncKey, finalDraft, _blobs,
                    (long)_settings.AutoUploadMb * 1024 * 1024,
                    _settings.HubEnabled,
                    _settings.SyncSensitive,
                    _shutdown.Token);
                runtime.Signal();
                NotifyDockChanged();
                _quota.ScheduleCleanup(finalDraft.SizeBytes);
            }

            async Task OnDraftFailedAsync(string draftSyncKey, string reason)
            {
                await _store.MarkDraftPrepErrorAsync(draftSyncKey, reason, _shutdown.Token);
                NotifyDockChanged();
            }

            capture = new ClipboardCaptureService(
                Identity.DeviceId, Identity.DeviceName, DataRoot, policy, loopGuard,
                OnCaptureAsync, OnUpgradeDraftAsync, _quota, OnDraftFailedAsync);
            _capture = capture;

            await runtime.StartAsync(_settings, _shutdown.Token);
            Mutations = new LocalMutationService(_store, runtime.Signal, () => _settings.SyncSensitive);

            try
            {
                await _pairingClient.ResumePendingConfirmAsync(runtime.SuspendAsync, ApplyPairingOutcomeAsync, _shutdown.Token);
            }
            catch (OperationCanceledException) when (_shutdown.IsCancellationRequested) { throw; }
            catch
            {
                await runtime.RebuildAsync(_settings, _shutdown.Token);
            }

            SystemEvents.PowerModeChanged += OnPowerModeChanged;
            _dockWindow = new DockWindow(UiStore, _capture, Mutations, _settings, DataRoot);
            _dockWindow.EnsureInitialized();
            _trayIcon = new TrayIconService(() => _dockWindow?.ShowDock(), () => ShowSettings(), ShowTransferCenter, ExitApplication)
            {
                Visible = _settings.ShowTrayIcon
            };
            StartupRegistrationService.Apply(_settings.RunAtStartup);

            if (!_settings.OnboardingCompleted) await ShowOnboardingAsync();
            // 默认后台静默驻留托盘并离屏预热（对齐 macOS 启动行为）；仅显式传入 --foreground / --show 时自动弹起主面板
            var showOnStartup = e.Args.Any(arg =>
                string.Equals(arg, "--foreground", StringComparison.OrdinalIgnoreCase)
                || string.Equals(arg, "--show", StringComparison.OrdinalIgnoreCase));
            if (showOnStartup)
                _dockWindow.ShowDock();
            else
                _ = Dispatcher.InvokeAsync(() => _dockWindow.WarmupOffScreenAsync(), System.Windows.Threading.DispatcherPriority.ApplicationIdle);

            ConfigureAutomaticUpdateChecks();

            // 延迟后台执行租约核销、全盘配额/孤儿巡检与历史来源应用主色补算，不阻塞冷启动就绪
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(3), _shutdown.Token);
                    await _quota.ReconcileAsync(_shutdown.Token);
                    if (await _quota.EvictOverQuotaAsync(_shutdown.Token) > 0)
                        NotifyDockChanged();
                    if (_store is not null && await _store.RefreshExistingAppAccentsAsync(_shutdown.Token) > 0)
                        NotifyDockChanged();
                }
                catch { }
            }, _shutdown.Token);
        }
        catch (Exception ex)
        {
            MessageBox.Show($"PurePaste 初始化失败：{ex.Message}", "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);
            Shutdown(-1);
        }
    }

    public async Task<PairingOutcome> PairAsync(
        PairTarget target,
        Func<string, CancellationToken, Task<bool>> confirmSas,
        bool replaceExistingSpace,
        CancellationToken ct = default)
    {
        if (_pairingClient is null || _runtime is null) throw new InvalidOperationException("同步引擎未初始化");
        try
        {
            return await _pairingClient.PairAsync(
                target, confirmSas, replaceExistingSpace, _runtime.SuspendAsync, ApplyPairingOutcomeAsync, ct);
        }
        catch
        {
            await _runtime.RebuildAsync(_settings, CancellationToken.None);
            throw;
        }
    }

    private async Task ApplyPairingOutcomeAsync(PairingOutcome outcome, CancellationToken ct)
    {
        var updated = _settings with
        {
            HubUrl = outcome.HubUrl,
            HubTlsSpkiPin = outcome.HubTlsSpkiPin,
            HubEnabled = outcome.HubUrl is not null
        };
        _settings = updated;
        RuntimeSettingsStore.Save(DataRoot, updated);
        if (_runtime is not null) await _runtime.RebuildAsync(updated, ct);
        await Dispatcher.InvokeAsync(() =>
        {
            _dockWindow?.ApplySettings(updated);
            SettingsChanged?.Invoke(updated);
            SyncStatusUpdated?.Invoke();
        });
    }

    public void ConfirmIncomingPair(string requestId, bool accepted) => _pairing?.ConfirmLocally(requestId, accepted);

    public Task<long> RotateKeysAsync(string? newHubToken, CancellationToken ct = default) =>
        _runtime?.RotateAsync(newHubToken, ct) ?? throw new InvalidOperationException("同步引擎未初始化");

    public Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct = default) =>
        RequireRuntime().ReadHubTokenHandoffAsync(ct);

    public void ClearHubTokenHandoff() => RequireRuntime().ClearHubTokenHandoff();

    public Task CopyHubTokenAsync(string token, CancellationToken ct = default) =>
        CopyTextWithOriginAsync(token, "hub-token-handoff", ct);

    public Task CopyTextWithOriginAsync(string text, string attributionId, CancellationToken ct = default) =>
        _capture?.WriteTextAsync(text, attributionId, ct) ?? throw new InvalidOperationException("剪贴板服务尚未初始化");

    public async Task<string> ReadCurrentHubTokenAsync(CancellationToken ct = default)
    {
        if (_database is null || _vault is null) return string.Empty;
        var state = await _database.GetSyncStateAsync(ct);
        if (string.IsNullOrWhiteSpace(state.SpaceId) || state.KeyEpoch < 1) return string.Empty;
        var bytes = _vault.TryGet(state.SpaceId, state.KeyEpoch, "hub_token");
        return bytes is null || bytes.Length == 0 ? string.Empty : Encoding.UTF8.GetString(bytes);
    }

    public async Task ConfigureHubAsync(Uri baseUri, string hubToken, string? tlsSpkiPin = null, CancellationToken ct = default)
    {
        var secure = SecureEndpoint.RequireHttps(baseUri, "hub_url");
        var cleanToken = hubToken?.Trim() ?? string.Empty;
        if (string.IsNullOrWhiteSpace(cleanToken) || _database is null || _vault is null)
            throw new ArgumentException("hub_token_required", nameof(hubToken));
        var pin = string.IsNullOrWhiteSpace(tlsSpkiPin) ? null : tlsSpkiPin.Trim();
        if (pin is not null) DeviceCertificateStore.RequirePin(pin, "hub_tls_spki_pin");
        var state = await _database.GetSyncStateAsync(ct);
        _vault.Put(state.SpaceId, state.KeyEpoch, "hub_token", Encoding.UTF8.GetBytes(cleanToken));
        var updated = _settings with { HubUrl = secure.AbsoluteUri, HubTlsSpkiPin = pin, HubEnabled = true };
        _settings = updated;
        RuntimeSettingsStore.Save(DataRoot, updated);
        await RequireRuntime().RebuildHubOnlyAsync(updated, ct);
        await Dispatcher.InvokeAsync(() =>
        {
            _dockWindow?.ApplySettings(updated);
            SettingsChanged?.Invoke(updated);
            SyncStatusUpdated?.Invoke();
        });
    }

    public async Task DisableHubAsync(CancellationToken ct = default)
    {
        if (_database is not null && _vault is not null)
        {
            var state = await _database.GetSyncStateAsync(ct);
            if (!string.IsNullOrWhiteSpace(state.SpaceId) && state.KeyEpoch >= 1)
                _vault.Delete(state.SpaceId, state.KeyEpoch, "hub_token");
        }
        var updated = _settings with { HubEnabled = false, HubUrl = null, HubTlsSpkiPin = null };
        _settings = updated;
        RuntimeSettingsStore.Save(DataRoot, updated);
        if (_runtime is not null) await _runtime.RebuildHubOnlyAsync(updated, ct);
        await Dispatcher.InvokeAsync(() =>
        {
            _dockWindow?.ApplySettings(updated);
            SettingsChanged?.Invoke(updated);
            SyncStatusUpdated?.Invoke();
        });
    }

    public async Task LeaveSpaceAsync(CancellationToken ct = default)
    {
        await RequireRuntime().LeaveSpaceAsync(ct);
        _nearby.Clear();
        SyncStatusUpdated?.Invoke();
    }

    public async Task<string> UpdateSpaceNameAsync(string newName, CancellationToken ct = default)
    {
        if (_store is null) throw new InvalidOperationException("同步存储尚未初始化");
        var effective = await _store.UpdateSpaceNameAsync(newName, ct);
        _runtime?.SetActiveSpaceName(effective);
        _runtime?.Signal();
        SyncStatusUpdated?.Invoke();
        return effective;
    }

    public string LocalTlsSpkiPin => _localSpkiPin;

    public async Task RunExpirationCleanupNowAsync(CancellationToken ct = default)
    {
        if (_quota is null) return;
        await _quota.EvictOverQuotaAsync(ct);
        _ = Dispatcher.InvokeAsync(() => _dockWindow?.ScheduleReload());
    }

    public async Task UpdateDeviceNameAsync(string newName, CancellationToken ct = default)
    {
        var trimmed = newName?.Trim() ?? string.Empty;
        if (string.IsNullOrWhiteSpace(trimmed))
            throw new ArgumentException("设备名称不能为空。", nameof(newName));
        if (trimmed.Length > 64)
            throw new ArgumentException("设备名称不能超过 64 个字符。", nameof(newName));
        if (string.Equals(Identity.DeviceName, trimmed, StringComparison.Ordinal)) return;

        Identity.DeviceName = trimmed;
        LocalIdentityStore.Save(DataRoot, Identity);
        _capture?.UpdateDeviceName(trimmed);

        if (_runtime is not null)
        {
            if (_settings.EffectiveLanEnabled)
            {
                await _runtime.RebuildAsync(_settings, ct);
            }
            else if (_runtime.HubConfigured)
            {
                try
                {
                    var ver = typeof(App).Assembly.GetName().Version?.ToString(3) ?? "3.0.0";
                    await _runtime.RegisterHubDeviceAsync(ver, ct);
                }
                catch { }
            }
        }
        SyncStatusUpdated?.Invoke();
    }

    public Task<HubHealthResponse> ValidateHubHealthAsync(CancellationToken ct = default) =>
        RequireRuntime().ValidateHubHealthAsync(ct);

    public Task<HubDevicesResponse> ListHubDevicesAsync(CancellationToken ct = default) =>
        RequireRuntime().ListHubDevicesAsync(ct);

    public Task<CloudRecordsPage> FetchDecryptedCloudRecordsAsync(long? before = null, int limit = 30, CancellationToken ct = default) =>
        RequireRuntime().FetchDecryptedCloudRecordsAsync(before, limit, ct);

    public Task<string?> LoadCloudRecordImageAsync(DecryptedCloudRecord record, CancellationToken ct = default) =>
        RequireRuntime().LoadCloudRecordImageAsync(record, ct);

    public Task ResetCloudSpaceAsync(CancellationToken ct = default) =>
        RequireRuntime().ResetCloudSpaceAsync(ct);

    public Task RegisterHubDeviceAsync(string appVersion, CancellationToken ct = default) =>
        RequireRuntime().RegisterHubDeviceAsync(appVersion, ct);

    public Task RevokeHubDeviceAsync(string deviceId, CancellationToken ct = default) =>
        RequireRuntime().RevokeHubDeviceAsync(deviceId, ct);

    public Task RevokePeerAsync(string deviceId, CancellationToken ct = default) =>
        RequireRuntime().RevokePeerAsync(deviceId, ct);

    public Task RestorePeerAsync(string deviceId, CancellationToken ct = default) =>
        RequireRuntime().RestorePeerAsync(deviceId, ct);

    public Task RequestManualSyncAsync(string syncKey, string channel, CancellationToken ct = default) =>
        RequireRuntime().RequestManualSyncAsync(syncKey, channel, ct);

    public Task RequestRemoteFileAsync(string syncKey, CancellationToken ct = default) =>
        RequireRuntime().RequestRemoteFileAsync(syncKey, ct);

    /// <summary>统一远端文件下载入口：超自动下载阈值时弹系统原生保存/文件夹选择器直写外部，不占用内部配额。</summary>
    public async Task<bool> RequestRemoteFileWithPromptAsync(
        Window? owner, string syncKey, string kind, long? sizeBytes, string? summary = null, CancellationToken ct = default)
    {
        var rt = RequireRuntime();
        var primary = await rt.GetPrimaryBlobAsync(syncKey, ct);
        var effectiveBytes = primary?.PlaintextBytes ?? sizeBytes ?? 0;
        if (kind == "files" && rt.IsOverAutoDownloadLimit(effectiveBytes))
        {
            var isZip = primary?.IsZip == true;
            var downloadsDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            if (!Directory.Exists(downloadsDir))
                downloadsDir = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);

            string? dest = null;
            if (isZip)
            {
                var dlg = new Microsoft.Win32.OpenFolderDialog
                {
                    Title = "选择保存文件夹（不占用剪贴板存储配额）",
                    InitialDirectory = downloadsDir,
                    Multiselect = false
                };
                if ((owner is not null ? dlg.ShowDialog(owner) : dlg.ShowDialog()) == true)
                    dest = dlg.FolderName;
            }
            else
            {
                var rawName = !string.IsNullOrWhiteSpace(primary?.FileName)
                    ? primary.FileName
                    : (!string.IsNullOrWhiteSpace(summary) ? Path.GetFileName(summary.Trim()) : $"PurePaste-{syncKey[..Math.Min(8, syncKey.Length)]}");
                var dlg = new Microsoft.Win32.SaveFileDialog
                {
                    Title = "选择保存位置（不占用剪贴板存储配额）",
                    InitialDirectory = downloadsDir,
                    FileName = rawName,
                    OverwritePrompt = true
                };
                if ((owner is not null ? dlg.ShowDialog(owner) : dlg.ShowDialog()) == true)
                    dest = dlg.FileName;
            }
            if (string.IsNullOrWhiteSpace(dest)) return false;
            await rt.RequestRemoteFileToExternalAsync(syncKey, dest, ct);
            return true;
        }
        await rt.RequestRemoteFileAsync(syncKey, ct);
        return true;
    }

    public Task MarkExternalFileMissingAsync(string syncKey, CancellationToken ct = default) =>
        RequireRuntime().MarkExternalFileMissingAsync(syncKey, ct);

    public Task CancelTransferAsync(string syncKey, CancellationToken ct = default) =>
        _runtime?.CancelTransferAsync(syncKey, ct) ?? Task.CompletedTask;

    public IReadOnlyList<LiveTransferState> SnapshotTransfers() =>
        _runtime?.SnapshotTransfers() ?? [];

    public LiveTransferState? ActiveTransferFor(string syncKey) =>
        _runtime?.ActiveTransferFor(syncKey);

    public int ClearFinishedTransfers() =>
        _runtime?.ClearFinishedTransfers() ?? 0;

    public Task<SyncState> GetSyncStateAsync(CancellationToken ct = default) =>
        _database?.GetSyncStateAsync(ct) ?? throw new InvalidOperationException("数据库尚未初始化");

    public IReadOnlyList<DiscoveredPeer> GetNearbyPeers() =>
        _nearby.Values.OrderBy(peer => peer.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();

    public async Task ApplySettingsAsync(RuntimeSettings settings, CancellationToken ct = default)
    {
        var previous = _settings;
        _settings = settings;
        RuntimeSettingsStore.Save(DataRoot, settings);
        StartupRegistrationService.Apply(settings.RunAtStartup);
        _quota?.UpdatePolicy(settings);
        if (previous.LocalQuotaBytes != settings.LocalQuotaBytes
            || previous.QuotaTriggerPercent != settings.QuotaTriggerPercent
            || previous.QuotaTargetPercent != settings.QuotaTargetPercent
            || previous.MaxCount != settings.MaxCount
            || previous.RetentionValue != settings.RetentionValue
            || previous.RetentionUnit != settings.RetentionUnit)
        {
            _quota?.ScheduleCleanup(forceMeasure: true);
        }
        _capture?.UpdatePolicy(CreateClipboardPolicy(settings));
        _dockWindow?.ApplySettings(settings);
        if (_trayIcon is not null) _trayIcon.Visible = settings.ShowTrayIcon;

        if (_runtime is not null)
        {
            _runtime.UpdateSettings(settings);
            if (previous.SyncEnabled != settings.SyncEnabled || previous.LanEnabled != settings.LanEnabled)
            {
                await _runtime.RebuildAsync(settings, ct);
            }
            else if (previous.HubEnabled != settings.HubEnabled
                || previous.HubUrl != settings.HubUrl
                || previous.HubTlsSpkiPin != settings.HubTlsSpkiPin)
            {
                await _runtime.RebuildHubOnlyAsync(settings, ct);
            }
            else if (previous.SyncSensitive != settings.SyncSensitive
                || previous.AutoUploadMb != settings.AutoUploadMb
                || previous.AutoDownloadMb != settings.AutoDownloadMb)
            {
                _runtime.Signal();
            }
        }
        if (previous.AutoCheckUpdates != settings.AutoCheckUpdates
            || previous.AutoDownloadUpdates != settings.AutoDownloadUpdates
            || !string.Equals(previous.UpdateFrequency, settings.UpdateFrequency, StringComparison.Ordinal)
            || !string.Equals(previous.SkippedVersion, settings.SkippedVersion, StringComparison.OrdinalIgnoreCase))
        {
            ConfigureAutomaticUpdateChecks();
            if (!previous.AutoDownloadUpdates && settings.AutoDownloadUpdates
                && AvailableUpdate is { } avail
                && !string.Equals(avail.VersionText, settings.SkippedVersion, StringComparison.OrdinalIgnoreCase)
                && !IsUpdateReady)
                _ = Task.Run(() => DownloadAvailableUpdateAsync(_shutdown.Token));
        }
        SyncStatusUpdated?.Invoke();
    }

    public void PreviewDockGlass(int blurRadius, int tintOpacity) =>
        _dockWindow?.ApplyGlassAppearance(blurRadius, tintOpacity);

    public void PreviewDetailGlass(int blurRadius, int tintOpacity) =>
        _dockWindow?.ApplyPreviewGlassAppearance(blurRadius, tintOpacity);

    public void ShowSettings() => ShowSettings(0);

    public void ShowSettings(int initialPage)
    {
        if (_settingsWindow is { IsVisible: true })
        {
            _settingsWindow.SelectPage(initialPage);
            _settingsWindow.Activate();
            return;
        }
        _settingsWindow = new SettingsWindow(this, UiStore, _settings, initialPage);
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
    }

    public void ShowTransferCenter()
    {
        if (_dockWindow is null) return;
        _dockWindow.ShowDock();
        _ = Dispatcher.BeginInvoke(() => _dockWindow.OpenTransfersPopover());
    }
    public void ShowCloudStatus() => ShowCloudStatus(_dockWindow?.IsDockOpen == true ? _dockWindow : null);
    public void ShowCloudStatus(Window? owner) => ManagementWindows.ShowCloudStatus(this, owner);
    public void ShowGroupManager() =>
        ManagementWindows.ShowGroupManager(this, _dockWindow?.IsDockOpen == true ? _dockWindow : null);
    public void SignalSync() => _runtime?.Signal();
    public void ForceReconnect() => _runtime?.ForceReconnect();
    public void ReconnectHubOnly() => _runtime?.ReconnectHubOnly();
    public void RefreshDock() => _dockWindow?.ScheduleReload();

    public void SaveDockHeight(double height)
    {
        _settings = _settings with { DockHeight = Math.Clamp(height, 260, 720) };
        RuntimeSettingsStore.Save(DataRoot, _settings);
    }

    public void ExitApplication() => Shutdown();

    public async Task ShowOnboardingAsync(Window? owner = null)
    {
        var window = new OnboardingWindow(_settings);
        if (owner is not null) window.Owner = owner;
        if (window.ShowDialog() == true && window.Result is { } result)
            await ApplySettingsAsync(result);
    }

    public async Task<string> CreatePairingPayloadAsync(CancellationToken ct = default)
    {
        var state = await GetSyncStateAsync(ct);
        var port = RequireRuntime().LocalPort;
        if (port <= 0) throw new InvalidOperationException("局域网同步未运行，无法生成可达配对二维码。");
        var host = LanInterfaces.ValidIpv4().FirstOrDefault()?.ToString()
            ?? throw new InvalidOperationException("未找到可用的局域网 IPv4 地址。");
        var payload = JsonSerializer.SerializeToUtf8Bytes(new
        {
            protocol_version = 3,
            request_id = Guid.NewGuid().ToString("D"),
            device_id = Identity.DeviceId,
            tls_spki_sha256 = _localSpkiPin,
            host,
            port,
            space_id = state.SpaceId,
            hub_url = _settings.EffectiveHubEnabled ? _settings.HubUrl : null,
            hub_tls_spki_sha256 = _settings.EffectiveHubEnabled ? _settings.HubTlsSpkiPin : null
        });
        return "purepaste://pair?data=" + SyncCrypto.Base64Url(payload);
    }

    internal static string DecodePairPayloadJson(string value)
    {
        if (string.IsNullOrWhiteSpace(value)) throw new InvalidDataException("配对载荷为空。");
        var text = value.Trim();
        if (Uri.TryCreate(text, UriKind.Absolute, out var link)
            && link.Scheme.Equals("purepaste", StringComparison.OrdinalIgnoreCase))
        {
            var query = System.Web.HttpUtility.ParseQueryString(link.Query);
            var encoded = query["data"] ?? throw new InvalidDataException("配对链接缺少 data。");
            return Encoding.UTF8.GetString(SyncCrypto.FromBase64Url(encoded));
        }
        return text.StartsWith('{') ? text : Encoding.UTF8.GetString(SyncCrypto.FromBase64Url(text));
    }

    public PairTarget ParsePairTarget(string value)
    {
        using var document = JsonDocument.Parse(DecodePairPayloadJson(value));
        var root = document.RootElement;
        if (root.GetProperty("protocol_version").GetInt32() != 3)
            throw new InvalidDataException("仅支持 protocol_version=3 的配对载荷。");
        var host = root.GetProperty("host").GetString() ?? throw new InvalidDataException("配对载荷缺少地址。");
        var port = root.GetProperty("port").GetInt32();
        var device = (root.TryGetProperty("device_id", out var d1) ? d1.GetString() : null)
            ?? (root.TryGetProperty("target_device_id", out var d2) ? d2.GetString() : null)
            ?? string.Empty;
        var pin = (root.TryGetProperty("tls_spki_sha256", out var p1) ? p1.GetString() : null)
            ?? (root.TryGetProperty("target_tls_spki_sha256", out var p2) ? p2.GetString() : null)
            ?? string.Empty;
        var request = root.TryGetProperty("request_id", out var reqEl) ? reqEl.GetString() : null;
        return new PairTarget(new Uri($"https://{SyncTransportHelpers.FormatHost(host)}:{port}"), device, pin, request);
    }

    public async Task<PairTarget> ResolvePairTargetAsync(DiscoveredPeer peer, CancellationToken ct = default)
    {
        if (_certificate is null)
            throw new InvalidOperationException("本机设备证书尚未初始化。");
        var pin = await DeviceCertificateStore.ProbeRemoteSpkiAsync(_certificate, peer.Host, peer.Port, ct);
        return new PairTarget(
            new Uri($"https://{SyncTransportHelpers.FormatHost(peer.Host)}:{peer.Port}"),
            peer.DeviceId,
            pin);
    }

    private SyncRuntimeCoordinator RequireRuntime() =>
        _runtime ?? throw new InvalidOperationException("同步引擎未初始化");

    private void NotifyUpdateStateChanged()
    {
        Dispatcher.BeginInvoke(() =>
        {
            var version = AvailableUpdate?.VersionText;
            var ready = IsUpdateReady;
            _trayIcon?.SetUpdateState(version, ready, () =>
            {
                if (IsUpdateReady) _ = InstallAvailableUpdateAsync();
                else ShowSettings(5);
            });
            UpdateStateChanged?.Invoke();
        });
    }

    private void ConfigureAutomaticUpdateChecks()
    {
        _updateLoopCts?.Cancel();
        _updateLoopCts?.Dispose();
        _updateLoopCts = null;
        if (!_settings.AutoCheckUpdates || _shutdown.IsCancellationRequested) return;
        var cts = CancellationTokenSource.CreateLinkedTokenSource(_shutdown.Token);
        _updateLoopCts = cts;
        _ = Task.Run(() => RunUpdateLoopAsync(cts.Token), cts.Token);
    }

    private async Task RunUpdateLoopAsync(CancellationToken ct)
    {
        try
        {
            await Task.Delay(TimeSpan.FromSeconds(5), ct);
            while (!ct.IsCancellationRequested)
            {
                var current = _settings;
                if (!current.AutoCheckUpdates) return;
                var interval = current.UpdateFrequency switch
                {
                    "每周" => TimeSpan.FromDays(7),
                    "每月" => TimeSpan.FromDays(30),
                    _ => TimeSpan.FromDays(1)
                };
                var lastCheck = current.LastUpdateCheckUnixMs > 0
                    ? DateTimeOffset.FromUnixTimeMilliseconds(current.LastUpdateCheckUnixMs)
                    : DateTimeOffset.MinValue;
                var remaining = lastCheck + interval - DateTimeOffset.UtcNow;
                if (remaining > TimeSpan.Zero)
                    await Task.Delay(remaining, ct);

                var before = _settings.LastUpdateCheckUnixMs;
                await CheckForUpdatesAsync(manual: false, ct);
                if (_settings.LastUpdateCheckUnixMs == before)
                    await Task.Delay(TimeSpan.FromHours(1), ct);
            }
        }
        catch (OperationCanceledException) { }
        catch { }
    }

    public async Task CheckForUpdatesAsync(bool manual, CancellationToken ct = default)
    {
        if (!await _updateGate.WaitAsync(0, ct)) return;
        var triggerAutoDownload = false;
        try
        {
            IsUpdateBusy = true;
            UpdateDownloadPercent = null;
            if (manual) UpdateStatusMessage = "正在检查更新…";
            NotifyUpdateStateChanged();

            var update = await UpdateClient.CheckAsync(new Uri(RuntimeSettings.DefaultUpdateManifestUrl), includePrerelease: false, ct);
            _settings = _settings with { LastUpdateCheckUnixMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() };
            RuntimeSettingsStore.Save(DataRoot, _settings);

            if (update is null)
            {
                AvailableUpdate = null;
                ReadyUpdateFilePath = null;
                UpdateClient.CleanupOldPackages(null);
                UpdateStatusMessage = "当前已是最新版本";
            }
            else if (!manual && string.Equals(update.VersionText, _settings.SkippedVersion, StringComparison.OrdinalIgnoreCase))
            {
                AvailableUpdate = null;
                ReadyUpdateFilePath = null;
                UpdateStatusMessage = $"版本 {update.VersionText} 已按设置跳过";
            }
            else
            {
                AvailableUpdate = update;
                UpdateClient.CleanupOldPackages(update.VersionText);
                var cached = UpdateClient.TryGetVerifiedCachedPackage(update);
                if (cached is not null)
                {
                    ReadyUpdateFilePath = cached;
                    UpdateStatusMessage = $"新版本 v{update.VersionText} 已就绪，点击即可重启更新";
                }
                else
                {
                    ReadyUpdateFilePath = null;
                    UpdateStatusMessage = $"发现新版本 v{update.VersionText}";
                    // 自动预下载仅作用于后台定时检查，手动点击“检查更新”时先展示说明由用户决定下载或跳过
                    triggerAutoDownload = !manual && _settings.AutoDownloadUpdates;
                }
            }
        }
        catch (Exception ex)
        {
            if (manual || AvailableUpdate is null)
                UpdateStatusMessage = $"检查失败：{ex.Message}";
        }
        finally
        {
            IsUpdateBusy = false;
            NotifyUpdateStateChanged();
            _updateGate.Release();
        }

        if (triggerAutoDownload)
            await DownloadAvailableUpdateAsync(ct);
    }

    public async Task<string?> DownloadAvailableUpdateAsync(CancellationToken ct = default)
    {
        var update = AvailableUpdate;
        if (update is null) return null;
        if (UpdateClient.TryGetVerifiedCachedPackage(update) is { } cached)
        {
            ReadyUpdateFilePath = cached;
            UpdateStatusMessage = $"新版本 v{update.VersionText} 已就绪，点击即可重启更新";
            NotifyUpdateStateChanged();
            return cached;
        }
        if (!await _updateGate.WaitAsync(0, ct)) return ReadyUpdateFilePath;
        using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        _updateDownloadCts = linkedCts;
        try
        {
            IsUpdateBusy = true;
            UpdateDownloadPercent = 0;
            UpdateStatusMessage = $"正在后台下载 v{update.VersionText}…";
            NotifyUpdateStateChanged();

            var lastReport = DateTimeOffset.MinValue;
            var progress = new Progress<UpdateDownloadProgress>(value =>
            {
                if (!string.Equals(AvailableUpdate?.VersionText, update.VersionText, StringComparison.OrdinalIgnoreCase))
                    return;
                var now = DateTimeOffset.UtcNow;
                if ((now - lastReport).TotalMilliseconds < 150) return;
                lastReport = now;
                UpdateDownloadPercent = value.Percent;
                var speed = value.FormatSpeed();
                var suffix = string.IsNullOrEmpty(speed) ? string.Empty : $" · {speed}";
                UpdateStatusMessage = value.Percent is { } pct
                    ? $"正在下载 v{update.VersionText}… {pct:F0}%{suffix}"
                    : $"正在下载 v{update.VersionText}…{suffix}";
                NotifyUpdateStateChanged();
            });
            var file = await UpdateClient.DownloadAsync(update, progress, linkedCts.Token);
            if (!string.Equals(AvailableUpdate?.VersionText, update.VersionText, StringComparison.OrdinalIgnoreCase))
            {
                UpdateClient.CleanupOldPackages(null);
                return null;
            }
            ReadyUpdateFilePath = file;
            UpdateStatusMessage = $"新版本 v{update.VersionText} 已就绪，点击即可重启更新";
            return file;
        }
        catch (OperationCanceledException)
        {
            if (string.Equals(AvailableUpdate?.VersionText, update.VersionText, StringComparison.OrdinalIgnoreCase))
                UpdateStatusMessage = $"已取消下载 v{update.VersionText}，可随时重试";
            return null;
        }
        catch (Exception ex)
        {
            if (string.Equals(AvailableUpdate?.VersionText, update.VersionText, StringComparison.OrdinalIgnoreCase))
                UpdateStatusMessage = $"下载失败：{ex.Message}";
            return null;
        }
        finally
        {
            if (ReferenceEquals(_updateDownloadCts, linkedCts)) _updateDownloadCts = null;
            IsUpdateBusy = false;
            UpdateDownloadPercent = null;
            NotifyUpdateStateChanged();
            _updateGate.Release();
        }
    }

    public void CancelUpdateDownload()
    {
        try { _updateDownloadCts?.Cancel(); } catch { }
    }

    public async Task InstallAvailableUpdateAsync()
    {
        var update = AvailableUpdate;
        if (update is null) return;
        var file = ReadyUpdateFilePath ?? await DownloadAvailableUpdateAsync(_shutdown.Token);
        if (string.IsNullOrEmpty(file)) return;
        try
        {
            if (UpdateClient.Launch(update, file))
                ExitApplication();
        }
        catch (Exception ex)
        {
            UpdateStatusMessage = $"安装失败：{ex.Message}";
            NotifyUpdateStateChanged();
        }
    }

    public void SkipAvailableUpdate()
    {
        if (AvailableUpdate is not { } update) return;
        _settings = _settings with { SkippedVersion = update.VersionText };
        RuntimeSettingsStore.Save(DataRoot, _settings);
        // 先清空目标与状态再中止进行中的下载，防止取消/完成分支覆写“已跳过”文案或回填安装包
        AvailableUpdate = null;
        ReadyUpdateFilePath = null;
        IsUpdateBusy = false;
        UpdateDownloadPercent = null;
        UpdateStatusMessage = $"版本 {update.VersionText} 已按设置跳过";
        try { _updateDownloadCts?.Cancel(); } catch { }
        UpdateClient.CleanupOldPackages(null);
        NotifyUpdateStateChanged();
    }

    public void ClearSkippedUpdateVersion()
    {
        _settings = _settings with { SkippedVersion = null };
        RuntimeSettingsStore.Save(DataRoot, _settings);
        NotifyUpdateStateChanged();
    }

    private static ClipboardPolicy CreateClipboardPolicy(RuntimeSettings settings) => new(
        IgnorePasswordManagers: settings.IgnorePasswordManagers,
        IgnoreSystemSensitiveMarkers: !settings.CollectSecrets,
        CaptureText: settings.CaptureText,
        CaptureHtml: settings.CaptureHtml,
        CaptureRtf: settings.CaptureRtf,
        CaptureImage: settings.CaptureImage,
        CaptureFiles: settings.CaptureFiles,
        TextLimitMb: settings.TextLimitMb,
        ImageLimitMb: settings.ImageLimitMb,
        CaptureOrder: settings.CaptureOrder,
        IgnoredApplications: settings.IgnoredApplications);

    public string ResolveDataPath(string relative)
    {
        var path = Path.GetFullPath(Path.Combine(DataRoot, relative));
        if (!path.StartsWith(Path.GetFullPath(DataRoot) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("path_escape");
        return path;
    }

    private void OnIncomingPairApproval(IncomingPairApproval request) => Dispatcher.BeginInvoke(() =>
    {
        var formattedSas = DialogSupport.FormatSas(request.Sas);
        var accepted = MessageBox.Show(
            $"设备“{request.DeviceName}”（{request.Platform}）请求加入当前空间。\n\n请在两台设备上核对六位码：\n\n        {formattedSas}\n\n两端完全一致吗？",
            "SAS 六位码确认", MessageBoxButton.YesNo, MessageBoxImage.Question) == MessageBoxResult.Yes;
        try { ConfirmIncomingPair(request.RequestId, accepted); }
        catch (KeyNotFoundException) { }
        catch (InvalidOperationException) { }
    });

    private void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode != PowerModes.Resume) return;
        _runtime?.ForceReconnect();
        if (_quota is not null)
        {
            _ = Task.Run(async () =>
            {
                await _quota.ReconcileAsync(_shutdown.Token);
                await _quota.EvictOverQuotaAsync(_shutdown.Token);
            });
        }
    }

    private bool TryAcquireSingleInstance(bool waitForPreviousExit)
    {
        try
        {
            var mutex = new Mutex(initiallyOwned: true, name: SingleInstanceMutexName, out var createdNew);
            if (!createdNew)
            {
                var acquired = false;
                if (waitForPreviousExit)
                {
                    // UAC 提权接棒时等待旧进程释放数据库与单实例锁
                    try { acquired = mutex.WaitOne(TimeSpan.FromSeconds(5)); }
                    catch (AbandonedMutexException) { acquired = true; }
                }
                if (!acquired)
                {
                    mutex.Dispose();
                    return false;
                }
            }

            _singleInstanceMutex = mutex;
            _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateEventName);
            _activateWaitRegistration = ThreadPool.RegisterWaitForSingleObject(
                _activateEvent,
                (_, _) => Dispatcher.BeginInvoke(() => _dockWindow?.ShowDock()),
                null,
                Timeout.Infinite,
                executeOnlyOnce: false);
            return true;
        }
        catch (UnauthorizedAccessException)
        {
            // 已存在管理员权限实例持有互斥体，直接放弃启动避免双进程冲突
            return false;
        }
    }

    private static void SignalExistingInstance()
    {
        try
        {
            using var ev = EventWaitHandle.OpenExisting(ActivateEventName);
            ev.Set();
        }
        catch { }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        _activateWaitRegistration?.Unregister(null);
        _activateWaitRegistration = null;
        _activateEvent?.Dispose();
        _activateEvent = null;
        _shutdown.Cancel();
        _trayIcon?.Dispose();
        if (_pairing is not null) _pairing.ApprovalRequested -= OnIncomingPairApproval;

        try
        {
            Task.Run(async () =>
            {
                if (_runtime is not null) await _runtime.DisposeAsync();
                if (_capture is not null) await _capture.DisposeAsync();
                if (_thumbnails is not null) await _thumbnails.DisposeAsync();
                if (_database is not null) await _database.DisposeAsync();
            }).Wait(TimeSpan.FromSeconds(3));
        }
        catch { }

        _certificate?.Dispose();
        _shutdown.Dispose();
        if (_singleInstanceMutex is not null)
        {
            try { _singleInstanceMutex.ReleaseMutex(); } catch { }
            _singleInstanceMutex.Dispose();
            _singleInstanceMutex = null;
        }
        base.OnExit(e);
    }
}
