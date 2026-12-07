using System.Collections.Concurrent;
using System.Net;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.AspNetCore.Server.Kestrel.Https;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 纯 HTTP/1.1 Keep-Alive mTLS Kestrel LAN 服务端（零 WebSocket，严格 5 组 v3 路由）。</summary>
public sealed class LanSyncServer : IAsyncDisposable
{
    private readonly LocalIdentity _identity;
    private readonly PurePasteDatabase _database;
    private readonly SyncStore _store;
    private readonly DpapiSecretVault _vault;
    private readonly X509Certificate2 _certificate;
    private readonly PairingService _pairing;
    private readonly KeyRotationService _rotation;
    private readonly BlobTransferRuntime _blobs;
    private readonly PeerDirectory _peerDirectory;
    private readonly Func<bool> _allowSensitive;
    private readonly Func<long> _autoDownloadLimitBytes;
    private readonly Func<RemoteMergeOutcome, Task> _onRemoteMerged;
    private readonly Func<string, bool, Task> _onItemBlobsReady;
    private readonly Action _onWakeSync;
    private readonly Action<string?, string?> _onEpochChanged;
    private readonly Action _onLocalDeviceRevoked;
    private readonly Action? _onDataChanged;
    private readonly ConcurrentDictionary<string, long> _lastRoutePersistMs = new(StringComparer.OrdinalIgnoreCase);
    private WebApplication? _application;

    public int Port { get; private set; }

    public LanSyncServer(
        LocalIdentity identity,
        PurePasteDatabase database,
        SyncStore store,
        DpapiSecretVault vault,
        X509Certificate2 certificate,
        PairingService pairing,
        KeyRotationService rotation,
        BlobTransferRuntime blobs,
        PeerDirectory peerDirectory,
        Func<bool> allowSensitive,
        Func<long> autoDownloadLimitBytes,
        Func<RemoteMergeOutcome, Task> onRemoteMerged,
        Func<string, bool, Task> onItemBlobsReady,
        Action onWakeSync,
        Action<string?, string?> onEpochChanged,
        Action onLocalDeviceRevoked,
        Action? onDataChanged = null)
    {
        _identity = identity;
        _database = database;
        _store = store;
        _vault = vault;
        _certificate = certificate;
        _pairing = pairing;
        _rotation = rotation;
        _blobs = blobs;
        _peerDirectory = peerDirectory;
        _allowSensitive = allowSensitive;
        _autoDownloadLimitBytes = autoDownloadLimitBytes;
        _onRemoteMerged = onRemoteMerged;
        _onItemBlobsReady = onItemBlobsReady;
        _onWakeSync = onWakeSync;
        _onEpochChanged = onEpochChanged;
        _onLocalDeviceRevoked = onLocalDeviceRevoked;
        _onDataChanged = onDataChanged;
    }

    public async Task StartAsync(CancellationToken ct)
    {
        var preferred = SyncCrypto.StableLanPort(_identity.DeviceId);
        Exception? last = null;
        for (var offset = 0; offset < 32; offset++)
        {
            var port = preferred + offset;
            if (port > 49000) port = 23000 + (port - 49001);
            try
            {
                var app = Build(port);
                await app.StartAsync(ct);
                _application = app;
                Port = port;
                return;
            }
            catch (Exception ex) { last = ex; }
        }
        throw new IOException("没有可用的 PurePaste LAN 端口", last);
    }

    private WebApplication Build(int port)
    {
        var builder = WebApplication.CreateSlimBuilder(new WebApplicationOptions
        {
            ApplicationName = typeof(LanSyncServer).Assembly.FullName,
            EnvironmentName = Environments.Production
        });
        builder.Services.ConfigureHttpJsonOptions(o =>
            o.SerializerOptions.PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower);

        builder.WebHost.ConfigureKestrel(k =>
        {
            k.Limits.MaxRequestBodySize = 16 * 1024 * 1024;
            k.Limits.KeepAliveTimeout = TimeSpan.FromSeconds(60);
            k.ListenAnyIP(port, listen =>
            {
                listen.Protocols = HttpProtocols.Http1;
                listen.UseHttps(https =>
                {
                    https.ServerCertificate = _certificate;
                    https.SslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13;
                    https.ClientCertificateMode = ClientCertificateMode.AllowCertificate;
                    https.ClientCertificateValidation = (_, _, _) => true;
                });
            });
        });

        var app = builder.Build();

        app.Use(async (context, next) =>
        {
            context.Response.Headers["X-PurePaste-Protocol"] = "3";
            var path = context.Request.Path;
            if (path.StartsWithSegments("/v1") || path.StartsWithSegments("/v2")
                || path.StartsWithSegments("/lan/v1") || path.StartsWithSegments("/lan/v2"))
            {
                await ErrorAsync(context, 426, "unsupported_protocol_version", "仅支持协议套件 v3");
                return;
            }
            var protocol = context.Request.Headers["X-PurePaste-Protocol"].ToString();
            if (protocol != "3")
            {
                await ErrorAsync(context, 426,
                    string.IsNullOrEmpty(protocol) ? "protocol_version_required" : "unsupported_protocol_version",
                    "需要 X-PurePaste-Protocol: 3");
                return;
            }
            try { await next(); }
            catch (PairRateLimitException)
            {
                context.Response.Headers.RetryAfter = "5";
                await ErrorAsync(context, 429, "rate_limited", "配对请求过于频繁");
            }
            catch (InvalidDataException ex) { await ErrorAsync(context, 400, ex.Message, "请求数据无效"); }
            catch (CryptographicException) { await ErrorAsync(context, 400, "authentication_failed", "认证或密文校验失败"); }
            catch (KeyNotFoundException ex) { await ErrorAsync(context, 404, ex.Message, "请求记录不存在"); }
            catch (InvalidOperationException ex) when (ex.Message == "pair_rejected") { await ErrorAsync(context, 403, "pair_rejected", "配对已拒绝"); }
            catch (InvalidOperationException ex) { await ErrorAsync(context, 409, ex.Message, "当前状态冲突"); }
        });

        app.Use(async (context, next) =>
        {
            var path = context.Request.Path;
            if (path.StartsWithSegments("/lan/v3/pair") || path == "/lan/v3/health" || path == "/v3/health")
            {
                await next();
                return;
            }
            if (!await AuthenticateLanAsync(context)) return;
            await next();
        });

        MapRoutes(app);
        return app;
    }

    private void MapRoutes(WebApplication app)
    {
        app.MapGet("/lan/v3/health", HealthPayload);
        app.MapGet("/v3/health", HealthPayload);

        app.MapPost("/lan/v3/pair/request", async (HttpContext context, PairRequest request, CancellationToken ct) =>
        {
            var certificate = await context.Connection.GetClientCertificateAsync(ct)
                ?? throw new CryptographicException("pair_client_certificate_required");
            DeviceCertificateStore.RequireP256Certificate(certificate);
            var actualPin = DeviceCertificateStore.SpkiPin(certificate);
            if (!DeviceCertificateStore.FixedPinText(actualPin, request.TlsSpkiSha256))
                throw new CryptographicException("pair_client_pin_mismatch");
            var remoteIp = NormalizeIp(context.Connection.RemoteIpAddress) ?? "unknown";
            return Results.Json(_pairing.Request(request, remoteIp), statusCode: 202);
        });
        app.MapPost("/lan/v3/pair/reveal", (PairReveal request) => _pairing.Reveal(request));
        app.MapPost("/lan/v3/pair/approve", (PairApprove request) =>
        {
            var result = _pairing.Approve(request);
            return Results.Json(result.Body, statusCode: result.StatusCode);
        });
        app.MapPost("/lan/v3/pair/confirm", (PairConfirm request, CancellationToken ct) => _pairing.ConfirmAsync(request, ct));

        app.MapPost("/lan/v3/key-rotate", async (HttpContext context, KeyRotateRequest request, CancellationToken ct) =>
        {
            var device = context.Request.Headers["X-Device-Id"].ToString();
            var epoch = long.Parse(context.Request.Headers["X-Key-Epoch"]!);
            var result = await _rotation.ApplyAsync(request, device, epoch, ct);
            // 仅首次真正提交切代（status == "committed"）时重启同步引擎，already_committed 幂等重放不中断在途传输
            if (string.Equals(result.Status, "committed", StringComparison.OrdinalIgnoreCase))
            {
                context.Response.OnCompleted(() =>
                {
                    _onEpochChanged(result.HubUrl, result.HubTlsSpkiPin);
                    return Task.CompletedTask;
                });
            }
            return Results.Json(new { protocol_version = 3, status = result.Status, to_key_epoch = request.ToKeyEpoch });
        });

        app.MapPost("/lan/v3/sync", HandleLanSyncAsync);
        app.MapPost("/lan/v3/acks", HandleLanAcksAsync);

        app.MapMethods("/lan/v3/blobs/{blobId}", ["HEAD"], async (HttpContext context, string blobId, CancellationToken ct) =>
        {
            var lowerId = blobId.ToLowerInvariant();
            if (!SyncTransportHelpers.IsLowerHex(lowerId, 64))
                return Results.Json(new { protocol_version = 3, error = new { code = "invalid_blob_id" } }, statusCode: 400);
            var blob = await _store.FindLocalBlobAsync(lowerId, ct);
            if (blob is null) return Results.NotFound();
            var epoch = Convert.ToInt64(context.Items["auth_key_epoch"]);
            context.Response.Headers["X-Blob-Status"] = "frozen";
            context.Response.Headers["X-Chunk-Count"] = blob.ChunkCount.ToString();
            context.Response.Headers["X-Key-Epoch"] = epoch.ToString();
            return Results.Ok();
        });

        app.MapGet("/lan/v3/blobs/{blobId}/chunks/{index:int}", async (HttpContext context, string blobId, int index, CancellationToken ct) =>
        {
            var lowerId = blobId.ToLowerInvariant();
            if (!SyncTransportHelpers.IsLowerHex(lowerId, 64))
                return Results.Json(new { protocol_version = 3, error = new { code = "invalid_blob_id" } }, statusCode: 400);
            var blob = await _store.FindLocalBlobAsync(lowerId, ct);
            if (blob is null) return Results.NotFound();
            var space = Convert.ToString(context.Items["auth_space_id"])!;
            var epoch = Convert.ToInt64(context.Items["auth_key_epoch"]);
            var keys = _vault.TryGetDerivedKeys(space, epoch) ?? throw new CryptographicException("key_unavailable");
            var (cipher, sha) = _blobs.SealChunkZeroCopy(blob, index, space, epoch, keys);
            _blobs.BeginLanChunkServe(blob, index);
            context.Response.StatusCode = 200;
            context.Response.ContentType = "application/octet-stream";
            context.Response.ContentLength = cipher.Length;
            context.Response.Headers["X-Chunk-Sha256"] = sha;
            context.Response.Headers["X-Chunk-Length"] = cipher.Length.ToString();
            context.Response.Headers["X-Chunk-Count"] = blob.ChunkCount.ToString();

            var chunkPlain = Math.Max(0L, Math.Min(blob.ChunkSize, blob.PlaintextBytes - (long)index * blob.ChunkSize));
            var cipherTotal = Math.Max(1L, cipher.Length);
            long writtenCipher = 0;
            long accountedPlain = 0;
            const int sliceSize = 65536;
            for (var offset = 0; offset < cipher.Length; offset += sliceSize)
            {
                var len = Math.Min(sliceSize, cipher.Length - offset);
                await context.Response.Body.WriteAsync(cipher.AsMemory(offset, len), ct);
                writtenCipher += len;
                var targetPlain = writtenCipher * chunkPlain / cipherTotal;
                var plainStep = Math.Max(0L, targetPlain - accountedPlain);
                accountedPlain += plainStep;
                if (plainStep > 0)
                    _blobs.RecordLanBytesWritten(blob, index, plainStep, chunkFinished: false);
            }
            await context.Response.Body.FlushAsync(ct);
            var remainder = Math.Max(0L, chunkPlain - accountedPlain);
            _blobs.RecordLanBytesWritten(blob, index, remainder, chunkFinished: true);
            return Results.Empty;
        });
    }

    private object HealthPayload() => new
    {
        protocol_version = 3,
        supported_protocol_versions = new[] { 3 },
        crypto_profile = 1,
        envelope_version = 1,
        tls_min = "1.2",
        device_id = _identity.DeviceId,
        device_name = _identity.DeviceName,
        platform = "windows",
        lan_port = Port,
        server_time = Rfc3339Milliseconds.Now()
    };

    private async Task<IResult> HandleLanAcksAsync(HttpContext context, LanAcksRequest ackReq, CancellationToken ct)
    {
        if (ackReq.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var peerId = Convert.ToString(context.Items["auth_device_id"])!;
        var targetId = "peer:" + peerId;
        var ts = Rfc3339Milliseconds.Now();
        var updated = 0;
        foreach (var ack in ackReq.Acks)
        {
            var si = await _store.GetSyncItemByItemKeyAsync(ack.ItemKey, ct);
            if (si is null) continue;
            var old = await _store.GetTargetAsync(si.SyncKey, targetId, ct);
            await _store.UpsertTargetAsync((old ?? new SyncItemTargetRecord(
                si.SyncKey, targetId, ack.ConfirmedContent, si.LocalSeq, 0, false, null, 0, null, ts)) with
            {
                ConfirmedContent = ack.ConfirmedContent,
                PendingCompleteAck = false,
                LastError = null,
                UpdatedAt = ts,
            }, ct);
            if (ack.ConfirmedContent == "complete")
                _blobs.CompleteLanServe(si.SyncKey);
            updated++;
        }
        if (updated > 0 && _onDataChanged is not null)
        {
            context.Response.OnCompleted(() =>
            {
                _onDataChanged();
                return Task.CompletedTask;
            });
        }
        return Results.Json(new { protocol_version = 3, accepted = ackReq.Acks.Count });
    }

    private async Task<IResult> HandleLanSyncAsync(HttpContext context, CancellationToken ct)
    {
        var peerId = Convert.ToString(context.Items["auth_device_id"])!;
        var space = Convert.ToString(context.Items["auth_space_id"])!;
        var epoch = Convert.ToInt64(context.Items["auth_key_epoch"]);
        var keys = _vault.TryGetDerivedKeys(space, epoch) ?? throw new CryptographicException("key_unavailable");

        using var ms = new MemoryStream();
        await context.Request.Body.CopyToAsync(ms, ct);
        var rawBody = ms.ToArray();
        var contentType = context.Request.ContentType?.ToLowerInvariant() ?? "";

        LanSyncRequest req;
        List<byte[]> sidecarBlobs;
        if (contentType.StartsWith(ProtocolV3Constants.SyncBundleContentType, StringComparison.Ordinal))
        {
            var jsonBytes = SyncBundleCodec.ExtractJsonPrefix(rawBody);
            req = JsonSerializer.Deserialize<LanSyncRequest>(jsonBytes, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_lan_sync_request");
            (_, sidecarBlobs) = SyncBundleCodec.Decode(rawBody, req.InlineBlobs.Select(s => s.CiphertextBytes).ToArray());
        }
        else
        {
            req = JsonSerializer.Deserialize<LanSyncRequest>(rawBody, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_lan_sync_request");
            sidecarBlobs = [];
        }

        if (req.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var peerNameChanged = !string.IsNullOrWhiteSpace(req.SenderDeviceName)
            && await _store.UpdatePeerDeviceNameAsync(peerId, req.SenderDeviceName, ct);
        var preWriteLocalSeq = (await _database.GetSyncStateAsync(ct)).LocalSeqHighWater;
        var targetId = "peer:" + peerId;
        var mergedOutcomes = new List<RemoteMergeOutcome>();
        var mergedSyncKeyByItemKey = new Dictionary<string, string>(StringComparer.Ordinal);

        var localRevoked = false;
        if (req.RemovedDevices.Count > 0)
            localRevoked = await _store.MergeRemovedPeersAsync(req.RemovedDevices, ct);
        if (localRevoked)
        {
            context.Response.OnCompleted(() =>
            {
                _onLocalDeviceRevoked();
                return Task.CompletedTask;
            });
            return Results.Json(
                new { protocol_version = 3, error = new { code = "device_revoked", message = "本机已被移除" } },
                statusCode: 403);
        }
        if (req.Acks.Count > 0)
        {
            var ts = Rfc3339Milliseconds.Now();
            foreach (var ack in req.Acks)
            {
                var si = await _store.GetSyncItemByItemKeyAsync(ack.ItemKey, ct);
                if (si is null) continue;
                var old = await _store.GetTargetAsync(si.SyncKey, targetId, ct);
                await _store.UpsertTargetAsync((old ?? new SyncItemTargetRecord(
                    si.SyncKey, targetId, ack.ConfirmedContent, si.LocalSeq, 0, false, null, 0, null, ts)) with
                {
                    ConfirmedContent = ack.ConfirmedContent,
                    PendingCompleteAck = false,
                    LastError = null,
                    UpdatedAt = ts,
                }, ct);
            }
        }

        foreach (var push in req.Items)
        {
            try
            {
                var env = SyncCrypto.FromBase64Url(push.Envelope);
                var available = new HashSet<string>(push.AvailableBlobIds ?? [], StringComparer.Ordinal);
                var outcome = await _store.MergeRemoteEnvelopeAsync(
                    push.EntityKind, push.ItemKey, push.Deleted, push.Protected, env, targetId, 0, null, available, _autoDownloadLimitBytes(), ct);
                if (outcome is not null)
                {
                    mergedOutcomes.Add(outcome);
                    mergedSyncKeyByItemKey[push.ItemKey] = outcome.SyncKey;
                }
            }
            catch { }
        }

        var sidecarReadyKeys = new HashSet<string>(StringComparer.Ordinal);
        for (var i = 0; i < Math.Min(req.InlineBlobs.Count, sidecarBlobs.Count); i++)
        {
            var meta = req.InlineBlobs[i];
            var cipher = sidecarBlobs[i];
            try
            {
                if (SyncCrypto.Sha256Hex(cipher) != meta.ChunkSha256.ToLowerInvariant()) continue;
                foreach (var blob in await _store.BlobsByBlobIdAsync(meta.BlobId, ct))
                {
                    await _blobs.IngestSidecarBlobAsync(blob, cipher, space, epoch, keys, ct);
                    // 仅主内容 Blob（optional == false）触发就绪与自动写回，隔离 source_icon 避免误覆写剪贴板
                    if (!blob.Optional) sidecarReadyKeys.Add(blob.SyncKey);
                }
            }
            catch { }
        }
        foreach (var sk in sidecarReadyKeys) await _onItemBlobsReady(sk, true);

        var acks = new List<LanSyncAckItem>(req.Items.Count);
        foreach (var push in req.Items)
        {
            var syncKey = mergedSyncKeyByItemKey.TryGetValue(push.ItemKey, out var foundSk)
                ? foundSk
                : (await _store.GetSyncItemByItemKeyAsync(push.ItemKey, ct))?.SyncKey;
            if (syncKey is null) continue; // 合并失败未落库绝不回假 ACK
            var reqBlobs = (await _store.BlobsForItemAsync(syncKey, ct)).Where(b => !b.Optional).ToArray();
            var complete = push.Deleted || reqBlobs.Length == 0 || reqBlobs.All(b => b.LocalAvailable);
            acks.Add(new LanSyncAckItem(push.ItemKey, complete ? "complete" : "metadata"));
        }

        await _store.SealPendingItemsAsync(32, ct);
        var state = await _database.GetSyncStateAsync(ct);
        var limit = Math.Clamp(req.Pull.Limit, 1, 100);
        var upperBound = req.Pull.BeforeSeq is { } bs ? Math.Min(bs, preWriteLocalSeq + 1) : preWriteLocalSeq + 1;
        var pullItems = await _store.ItemsForPeerPullAsync(state.KeyEpoch, req.Pull.AfterSeq, upperBound, _allowSensitive(), limit + 1, ct);
        var hasMore = pullItems.Count > limit;
        var page = hasMore ? pullItems.Take(limit).ToArray() : pullItems;
        var nextBefore = hasMore && page.Count > 0 ? page[^1].LocalSeq : (long?)null;

        var (pullWires, outMeta, outBytes) = await BuildLanPullWireBatchAsync(page, state.SpaceId, state.KeyEpoch, keys, ct);
        var removedWires = (await _store.ListRemovedPeersAsync(ct))
            .Select(r => new HubRemovedPeerWire(r.DeviceId, r.TlsSpkiSha256, r.RemovedAtMs, r.RestoredAtMs)).ToArray();

        var respObj = new LanSyncResponse(
            3, 1, state.SpaceId, (int)state.KeyEpoch, _identity.DeviceId,
            preWriteLocalSeq, state.LocalSeqHighWater, acks, pullWires, outMeta, hasMore, nextBefore, removedWires,
            PeerDeviceName: _identity.DeviceName);
        var respJson = JsonSerializer.SerializeToUtf8Bytes(respObj, ProtocolV3Constants.JsonOptions);

        var anyInboundChanges = mergedOutcomes.Any(o => o.Changed) || sidecarReadyKeys.Count > 0;
        context.Response.OnCompleted(async () =>
        {
            foreach (var o in mergedOutcomes) await _onRemoteMerged(o);
            if (peerNameChanged && !anyInboundChanges) _onDataChanged?.Invoke();
            if (anyInboundChanges) _onWakeSync();
        });

        return outBytes.Count > 0
            ? Results.Bytes(SyncBundleCodec.Encode(respJson, outBytes), ProtocolV3Constants.SyncBundleContentType)
            : Results.Bytes(respJson, "application/json");
    }

    internal async Task<(List<HubSyncPushItem> Wires, List<LanSidecarBlobMeta> Meta, List<byte[]> Blobs)> BuildLanPushWireBatchAsync(
        IReadOnlyList<SyncItemRecord> items, string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct)
    {
        var wires = new List<HubSyncPushItem>(items.Count);
        var meta = new List<LanSidecarBlobMeta>();
        var blobs = new List<byte[]>();
        var budget = 0;

        foreach (var si in items)
        {
            var payload = await _store.GetPayloadAsync(si.SyncKey, ct);
            if (payload is null) continue;
            var itemKey = si.ItemKey ?? SyncCrypto.ItemKey(si.SyncKey, keys.ItemKeySecret);
            var itemBlobs = payload.SealedDeleted ? [] : await _store.BlobsForItemAsync(si.SyncKey, ct);
            wires.Add(new HubSyncPushItem(
                itemKey, si.EntityKind, (int)keyEpoch, 0, payload.SealedDeleted, payload.SealedProtected,
                itemBlobs.Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                itemBlobs.Where(b => !b.Optional).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                SyncCrypto.Base64Url(payload.Envelope), payload.EnvelopeSha256,
                itemBlobs.Where(b => b.LocalAvailable).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray()));
            CollectSidecars(itemBlobs, spaceId, keyEpoch, keys, meta, blobs, ref budget);
        }
        return (wires, meta, blobs);
    }

    internal async Task<(List<HubSyncPulledItem> Wires, List<LanSidecarBlobMeta> Meta, List<byte[]> Blobs)> BuildLanPullWireBatchAsync(
        IReadOnlyList<SyncItemRecord> items, string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct)
    {
        var wires = new List<HubSyncPulledItem>(items.Count);
        var meta = new List<LanSidecarBlobMeta>();
        var blobs = new List<byte[]>();
        var budget = 0;

        foreach (var si in items)
        {
            var payload = await _store.GetPayloadAsync(si.SyncKey, ct);
            if (payload is null) continue;
            var itemKey = si.ItemKey ?? SyncCrypto.ItemKey(si.SyncKey, keys.ItemKeySecret);
            var itemBlobs = payload.SealedDeleted ? [] : await _store.BlobsForItemAsync(si.SyncKey, ct);
            wires.Add(new HubSyncPulledItem(
                si.LocalSeq, itemKey, si.EntityKind, (int)keyEpoch, si.HubRev, payload.SealedDeleted, payload.SealedProtected,
                itemBlobs.Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                itemBlobs.Where(b => !b.Optional).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                itemBlobs.Where(b => b.LocalAvailable).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                SyncCrypto.Base64Url(payload.Envelope), payload.EnvelopeSha256, si.UpdatedAt));
            CollectSidecars(itemBlobs, spaceId, keyEpoch, keys, meta, blobs, ref budget);
        }
        return (wires, meta, blobs);
    }

    private void CollectSidecars(
        IReadOnlyList<SyncItemBlobRecord> itemBlobs, string spaceId, long keyEpoch, DerivedKeys keys,
        List<LanSidecarBlobMeta> meta, List<byte[]> blobs, ref int budget)
    {
        foreach (var b in itemBlobs)
        {
            var eligible = b.LocalAvailable && b.ChunkCount == 1
                && ((b.Role == "image" && b.PlaintextBytes <= ProtocolV3Constants.InlineBlobLimitBytes) || b.Role == "source_icon");
            if (eligible && budget + b.PlaintextBytes + 128 <= ProtocolV3Constants.LanBundleMaxBlobBytes)
            {
                try
                {
                    var (cipher, sha) = _blobs.SealChunkZeroCopy(b, 0, spaceId, keyEpoch, keys);
                    if (budget + cipher.Length <= ProtocolV3Constants.LanBundleMaxBlobBytes)
                    {
                        meta.Add(new LanSidecarBlobMeta(b.BlobId, b.ChunkCount, cipher.Length, sha));
                        blobs.Add(cipher);
                        budget += cipher.Length;
                    }
                }
                catch { }
            }
        }
    }

    private async Task<bool> AuthenticateLanAsync(HttpContext context)
    {
        var cert = await context.Connection.GetClientCertificateAsync(context.RequestAborted);
        if (cert is null) { await ErrorAsync(context, 401, "client_certificate_required", "需要客户端 TLS 证书"); return false; }

        var deviceId = context.Request.Headers["X-Device-Id"].ToString();
        var spaceId = context.Request.Headers["X-Space-Id"].ToString();
        var epochText = context.Request.Headers["X-Key-Epoch"].ToString();
        var timestamp = context.Request.Headers["X-Timestamp"].ToString();
        var sig = context.Request.Headers["X-Lan-Signature"].ToString();
        if (!long.TryParse(epochText, out var epoch) || epoch < 1)
        {
            await ErrorAsync(context, 401, "invalid_key_epoch", "无效密钥纪元");
            return false;
        }

        var state = await _database.GetSyncStateAsync(context.RequestAborted);
        if (!string.Equals(spaceId, state.SpaceId, StringComparison.OrdinalIgnoreCase))
        {
            await ErrorAsync(context, 401, "epoch_mismatch", "空间不匹配");
            return false;
        }
        var isRotationRetry = context.Request.Path == "/lan/v3/key-rotate" && _rotation.CanAuthenticateRetry(spaceId, deviceId, epoch, state.KeyEpoch);
        var isPendingKnock = epoch != state.KeyEpoch && !isRotationRetry
            && _rotation.CanAuthenticatePendingKnock(spaceId, deviceId, epoch, state.KeyEpoch);
        if (epoch != state.KeyEpoch && !isRotationRetry && !isPendingKnock)
        {
            await ErrorAsync(context, 401, "epoch_mismatch", "密钥纪元不匹配");
            return false;
        }

        var peer = await _store.FindPeerAsync(deviceId, context.RequestAborted);
        if (peer is null || !DeviceCertificateStore.FixedPin(cert, peer.SpkiPin))
        {
            await ErrorAsync(context, 401, "peer_not_trusted", "设备未受信任或证书指纹不匹配");
            return false;
        }

        var lanKey = _vault.TryGet(state.SpaceId, epoch, "lan_auth_key");
        var rawTarget = context.Request.Path.ToUriComponent() + context.Request.QueryString.ToUriComponent();
        if (lanKey is null || !SyncCrypto.VerifyLanHmac(sig, context.Request.Method, rawTarget, timestamp, deviceId, state.SpaceId, epoch, lanKey, DateTimeOffset.UtcNow))
        {
            await ErrorAsync(context, 401, "invalid_signature", "LAN 签名校验失败");
            return false;
        }

        var host = NormalizeIp(context.Connection.RemoteIpAddress);
        var advPort = int.TryParse(context.Request.Headers["X-Lan-Port"].ToString(), out var p) && p is >= 1 and <= 65535 ? p : peer.Port;
        if (host is not null && advPort > 0)
        {
            var routeChanged = _peerDirectory.RecordInboundVerified(deviceId, host, advPort);
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var persistDue = routeChanged
                || !_lastRoutePersistMs.TryGetValue(deviceId, out var prevMs)
                || nowMs - prevMs >= 60_000;
            // 分块拉取热路径仅在路由变化或间隔满 60s 时写库，避免每 4 MiB 分块触发一次 SQLite 写事务
            if (persistDue)
            {
                _lastRoutePersistMs[deviceId] = nowMs;
                await _store.RefreshInboundRouteAsync(deviceId, host, advPort, context.RequestAborted);
            }
            if (routeChanged || isPendingKnock)
                _onWakeSync();
        }
        if (isPendingKnock)
        {
            // 已验证离线旧代次对端敲门：路由已刷新并将由后台循环补发 /lan/v3/key-rotate，普通数据接口仍返回 409
            await ErrorAsync(context, 409, "key_epoch_mismatch", "对端密钥代次已过期，正在补发新密钥");
            return false;
        }

        context.Items["auth_device_id"] = deviceId;
        context.Items["auth_space_id"] = state.SpaceId;
        context.Items["auth_key_epoch"] = epoch;
        return true;
    }

    private static string? NormalizeIp(IPAddress? address)
    {
        if (address is null) return null;
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        return address.ToString();
    }

    private static Task ErrorAsync(HttpContext context, int status, string code, string message)
    {
        context.Response.StatusCode = status;
        return context.Response.WriteAsJsonAsync(new { protocol_version = 3, error = new { code, message } });
    }

    public async ValueTask DisposeAsync()
    {
        if (_application is not null)
        {
            try { await _application.StopAsync(); } catch { }
            await _application.DisposeAsync();
            _application = null;
        }
    }
}
