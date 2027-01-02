using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>
/// Protocol Suite v3 纯原生 .NET 10 TcpListener + SslStream HTTP/1.1 Keep-Alive mTLS LAN 服务端
/// （零 ASP.NET Core / Kestrel 依赖，严格 5 组 v3 路由，与 Android SSLServerSocket 架构完全对称）。
/// </summary>
public sealed class LanSyncServer : IAsyncDisposable
{
    private const int MaxHeaderBytes = 64 * 1024;
    private const int MaxHeaderCount = 100;
    private const int MaxRequestBodyBytes = 16 * 1024 * 1024;
    private static readonly TimeSpan HandshakeTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan KeepAliveIdleTimeout = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan RequestIoTimeout = TimeSpan.FromSeconds(60);

    private static readonly JsonSerializerOptions HttpJsonOptions = new(ProtocolV3Constants.JsonOptions)
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower,
    };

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
    private readonly ConcurrentDictionary<long, Task> _activeConnections = new();
    private long _nextConnectionId;

    private TcpListener? _listener;
    private CancellationTokenSource? _shutdownCts;
    private Task? _acceptLoopTask;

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

    public Task StartAsync(CancellationToken ct)
    {
        var preferred = SyncCrypto.StableLanPort(_identity.DeviceId);
        Exception? last = null;
        for (var offset = 0; offset < 32; offset++)
        {
            var port = preferred + offset;
            if (port > 49000) port = 23000 + (port - 49001);
            try
            {
                var listener = BindListener(port);
                _listener = listener;
                Port = port;
                _shutdownCts = new CancellationTokenSource();
                _acceptLoopTask = Task.Run(() => AcceptLoopAsync(listener, _shutdownCts.Token), CancellationToken.None);
                return Task.CompletedTask;
            }
            catch (Exception ex) { last = ex; }
        }
        throw new IOException("没有可用的 PurePaste LAN 端口", last);
    }

    private static TcpListener BindListener(int port)
    {
        try
        {
            // 优先双栈监听（同时接受 IPv4 与 IPv6 局域网连接），IPv6 被禁用时回退纯 IPv4。
            var dual = TcpListener.Create(port);
            dual.Start(backlog: 64);
            return dual;
        }
        catch (SocketException)
        {
            var ipv4 = new TcpListener(IPAddress.Any, port);
            ipv4.Start(backlog: 64);
            return ipv4;
        }
    }

    private async Task AcceptLoopAsync(TcpListener listener, CancellationToken shutdownCt)
    {
        while (!shutdownCt.IsCancellationRequested)
        {
            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(shutdownCt);
            }
            catch (OperationCanceledException) when (shutdownCt.IsCancellationRequested)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch (SocketException)
            {
                if (shutdownCt.IsCancellationRequested) break;
                continue;
            }

            var connId = Interlocked.Increment(ref _nextConnectionId);
            var connTask = Task.Run(async () =>
            {
                try { await HandleConnectionAsync(client, shutdownCt); }
                catch { }
                finally { _activeConnections.TryRemove(connId, out _); }
            }, CancellationToken.None);
            _activeConnections[connId] = connTask;
        }
    }

    private async Task HandleConnectionAsync(TcpClient client, CancellationToken shutdownCt)
    {
        using (client)
        {
            client.NoDelay = true;
            var remoteIp = (client.Client.RemoteEndPoint as IPEndPoint)?.Address;

            await using var ssl = new SslStream(
                client.GetStream(),
                leaveInnerStreamOpen: false,
                userCertificateValidationCallback: static (_, _, _, _) => true);

            using (var handshakeCts = CancellationTokenSource.CreateLinkedTokenSource(shutdownCt))
            {
                handshakeCts.CancelAfter(HandshakeTimeout);
                try
                {
                    await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
                    {
                        ServerCertificate = _certificate,
                        // 主动索要客户端证书以支持 mTLS，但自定义校验回调放行未带证书/自签证书，
                        // 由路由层按端点策略精确校验（/health 免证书，/pair/request 与业务路由强制校验 SPKI）。
                        ClientCertificateRequired = true,
                        EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                        CertificateRevocationCheckMode = X509RevocationMode.NoCheck,
                    }, handshakeCts.Token);
                }
                catch
                {
                    return;
                }
            }

            X509Certificate2? ownedClientCert = null;
            X509Certificate2? clientCert = ssl.RemoteCertificate switch
            {
                X509Certificate2 c2 => c2,
                { } raw => ownedClientCert = new X509Certificate2(raw),
                null => null,
            };

            try
            {
                var reader = new HttpStreamReader(ssl);
                while (!shutdownCt.IsCancellationRequested)
                {
                    LanHttpRequest? request;
                    try
                    {
                        request = await ReadHttpRequestAsync(reader, ssl, remoteIp, clientCert, shutdownCt);
                    }
                    catch (PayloadTooLargeException)
                    {
                        await WriteBufferedResponseAsync(
                            ssl,
                            LanHttpResponse.JsonError(413, "payload_too_large", "请求体超过 16 MiB 上限"),
                            isHead: false,
                            keepAlive: false,
                            shutdownCt);
                        return;
                    }
                    catch (BadHttpRequestException)
                    {
                        await WriteBufferedResponseAsync(
                            ssl,
                            LanHttpResponse.JsonError(400, "invalid_request", "HTTP 请求格式无效"),
                            isHead: false,
                            keepAlive: false,
                            shutdownCt);
                        return;
                    }
                    catch
                    {
                        return;
                    }

                    if (request is null) return;

                    using var reqCts = CancellationTokenSource.CreateLinkedTokenSource(shutdownCt);
                    reqCts.CancelAfter(RequestIoTimeout);

                    var response = await DispatchRequestAsync(request, reqCts.Token);
                    var keepAlive = request.KeepAlive && !response.ForceClose && !shutdownCt.IsCancellationRequested;
                    var isHead = string.Equals(request.Method, "HEAD", StringComparison.OrdinalIgnoreCase);

                    try
                    {
                        if (response.ChunkStreamWriter is not null)
                        {
                            await WriteStreamedResponseAsync(ssl, response, keepAlive, reqCts.Token);
                        }
                        else
                        {
                            await WriteBufferedResponseAsync(ssl, response, isHead, keepAlive, reqCts.Token);
                        }
                    }
                    catch
                    {
                        return;
                    }

                    if (response.AfterSend is not null)
                    {
                        try { await response.AfterSend(); } catch { }
                    }

                    if (!keepAlive) return;
                }
            }
            finally
            {
                ownedClientCert?.Dispose();
            }
        }
    }

    private async Task<LanHttpRequest?> ReadHttpRequestAsync(
        HttpStreamReader reader,
        Stream rawStream,
        IPAddress? remoteIp,
        X509Certificate2? clientCert,
        CancellationToken shutdownCt)
    {
        string? requestLine;
        using (var idleCts = CancellationTokenSource.CreateLinkedTokenSource(shutdownCt))
        {
            idleCts.CancelAfter(KeepAliveIdleTimeout);
            requestLine = await reader.ReadLineAsync(MaxHeaderBytes, idleCts.Token);
        }
        if (requestLine is null) return null;
        if (requestLine.Length == 0)
        {
            // 容忍 Keep-Alive 复用连接前导空行（RFC 9112 §2.2）
            using var retryCts = CancellationTokenSource.CreateLinkedTokenSource(shutdownCt);
            retryCts.CancelAfter(KeepAliveIdleTimeout);
            requestLine = await reader.ReadLineAsync(MaxHeaderBytes, retryCts.Token);
            if (string.IsNullOrEmpty(requestLine)) return null;
        }

        var parts = requestLine.Split(' ');
        if (parts.Length != 3 || !parts[2].StartsWith("HTTP/", StringComparison.OrdinalIgnoreCase))
            throw new BadHttpRequestException();

        var method = parts[0].ToUpperInvariant();
        var rawTarget = parts[1];
        var version = parts[2];

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var headerBytes = requestLine.Length + 2;
        using var headerCts = CancellationTokenSource.CreateLinkedTokenSource(shutdownCt);
        headerCts.CancelAfter(RequestIoTimeout);
        while (true)
        {
            var line = await reader.ReadLineAsync(MaxHeaderBytes - headerBytes, headerCts.Token);
            if (line is null) throw new BadHttpRequestException();
            headerBytes += line.Length + 2;
            if (line.Length == 0) break;
            if (headers.Count >= MaxHeaderCount || headerBytes > MaxHeaderBytes)
                throw new BadHttpRequestException();
            var colon = line.IndexOf(':');
            if (colon <= 0) throw new BadHttpRequestException();
            var name = line[..colon].Trim();
            var val = line[(colon + 1)..].Trim();
            headers[name] = headers.TryGetValue(name, out var prev) ? $"{prev}, {val}" : val;
        }

        if (headers.TryGetValue("Expect", out var expect)
            && expect.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
        {
            await rawStream.WriteAsync("HTTP/1.1 100 Continue\r\n\r\n"u8.ToArray(), headerCts.Token);
            await rawStream.FlushAsync(headerCts.Token);
        }

        byte[] body;
        if (headers.TryGetValue("Transfer-Encoding", out var te)
            && te.Contains("chunked", StringComparison.OrdinalIgnoreCase))
        {
            body = await ReadChunkedBodyAsync(reader, headerCts.Token);
        }
        else if (headers.TryGetValue("Content-Length", out var clText))
        {
            if (!long.TryParse(clText, NumberStyles.None, CultureInfo.InvariantCulture, out var contentLength) || contentLength < 0)
                throw new BadHttpRequestException();
            if (contentLength > MaxRequestBodyBytes)
                throw new PayloadTooLargeException();
            body = contentLength == 0 ? [] : await reader.ReadExactAsync((int)contentLength, headerCts.Token);
        }
        else
        {
            body = [];
        }

        var connHeader = headers.TryGetValue("Connection", out var connVal) ? connVal : string.Empty;
        var isHttp10 = string.Equals(version, "HTTP/1.0", StringComparison.OrdinalIgnoreCase);
        var keepAlive = isHttp10
            ? connHeader.Contains("keep-alive", StringComparison.OrdinalIgnoreCase)
            : !connHeader.Contains("close", StringComparison.OrdinalIgnoreCase);

        var queryIdx = rawTarget.IndexOf('?');
        var path = queryIdx >= 0 ? rawTarget[..queryIdx] : rawTarget;

        return new LanHttpRequest(method, rawTarget, path, headers, body, remoteIp, clientCert, keepAlive);
    }

    private static async Task<byte[]> ReadChunkedBodyAsync(HttpStreamReader reader, CancellationToken ct)
    {
        using var ms = new MemoryStream();
        while (true)
        {
            var sizeLine = await reader.ReadLineAsync(1024, ct) ?? throw new BadHttpRequestException();
            var semi = sizeLine.IndexOf(';');
            var hexPart = (semi >= 0 ? sizeLine[..semi] : sizeLine).Trim();
            if (!int.TryParse(hexPart, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var chunkLen) || chunkLen < 0)
                throw new BadHttpRequestException();
            if (chunkLen == 0)
            {
                // 消耗尾部 trailers 直到空行
                while (true)
                {
                    var trailer = await reader.ReadLineAsync(4096, ct) ?? throw new BadHttpRequestException();
                    if (trailer.Length == 0) break;
                }
                return ms.ToArray();
            }
            if (ms.Length + chunkLen > MaxRequestBodyBytes)
                throw new PayloadTooLargeException();
            var chunk = await reader.ReadExactAsync(chunkLen, ct);
            ms.Write(chunk, 0, chunk.Length);
            var crlf = await reader.ReadLineAsync(16, ct);
            if (crlf is null || crlf.Length != 0) throw new BadHttpRequestException();
        }
    }

    private async Task<LanHttpResponse> DispatchRequestAsync(LanHttpRequest request, CancellationToken ct)
    {
        var path = request.Path;
        if (HasSegmentPrefix(path, "/v1") || HasSegmentPrefix(path, "/v2")
            || HasSegmentPrefix(path, "/lan/v1") || HasSegmentPrefix(path, "/lan/v2"))
        {
            return LanHttpResponse.JsonError(426, "unsupported_protocol_version", "仅支持协议套件 v3");
        }

        var protocol = request.Header("X-PurePaste-Protocol");
        if (protocol != "3")
        {
            return LanHttpResponse.JsonError(
                426,
                string.IsNullOrEmpty(protocol) ? "protocol_version_required" : "unsupported_protocol_version",
                "需要 X-PurePaste-Protocol: 3");
        }

        try
        {
            var isPublicRoute = HasSegmentPrefix(path, "/lan/v3/pair")
                || string.Equals(path, "/lan/v3/health", StringComparison.Ordinal)
                || string.Equals(path, "/v3/health", StringComparison.Ordinal);

            AuthenticatedLanContext? auth = null;
            if (!isPublicRoute)
            {
                var (ok, ctx, errResp) = await AuthenticateLanAsync(request, ct);
                if (!ok) return errResp!;
                auth = ctx!;
            }

            return (request.Method, path) switch
            {
                ("GET", "/lan/v3/health") or ("GET", "/v3/health") => BuildHealthResponse(),
                ("POST", "/lan/v3/pair/request") => HandlePairRequest(request),
                ("POST", "/lan/v3/pair/reveal") => LanHttpResponse.Json(200, _pairing.Reveal(DeserializeJson<PairReveal>(request.Body))),
                ("POST", "/lan/v3/pair/approve") => HandlePairApprove(request),
                ("POST", "/lan/v3/pair/confirm") => LanHttpResponse.Json(200, await _pairing.ConfirmAsync(DeserializeJson<PairConfirm>(request.Body), ct)),
                ("POST", "/lan/v3/key-rotate") => await HandleKeyRotateAsync(request, ct),
                ("POST", "/lan/v3/sync") => await HandleLanSyncAsync(request, auth!, ct),
                ("POST", "/lan/v3/acks") => await HandleLanAcksAsync(request, auth!, ct),
                _ => await HandleBlobRoutesAsync(request, auth, ct),
            };
        }
        catch (PairRateLimitException)
        {
            var resp = LanHttpResponse.JsonError(429, "rate_limited", "配对请求过于频繁");
            resp.Headers["Retry-After"] = "5";
            return resp;
        }
        catch (JsonException)
        {
            return LanHttpResponse.JsonError(400, "invalid_json", "请求数据无效");
        }
        catch (InvalidDataException ex)
        {
            return LanHttpResponse.JsonError(400, ex.Message, "请求数据无效");
        }
        catch (CryptographicException)
        {
            return LanHttpResponse.JsonError(400, "authentication_failed", "认证或密文校验失败");
        }
        catch (KeyNotFoundException ex)
        {
            return LanHttpResponse.JsonError(404, ex.Message, "请求记录不存在");
        }
        catch (InvalidOperationException ex) when (ex.Message == "pair_rejected")
        {
            return LanHttpResponse.JsonError(403, "pair_rejected", "配对已拒绝");
        }
        catch (InvalidOperationException ex)
        {
            return LanHttpResponse.JsonError(409, ex.Message, "当前状态冲突");
        }
    }

    private LanHttpResponse HandlePairRequest(LanHttpRequest request)
    {
        var req = DeserializeJson<PairRequest>(request.Body);
        var certificate = request.ClientCertificate
            ?? throw new CryptographicException("pair_client_certificate_required");
        DeviceCertificateStore.RequireP256Certificate(certificate);
        var actualPin = DeviceCertificateStore.SpkiPin(certificate);
        if (!DeviceCertificateStore.FixedPinText(actualPin, req.TlsSpkiSha256))
            throw new CryptographicException("pair_client_pin_mismatch");
        var remoteIp = NormalizeIp(request.RemoteIpAddress) ?? "unknown";
        return LanHttpResponse.Json(202, _pairing.Request(req, remoteIp));
    }

    private LanHttpResponse HandlePairApprove(LanHttpRequest request)
    {
        var req = DeserializeJson<PairApprove>(request.Body);
        var result = _pairing.Approve(req);
        return LanHttpResponse.Json(result.StatusCode, result.Body);
    }

    private async Task<LanHttpResponse> HandleKeyRotateAsync(LanHttpRequest request, CancellationToken ct)
    {
        var req = DeserializeJson<KeyRotateRequest>(request.Body);
        var device = request.Header("X-Device-Id");
        var epoch = long.Parse(request.Header("X-Key-Epoch"), CultureInfo.InvariantCulture);
        var result = await _rotation.ApplyAsync(req, device, epoch, ct);
        Func<Task>? afterSend = null;
        // 仅首次真正提交切代（status == "committed"）时重启同步引擎，already_committed 幂等重放不中断在途传输
        if (string.Equals(result.Status, "committed", StringComparison.OrdinalIgnoreCase))
        {
            afterSend = () =>
            {
                _onEpochChanged(result.HubUrl, result.HubTlsSpkiPin);
                return Task.CompletedTask;
            };
        }
        return LanHttpResponse.Json(200, new { protocol_version = 3, status = result.Status, to_key_epoch = req.ToKeyEpoch }, afterSend);
    }

    private async Task<LanHttpResponse> HandleBlobRoutesAsync(LanHttpRequest request, AuthenticatedLanContext? auth, CancellationToken ct)
    {
        var segs = request.Path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        // HEAD /lan/v3/blobs/{blobId}
        if (request.Method == "HEAD"
            && segs.Length == 4
            && segs[0] == "lan" && segs[1] == "v3" && segs[2] == "blobs")
        {
            var lowerId = segs[3].ToLowerInvariant();
            if (!SyncTransportHelpers.IsLowerHex(lowerId, 64))
                return LanHttpResponse.Json(400, new { protocol_version = 3, error = new { code = "invalid_blob_id" } });
            var blob = await _store.FindLocalBlobAsync(lowerId, ct);
            if (blob is null) return LanHttpResponse.Empty(404);
            if (!BlobTransferRuntime.IsLocalBlobReadable(blob))
            {
                await _store.MarkBlobsLocalUnavailableAsync([(blob.SyncKey, blob.BlobId)], ct);
                return LanHttpResponse.JsonError(404, "blob_not_found", "本地无此附件");
            }
            var resp = LanHttpResponse.Empty(200);
            resp.Headers["X-Blob-Status"] = "frozen";
            resp.Headers["X-Chunk-Count"] = blob.ChunkCount.ToString(CultureInfo.InvariantCulture);
            resp.Headers["X-Key-Epoch"] = auth!.KeyEpoch.ToString(CultureInfo.InvariantCulture);
            return resp;
        }

        // GET /lan/v3/blobs/{blobId}/chunks/{index}
        if (request.Method == "GET"
            && segs.Length == 6
            && segs[0] == "lan" && segs[1] == "v3" && segs[2] == "blobs" && segs[4] == "chunks"
            && int.TryParse(segs[5], NumberStyles.None, CultureInfo.InvariantCulture, out var index))
        {
            var lowerId = segs[3].ToLowerInvariant();
            if (!SyncTransportHelpers.IsLowerHex(lowerId, 64))
                return LanHttpResponse.Json(400, new { protocol_version = 3, error = new { code = "invalid_blob_id" } });
            var blob = await _store.FindLocalBlobAsync(lowerId, ct);
            if (blob is null) return LanHttpResponse.Empty(404);

            var space = auth!.SpaceId;
            var epoch = auth.KeyEpoch;
            var keys = _vault.TryGetDerivedKeys(space, epoch) ?? throw new CryptographicException("key_unavailable");
            (byte[] Ciphertext, string Sha256) sealedChunk;
            try
            {
                sealedChunk = _blobs.SealChunkZeroCopy(blob, index, space, epoch, keys);
            }
            catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
            {
                await _store.MarkBlobsLocalUnavailableAsync([(blob.SyncKey, blob.BlobId)], ct);
                return LanHttpResponse.JsonError(404, "blob_not_found", "本地无此附件");
            }
            var (cipher, sha) = sealedChunk;
            _blobs.BeginLanChunkServe(blob, index);

            var resp = LanHttpResponse.StreamedBinary(
                statusCode: 200,
                contentType: "application/octet-stream",
                contentLength: cipher.Length,
                writer: async (stream, token) =>
                {
                    var chunkPlain = Math.Max(0L, Math.Min(blob.ChunkSize, blob.PlaintextBytes - (long)index * blob.ChunkSize));
                    var cipherTotal = Math.Max(1L, cipher.Length);
                    long writtenCipher = 0;
                    long accountedPlain = 0;
                    const int sliceSize = 65536;
                    for (var offset = 0; offset < cipher.Length; offset += sliceSize)
                    {
                        var len = Math.Min(sliceSize, cipher.Length - offset);
                        await stream.WriteAsync(cipher.AsMemory(offset, len), token);
                        writtenCipher += len;
                        var targetPlain = writtenCipher * chunkPlain / cipherTotal;
                        var plainStep = Math.Max(0L, targetPlain - accountedPlain);
                        accountedPlain += plainStep;
                        if (plainStep > 0)
                            _blobs.RecordLanBytesWritten(blob, index, plainStep, chunkFinished: false);
                    }
                    await stream.FlushAsync(token);
                    var remainder = Math.Max(0L, chunkPlain - accountedPlain);
                    _blobs.RecordLanBytesWritten(blob, index, remainder, chunkFinished: true);
                });
            resp.Headers["X-Chunk-Sha256"] = sha;
            resp.Headers["X-Chunk-Length"] = cipher.Length.ToString(CultureInfo.InvariantCulture);
            resp.Headers["X-Chunk-Count"] = blob.ChunkCount.ToString(CultureInfo.InvariantCulture);
            return resp;
        }

        return LanHttpResponse.JsonError(404, "not_found", "未知接口路径");
    }

    private LanHttpResponse BuildHealthResponse()
    {
        var resp = LanHttpResponse.Json(200, HealthPayload());
        resp.Headers[ProtocolV3Constants.CapabilitiesHeader] = ProtocolV3Constants.MemberEntityCapability;
        return resp;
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
        capabilities = new { member_entity = true },
        server_time = Rfc3339Milliseconds.Now()
    };

    private async Task<LanHttpResponse> HandleLanAcksAsync(LanHttpRequest request, AuthenticatedLanContext auth, CancellationToken ct)
    {
        var ackReq = DeserializeJson<LanAcksRequest>(request.Body);
        if (ackReq.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var updated = await SyncTransportHelpers.ApplyLanAcksAsync(_store, ackReq.Acks, "peer:" + auth.DeviceId, _blobs.CompleteLanServe, ct);
        Func<Task>? afterSend = updated > 0 && _onDataChanged is not null
            ? () => { _onDataChanged(); return Task.CompletedTask; }
            : null;
        return LanHttpResponse.Json(200, new { protocol_version = 3, accepted = ackReq.Acks.Count }, afterSend);
    }

    private async Task<LanHttpResponse> HandleLanSyncAsync(LanHttpRequest request, AuthenticatedLanContext auth, CancellationToken ct)
    {
        var peerId = auth.DeviceId;
        var space = auth.SpaceId;
        var epoch = auth.KeyEpoch;
        var keys = _vault.TryGetDerivedKeys(space, epoch) ?? throw new CryptographicException("key_unavailable");

        var (req, sidecarBlobs) = SyncTransportHelpers.DecodeSyncBundle<LanSyncRequest>(
            request.Body, request.Header("Content-Type"), r => r.InlineBlobs, "invalid_lan_sync_request");

        if (req.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var peerNameChanged = !string.IsNullOrWhiteSpace(req.SenderDeviceName)
            && await _store.UpdatePeerDeviceNameAsync(peerId, req.SenderDeviceName, ct);
        var preWriteLocalSeq = (await _database.GetSyncStateAsync(ct)).LocalSeqHighWater;
        var targetId = "peer:" + peerId;
        var mergedOutcomes = new List<RemoteMergeOutcome>();
        var mergedSyncKeyByItemKey = new Dictionary<string, string>(StringComparer.Ordinal);

        if (req.RemovedDevices.Count > 0 && await _store.MergeRemovedPeersAsync(req.RemovedDevices, ct))
        {
            return LanHttpResponse.Json(
                403,
                new { protocol_version = 3, error = new { code = "device_revoked", message = "本机已被移除" } },
                afterSend: () => { _onLocalDeviceRevoked(); return Task.CompletedTask; });
        }
        var acksUpdated = req.Acks.Count > 0
            ? await SyncTransportHelpers.ApplyLanAcksAsync(_store, req.Acks, targetId, _blobs.CompleteLanServe, ct)
            : 0;

        var pushedMembers = new List<HubSyncPushItem>();
        foreach (var push in req.Items)
        {
            if (push.EntityKind == "member")
            {
                pushedMembers.Add(push);
                continue;
            }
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
            catch (Exception ex)
            {
                AppLog.Warn("LanServer", $"merge inbound item failed kind={push.EntityKind} peer={peerId}", ex);
            }
        }
        if (pushedMembers.Count > 0)
        {
            await SyncTransportHelpers.ApplyMemberFixedPointAsync(pushedMembers, async push =>
            {
                try
                {
                    var env = SyncCrypto.FromBase64Url(push.Envelope);
                    var outcome = await _store.MergeRemoteEnvelopeAsync(
                        push.EntityKind, push.ItemKey, push.Deleted, push.Protected, env, targetId, 0, null, new HashSet<string>(), _autoDownloadLimitBytes(), ct);
                    if (outcome is not null)
                    {
                        mergedSyncKeyByItemKey[push.ItemKey] = outcome.SyncKey;
                        if (outcome.Changed)
                        {
                            mergedOutcomes.Add(outcome);
                            return true;
                        }
                    }
                }
                catch (Exception ex)
                {
                    AppLog.Warn("LanServer", $"merge inbound member failed peer={peerId}", ex);
                }
                return false;
            });
        }

        var sidecarReadyKeys = await SyncTransportHelpers.IngestSidecarBlobsAsync(
            _store, _blobs, req.InlineBlobs, sidecarBlobs, space, epoch, keys, ct);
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
        var peerSupportsMemberEntity = ProtocolV3Constants.HasCapability(
            request.Header(ProtocolV3Constants.CapabilitiesHeader), ProtocolV3Constants.MemberEntityCapability);
        _peerDirectory.SetMemberEntityCapable(peerId, peerSupportsMemberEntity);
        var limit = Math.Clamp(req.Pull.Limit, 1, 100);
        var upperBound = req.Pull.BeforeSeq is { } bs ? Math.Min(bs, preWriteLocalSeq + 1) : preWriteLocalSeq + 1;
        var pullItems = await _store.ItemsForPeerPullAsync(
            state.KeyEpoch, req.Pull.AfterSeq, upperBound, _allowSensitive(), limit + 1, ct, includeMembers: peerSupportsMemberEntity);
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
        Func<Task> afterSend = async () =>
        {
            foreach (var o in mergedOutcomes) await _onRemoteMerged(o);
            if ((peerNameChanged || acksUpdated > 0) && !anyInboundChanges) _onDataChanged?.Invoke();
            if (anyInboundChanges) _onWakeSync();
        };

        var response = outBytes.Count > 0
            ? LanHttpResponse.Bytes(200, ProtocolV3Constants.SyncBundleContentType, SyncBundleCodec.Encode(respJson, outBytes), afterSend)
            : LanHttpResponse.Bytes(200, "application/json", respJson, afterSend);
        response.Headers[ProtocolV3Constants.CapabilitiesHeader] = ProtocolV3Constants.MemberEntityCapability;
        return response;
    }

    internal Task<(List<HubSyncPushItem> Wires, List<LanSidecarBlobMeta> Meta, List<byte[]> Blobs)> BuildLanPushWireBatchAsync(
        IReadOnlyList<SyncItemRecord> items, string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct) =>
        BuildLanWireBatchAsync(items, spaceId, keyEpoch, keys, (si, payload, itemKey, allIds, reqIds, availIds) =>
            new HubSyncPushItem(itemKey, si.EntityKind, (int)keyEpoch, 0, payload.SealedDeleted, payload.SealedProtected,
                allIds, reqIds, SyncCrypto.Base64Url(payload.Envelope), payload.EnvelopeSha256, availIds), ct);

    internal Task<(List<HubSyncPulledItem> Wires, List<LanSidecarBlobMeta> Meta, List<byte[]> Blobs)> BuildLanPullWireBatchAsync(
        IReadOnlyList<SyncItemRecord> items, string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct) =>
        BuildLanWireBatchAsync(items, spaceId, keyEpoch, keys, (si, payload, itemKey, allIds, reqIds, availIds) =>
            new HubSyncPulledItem(si.LocalSeq, itemKey, si.EntityKind, (int)keyEpoch, si.HubRev, payload.SealedDeleted, payload.SealedProtected,
                allIds, reqIds, availIds, SyncCrypto.Base64Url(payload.Envelope), payload.EnvelopeSha256, si.UpdatedAt), ct);

    private async Task<(List<TWire> Wires, List<LanSidecarBlobMeta> Meta, List<byte[]> Blobs)> BuildLanWireBatchAsync<TWire>(
        IReadOnlyList<SyncItemRecord> items, string spaceId, long keyEpoch, DerivedKeys keys,
        Func<SyncItemRecord, SyncItemPayloadRecord, string, string[], string[], string[], TWire> createWire,
        CancellationToken ct)
    {
        var wires = new List<TWire>(items.Count);
        var meta = new List<LanSidecarBlobMeta>();
        var blobs = new List<byte[]>();
        var seenSidecarIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var missingBlobs = new List<(string SyncKey, string BlobId)>();
        var budget = 0;

        foreach (var si in items)
        {
            var payload = await _store.GetPayloadAsync(si.SyncKey, ct);
            if (payload is null) continue;
            var itemKey = si.ItemKey ?? SyncCrypto.ItemKey(si.SyncKey, keys.ItemKeySecret);
            var itemBlobs = payload.SealedDeleted ? [] : await _store.BlobsForItemAsync(si.SyncKey, ct);
            var allIds = itemBlobs.Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray();
            var reqIds = itemBlobs.Where(b => !b.Optional).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray();
            // 按实核验 local_available=1 的本地源文件，已缺失项剔出 available_blob_ids 并批量惰性自愈
            var readableBlobs = new List<SyncItemBlobRecord>(itemBlobs.Count);
            foreach (var b in itemBlobs)
            {
                if (!b.LocalAvailable) continue;
                if (BlobTransferRuntime.IsLocalBlobReadable(b))
                    readableBlobs.Add(b);
                else
                    missingBlobs.Add((b.SyncKey, b.BlobId));
            }
            var availIds = readableBlobs.Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray();
            wires.Add(createWire(si, payload, itemKey, allIds, reqIds, availIds));
            CollectSidecars(readableBlobs, spaceId, keyEpoch, keys, meta, blobs, seenSidecarIds, ref budget);
        }
        if (missingBlobs.Count > 0)
            await _store.MarkBlobsLocalUnavailableAsync(missingBlobs, ct);
        return (wires, meta, blobs);
    }

    private void CollectSidecars(
        IReadOnlyList<SyncItemBlobRecord> itemBlobs, string spaceId, long keyEpoch, DerivedKeys keys,
        List<LanSidecarBlobMeta> meta, List<byte[]> blobs, HashSet<string> seenSidecarIds, ref int budget)
    {
        foreach (var b in itemBlobs)
        {
            if (seenSidecarIds.Contains(b.BlobId)) continue;
            var eligible = b.LocalAvailable && b.ChunkCount == 1
                && ((b.Role == "image" && b.PlaintextBytes <= ProtocolV3Constants.InlineBlobLimitBytes) || b.Role == "source_icon");
            if (eligible && budget + b.PlaintextBytes + 128 <= ProtocolV3Constants.LanBundleMaxBlobBytes)
            {
                try
                {
                    var (cipher, sha) = _blobs.SealChunkZeroCopy(b, 0, spaceId, keyEpoch, keys);
                    if (budget + cipher.Length <= ProtocolV3Constants.LanBundleMaxBlobBytes)
                    {
                        seenSidecarIds.Add(b.BlobId);
                        meta.Add(new LanSidecarBlobMeta(b.BlobId, b.ChunkCount, cipher.Length, sha));
                        blobs.Add(cipher);
                        budget += cipher.Length;
                    }
                }
                catch { }
            }
        }
    }

    private async Task<(bool Ok, AuthenticatedLanContext? Context, LanHttpResponse? Error)> AuthenticateLanAsync(
        LanHttpRequest request, CancellationToken ct)
    {
        var cert = request.ClientCertificate;
        if (cert is null)
            return (false, null, LanHttpResponse.JsonError(401, "client_certificate_required", "需要客户端 TLS 证书"));

        var deviceId = request.Header("X-Device-Id");
        var spaceId = request.Header("X-Space-Id");
        var epochText = request.Header("X-Key-Epoch");
        var timestamp = request.Header("X-Timestamp");
        var sig = request.Header("X-Lan-Signature");
        if (!long.TryParse(epochText, NumberStyles.None, CultureInfo.InvariantCulture, out var epoch) || epoch < 1)
            return (false, null, LanHttpResponse.JsonError(401, "invalid_key_epoch", "无效密钥纪元"));

        var state = await _database.GetSyncStateAsync(ct);
        if (!string.Equals(spaceId, state.SpaceId, StringComparison.OrdinalIgnoreCase))
            return (false, null, LanHttpResponse.JsonError(401, "epoch_mismatch", "空间不匹配"));

        var isRotationRetry = request.Path == "/lan/v3/key-rotate"
            && _rotation.CanAuthenticateRetry(spaceId, deviceId, epoch, state.KeyEpoch);
        var isPendingKnock = epoch != state.KeyEpoch && !isRotationRetry
            && _rotation.CanAuthenticatePendingKnock(spaceId, deviceId, epoch, state.KeyEpoch);
        if (epoch != state.KeyEpoch && !isRotationRetry && !isPendingKnock)
            return (false, null, LanHttpResponse.JsonError(401, "epoch_mismatch", "密钥纪元不匹配"));

        var lanKey = _vault.TryGet(state.SpaceId, epoch, "lan_auth_key");
        if (lanKey is null || !SyncCrypto.VerifyLanHmac(sig, request.Method, request.RawTarget, timestamp, deviceId, state.SpaceId, epoch, lanKey, DateTimeOffset.UtcNow))
            return (false, null, LanHttpResponse.JsonError(401, "invalid_signature", "LAN 签名校验失败"));

        var peer = await _store.FindPeerAsync(deviceId, ct);
        if (peer is null && epoch == state.KeyEpoch && request.Path == "/lan/v3/sync")
        {
            var rawTicket = request.Header(ProtocolV3Constants.MemberTicketHeader);
            if (!string.IsNullOrWhiteSpace(rawTicket))
            {
                try
                {
                    var ticketBytes = SyncCrypto.FromBase64Url(rawTicket.Trim());
                    var ticket = JsonSerializer.Deserialize<SignedMemberRecord>(ticketBytes, ProtocolV3Constants.JsonOptions);
                    if (ticket is not null
                        && string.Equals(ticket.DeviceId, deviceId, StringComparison.OrdinalIgnoreCase)
                        && DeviceCertificateStore.FixedPin(cert, ticket.TlsSpkiSha256))
                    {
                        peer = await _store.VerifyAndApplySignedMemberAsync(ticket, allowOverwriteDifferentPin: false, ct);
                    }
                }
                catch { }
            }
        }
        if (peer is null || !DeviceCertificateStore.FixedPin(cert, peer.SpkiPin))
            return (false, null, LanHttpResponse.JsonError(401, "peer_not_trusted", "设备未受信任或证书指纹不匹配"));

        var host = NormalizeIp(request.RemoteIpAddress);
        var advPort = int.TryParse(request.Header("X-Lan-Port"), NumberStyles.None, CultureInfo.InvariantCulture, out var p) && p is >= 1 and <= 65535
            ? p : peer.Port;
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
                await _store.RefreshInboundRouteAsync(deviceId, host, advPort, ct);
            }
            if (routeChanged || isPendingKnock)
                _onWakeSync();
        }
        if (isPendingKnock)
        {
            // 已验证离线旧代次对端敲门：路由已刷新并将由后台循环补发 /lan/v3/key-rotate，普通数据接口仍返回 409
            return (false, null, LanHttpResponse.JsonError(409, "key_epoch_mismatch", "对端密钥代次已过期，正在补发新密钥"));
        }

        return (true, new AuthenticatedLanContext(deviceId, state.SpaceId, epoch), null);
    }

    private static async Task WriteBufferedResponseAsync(
        Stream stream,
        LanHttpResponse response,
        bool isHead,
        bool keepAlive,
        CancellationToken ct)
    {
        var body = response.Body ?? [];
        var headerBytes = BuildResponseHeaderBytes(response, body.Length, keepAlive);
        await stream.WriteAsync(headerBytes, ct);
        if (!isHead && body.Length > 0)
            await stream.WriteAsync(body, ct);
        await stream.FlushAsync(ct);
    }

    private static async Task WriteStreamedResponseAsync(
        Stream stream,
        LanHttpResponse response,
        bool keepAlive,
        CancellationToken ct)
    {
        var headerBytes = BuildResponseHeaderBytes(response, response.StreamContentLength, keepAlive);
        await stream.WriteAsync(headerBytes, ct);
        await response.ChunkStreamWriter!(stream, ct);
    }

    private static byte[] BuildResponseHeaderBytes(LanHttpResponse response, long contentLength, bool keepAlive)
    {
        var sb = new StringBuilder(256);
        sb.Append("HTTP/1.1 ").Append(response.StatusCode).Append(' ').Append(ReasonPhrase(response.StatusCode)).Append("\r\n");
        sb.Append("X-PurePaste-Protocol: 3\r\n");
        if (!string.IsNullOrEmpty(response.ContentType))
            sb.Append("Content-Type: ").Append(response.ContentType).Append("\r\n");
        sb.Append("Content-Length: ").Append(contentLength.ToString(CultureInfo.InvariantCulture)).Append("\r\n");
        sb.Append("Connection: ").Append(keepAlive ? "keep-alive" : "close").Append("\r\n");
        if (keepAlive)
            sb.Append("Keep-Alive: timeout=60\r\n");
        foreach (var (k, v) in response.Headers)
        {
            sb.Append(k).Append(": ").Append(v).Append("\r\n");
        }
        sb.Append("\r\n");
        return Encoding.ASCII.GetBytes(sb.ToString());
    }

    private static string ReasonPhrase(int statusCode) => statusCode switch
    {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        426 => "Upgrade Required",
        429 => "Too Many Requests",
        _ => "Error",
    };

    private static T DeserializeJson<T>(byte[] body)
    {
        if (body.Length == 0) throw new InvalidDataException("empty_body");
        return JsonSerializer.Deserialize<T>(body, HttpJsonOptions)
            ?? throw new InvalidDataException("invalid_json");
    }

    private static bool HasSegmentPrefix(string path, string prefix) =>
        path.Equals(prefix, StringComparison.Ordinal)
        || (path.StartsWith(prefix, StringComparison.Ordinal) && path.Length > prefix.Length && path[prefix.Length] == '/');

    private static string? NormalizeIp(IPAddress? address)
    {
        if (address is null) return null;
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        return address.ToString();
    }

    public async ValueTask DisposeAsync()
    {
        if (_shutdownCts is not null)
        {
            try { _shutdownCts.Cancel(); } catch { }
        }
        if (_listener is not null)
        {
            try { _listener.Stop(); } catch { }
            _listener = null;
        }
        if (_acceptLoopTask is not null)
        {
            try { await _acceptLoopTask.WaitAsync(TimeSpan.FromSeconds(2)); } catch { }
            _acceptLoopTask = null;
        }
        var pending = _activeConnections.Values.ToArray();
        if (pending.Length > 0)
        {
            try { await Task.WhenAll(pending).WaitAsync(TimeSpan.FromSeconds(2)); } catch { }
        }
        _shutdownCts?.Dispose();
        _shutdownCts = null;
    }

    // --- 轻量内部 HTTP/1.1 传输模型与缓冲读取器 ---

    private sealed record AuthenticatedLanContext(string DeviceId, string SpaceId, long KeyEpoch);

    private sealed record LanHttpRequest(
        string Method,
        string RawTarget,
        string Path,
        Dictionary<string, string> Headers,
        byte[] Body,
        IPAddress? RemoteIpAddress,
        X509Certificate2? ClientCertificate,
        bool KeepAlive)
    {
        public string Header(string name) => Headers.TryGetValue(name, out var value) ? value : string.Empty;
    }

    private sealed class LanHttpResponse
    {
        public int StatusCode { get; init; }
        public string? ContentType { get; init; }
        public byte[]? Body { get; init; }
        public long StreamContentLength { get; init; }
        public Func<Stream, CancellationToken, Task>? ChunkStreamWriter { get; init; }
        public Dictionary<string, string> Headers { get; } = new(StringComparer.OrdinalIgnoreCase);
        public Func<Task>? AfterSend { get; init; }
        public bool ForceClose { get; init; }

        public static LanHttpResponse Empty(int statusCode) => new() { StatusCode = statusCode, Body = [] };

        public static LanHttpResponse Json(int statusCode, object payload, Func<Task>? afterSend = null) => new()
        {
            StatusCode = statusCode,
            ContentType = "application/json; charset=utf-8",
            Body = JsonSerializer.SerializeToUtf8Bytes(payload, HttpJsonOptions),
            AfterSend = afterSend,
        };

        public static LanHttpResponse JsonError(int statusCode, string code, string message) => new()
        {
            StatusCode = statusCode,
            ContentType = "application/json; charset=utf-8",
            Body = JsonSerializer.SerializeToUtf8Bytes(
                new { protocol_version = 3, error = new { code, message } },
                HttpJsonOptions),
            ForceClose = statusCode is 400 or 413,
        };

        public static LanHttpResponse Bytes(int statusCode, string contentType, byte[] data, Func<Task>? afterSend = null) => new()
        {
            StatusCode = statusCode,
            ContentType = contentType,
            Body = data,
            AfterSend = afterSend,
        };

        public static LanHttpResponse StreamedBinary(
            int statusCode,
            string contentType,
            long contentLength,
            Func<Stream, CancellationToken, Task> writer) => new()
        {
            StatusCode = statusCode,
            ContentType = contentType,
            StreamContentLength = contentLength,
            ChunkStreamWriter = writer,
        };
    }

    private sealed class BadHttpRequestException : Exception;
    private sealed class PayloadTooLargeException : Exception;

    /// <summary>支持 HTTP/1.1 Keep-Alive 文本头与二进制体无损混读的定长字节缓冲读取器。</summary>
    private sealed class HttpStreamReader
    {
        private readonly Stream _stream;
        private readonly byte[] _buffer = new byte[16 * 1024];
        private int _pos;
        private int _end;

        public HttpStreamReader(Stream stream) => _stream = stream;

        public async Task<string?> ReadLineAsync(int maxBytes, CancellationToken ct)
        {
            using var lineBuf = new MemoryStream(128);
            while (true)
            {
                if (_pos < _end)
                {
                    var nlIdx = Array.IndexOf(_buffer, (byte)'\n', _pos, _end - _pos);
                    if (nlIdx >= 0)
                    {
                        var segLen = nlIdx - _pos;
                        if (lineBuf.Length + segLen > maxBytes) throw new BadHttpRequestException();
                        if (segLen > 0) lineBuf.Write(_buffer, _pos, segLen);
                        _pos = nlIdx + 1;
                        var raw = lineBuf.ToArray();
                        var trimLen = raw.Length > 0 && raw[^1] == (byte)'\r' ? raw.Length - 1 : raw.Length;
                        return Encoding.ASCII.GetString(raw, 0, trimLen);
                    }
                    var rem = _end - _pos;
                    if (lineBuf.Length + rem > maxBytes) throw new BadHttpRequestException();
                    lineBuf.Write(_buffer, _pos, rem);
                    _pos = _end;
                }

                var read = await _stream.ReadAsync(_buffer, ct);
                if (read == 0)
                {
                    return lineBuf.Length == 0 ? null : throw new BadHttpRequestException();
                }
                _pos = 0;
                _end = read;
            }
        }

        public async Task<byte[]> ReadExactAsync(int length, CancellationToken ct)
        {
            var result = new byte[length];
            var copied = 0;
            if (_pos < _end)
            {
                var take = Math.Min(length, _end - _pos);
                Buffer.BlockCopy(_buffer, _pos, result, 0, take);
                _pos += take;
                copied += take;
            }
            while (copied < length)
            {
                var read = await _stream.ReadAsync(result.AsMemory(copied, length - copied), ct);
                if (read == 0) throw new BadHttpRequestException();
                copied += read;
            }
            return result;
        }
    }
}
