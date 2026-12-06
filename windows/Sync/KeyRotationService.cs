using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record KeyRotateRequest(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("from_key_epoch")] long FromKeyEpoch,
    [property: JsonPropertyName("to_key_epoch")] long ToKeyEpoch,
    [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
    [property: JsonPropertyName("rotation_id")] string RotationId,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("encrypted_payload")] string EncryptedPayload);

public sealed record KeyRotatePayload(
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("to_key_epoch")] long ToKeyEpoch,
    [property: JsonPropertyName("group_key")] string GroupKey,
    [property: JsonPropertyName("hub_url")] string? HubUrl,
    [property: JsonPropertyName("hub_token")] string? HubToken,
    [property: JsonPropertyName("hub_tls_spki_sha256")] string? HubTlsSpkiPin,
    [property: JsonPropertyName("rotated_by_device_id")] string RotatedByDeviceId);

public sealed record KeyRotationApplyResult(string Status, string? HubUrl, string? HubTlsSpkiPin);
public sealed record HubTokenHandoff(string SpaceId, long KeyEpoch, string Token, string CreatedAt);

/// <summary>Protocol Suite v3 密钥轮换与 Epoch Cutover 服务（崩溃可恢复）。</summary>
public sealed class KeyRotationService
{
    private const string HubTokenHandoffPurpose = "hub_token_handoff";

    private sealed record PendingRotation(
        long FromEpoch, long ToEpoch, byte[] GroupKey, string? HubToken, string? HubTlsSpkiPin,
        bool TokenChanged, KeyRotateRequest Request, string Phase, string[]? PendingLanPeers = null);

    private sealed record InboundRotation(
        string Fingerprint, string SpaceId, long FromEpoch, long ToEpoch, byte[] GroupKey,
        string? HubToken, string? HubUrl, string? HubTlsSpkiPin, string Phase);

    private sealed record RotationRetryBoundary(
        string SpaceId, string SenderDeviceId, long FromEpoch, long ToEpoch, string Phase);

    private readonly PurePasteDatabase _database;
    private readonly DpapiSecretVault _vault;
    private readonly string _deviceId;

    public KeyRotationService(PurePasteDatabase database, DpapiSecretVault vault, string deviceId)
    {
        _database = database;
        _vault = vault;
        _deviceId = deviceId;
    }

    public async Task<KeyRotationApplyResult> ApplyAsync(
        KeyRotateRequest request, string authenticatedDevice, long authenticatedEpoch, CancellationToken ct)
    {
        if (request.ProtocolVersion != 3 || request.CryptoProfile != 1
            || request.SenderDeviceId != authenticatedDevice || request.FromKeyEpoch != authenticatedEpoch)
            throw new InvalidOperationException("key_epoch_conflict");

        var fingerprint = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(request))));
        var purpose = InboundPurpose(request.RotationId);
        var persisted = ReadInbound(purpose);
        if (persisted is not null)
        {
            if (!FixedHex(persisted.Fingerprint, fingerprint)) throw new InvalidOperationException("key_epoch_conflict");
            var recovered = await _database.GetSyncStateAsync(ct);
            if (persisted.Phase == "committed") return new("already_committed", persisted.HubUrl, persisted.HubTlsSpkiPin);
            var epoch = recovered.KeyEpoch;
            if (recovered.SpaceId != persisted.SpaceId || (epoch != persisted.FromEpoch && epoch != persisted.ToEpoch))
                throw new InvalidOperationException("key_epoch_conflict");
            var recoveredKeys = SyncCrypto.DeriveKeys(persisted.GroupKey, persisted.SpaceId, persisted.ToEpoch);
            _vault.PutEpoch(persisted.SpaceId, persisted.ToEpoch, persisted.GroupKey, persisted.HubToken);
            if (epoch == persisted.FromEpoch)
                await _database.RotateEpochAsync(persisted.FromEpoch, persisted.ToEpoch, recoveredKeys, ct);
            PersistInbound(purpose, persisted with { Phase = "committed" });
            PersistRetryBoundary(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch,
                new(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch, request.ToKeyEpoch, "committed"));
            return new("committed", persisted.HubUrl, persisted.HubTlsSpkiPin);
        }

        var state = await _database.GetSyncStateAsync(ct);
        if (request.SpaceId != state.SpaceId || request.FromKeyEpoch != state.KeyEpoch
            || request.ToKeyEpoch <= request.FromKeyEpoch || request.ToKeyEpoch > int.MaxValue)
            throw new InvalidOperationException("key_epoch_conflict");

        Rfc3339Milliseconds.Require(request.CreatedAt);
        if (!Uuid7.IsValid(request.RotationId)) throw new InvalidDataException("invalid_rotation_id");
        var oldKey = _vault.TryGet(state.SpaceId, state.KeyEpoch, "enc_key") ?? throw new CryptographicException("missing_epoch_key");
        var envelope = SyncCrypto.FromBase64Url(request.EncryptedPayload);
        if (envelope.Length < 30 || envelope[1] != 0) throw new CryptographicException("invalid_rotation_envelope");

        var opened = SyncCrypto.OpenEnvelope(envelope, oldKey, flags =>
            SyncCrypto.KeyRotateAadBytes(request.SpaceId, request.FromKeyEpoch, request.ToKeyEpoch,
                request.RotationId, request.SenderDeviceId, request.CreatedAt, flags));
        var payload = JsonSerializer.Deserialize<KeyRotatePayload>(opened.Plaintext)
            ?? throw new InvalidDataException("invalid_rotation_payload");
        if (payload.SpaceId != request.SpaceId || payload.ToKeyEpoch != request.ToKeyEpoch
            || payload.RotatedByDeviceId != request.SenderDeviceId)
            throw new InvalidDataException("invalid_rotation_payload");
        // 防御性归一化空字符串 Hub 字段为 null，兼容跨端序列化
        var normalizedHubUrl = string.IsNullOrWhiteSpace(payload.HubUrl) ? null : payload.HubUrl.Trim();
        var normalizedHubToken = string.IsNullOrWhiteSpace(payload.HubToken) ? null : payload.HubToken;
        var normalizedHubPin = string.IsNullOrWhiteSpace(payload.HubTlsSpkiPin) ? null : payload.HubTlsSpkiPin.Trim();
        if (normalizedHubUrl is not null)
        {
            if (!Uri.TryCreate(normalizedHubUrl, UriKind.Absolute, out var hubUri))
                throw new InvalidDataException("invalid_hub_url");
            SecureEndpoint.RequireHttps(hubUri, "hub_url");
        }
        if (normalizedHubPin is not null)
            DeviceCertificateStore.RequirePin(normalizedHubPin, "hub_tls_spki_sha256");

        var groupKey = SyncCrypto.FromBase64Url(payload.GroupKey);
        if (groupKey.Length != 32) throw new InvalidDataException("invalid_group_key");

        var effectiveToken = normalizedHubToken;
        if (effectiveToken is null)
        {
            var oldTokenBytes = _vault.TryGet(request.SpaceId, request.FromKeyEpoch, "hub_token");
            if (oldTokenBytes is not null) effectiveToken = Encoding.UTF8.GetString(oldTokenBytes);
        }

        var record = new InboundRotation(
            fingerprint, request.SpaceId, request.FromKeyEpoch, request.ToKeyEpoch,
            groupKey, effectiveToken, normalizedHubUrl, normalizedHubPin, "prepared");
        PersistInbound(purpose, record);
        PersistRetryBoundary(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch,
            new(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch, request.ToKeyEpoch, "prepared"));

        var newKeys = SyncCrypto.DeriveKeys(groupKey, request.SpaceId, request.ToKeyEpoch);
        _vault.PutEpoch(request.SpaceId, request.ToKeyEpoch, groupKey, effectiveToken);
        await _database.RotateEpochAsync(request.FromKeyEpoch, request.ToKeyEpoch, newKeys, ct);
        PersistInbound(purpose, record with { Phase = "committed" });
        PersistRetryBoundary(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch,
            new(request.SpaceId, request.SenderDeviceId, request.FromKeyEpoch, request.ToKeyEpoch, "committed"));
        return new("committed", normalizedHubUrl, normalizedHubPin);
    }

    public async Task<long> RotateAndDistributeAsync(
        SyncStore store,
        PeerDirectory peerDirectory,
        X509Certificate2 certificate,
        int localPort,
        bool hubConfigured,
        string? hubUrl,
        string? hubTlsSpkiPin,
        string? newHubToken,
        HubClient? hub,
        CancellationToken ct)
    {
        if (newHubToken is not null && string.IsNullOrWhiteSpace(newHubToken))
            throw new ArgumentException("invalid_hub_token", nameof(newHubToken));

        var state = await _database.GetSyncStateAsync(ct);
        var pending = ReadPending();
        if (pending is not null && pending.Request.SpaceId == state.SpaceId
            && pending.Phase is "prepared" or "committed" && state.KeyEpoch == pending.ToEpoch)
        {
            WritePending(pending with { Phase = "committed" });
            if (pending.TokenChanged) PersistHubTokenHandoff(pending);
            await RetryPendingLanDistributionsAsync(store, peerDirectory, certificate, localPort, ct);
            return pending.ToEpoch;
        }

        if (pending is null || pending.Request.SpaceId != state.SpaceId || pending.Phase == "settled" || pending.FromEpoch != state.KeyEpoch)
        {
            if (hubUrl is not null)
            {
                if (!Uri.TryCreate(hubUrl, UriKind.Absolute, out var hubUri))
                    throw new InvalidDataException("invalid_hub_url");
                SecureEndpoint.RequireHttps(hubUri, "hub_url");
            }
            if (hubConfigured && (hubUrl is null || hub is null))
                throw new InvalidOperationException("hub_unavailable_for_cutover");

            var to = checked(state.KeyEpoch + 1);
            if (to > int.MaxValue) throw new InvalidOperationException("key_epoch_exhausted");

            var group = SyncCrypto.GenerateGroupKey();
            var oldEnc = _vault.TryGet(state.SpaceId, state.KeyEpoch, "enc_key")
                ?? throw new InvalidOperationException("missing_epoch_key");
            var existingBytes = _vault.TryGet(state.SpaceId, state.KeyEpoch, "hub_token");
            var existing = existingBytes is null ? null : Encoding.UTF8.GetString(existingBytes);
            string? token = null;
            var tokenChanged = false;
            if (hubConfigured)
            {
                token = newHubToken ?? existing;
                tokenChanged = newHubToken is not null && !string.Equals(newHubToken, existing, StringComparison.Ordinal);
            }

            var rotationId = Uuid7.NewString();
            var created = Rfc3339Milliseconds.Now();
            var plain = JsonSerializer.SerializeToUtf8Bytes(new
            {
                space_id = state.SpaceId,
                to_key_epoch = to,
                group_key = SyncCrypto.Base64Url(group),
                hub_url = hubConfigured ? hubUrl : null,
                hub_token = token,
                hub_tls_spki_sha256 = hubConfigured ? hubTlsSpkiPin : null,
                rotated_by_device_id = _deviceId
            });
            var envelope = SyncCrypto.SealEnvelope(plain, oldEnc,
                SyncCrypto.KeyRotateAadBytes(state.SpaceId, state.KeyEpoch, to, rotationId, _deviceId, created));
            var body = new KeyRotateRequest(3, 1, state.SpaceId, state.KeyEpoch, to, _deviceId, rotationId, created, SyncCrypto.Base64Url(envelope));
            var allPeerIds = (await store.GetPeerRoutesAsync(ct)).Select(p => p.DeviceId).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
            pending = new PendingRotation(state.KeyEpoch, to, group, token, hubTlsSpkiPin, tokenChanged, body, "prepared", allPeerIds);
            WritePending(pending);
        }

        // Hub-First Epoch Cutover：已配置 Hub 时必须先完成 Hub 原子切换，失败立刻中止计划避免脑裂
        if (hubConfigured)
        {
            if (hub is null)
            {
                AbortPendingPlan();
                throw new InvalidOperationException("hub_unavailable_for_cutover");
            }
            try
            {
                await hub.CutoverEpochAsync(pending.FromEpoch, pending.ToEpoch, pending.Request.RotationId, ct);
            }
            catch
            {
                AbortPendingPlan();
                throw;
            }
        }

        // 提交本地新纪元密钥并单事务原子重建全库 item_key / blob_id（旧纪元密钥保留在 DPAPI 供离线 LAN 对端补发）
        var derivedNew = SyncCrypto.DeriveKeys(pending.GroupKey, pending.Request.SpaceId, pending.ToEpoch);
        _vault.PutEpoch(pending.Request.SpaceId, pending.ToEpoch, pending.GroupKey, pending.HubToken);
        await _database.RotateEpochAsync(pending.FromEpoch, pending.ToEpoch, derivedNew, ct);
        pending = pending with { Phase = "committed" };
        WritePending(pending);
        if (pending.TokenChanged) PersistHubTokenHandoff(pending);

        // 向在线 LAN 对端分发新密钥；离线对端保留在 PendingLanPeers 中，上线后自动补发
        await RetryPendingLanDistributionsAsync(store, peerDirectory, certificate, localPort, ct);
        return pending.ToEpoch;
    }

    public bool CanAuthenticatePendingKnock(string spaceId, string deviceId, long epoch, long currentEpoch)
    {
        var pending = ReadPending();
        return pending is not null
            && string.Equals(pending.Request.SpaceId, spaceId, StringComparison.OrdinalIgnoreCase)
            && pending.FromEpoch == epoch
            && pending.ToEpoch == currentEpoch
            && pending.PendingLanPeers is { Length: > 0 }
            && pending.PendingLanPeers.Contains(deviceId, StringComparer.OrdinalIgnoreCase);
    }

    public async Task RetryPendingLanDistributionsAsync(
        SyncStore store,
        PeerDirectory peerDirectory,
        X509Certificate2 certificate,
        int localPort,
        CancellationToken ct)
    {
        var pending = ReadPending();
        if (pending is null || pending.PendingLanPeers is not { Length: > 0 } || localPort <= 0) return;

        var state = await _database.GetSyncStateAsync(ct);
        if (!string.Equals(pending.Request.SpaceId, state.SpaceId, StringComparison.OrdinalIgnoreCase)
            || pending.ToEpoch != state.KeyEpoch)
        {
            // 已切空间或越过该代次，立刻清理过期残留计划
            AbortPendingPlan();
            return;
        }

        var oldAuth = _vault.TryGet(pending.Request.SpaceId, pending.FromEpoch, "lan_auth_key");
        if (oldAuth is null) return;

        var peers = await store.GetPeerRoutesAsync(ct);
        var peerById = peers.ToDictionary(p => p.DeviceId, StringComparer.OrdinalIgnoreCase);
        var remaining = new List<string>();

        foreach (var peerId in pending.PendingLanPeers)
        {
            if (!peerById.TryGetValue(peerId, out var peer)) continue;
            string host;
            int port;
            if (peerDirectory.TryGetVerifiedRoute(peer.DeviceId, out var live))
            {
                host = live.Host;
                port = live.Port;
            }
            else if (!string.IsNullOrWhiteSpace(peer.Host) && peer.Port > 0)
            {
                host = peer.Host;
                port = peer.Port;
            }
            else
            {
                remaining.Add(peerId);
                continue;
            }

            try
            {
                var status = await SendRotateToPeerAsync(host, port, peer.SpkiPin, certificate, localPort, oldAuth, pending, ct);
                // 2xx 成功，或 401/403/409 终态（对端已切更高代次或已离群）均移出队列，杜绝每 15s 死重试
                if (!status.IsSuccess && status.Code is not (401 or 403 or 409))
                    remaining.Add(peerId);
            }
            catch
            {
                remaining.Add(peerId);
            }
        }

        if (remaining.Count == 0)
            AbortPendingPlan();
        else if (remaining.Count != pending.PendingLanPeers.Length)
            WritePending(pending with { PendingLanPeers = remaining.ToArray() });
    }

    private async Task<(bool IsSuccess, int Code)> SendRotateToPeerAsync(
        string host,
        int port,
        string spkiPin,
        X509Certificate2 certificate,
        int localPort,
        byte[] oldAuth,
        PendingRotation pending,
        CancellationToken ct)
    {
        using var handler = DeviceCertificateStore.CreatePinnedHandler(certificate, spkiPin);
        handler.AllowAutoRedirect = false;
        using var client = new HttpClient(handler)
        {
            BaseAddress = new Uri($"https://{SyncTransportHelpers.FormatHost(host)}:{port}"),
            Timeout = TimeSpan.FromSeconds(15)
        };
        const string path = "/lan/v3/key-rotate";
        var timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
        using var request = new HttpRequestMessage(HttpMethod.Post, path) { Content = JsonContent.Create(pending.Request) };
        request.Headers.Add("X-PurePaste-Protocol", "3");
        request.Headers.Add("X-Device-Id", _deviceId);
        request.Headers.Add("X-Space-Id", pending.Request.SpaceId);
        request.Headers.Add("X-Key-Epoch", pending.FromEpoch.ToString());
        request.Headers.Add("X-Timestamp", timestamp);
        request.Headers.Add("X-Lan-Port", localPort.ToString());
        request.Headers.Add("X-Lan-Signature", SyncCrypto.LanHmacSignature(
            "POST", path, timestamp, _deviceId, pending.Request.SpaceId, pending.FromEpoch, oldAuth));
        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        return (response.IsSuccessStatusCode, (int)response.StatusCode);
    }

    private void AbortPendingPlan() => _vault.DeleteDeviceSecret(_deviceId, "rotation_pending");

    public void MarkRuntimeAdopted(long epoch)
    {
        var pending = ReadPending();
        if (pending is not null && (pending.Phase is "prepared" or "committed") && pending.ToEpoch == epoch)
        {
            if (pending.TokenChanged) PersistHubTokenHandoff(pending);
            // 若仍有离线对端待补发，保留 PendingLanPeers 仅更新 Phase
            WritePending(pending with { Phase = "settled" });
        }
    }

    public async Task<HubTokenHandoff?> ReadHubTokenHandoffAsync(CancellationToken ct = default)
    {
        var bytes = _vault.TryGetDeviceSecret(_deviceId, HubTokenHandoffPurpose);
        if (bytes is null) return null;
        var handoff = JsonSerializer.Deserialize<HubTokenHandoff>(bytes) ?? throw new InvalidDataException("invalid_hub_token_handoff");
        var state = await _database.GetSyncStateAsync(ct);
        return handoff.SpaceId == state.SpaceId && handoff.KeyEpoch == state.KeyEpoch ? handoff : null;
    }

    public void ClearHubTokenHandoff() => _vault.DeleteDeviceSecret(_deviceId, HubTokenHandoffPurpose);

    public bool CanAuthenticateRetry(string spaceId, string senderDeviceId, long fromEpoch, long currentEpoch)
    {
        var bytes = _vault.TryGetDeviceSecret(_deviceId, RetryPurpose(spaceId, senderDeviceId, fromEpoch));
        if (bytes is null) return false;
        var boundary = JsonSerializer.Deserialize<RotationRetryBoundary>(bytes);
        return boundary is not null && boundary.SpaceId == spaceId && boundary.SenderDeviceId == senderDeviceId
            && boundary.FromEpoch == fromEpoch && boundary.ToEpoch == currentEpoch
            && boundary.ToEpoch > boundary.FromEpoch && boundary.Phase is "prepared" or "committed";
    }

    private string InboundPurpose(string rotationId) => "rotation_" + rotationId.Replace("-", "");
    private InboundRotation? ReadInbound(string purpose)
    {
        var bytes = _vault.TryGetDeviceSecret(_deviceId, purpose);
        return bytes is null ? null : JsonSerializer.Deserialize<InboundRotation>(bytes);
    }
    private void PersistInbound(string purpose, InboundRotation value) =>
        _vault.PutDeviceSecret(_deviceId, purpose, JsonSerializer.SerializeToUtf8Bytes(value));

    private string RetryPurpose(string spaceId, string senderDeviceId, long fromEpoch) =>
        "rotation_retry_" + Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(spaceId + ":" + senderDeviceId + ":" + fromEpoch)))[..32];
    private void PersistRetryBoundary(string spaceId, string senderDeviceId, long fromEpoch, RotationRetryBoundary value) =>
        _vault.PutDeviceSecret(_deviceId, RetryPurpose(spaceId, senderDeviceId, fromEpoch), JsonSerializer.SerializeToUtf8Bytes(value));

    private PendingRotation? ReadPending()
    {
        var bytes = _vault.TryGetDeviceSecret(_deviceId, "rotation_pending");
        return bytes is null ? null : JsonSerializer.Deserialize<PendingRotation>(bytes);
    }
    private void WritePending(PendingRotation value) =>
        _vault.PutDeviceSecret(_deviceId, "rotation_pending", JsonSerializer.SerializeToUtf8Bytes(value));

    private void PersistHubTokenHandoff(PendingRotation value)
    {
        if (value.HubToken is not null)
            _vault.PutDeviceSecret(_deviceId, HubTokenHandoffPurpose,
                JsonSerializer.SerializeToUtf8Bytes(new HubTokenHandoff(value.Request.SpaceId, value.ToEpoch, value.HubToken, value.Request.CreatedAt)));
    }

    private static bool FixedHex(string left, string right) =>
        left.Length == right.Length && CryptographicOperations.FixedTimeEquals(Convert.FromHexString(left), Convert.FromHexString(right));
}
