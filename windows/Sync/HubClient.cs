using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.WebSockets;
using System.Text.Json;
using PurePaste.Storage;

namespace PurePaste.Sync;

public enum HubConnectionState
{
    Connecting,
    Connected,
    Disconnected,
}

public sealed class DeviceRevokedException(string message = "device_revoked") : Exception(message);
public sealed class KeyEpochStaleException(string message = "key_epoch_mismatch") : Exception(message);
public sealed class HubUnauthorizedException(string message = "invalid_hub_token") : Exception(message);

public sealed record HubHelloInfo(long LatestSeq, long PrunedThroughSeq, long SpaceResetGeneration);
public sealed record HubSpaceResetInfo(long SpaceResetGeneration, long LatestSeq, long PrunedThroughSeq);
public sealed record HubWsChange(
    long CursorFromSeq,
    long LatestSeq,
    long PrunedThroughSeq,
    IReadOnlyList<HubSyncPulledItem> InlineItems,
    long LatestRemovedAtMs = 0);

/// <summary>Protocol Suite v3 Go Hub HTTP + WSS 客户端。</summary>
public sealed class HubClient : IAsyncDisposable
{
    private readonly HttpClient _http;
    private readonly HubConfiguration _configuration;
    private readonly LocalIdentity _identity;
    private readonly PurePasteDatabase _database;
    private readonly Action<HubHelloInfo> _onHello;
    private readonly Action<HubWsChange> _onHubChanged;
    private readonly Action<HubSpaceResetInfo> _onSpaceReset;
    private readonly Action<long> _onEpochCutover;
    private readonly Action? _onDeviceRevoked;
    private readonly Action? _onConnectionStateChanged;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly SemaphoreSlim _reconnect = new(0, 1);
    private Task? _connection;
    private ClientWebSocket? _activeSocket;
    private int _connectionState = (int)HubConnectionState.Connecting;
    private string? _lastServerVersion;
    private int _supportsMemberEntity;

    public HubConnectionState ConnectionState => (HubConnectionState)Volatile.Read(ref _connectionState);
    public bool IsConnected => ConnectionState == HubConnectionState.Connected;
    public string? LastServerVersion => Volatile.Read(ref _lastServerVersion);
    public bool SupportsMemberEntity => Volatile.Read(ref _supportsMemberEntity) != 0;

    private void SetConnectionState(HubConnectionState next)
    {
        if (Interlocked.Exchange(ref _connectionState, (int)next) != (int)next)
            _onConnectionStateChanged?.Invoke();
    }

    public HubClient(
        HubConfiguration configuration,
        LocalIdentity identity,
        PurePasteDatabase database,
        Action<HubHelloInfo> onHello,
        Action<HubWsChange> onHubChanged,
        Action<HubSpaceResetInfo> onSpaceReset,
        Action<long> onEpochCutover,
        Action? onDeviceRevoked = null,
        Action? onConnectionStateChanged = null)
    {
        _configuration = configuration;
        _identity = identity;
        _database = database;
        _onHello = onHello;
        _onHubChanged = onHubChanged;
        _onSpaceReset = onSpaceReset;
        _onEpochCutover = onEpochCutover;
        _onDeviceRevoked = onDeviceRevoked;
        _onConnectionStateChanged = onConnectionStateChanged;
        _http = new HttpClient(SecureEndpoint.CreateHubHandler(configuration.TlsSpkiPin))
        {
            BaseAddress = configuration.BaseUri,
            Timeout = TimeSpan.FromSeconds(30)
        };
    }

    public void Start() => _connection ??= Task.Run(() => ConnectionLoopAsync(_shutdown.Token));

    public void ForceReconnect()
    {
        SetConnectionState(HubConnectionState.Connecting);
        _activeSocket?.Abort();
        try { _reconnect.Release(); } catch (SemaphoreFullException) { }
    }

    public async Task<HubHealthResponse> ValidateHealthAsync(CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/v3/health");
        request.Headers.Add("X-PurePaste-Protocol", "3");
        using var response = await _http.SendAsync(request, ct);
        if (response.StatusCode == HttpStatusCode.UpgradeRequired)
            throw new InvalidDataException("unsupported_protocol_version");
        response.EnsureSuccessStatusCode();
        var health = await response.Content.ReadFromJsonAsync<HubHealthResponse>(ProtocolV3Constants.JsonOptions, ct)
            ?? throw new InvalidDataException("invalid_health");
        if (health.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        Volatile.Write(ref _lastServerVersion, string.IsNullOrWhiteSpace(health.ServerVersion) ? null : health.ServerVersion.Trim());
        var supportsMember = health.Capabilities is not null
            && health.Capabilities.TryGetValue(ProtocolV3Constants.MemberEntityCapability, out var cap)
            && cap;
        Volatile.Write(ref _supportsMemberEntity, supportsMember ? 1 : 0);
        return health;
    }

    public async Task<HubSyncResponse> SyncAsync(HubSyncRequest payload, CancellationToken ct = default)
    {
        var parsed = await SendJsonAsync<HubSyncResponse>(HttpMethod.Post, "/v3/sync", payload, ct)
            ?? throw new InvalidDataException("invalid_sync_response");
        if (parsed.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        return parsed;
    }

    public async Task<(HashSet<string> Present, HashSet<string> Missing)> CheckBlobsAsync(IReadOnlyList<string> blobIds, CancellationToken ct = default)
    {
        if (blobIds.Count == 0) return ([], []);
        using var doc = await SendJsonDocAsync(HttpMethod.Post, "/v3/blobs/check", new { protocol_version = 3, blob_ids = blobIds }, ct);
        var present = doc.RootElement.TryGetProperty("available_blob_ids", out var p)
            ? p.EnumerateArray().Select(e => e.GetString()!).ToHashSet(StringComparer.Ordinal)
            : new HashSet<string>(StringComparer.Ordinal);
        return (present, blobIds.Where(id => !present.Contains(id)).ToHashSet(StringComparer.Ordinal));
    }

    public async Task<(bool Complete, HashSet<int> Uploaded)> HeadBlobAsync(string blobId, int chunkCount, CancellationToken ct = default)
    {
        using var response = await SendRawAsync(HttpMethod.Head, $"/v3/blobs/{blobId}", null, ct);
        if (response.StatusCode == HttpStatusCode.OK) return (true, []);
        if (response.StatusCode == HttpStatusCode.PartialContent)
        {
            var raw = response.Headers.TryGetValues("X-Uploaded-Ranges", out var vals) ? vals.FirstOrDefault() ?? "" : "";
            return (false, SyncTransportHelpers.ParseRangesStrict(raw, chunkCount));
        }
        if (response.StatusCode == HttpStatusCode.NotFound) return (false, []);
        await EnsureSuccessOrThrowAsync(response, ct);
        return (false, []);
    }

    private sealed class ProgressBytesContent(byte[] data, Action<int>? onDelta) : HttpContent
    {
        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context)
        {
            const int step = 65536;
            for (var offset = 0; offset < data.Length; offset += step)
            {
                var len = Math.Min(step, data.Length - offset);
                await stream.WriteAsync(data.AsMemory(offset, len));
                onDelta?.Invoke(len);
            }
        }

        protected override bool TryComputeLength(out long length)
        {
            length = data.Length;
            return true;
        }
    }

    public async Task PutBlobChunkAsync(string blobId, int index, int chunkCount, byte[] bytes, string sha256, Action<int>? onBytesWritten = null, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Put, $"/v3/blobs/{blobId}/chunks/{index}")
        {
            Content = onBytesWritten is null ? new ByteArrayContent(bytes) : new ProgressBytesContent(bytes, onBytesWritten)
        };
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        await AddHeadersAsync(request, ct);
        request.Headers.Add("X-Chunk-Sha256", sha256);
        request.Headers.Add("X-Chunk-Length", bytes.Length.ToString());
        request.Headers.Add("X-Chunk-Count", chunkCount.ToString());
        using var response = await _http.SendAsync(request, ct);
        if (response.StatusCode == HttpStatusCode.Conflict && await MatchesErrorCodeAsync(response, "blob_frozen", ct))
            return; // 并发上传已被其他设备冻结：幂等成功
        await EnsureSuccessOrThrowAsync(response, ct);
    }

    public async Task<DownloadedBlobChunk> GetBlobChunkAsync(string blobId, int index, Action<int>? onBytesRead = null, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, $"/v3/blobs/{blobId}/chunks/{index}");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        if (response.StatusCode == HttpStatusCode.NotFound) throw new KeyNotFoundException("blob_not_found");
        await EnsureSuccessOrThrowAsync(response, ct);
        return await SyncTransportHelpers.ReadDownloadedChunkAsync(response, onBytesRead, ct);
    }

    public async Task<long> CompleteBlobAsync(string blobId, IReadOnlyList<BlobChunkManifest> chunks, long ciphertextTotalBytes, CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        using var response = await SendAsync(HttpMethod.Post, $"/v3/blobs/{blobId}/complete", new
        {
            protocol_version = 3,
            space_id = state.SpaceId,
            key_epoch = state.KeyEpoch,
            chunk_count = chunks.Count,
            ciphertext_total_bytes = ciphertextTotalBytes,
            chunks = chunks.Select(c => new { index = c.Index, length = c.Length, sha256 = c.Sha256 }).ToArray()
        }, ct);
        try
        {
            using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
            return doc.RootElement.TryGetProperty("latest_seq", out var ls) ? ls.GetInt64() : 0;
        }
        catch { return 0; }
    }

    public async Task CutoverEpochAsync(long fromEpoch, long toEpoch, string rotationId, CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        using var _ = await SendAsync(HttpMethod.Post, "/v3/space/cutover", new
        {
            protocol_version = 3,
            space_id = state.SpaceId,
            from_key_epoch = fromEpoch,
            to_key_epoch = toEpoch,
            rotation_id = rotationId.ToLowerInvariant()
        }, ct);
    }

    public async Task<HubSpaceResetInfo> ResetSpaceAsync(string confirmSpaceId, CancellationToken ct = default)
    {
        using var doc = await SendJsonDocAsync(HttpMethod.Post, "/v3/space/reset",
            new { protocol_version = 3, confirm_space_id = confirmSpaceId }, ct);
        var root = doc.RootElement;
        return new HubSpaceResetInfo(
            root.TryGetProperty("space_reset_generation", out var g) ? g.GetInt64() : 1,
            root.TryGetProperty("latest_seq", out var ls) ? ls.GetInt64() : 0,
            root.TryGetProperty("pruned_through_seq", out var pts) ? pts.GetInt64() : 0);
    }

    public async Task RegisterCurrentDeviceAsync(string appVersion, CancellationToken ct = default)
    {
        using var _ = await SendAsync(HttpMethod.Put, "/v3/devices/current", new
        {
            protocol_version = 3,
            device_name = _identity.DeviceName,
            platform = "windows",
            app_version = appVersion
        }, ct);
    }

    public async Task<HubDevicesResponse> ListDevicesAsync(CancellationToken ct = default) =>
        await SendJsonAsync<HubDevicesResponse>(HttpMethod.Get, "/v3/devices", null, ct)
            ?? new HubDevicesResponse(3, [], null);

    public async Task RevokeDeviceAsync(string deviceId, CancellationToken ct = default)
    {
        using var _ = await SendAsync(HttpMethod.Delete, $"/v3/devices/{deviceId}", null, ct);
    }

    public async Task<HubRecordsResponse> ListRecordsAsync(long? before = null, int limit = 30, CancellationToken ct = default)
    {
        var query = before is > 0 ? $"before={before}&limit={Math.Clamp(limit, 1, 100)}" : $"limit={Math.Clamp(limit, 1, 100)}";
        return await SendJsonAsync<HubRecordsResponse>(HttpMethod.Get, $"/v3/records?{query}", null, ct)
            ?? new HubRecordsResponse(3, [], 0, false, null, null);
    }

    private async Task<HttpResponseMessage> SendRawAsync(HttpMethod method, string path, object? jsonBody, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(method, path);
        if (jsonBody is not null)
            request.Content = JsonContent.Create(jsonBody, options: ProtocolV3Constants.JsonOptions);
        await AddHeadersAsync(request, ct);
        return await _http.SendAsync(request, ct);
    }

    private async Task<HttpResponseMessage> SendAsync(HttpMethod method, string path, object? jsonBody, CancellationToken ct)
    {
        var response = await SendRawAsync(method, path, jsonBody, ct);
        try
        {
            await EnsureSuccessOrThrowAsync(response, ct);
            return response;
        }
        catch
        {
            response.Dispose();
            throw;
        }
    }

    private async Task<T?> SendJsonAsync<T>(HttpMethod method, string path, object? jsonBody, CancellationToken ct)
    {
        using var response = await SendAsync(method, path, jsonBody, ct);
        return await response.Content.ReadFromJsonAsync<T>(ProtocolV3Constants.JsonOptions, ct);
    }

    private async Task<JsonDocument> SendJsonDocAsync(HttpMethod method, string path, object? jsonBody, CancellationToken ct)
    {
        using var response = await SendAsync(method, path, jsonBody, ct);
        return JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
    }

    private async Task ConnectionLoopAsync(CancellationToken ct)
    {
        var schedule = SyncTransportHelpers.RetryBackoffSeconds;
        var attempt = 0;
        while (!ct.IsCancellationRequested)
        {
            try
            {
                if (attempt == 0) SetConnectionState(HubConnectionState.Connecting);
                await ValidateHealthAsync(ct);
                await SubscribeWsAsync(ct);
                attempt = 0;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch (DeviceRevokedException) { break; }
            catch (KeyEpochStaleException) { break; } // 旧密钥代次暂停 WS 重连，等待 LAN 推送新密钥
            catch (HubUnauthorizedException) { break; } // Hub Token 凭证错误不自动退群也不高频重试
            catch
            {
                SetConnectionState(HubConnectionState.Disconnected);
                var delay = TimeSpan.FromSeconds(schedule[Math.Min(attempt, schedule.Length - 1)]);
                if (await SyncTransportHelpers.WaitSignalOrDelayAsync(_reconnect, delay, ct))
                {
                    attempt = 0;
                    SetConnectionState(HubConnectionState.Connecting);
                }
                else
                {
                    attempt++;
                }
            }
        }
        SetConnectionState(HubConnectionState.Disconnected);
    }

    private async Task SubscribeWsAsync(CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        if (string.IsNullOrWhiteSpace(state.SpaceId) || state.KeyEpoch < 1) return;

        using var ws = new ClientWebSocket();
        _activeSocket = ws;
        ws.Options.CollectHttpResponseDetails = true;
        ws.Options.SetRequestHeader("X-PurePaste-Protocol", "3");
        ws.Options.SetRequestHeader(ProtocolV3Constants.CapabilitiesHeader, ProtocolV3Constants.MemberEntityCapability);
        ws.Options.SetRequestHeader("Authorization", "Bearer " + _configuration.Token);
        ws.Options.SetRequestHeader("X-Device-Id", _identity.DeviceId);
        ws.Options.SetRequestHeader("X-Space-Id", state.SpaceId);
        ws.Options.SetRequestHeader("X-Key-Epoch", state.KeyEpoch.ToString());

        var uri = new UriBuilder(new Uri(_configuration.BaseUri, "/v3/ws")) { Scheme = "wss" }.Uri;
        using var wsHandler = SecureEndpoint.CreateHubHandler(_configuration.TlsSpkiPin);
        using var invoker = new HttpMessageInvoker(wsHandler);
        try
        {
            await ws.ConnectAsync(uri, invoker, ct);
        }
        catch (WebSocketException) when (ws.HttpStatusCode == HttpStatusCode.Unauthorized)
        {
            throw new HubUnauthorizedException();
        }
        catch (WebSocketException) when (ws.HttpStatusCode == HttpStatusCode.Conflict)
        {
            _onEpochCutover(0);
            throw new KeyEpochStaleException();
        }
        catch (WebSocketException) when (ws.HttpStatusCode == HttpStatusCode.Forbidden)
        {
            // 仅当服务端明确返回 X-PurePaste-Error: device_revoked 时才自动退群，严禁把普通 403/space_mismatch 误判为撤销
            var errCode = ws.HttpResponseHeaders is not null
                && ws.HttpResponseHeaders.TryGetValue("X-PurePaste-Error", out var hdrVals)
                ? hdrVals.FirstOrDefault()
                : null;
            if (string.Equals(errCode, "device_revoked", StringComparison.OrdinalIgnoreCase))
            {
                _onDeviceRevoked?.Invoke();
                throw new DeviceRevokedException();
            }
            throw;
        }

        using var hello = await SyncTransportHelpers.ReceiveWebSocketJsonAsync(ws, ct)
            ?? throw new IOException("ws_closed_before_hello");
        var root = hello.RootElement;
        if (root.GetProperty("protocol_version").GetInt32() != 3 || root.GetProperty("type").GetString() != "hello")
            throw new InvalidDataException("invalid_ws_hello");

        SetConnectionState(HubConnectionState.Connected);
        _onHello(new HubHelloInfo(
            root.TryGetProperty("latest_seq", out var ls) ? ls.GetInt64() : 0,
            root.TryGetProperty("pruned_through_seq", out var pts) ? pts.GetInt64() : 0,
            root.TryGetProperty("space_reset_generation", out var srg) ? srg.GetInt64() : 0));

        while (ws.State == WebSocketState.Open && !ct.IsCancellationRequested)
        {
            using var frame = await SyncTransportHelpers.ReceiveWebSocketJsonAsync(ws, ct);
            if (frame is null) break;
            root = frame.RootElement;
            if (root.GetProperty("protocol_version").GetInt32() != 3)
                throw new InvalidDataException("unsupported_protocol_version");

            switch (root.GetProperty("type").GetString())
            {
                case "hub_changed":
                    var items = root.TryGetProperty("items", out var arr) && arr.ValueKind == JsonValueKind.Array
                        ? arr.Deserialize<List<HubSyncPulledItem>>(ProtocolV3Constants.JsonOptions) ?? []
                        : [];
                    _onHubChanged(new HubWsChange(
                        root.TryGetProperty("cursor_from_seq", out var cf) ? cf.GetInt64() : 0,
                        root.TryGetProperty("latest_seq", out var l2) ? l2.GetInt64() : 0,
                        root.TryGetProperty("pruned_through_seq", out var p2) ? p2.GetInt64() : 0,
                        items,
                        root.TryGetProperty("latest_removed_at_ms", out var lrm) ? lrm.GetInt64() : 0));
                    break;
                case "space_reset":
                    _onSpaceReset(new HubSpaceResetInfo(
                        root.TryGetProperty("space_reset_generation", out var gen) ? gen.GetInt64() : 1,
                        root.TryGetProperty("latest_seq", out var rls) ? rls.GetInt64() : 0,
                        root.TryGetProperty("pruned_through_seq", out var rpts) ? rpts.GetInt64() : 0));
                    break;
                case "epoch_cutover":
                    if (root.TryGetProperty("key_epoch", out var ke)) _onEpochCutover(ke.GetInt64());
                    else if (root.TryGetProperty("to_key_epoch", out var te)) _onEpochCutover(te.GetInt64());
                    throw new KeyEpochStaleException();
                case "device_revoked":
                    _onDeviceRevoked?.Invoke();
                    throw new DeviceRevokedException();
            }
        }
        SetConnectionState(HubConnectionState.Disconnected);
    }

    private static string? TryGetErrorHeader(HttpResponseMessage response) =>
        response.Headers.TryGetValues("X-PurePaste-Error", out var vals) ? vals.FirstOrDefault() : null;

    private static async Task<bool> MatchesErrorCodeAsync(HttpResponseMessage response, string code, CancellationToken ct)
    {
        if (string.Equals(TryGetErrorHeader(response), code, StringComparison.OrdinalIgnoreCase))
            return true;
        try
        {
            var body = await response.Content.ReadAsStringAsync(ct);
            return body.Contains($"\"{code}\"", StringComparison.OrdinalIgnoreCase);
        }
        catch { return false; }
    }

    private async Task EnsureSuccessOrThrowAsync(HttpResponseMessage response, CancellationToken ct)
    {
        if (response.StatusCode == HttpStatusCode.UpgradeRequired)
            throw new InvalidDataException("unsupported_protocol_version");
        if (response.StatusCode == HttpStatusCode.Unauthorized)
            throw new HubUnauthorizedException(TryGetErrorHeader(response) ?? "invalid_hub_token");
        if (response.StatusCode == HttpStatusCode.Conflict && await MatchesErrorCodeAsync(response, "key_epoch_mismatch", ct))
        {
            _onEpochCutover(0);
            throw new KeyEpochStaleException();
        }
        if (response.StatusCode == HttpStatusCode.Forbidden && await MatchesErrorCodeAsync(response, "device_revoked", ct))
        {
            _onDeviceRevoked?.Invoke();
            throw new DeviceRevokedException();
        }
        response.EnsureSuccessStatusCode();
    }

    private async Task AddHeadersAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        request.Headers.Add("X-PurePaste-Protocol", "3");
        request.Headers.Add(ProtocolV3Constants.CapabilitiesHeader, ProtocolV3Constants.MemberEntityCapability);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _configuration.Token);
        request.Headers.Add("X-Device-Id", _identity.DeviceId);
        request.Headers.Add("X-Space-Id", state.SpaceId);
        request.Headers.Add("X-Key-Epoch", state.KeyEpoch.ToString());
    }

    public async ValueTask DisposeAsync()
    {
        _shutdown.Cancel();
        _activeSocket?.Abort();
        try { _reconnect.Release(); } catch (SemaphoreFullException) { }
        if (_connection is not null)
        {
            try { await _connection; } catch { }
        }
        _http.Dispose();
        _reconnect.Dispose();
        _shutdown.Dispose();
    }
}
