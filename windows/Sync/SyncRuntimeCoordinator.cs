using System.Collections.Concurrent;
using System.Net.NetworkInformation;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 统一运行时协调器（核心生命周期、公共 API、只读云端解密与设备撤销退出）。</summary>
public sealed partial class SyncRuntimeCoordinator : IAsyncDisposable
{
    private sealed record CachedPeerClient(string Host, int Port, string SpkiPin, HttpClient Client) : IDisposable
    {
        public void Dispose() => Client.Dispose();
    }

    private readonly string _dataRoot;
    private readonly PurePasteDatabase _database;
    private readonly SyncStore _store;
    private readonly DpapiSecretVault _vault;
    private readonly LocalIdentity _identity;
    private readonly X509Certificate2 _certificate;
    private readonly PairingService _pairing;
    private readonly KeyRotationService _rotation;
    private readonly BlobTransferRuntime _blobs;
    private readonly DiskQuotaLeaseManager _quota;
    private readonly PeerDirectory _peerDirectory = new();
    private readonly Func<ClipboardItemRow, Task> _onAutoWriteItem;
    private readonly Func<string, string, string, bool, Task> _onBlobDownloaded;
    private readonly Action? _onDataChanged;
    private readonly Action<RuntimeSettings>? _onSettingsChanged;
    private readonly SemaphoreSlim _transition = new(1, 1);
    private readonly SemaphoreSlim _hubSyncGate = new(1, 1);
    private readonly SemaphoreSlim _hubWake = new(0, 1);
    private readonly SemaphoreSlim _lanWake = new(0, 1);
    private readonly ConcurrentDictionary<string, CachedPeerClient> _peerClients = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, (Task Done, bool ForceManual)> _inFlightDownloads = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, int> _optionalIconAttempts = new(StringComparer.Ordinal);

    private sealed record CachedCloudDevices(long HubGeneration, HubDevicesResponse Response);

    private RuntimeSettings _settings = new();
    private long _generation;
    private long _hubGeneration;
    private long _hubAppliedSeq;
    private long _hubLatestSeq;
    private long _lastObservedRemovedAtMs;
    private int _leavingAfterRemoval;
    private volatile bool _hubEpochStale;
    private volatile CachedCloudDevices? _lastCloudDevices;
    private volatile string _activeSpaceName = "我的同步空间";
    private CancellationTokenSource? _lanCts;
    private CancellationTokenSource? _hubCts;
    private LanSyncServer? _lanServer;
    private LanDiscoveryService? _discovery;
    private string? _lastLanNetworkFingerprint;
    private CancellationTokenSource? _networkChangeDebounceCts;
    private bool _networkChangeSubscribed;
    private HubClient? _hub;
    private Task? _hubLoop;
    private Task? _lanLoop;

    public event Action<DiscoveredPeer>? PeerDiscovered;

    public SyncRuntimeCoordinator(
        string dataRoot,
        PurePasteDatabase database,
        SyncStore store,
        DpapiSecretVault vault,
        LocalIdentity identity,
        X509Certificate2 certificate,
        PairingService pairing,
        KeyRotationService rotation,
        BlobTransferRuntime blobs,
        DiskQuotaLeaseManager quota,
        Func<ClipboardItemRow, Task> onAutoWriteItem,
        Func<string, string, string, bool, Task> onBlobDownloaded,
        Action? onDataChanged = null,
        Action<RuntimeSettings>? onSettingsChanged = null)
    {
        _dataRoot = dataRoot;
        _database = database;
        _store = store;
        _vault = vault;
        _identity = identity;
        _certificate = certificate;
        _pairing = pairing;
        _rotation = rotation;
        _blobs = blobs;
        _quota = quota;
        _onAutoWriteItem = onAutoWriteItem;
        _onBlobDownloaded = onBlobDownloaded;
        _onDataChanged = onDataChanged;
        _onSettingsChanged = onSettingsChanged;
    }

    public long Generation => Interlocked.Read(ref _generation);
    public long HubGeneration => Interlocked.Read(ref _hubGeneration);
    public int LocalPort => _lanServer?.Port ?? 0;
    public bool HubConfigured => _hub is not null;
    public HubConnectionState HubConnectionState => _hub?.ConnectionState ?? HubConnectionState.Disconnected;
    public bool IsHubConnected => _hub?.IsConnected == true;
    public string? HubServerVersion => _hub?.LastServerVersion;
    public long HubAppliedSeq => Interlocked.Read(ref _hubAppliedSeq);
    public long HubLatestSeq => Interlocked.Read(ref _hubLatestSeq);
    public HubDevicesResponse? LastCloudDevices =>
        _lastCloudDevices is { } cached && cached.HubGeneration == HubGeneration ? cached.Response : null;
    public string ActiveSpaceName => _activeSpaceName;
    public int OnlinePeerCount => _peerDirectory.OnlineCount;
    public IReadOnlySet<string> OnlinePeerIds => _peerDirectory.OnlinePeerIds();

    public void SetActiveSpaceName(string? name) =>
        _activeSpaceName = string.IsNullOrWhiteSpace(name) ? "我的同步空间" : name.Trim();

    public void UpdateSettings(RuntimeSettings settings) => _settings = settings;

    private long AutoDownloadLimitBytes() => (long)_settings.AutoDownloadMb * 1024 * 1024;

    public IReadOnlyList<LiveTransferState> SnapshotTransfers() => _blobs.SnapshotTransfers();
    public LiveTransferState? ActiveTransferFor(string syncKey) => _blobs.ActiveTransferFor(syncKey);
    public int ClearCompletedTransfers() => _blobs.ClearCompleted();

    public void Signal()
    {
        SignalHub();
        SignalLan();
    }

    private void SignalHub()
    {
        if (_hubEpochStale) return;
        try { _hubWake.Release(); } catch (SemaphoreFullException) { }
    }

    private void SignalLan()
    {
        try { _lanWake.Release(); } catch (SemaphoreFullException) { }
    }

    public void ForceReconnect()
    {
        _hubEpochStale = false;
        _hub?.ForceReconnect();
        DisposePeerClients();
        Signal();
    }

    public void ReconnectHubOnly()
    {
        _hubEpochStale = false;
        _hub?.ForceReconnect();
        SignalHub();
    }

    public Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct = default) =>
        _rotation.ReadHubTokenHandoffAsync(ct);

    public void ClearHubTokenHandoff() => _rotation.ClearHubTokenHandoff();
    public Task<HubHealthResponse> ValidateHubHealthAsync(CancellationToken ct) => RequireHub().ValidateHealthAsync(ct);

    public async Task<HubDevicesResponse> ListHubDevicesAsync(CancellationToken ct)
    {
        var gen = HubGeneration;
        var resp = await RequireHub().ListDevicesAsync(ct);
        if (HubGeneration == gen)
            _lastCloudDevices = new CachedCloudDevices(gen, resp);
        var anyRenamed = false;
        foreach (var d in resp.Devices ?? [])
        {
            if (!string.Equals(d.DeviceId, _identity.DeviceId, StringComparison.OrdinalIgnoreCase)
                && !string.IsNullOrWhiteSpace(d.DeviceName))
            {
                if (await _store.UpdatePeerDeviceNameAsync(d.DeviceId, d.DeviceName, ct))
                    anyRenamed = true;
            }
        }
        if (anyRenamed) _onDataChanged?.Invoke();
        return resp;
    }

    public Task RegisterHubDeviceAsync(string appVersion, CancellationToken ct) => RequireHub().RegisterCurrentDeviceAsync(appVersion, ct);

    public async Task RevokeHubDeviceAsync(string deviceId, CancellationToken ct)
    {
        await RequireHub().RevokeDeviceAsync(deviceId, ct);
        _lastCloudDevices = null;
        if (!string.Equals(deviceId, _identity.DeviceId, StringComparison.OrdinalIgnoreCase))
        {
            await _store.RevokePeerAsync(deviceId, ct);
            _peerDirectory.MarkOffline(deviceId);
            if (_peerClients.TryRemove(deviceId, out var client)) client.Dispose();
        }
        Signal();
        _onDataChanged?.Invoke();
    }

    public async Task RequestManualSyncAsync(string syncKey, string channel, CancellationToken ct = default)
    {
        await _store.RequestManualSyncAsync(syncKey, channel, ct);
        Signal();
        _onDataChanged?.Invoke();
    }

    public bool IsOverAutoDownloadLimit(long? sizeBytes)
    {
        var limit = AutoDownloadLimitBytes();
        return limit <= 0 || (sizeBytes ?? 0) > limit;
    }

    public async Task<SyncItemBlobRecord?> GetPrimaryBlobAsync(string syncKey, CancellationToken ct = default) =>
        (await _store.BlobsForItemAsync(syncKey, ct)).FirstOrDefault(b => !b.Optional);

    public Task MarkExternalFileMissingAsync(string syncKey, CancellationToken ct = default) =>
        _store.MarkExternalFileMissingAsync(syncKey, ct);

    public async Task RequestRemoteFileAsync(string syncKey, CancellationToken ct = default)
    {
        // 仅置 needs_blob_pull=1 并保持远端态为 available，下载中状态完全由 Stage 2 内存传输层提供
        await _store.MarkNeedsBlobPullAsync(syncKey, ct);
        _onDataChanged?.Invoke();
        _ = Task.Run(async () =>
        {
            try
            {
                await DownloadItemBlobsAsync(syncKey, forceManual: true, CancellationToken.None);
            }
            catch (OperationCanceledException)
            {
                _onDataChanged?.Invoke();
            }
            catch
            {
                await _store.UpdateRemoteFileStateAsync(syncKey, "failed", null, ct: CancellationToken.None);
                _onDataChanged?.Invoke();
            }
        });
    }

    /// <summary>超阈值大文件直写用户选定的外部位置（不占应用内部配额，记为 local_state='external'）。</summary>
    public Task RequestRemoteFileToExternalAsync(string syncKey, string destinationPath, CancellationToken ct = default)
    {
        _onDataChanged?.Invoke();
        _ = Task.Run(async () =>
        {
            try
            {
                await DownloadItemBlobsAsync(syncKey, forceManual: true, CancellationToken.None, externalDestination: destinationPath);
            }
            catch (OperationCanceledException)
            {
                _onDataChanged?.Invoke();
            }
            catch
            {
                await _store.UpdateRemoteFileStateAsync(syncKey, "failed", null, ct: CancellationToken.None);
                _onDataChanged?.Invoke();
            }
        });
        return Task.CompletedTask;
    }

    public async Task CancelTransferAsync(string syncKey, CancellationToken ct = default)
    {
        _blobs.CancelBySyncKey(syncKey);
        await _store.ClearNeedsBlobPullAsync(syncKey, ct);
        _onDataChanged?.Invoke();
    }

    public async Task RevokePeerAsync(string deviceId, CancellationToken ct = default)
    {
        await _store.RevokePeerAsync(deviceId, ct);
        _peerDirectory.MarkOffline(deviceId);
        if (_peerClients.TryRemove(deviceId, out var client)) client.Dispose();
        if (_hub is { } hub)
        {
            try { await hub.RevokeDeviceAsync(deviceId, ct); }
            catch (DeviceRevokedException) { throw; }
            catch { }
        }
        Signal();
        _onDataChanged?.Invoke();
    }

    public async Task RestorePeerAsync(string deviceId, CancellationToken ct = default)
    {
        await _store.RestorePeerAsync(deviceId, ct);
        Signal();
        _onDataChanged?.Invoke();
    }

    /// <summary>只读端到端解密云端剪贴板记录分页查询。</summary>
    public async Task<CloudRecordsPage> FetchDecryptedCloudRecordsAsync(long? before = null, int limit = 30, CancellationToken ct = default)
    {
        var hub = RequireHub();
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct) ?? throw new InvalidOperationException("missing_epoch_key");
        var resp = await hub.ListRecordsAsync(before, limit, ct);
        HubSpaceStatus? hubStatus = resp.HubStatus;
        if (hubStatus is null)
        {
            try { hubStatus = (await hub.ListDevicesAsync(ct)).HubStatus; } catch { }
        }
        var records = new List<DecryptedCloudRecord>();

        foreach (var raw in resp.Records ?? [])
        {
            try
            {
                var env = SyncCrypto.FromBase64Url(raw.Envelope);
                var (plain, _) = SyncCrypto.OpenEnvelope(env, keys.EncKey, f =>
                    SyncCrypto.ItemSnapshotAadBytes(state.SpaceId, state.KeyEpoch, raw.ItemKey, raw.EntityKind, raw.Deleted, raw.Protected, f));
                var snap = JsonSerializer.Deserialize<ItemSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions);
                if (snap is null || !snap.IsPresent || snap.Item is null) continue;

                var item = snap.Item;
                var presentSet = new HashSet<string>(raw.AvailableBlobIds ?? [], StringComparer.Ordinal);
                var imgBlob = snap.Blobs.FirstOrDefault(b => b.Role == "image" && !b.Optional);
                var fileBlob = snap.Blobs.FirstOrDefault(b => b.Role == "file" && !b.Optional);
                records.Add(new DecryptedCloudRecord(
                    raw.Seq, raw.ItemKey, snap.SyncKey, item.Kind, item.SubKind,
                    item.Summary, item.Content, item.ContentDeviceName, item.Platform, item.CreatedAt,
                    item.SizeBytes, item.IsSensitive, item.IsFavorite, item.IsPinned, item.Note,
                    fileBlob?.FileName ?? imgBlob?.FileName,
                    imgBlob?.BlobId, imgBlob is not null && presentSet.Contains(imgBlob.BlobId),
                    imgBlob?.PlaintextSha256, imgBlob?.ChunkCount ?? 0));
            }
            catch { }
        }

        var status = hubStatus ?? new HubSpaceStatus(
            state.SpaceId, state.KeyEpoch, state.SpaceResetGeneration, 0, 0, resp.Total, 0, 0, 0, 0, 0);
        return new CloudRecordsPage(records, resp.Total, resp.HasMore, resp.NextBeforeSeq, status);
    }

    /// <summary>按需解密云端图片记录并缓存到 cloud-preview（50 MiB LRU）。</summary>
    public async Task<string?> LoadCloudRecordImageAsync(DecryptedCloudRecord record, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(record.ImageBlobId) || !record.ImageBlobAvailable || record.ImageChunkCount <= 0)
            return null;

        var cacheDir = Path.Combine(_dataRoot, "cloud-preview");
        Directory.CreateDirectory(cacheDir);
        var cachedPath = Path.Combine(cacheDir, record.ImageBlobId + ".img");
        if (File.Exists(cachedPath))
        {
            try { File.SetLastWriteTimeUtc(cachedPath, DateTime.UtcNow); } catch { }
            return cachedPath;
        }

        var hub = RequireHub();
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct) ?? throw new InvalidOperationException("missing_epoch_key");

        using var ms = new MemoryStream();
        for (var idx = 0; idx < record.ImageChunkCount; idx++)
        {
            var chunk = await hub.GetBlobChunkAsync(record.ImageBlobId, idx, ct: ct);
            if (chunk.DeclaredSha256.Length == 64 && SyncCrypto.Sha256Hex(chunk.Bytes) != chunk.DeclaredSha256)
                throw new InvalidDataException("chunk_sha256_mismatch");
            var (plain, _) = SyncCrypto.OpenEnvelope(
                chunk.Bytes, keys.EncKey,
                f => SyncCrypto.BlobAadBytes(state.SpaceId, state.KeyEpoch, record.ImageBlobId, idx, record.ImageChunkCount, f));
            ms.Write(plain, 0, plain.Length);
        }

        var full = ms.ToArray();
        if (!string.IsNullOrWhiteSpace(record.ImagePlaintextSha256)
            && SyncCrypto.Sha256Hex(full) != record.ImagePlaintextSha256.ToLowerInvariant())
        {
            throw new InvalidDataException("cloud_preview_sha256_mismatch");
        }

        var tmp = cachedPath + ".tmp";
        await File.WriteAllBytesAsync(tmp, full, ct);
        File.Move(tmp, cachedPath, true);
        TrimCloudPreviewCache(cacheDir, 50L * 1024 * 1024);
        return cachedPath;
    }

    /// <summary>二次确认逃生阀：清空云端空间数据并推进 space_reset_generation 与拉取游标基线，绝不自动回推旧历史。</summary>
    public async Task ResetCloudSpaceAsync(CancellationToken ct = default)
    {
        var hub = RequireHub();
        var state = await _database.GetSyncStateAsync(ct);
        if (string.IsNullOrWhiteSpace(state.SpaceId)) throw new InvalidOperationException("space_not_initialized");
        var reset = await hub.ResetSpaceAsync(state.SpaceId, ct);
        _lastCloudDevices = null;
        await _database.ApplyCloudSpaceResetAsync(reset.SpaceResetGeneration, reset.LatestSeq, reset.PrunedThroughSeq, ct);
        _onDataChanged?.Invoke();
    }

    public async Task StartAsync(RuntimeSettings settings, CancellationToken ct)
    {
        _settings = settings;
        await _transition.WaitAsync(ct);
        try { await BuildLockedAsync(ct); }
        finally { _transition.Release(); }
    }

    public async Task SuspendAsync(CancellationToken ct)
    {
        await _transition.WaitAsync(ct);
        try
        {
            Interlocked.Increment(ref _generation);
            await StopLockedAsync();
        }
        finally { _transition.Release(); }
    }

    public async Task RebuildAsync(RuntimeSettings settings, CancellationToken ct)
    {
        var prevHubUrl = _settings.HubUrl;
        _settings = settings;
        await _transition.WaitAsync(ct);
        try
        {
            Interlocked.Increment(ref _generation);
            Interlocked.Increment(ref _hubGeneration);
            await StopLockedAsync();
            await ResetHubCursorIfUrlChangedLockedAsync(prevHubUrl, settings.HubUrl, ct);
            await BuildLockedAsync(ct);
        }
        finally { _transition.Release(); }
    }

    /// <summary>正交重建 Go Hub 客户端与 WSS 循环，绝不中断正在运行的 LanSyncServer 与 LanDiscoveryService。</summary>
    public async Task RebuildHubOnlyAsync(RuntimeSettings settings, CancellationToken ct = default)
    {
        var prevHubUrl = _settings.HubUrl;
        _settings = settings;
        await _transition.WaitAsync(ct);
        try
        {
            await StopHubLockedAsync();
            await ResetHubCursorIfUrlChangedLockedAsync(prevHubUrl, settings.HubUrl, ct);
            var state = await _database.GetSyncStateAsync(ct);
            BuildHubLocked(state, state.SpaceId);
            SignalHub();
            _onDataChanged?.Invoke();
        }
        finally { _transition.Release(); }
    }

    private async Task ResetHubCursorIfUrlChangedLockedAsync(string? prevHubUrl, string? nextHubUrl, CancellationToken ct)
    {
        if (!string.Equals(prevHubUrl?.TrimEnd('/'), nextHubUrl?.TrimEnd('/'), StringComparison.OrdinalIgnoreCase))
        {
            // 切换 Hub 地址时清空旧服务器游标，防止新旧序列号空间不一致导致漏拉取
            await _store.UpsertCursorAsync(new SyncTargetCursorRecord("hub", 0, 0, null, Rfc3339Milliseconds.Now()), ct);
            Interlocked.Exchange(ref _hubAppliedSeq, 0);
            Interlocked.Exchange(ref _hubLatestSeq, 0);
        }
    }

    /// <summary>用户主动离开当前同步空间：保留全部本地剪贴板历史，清理旧空间密钥并创建全新独立本地空间。</summary>
    public async Task LeaveSpaceAsync(CancellationToken ct = default)
    {
        await _transition.WaitAsync(ct);
        try { await ResetToFreshLocalSpaceLockedAsync(disableLan: false, ct); }
        finally { _transition.Release(); }
    }

    private async Task ResetToFreshLocalSpaceLockedAsync(bool disableLan, CancellationToken ct)
    {
        Interlocked.Increment(ref _generation);
        Interlocked.Increment(ref _hubGeneration);
        Interlocked.Exchange(ref _lastObservedRemovedAtMs, 0);
        _hubEpochStale = false;
        _optionalIconAttempts.Clear();
        await StopLockedAsync();
        await _store.LeaveToFreshLocalSpaceAsync(ct);
        _settings = _settings with
        {
            LanEnabled = disableLan ? false : _settings.LanEnabled,
            HubEnabled = false,
            HubUrl = null,
            HubTlsSpkiPin = null
        };
        RuntimeSettingsStore.Save(_dataRoot, _settings);
        _onSettingsChanged?.Invoke(_settings);
        await BuildLockedAsync(ct);
        _onDataChanged?.Invoke();
    }

    public async Task<long> RotateAsync(string? newHubToken, CancellationToken ct)
    {
        await _transition.WaitAsync(ct);
        try
        {
            var oldPort = LocalPort;
            var hubConfigured = _settings.EffectiveHubEnabled;
            var oldHub = _hub;
            Interlocked.Increment(ref _generation);
            await StopBackgroundLoopsLockedAsync();

            var epoch = await _rotation.RotateAndDistributeAsync(
                _store, _peerDirectory, _certificate, oldPort, hubConfigured,
                hubConfigured ? _settings.HubUrl : null,
                hubConfigured ? _settings.HubTlsSpkiPin : null,
                newHubToken, oldHub, ct);

            await StopLockedAsync();
            await BuildLockedAsync(ct);
            return epoch;
        }
        catch
        {
            await StopLockedAsync();
            await BuildLockedAsync(CancellationToken.None);
            throw;
        }
        finally
        {
            _transition.Release();
        }
    }

    /// <summary>本机被 Hub 403 device_revoked 或对端 removed_devices 撤销后：按 expectedSpaceId 校验防旧代次误删，自动退回全新独立本地空间并停用同步开关。</summary>
    private void TriggerLeaveAfterRemoval(string? expectedSpaceId = null)
    {
        if (Interlocked.CompareExchange(ref _leavingAfterRemoval, 1, 0) != 0) return;
        _ = Task.Run(async () =>
        {
            await _transition.WaitAsync();
            try
            {
                if (!string.IsNullOrWhiteSpace(expectedSpaceId))
                {
                    var cur = await _database.GetSyncStateAsync(CancellationToken.None);
                    if (!string.Equals(cur.SpaceId, expectedSpaceId, StringComparison.OrdinalIgnoreCase))
                        return;
                }
                await ResetToFreshLocalSpaceLockedAsync(disableLan: true, CancellationToken.None);
            }
            catch { }
            finally
            {
                Interlocked.Exchange(ref _leavingAfterRemoval, 0);
                _transition.Release();
            }
        });
    }

    private void EnterHubEpochStaleState(long hubGeneration)
    {
        if (HubGeneration != hubGeneration) return;
        _hubEpochStale = true;
        // 停止撞 Hub 409，仅唤醒 LAN 等待发起端推送 /lan/v3/key-rotate
        SignalLan();
        _onDataChanged?.Invoke();
    }

    private async Task BuildLockedAsync(CancellationToken ct)
    {
        try
        {
            var generation = Interlocked.Increment(ref _generation);
            Interlocked.Exchange(ref _lastObservedRemovedAtMs, 0);
            _hubEpochStale = false;
            _lanCts = new CancellationTokenSource();
            var lanCt = _lanCts.Token;

            var state = await _database.GetSyncStateAsync(ct);
            var expectedSpaceId = state.SpaceId;
            await _store.EnsureLocalMemberAttestationsAsync(ct);

            if (_settings.EffectiveLanEnabled)
            {
                _lanServer = new LanSyncServer(
                    _identity, _database, _store, _vault, _certificate, _pairing, _rotation, _blobs, _peerDirectory,
                    () => _settings.SyncSensitive,
                    AutoDownloadLimitBytes,
                    OnRemoteMergedAsync,
                    OnItemBlobsReadyAsync,
                    Signal,
                    (hubUrl, hubPin) => _ = Task.Run(() => RebuildForEpochAsync(generation, hubUrl, hubPin)),
                    () => TriggerLeaveAfterRemoval(expectedSpaceId),
                    _onDataChanged);
                await _lanServer.StartAsync(ct);

                _discovery = new LanDiscoveryService(
                    _identity.DeviceId, state.SpaceId, _identity.DeviceName, _lanServer.Port,
                    peer => OnDiscovered(peer, state.SpaceId, generation));
                _discovery.Start();
                _lastLanNetworkFingerprint = LanInterfaces.NetworkFingerprint();
                if (!_networkChangeSubscribed)
                {
                    NetworkChange.NetworkAddressChanged += OnNetworkAddressChanged;
                    _networkChangeSubscribed = true;
                }
            }

            BuildHubLocked(state, expectedSpaceId);

            if (_lanServer is not null)
                _lanLoop = Task.Run(() => LanLoopAsync(generation, lanCt), lanCt);

            _rotation.MarkRuntimeAdopted(state.KeyEpoch);
            Signal();
        }
        catch
        {
            await StopLockedAsync();
            throw;
        }
    }

    private void BuildHubLocked(SyncState state, string expectedSpaceId)
    {
        var hubGen = Interlocked.Increment(ref _hubGeneration);
        _lastCloudDevices = null;
        _hubEpochStale = false;
        SetActiveSpaceName(state.SpaceName);
        var hubConfig = CreateHub(state);
        if (hubConfig is null) return;

        _hubCts = new CancellationTokenSource();
        var hubCt = _hubCts.Token;
        _hub = new HubClient(
            hubConfig, _identity, _database,
            info => _ = Task.Run(() => OnHubHelloAsync(info, hubGen)),
            change => _ = Task.Run(() => OnHubWsChangedAsync(change, hubGen)),
            reset => _ = Task.Run(() => OnHubSpaceResetAsync(reset, hubGen)),
            _ => EnterHubEpochStaleState(hubGen),
            () => TriggerLeaveAfterRemoval(expectedSpaceId),
            () => _onDataChanged?.Invoke());
        _hub.Start();
        _hubLoop = Task.Run(() => HubLoopAsync(hubGen, hubCt), hubCt);
    }

    private async Task RebuildForEpochAsync(long originatingGeneration, string? hubUrl, string? hubPin)
    {
        try
        {
            if (Generation != originatingGeneration) return;
            var changed = false;
            var next = _settings;
            if (hubUrl is not null && hubUrl != next.HubUrl) { next = next with { HubUrl = hubUrl }; changed = true; }
            if (hubPin is not null && hubPin != next.HubTlsSpkiPin) { next = next with { HubTlsSpkiPin = hubPin }; changed = true; }
            if (changed)
            {
                _settings = next;
                RuntimeSettingsStore.Save(_dataRoot, _settings);
                _onSettingsChanged?.Invoke(_settings);
            }
            await RebuildAsync(_settings, CancellationToken.None);
        }
        catch { }
    }

    private HubConfiguration? CreateHub(SyncState state)
    {
        if (!_settings.EffectiveHubEnabled) return null;
        var token = _vault.TryGet(state.SpaceId, state.KeyEpoch, "hub_token");
        if (token is null
            || !Uri.TryCreate(_settings.HubUrl, UriKind.Absolute, out var uri)
            || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }
        return new HubConfiguration(uri, Encoding.UTF8.GetString(token), _settings.HubTlsSpkiPin);
    }

    private HubClient RequireHub() => _hub ?? throw new InvalidOperationException("Hub 尚未配置或未启用");

    private static void TrimCloudPreviewCache(string dir, long maxBytes)
    {
        try
        {
            var files = new DirectoryInfo(dir).GetFiles("*.img").OrderByDescending(f => f.LastWriteTimeUtc).ToArray();
            long total = 0;
            foreach (var f in files)
            {
                total += f.Length;
                if (total > maxBytes)
                {
                    try { f.Delete(); } catch { }
                }
            }
        }
        catch { }
    }

    private void DisposePeerClients()
    {
        foreach (var kv in _peerClients.ToArray())
        {
            if (_peerClients.TryRemove(kv.Key, out var c)) c.Dispose();
        }
    }

    private static async Task StopLoopAsync(CancellationTokenSource? cts, Task? loop)
    {
        if (cts is null) return;
        cts.Cancel();
        if (loop is not null)
        {
            try { await loop; } catch { }
        }
        cts.Dispose();
    }

    private async Task StopHubLockedAsync()
    {
        Interlocked.Increment(ref _hubGeneration);
        _lastCloudDevices = null;
        _hubEpochStale = false;
        await StopLoopAsync(_hubCts, _hubLoop);
        _hubCts = null;
        _hubLoop = null;
        if (_hub is not null)
        {
            await _hub.DisposeAsync();
            _hub = null;
        }
    }

    private async Task StopBackgroundLoopsLockedAsync()
    {
        await StopLoopAsync(_hubCts, _hubLoop);
        _hubCts = null;
        _hubLoop = null;
        await StopLoopAsync(_lanCts, _lanLoop);
        _lanCts = null;
        _lanLoop = null;
    }

    private void OnNetworkAddressChanged(object? sender, EventArgs e)
    {
        var prev = Interlocked.Exchange(ref _networkChangeDebounceCts, new CancellationTokenSource());
        try { prev?.Cancel(); prev?.Dispose(); } catch { }
        var cts = _networkChangeDebounceCts;
        if (cts is null) return;
        var token = cts.Token;
        var expectedGen = Generation;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(500, token);
                var nextFp = LanInterfaces.NetworkFingerprint();
                if (string.Equals(nextFp, _lastLanNetworkFingerprint, StringComparison.Ordinal))
                    return;
                await _transition.WaitAsync(token);
                try
                {
                    if (Generation != expectedGen || !_settings.EffectiveLanEnabled || _lanServer is null)
                        return;
                    var state = await _database.GetSyncStateAsync(token);
                    var next = new LanDiscoveryService(
                        _identity.DeviceId, state.SpaceId, _identity.DeviceName, _lanServer.Port,
                        peer => OnDiscovered(peer, state.SpaceId, expectedGen));
                    if (_discovery is { } previous)
                    {
                        await previous.DisposeAsync();
                        // 只清理已经离开的网段，保留其他网卡上的同步和连接池。
                        bool LeftNetwork(string host) => LanInterfaces.IsSameSubnet(host, previous.Subnets)
                            && !LanInterfaces.IsSameSubnet(host, next.Subnets);
                        _peerDirectory.RemoveRoutesMatching(LeftNetwork);
                        foreach (var entry in _peerClients)
                            if (LeftNetwork(entry.Value.Host) && _peerClients.TryRemove(entry)) entry.Value.Dispose();
                    }
                    _discovery = next;
                    next.Start();
                    _lastLanNetworkFingerprint = nextFp;
                    _onDataChanged?.Invoke();
                    SignalLan();
                }
                finally
                {
                    _transition.Release();
                }
            }
            catch { }
        }, token);
    }

    private async Task StopLockedAsync()
    {
        if (_networkChangeSubscribed)
        {
            NetworkChange.NetworkAddressChanged -= OnNetworkAddressChanged;
            _networkChangeSubscribed = false;
        }
        var debounce = Interlocked.Exchange(ref _networkChangeDebounceCts, null);
        try { debounce?.Cancel(); debounce?.Dispose(); } catch { }
        await StopBackgroundLoopsLockedAsync();
        if (_discovery is not null) { await _discovery.DisposeAsync(); _discovery = null; }
        if (_hub is not null) { await _hub.DisposeAsync(); _hub = null; }
        if (_lanServer is not null) { await _lanServer.DisposeAsync(); _lanServer = null; }
        DisposePeerClients();
        _peerDirectory.Clear();
    }

    public async ValueTask DisposeAsync()
    {
        await _transition.WaitAsync();
        try
        {
            Interlocked.Increment(ref _generation);
            await StopLockedAsync();
        }
        finally
        {
            _transition.Release();
            _transition.Dispose();
            _hubWake.Dispose();
            _lanWake.Dispose();
        }
    }
}
