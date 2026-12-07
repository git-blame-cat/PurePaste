using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using PurePaste.Crypto;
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

    public HubConnectionState ConnectionState => (HubConnectionState)Volatile.Read(ref _connectionState);
    public bool IsConnected => ConnectionState == HubConnectionState.Connected;
    public string? LastServerVersion => Volatile.Read(ref _lastServerVersion);

    private void SetConnectionState(HubConnectionState next)
    {
        if (Interlocked.Exchange(ref _connectionState, (int)next) != (int)next)
        {
            _onConnectionStateChanged?.Invoke();
        }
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
        var ver = string.IsNullOrWhiteSpace(health.ServerVersion) ? null : health.ServerVersion.Trim();
        Volatile.Write(ref _lastServerVersion, ver);
        return health;
    }

    public async Task<HubSyncResponse> SyncAsync(HubSyncRequest payload, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/v3/sync")
        {
            Content = JsonContent.Create(payload, options: ProtocolV3Constants.JsonOptions)
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
        var parsed = await response.Content.ReadFromJsonAsync<HubSyncResponse>(ProtocolV3Constants.JsonOptions, ct)
            ?? throw new InvalidDataException("invalid_sync_response");
        if (parsed.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        return parsed;
    }

    public async Task<(HashSet<string> Present, HashSet<string> Missing)> CheckBlobsAsync(IReadOnlyList<string> blobIds, CancellationToken ct = default)
    {
        if (blobIds.Count == 0) return ([], []);
        using var request = new HttpRequestMessage(HttpMethod.Post, "/v3/blobs/check")
        {
            Content = JsonContent.Create(new { protocol_version = 3, blob_ids = blobIds })
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
        using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
        var present = doc.RootElement.TryGetProperty("available_blob_ids", out var p)
            ? p.EnumerateArray().Select(e => e.GetString()!).ToHashSet(StringComparer.Ordinal)
            : new HashSet<string>(StringComparer.Ordinal);
        var missing = blobIds.Where(id => !present.Contains(id)).ToHashSet(StringComparer.Ordinal);
        return (present, missing);
    }

    public async Task<(bool Complete, HashSet<int> Uploaded)> HeadBlobAsync(string blobId, int chunkCount, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Head, $"/v3/blobs/{blobId}");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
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
        if (response.StatusCode == HttpStatusCode.Conflict)
        {
            var errCode = TryGetErrorHeader(response);
            var body = string.Empty;
            try { body = await response.Content.ReadAsStringAsync(ct); } catch { }
            if (string.Equals(errCode, "blob_frozen", StringComparison.OrdinalIgnoreCase)
                || body.Contains("\"blob_frozen\"", StringComparison.OrdinalIgnoreCase))
            {
                // 并发上传已被其他设备冻结：幂等成功
                return;
            }
        }
        await EnsureSuccessOrThrowAsync(response, ct);
    }

    public async Task<DownloadedBlobChunk> GetBlobChunkAsync(string blobId, int index, Action<int>? onBytesRead = null, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, $"/v3/blobs/{blobId}/chunks/{index}");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        if (response.StatusCode == HttpStatusCode.NotFound) throw new KeyNotFoundException("blob_not_found");
        await EnsureSuccessOrThrowAsync(response, ct);
        var declaredLen = response.Headers.TryGetValues("X-Chunk-Length", out var lVals) && int.TryParse(lVals.FirstOrDefault(), out var parsedLen)
            ? parsedLen : -1;
        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        var bytes = await BlobTransferRuntime.ReadStreamWithProgressAsync(stream, declaredLen, onBytesRead, ct);
        var len = declaredLen >= 0 ? declaredLen : bytes.Length;
        var sha = response.Headers.TryGetValues("X-Chunk-Sha256", out var sVals) ? (sVals.FirstOrDefault() ?? "").ToLowerInvariant() : "";
        return new DownloadedBlobChunk(bytes, len, sha);
    }

    public async Task<long> CompleteBlobAsync(string blobId, IReadOnlyList<BlobChunkManifest> chunks, long ciphertextTotalBytes, CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        using var request = new HttpRequestMessage(HttpMethod.Post, $"/v3/blobs/{blobId}/complete")
        {
            Content = JsonContent.Create(new
            {
                protocol_version = 3,
                space_id = state.SpaceId,
                key_epoch = state.KeyEpoch,
                chunk_count = chunks.Count,
                ciphertext_total_bytes = ciphertextTotalBytes,
                chunks = chunks.Select(c => new { index = c.Index, length = c.Length, sha256 = c.Sha256 }).ToArray()
            })
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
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
        using var request = new HttpRequestMessage(HttpMethod.Post, "/v3/space/cutover")
        {
            Content = JsonContent.Create(new
            {
                protocol_version = 3,
                space_id = state.SpaceId,
                from_key_epoch = fromEpoch,
                to_key_epoch = toEpoch,
                rotation_id = rotationId.ToLowerInvariant()
            })
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
    }

    public async Task<HubSpaceResetInfo> ResetSpaceAsync(string confirmSpaceId, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, "/v3/space/reset")
        {
            Content = JsonContent.Create(new { protocol_version = 3, confirm_space_id = confirmSpaceId })
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
        using var doc = JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
        var root = doc.RootElement;
        return new HubSpaceResetInfo(
            root.TryGetProperty("space_reset_generation", out var g) ? g.GetInt64() : 1,
            root.TryGetProperty("latest_seq", out var ls) ? ls.GetInt64() : 0,
            root.TryGetProperty("pruned_through_seq", out var pts) ? pts.GetInt64() : 0);
    }

    public async Task RegisterCurrentDeviceAsync(string appVersion, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Put, "/v3/devices/current")
        {
            Content = JsonContent.Create(new
            {
                protocol_version = 3,
                device_name = _identity.DeviceName,
                platform = "windows",
                app_version = appVersion
            })
        };
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
    }

    public async Task<HubDevicesResponse> ListDevicesAsync(CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, "/v3/devices");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
        return await response.Content.ReadFromJsonAsync<HubDevicesResponse>(ProtocolV3Constants.JsonOptions, ct)
            ?? new HubDevicesResponse(3, [], null);
    }

    public async Task RevokeDeviceAsync(string deviceId, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(HttpMethod.Delete, $"/v3/devices/{deviceId}");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
    }

    public async Task<HubRecordsResponse> ListRecordsAsync(long? before = null, int limit = 30, CancellationToken ct = default)
    {
        var query = before is > 0 ? $"before={before}&limit={Math.Clamp(limit, 1, 100)}" : $"limit={Math.Clamp(limit, 1, 100)}";
        using var request = new HttpRequestMessage(HttpMethod.Get, $"/v3/records?{query}");
        await AddHeadersAsync(request, ct);
        using var response = await _http.SendAsync(request, ct);
        await EnsureSuccessOrThrowAsync(response, ct);
        return await response.Content.ReadFromJsonAsync<HubRecordsResponse>(ProtocolV3Constants.JsonOptions, ct)
            ?? new HubRecordsResponse(3, [], 0, false, null, null);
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
            catch (DeviceRevokedException)
            {
                SetConnectionState(HubConnectionState.Disconnected);
                break;
            }
            catch (KeyEpochStaleException)
            {
                // 本机处于旧密钥代次：暂停 WS 重连，避免无限 409 轰炸，等待局域网新密钥推送后重建
                SetConnectionState(HubConnectionState.Disconnected);
                break;
            }
            catch (HubUnauthorizedException)
            {
                // Hub Token 凭证错误：绝不自动退群，也不做无意义高频重连
                SetConnectionState(HubConnectionState.Disconnected);
                break;
            }
            catch
            {
                SetConnectionState(HubConnectionState.Disconnected);
                if (await WaitRetryAsync(TimeSpan.FromSeconds(schedule[Math.Min(attempt, schedule.Length - 1)]), ct))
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
            // Token 输错返回 401：绝不误判为 device_revoked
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

    private async Task EnsureSuccessOrThrowAsync(HttpResponseMessage response, CancellationToken ct)
    {
        if (response.StatusCode == HttpStatusCode.UpgradeRequired)
            throw new InvalidDataException("unsupported_protocol_version");
        var headerCode = TryGetErrorHeader(response);
        if (response.StatusCode == HttpStatusCode.Unauthorized)
            throw new HubUnauthorizedException(headerCode ?? "invalid_hub_token");
        if (response.StatusCode == HttpStatusCode.Conflict)
        {
            var body = string.Empty;
            try { body = await response.Content.ReadAsStringAsync(ct); } catch { }
            if (string.Equals(headerCode, "key_epoch_mismatch", StringComparison.OrdinalIgnoreCase)
                || body.Contains("\"key_epoch_mismatch\"", StringComparison.OrdinalIgnoreCase))
            {
                _onEpochCutover(0);
                throw new KeyEpochStaleException();
            }
        }
        if (response.StatusCode == HttpStatusCode.Forbidden)
        {
            var body = string.Empty;
            try { body = await response.Content.ReadAsStringAsync(ct); } catch { }
            if (string.Equals(headerCode, "device_revoked", StringComparison.OrdinalIgnoreCase)
                || body.Contains("\"device_revoked\"", StringComparison.OrdinalIgnoreCase))
            {
                _onDeviceRevoked?.Invoke();
                throw new DeviceRevokedException();
            }
        }
        response.EnsureSuccessStatusCode();
    }

    private async Task<bool> WaitRetryAsync(TimeSpan delay, CancellationToken ct)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var timer = Task.Delay(delay, linked.Token);
        var signal = _reconnect.WaitAsync(linked.Token);
        var winner = await Task.WhenAny(timer, signal);
        linked.Cancel();
        try { await winner; }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        return winner == signal;
    }

    private async Task AddHeadersAsync(HttpRequestMessage request, CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        request.Headers.Add("X-PurePaste-Protocol", "3");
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
