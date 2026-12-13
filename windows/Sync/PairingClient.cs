using System.Globalization;
using System.Net.Http.Json;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.Json.Serialization;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record PairTarget
{
    public Uri BaseUri { get; }
    public string DeviceId { get; }
    public string TlsSpkiSha256 { get; }
    public string? RequestId { get; }

    public PairTarget(Uri baseUri, string deviceId, string tlsSpkiSha256, string? requestId = null)
    {
        BaseUri = SecureEndpoint.RequireHttps(baseUri, nameof(baseUri));
        if (deviceId.Length != 36 || deviceId[14] != '4' || !Guid.TryParseExact(deviceId, "D", out _))
            throw new ArgumentException("invalid_device_id", nameof(deviceId));
        if (requestId is not null && (!Guid.TryParseExact(requestId, "D", out var parsedRequest) || parsedRequest.Version != 4))
            throw new ArgumentException("invalid_request_id", nameof(requestId));
        DeviceCertificateStore.RequirePin(tlsSpkiSha256, nameof(tlsSpkiSha256));
        DeviceId = deviceId;
        TlsSpkiSha256 = tlsSpkiSha256;
        RequestId = requestId;
    }
}

public sealed record PairingOutcome(
    string SpaceId,
    string SpaceName,
    long KeyEpoch,
    string PeerDeviceId,
    string PeerName,
    string? HubUrl,
    string? HubTlsSpkiPin = null);

/// <summary>Protocol Suite v3 申请方两阶段配对（DPAPI 持久化恢复边界）。</summary>
public sealed class PairingClient
{
    private const string PendingPurpose = "pair_applicant_pending";

    private sealed record ApplicantCommit(
        string RequestId,
        string BaseUri,
        string TargetDeviceId,
        string TargetPin,
        string TargetPlatform,
        byte[] PairKey,
        byte[] Transcript,
        string State,
        string ExpiresAt,
        BootstrapPayload Bootstrap);

    private readonly LocalIdentity _identity;
    private readonly X509Certificate2 _certificate;
    private readonly PurePasteDatabase _database;
    private readonly SyncStore _store;
    private readonly DpapiSecretVault _vault;

    public PairingClient(
        LocalIdentity identity,
        X509Certificate2 certificate,
        PurePasteDatabase database,
        SyncStore store,
        DpapiSecretVault vault)
    {
        _identity = identity;
        _certificate = certificate;
        _database = database;
        _store = store;
        _vault = vault;
    }

    public async Task<PairingOutcome> PairAsync(
        PairTarget target,
        Func<string, CancellationToken, Task<bool>> confirmSas,
        bool replaceExistingSpace,
        Func<CancellationToken, Task>? beforeSwitch = null,
        Func<PairingOutcome, CancellationToken, Task>? afterSwitch = null,
        CancellationToken ct = default)
    {
        var requestId = target.RequestId ?? Guid.NewGuid().ToString("D");
        using var ephemeral = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        var nonce = RandomNumberGenerator.GetBytes(32);
        var publicKey = SyncCrypto.Base64Url(PairingCrypto.PublicSec1(ephemeral));
        var nonceText = SyncCrypto.Base64Url(nonce);
        var localPin = DeviceCertificateStore.SpkiPin(_certificate);
        var applicantBinding = PairingCrypto.Binding(
            "applicant", requestId, _identity.DeviceId, publicKey, nonceText, localPin);
        var commitment = SyncCrypto.Base64Url(PairingCrypto.Commitment(applicantBinding));

        using var client = CreateClient(target.BaseUri, target.TlsSpkiSha256);
        var request = new PairRequest(
            3, requestId, _identity.DeviceId, _identity.DeviceName, "windows",
            typeof(PairingClient).Assembly.GetName().Version?.ToString() ?? "3.0.0",
            publicKey, commitment, localPin, replaceExistingSpace);

        using var initial = await SendAsync(client, "/lan/v3/pair/request", request, ct);
        var first = initial.RootElement;
        var responsePin = first.GetProperty("tls_spki_sha256").GetString() ?? "";
        if (first.GetProperty("protocol_version").GetInt32() != 3
            || first.GetProperty("device_id").GetString() != target.DeviceId
            || !DeviceCertificateStore.FixedPinText(responsePin, target.TlsSpkiSha256))
        {
            throw new InvalidDataException("pair_target_mismatch");
        }

        var approverPlatform = first.TryGetProperty("platform", out var platEl) && !string.IsNullOrWhiteSpace(platEl.GetString())
            ? platEl.GetString()!
            : "windows";
        var approverPublic = first.GetProperty("ephemeral_public_key").GetString()!;
        var approverCommit = first.GetProperty("approver_nonce_commitment").GetString()!;

        using var revealed = await SendAsync(client, "/lan/v3/pair/reveal", new PairReveal(3, requestId, nonceText), ct);
        var approverNonceText = revealed.RootElement.GetProperty("approver_nonce").GetString()!;
        var approverBinding = PairingCrypto.Binding(
            "approver", requestId, target.DeviceId, approverPublic, approverNonceText, target.TlsSpkiSha256);
        if (!CryptographicOperations.FixedTimeEquals(
            PairingCrypto.Commitment(approverBinding), SyncCrypto.FromBase64Url(approverCommit)))
        {
            throw new CryptographicException("approver_commitment_mismatch");
        }

        var transcript = PairingCrypto.Transcript(applicantBinding, approverBinding);
        var pairKey = PairingCrypto.PairKey(
            ephemeral, SyncCrypto.FromBase64Url(approverPublic), nonce,
            SyncCrypto.FromBase64Url(approverNonceText), requestId, transcript);
        var expectedApprover = PairingCrypto.Proof(pairKey, "approver", transcript);
        if (!CryptographicOperations.FixedTimeEquals(
            expectedApprover, SyncCrypto.FromBase64Url(revealed.RootElement.GetProperty("approver_proof").GetString()!)))
        {
            throw new CryptographicException("approver_proof_mismatch");
        }

        var sas = PairingCrypto.Sas(pairKey, transcript);
        if (!await confirmSas(sas, ct))
        {
            // 按 v3 配对契约通知审批方拒绝（走 /lan/v3/pair/approve sas_confirmed=false，而非尚未提交阶段的 /confirm）
            try
            {
                using var _ = await SendAsync(
                    client,
                    "/lan/v3/pair/approve",
                    new PairApprove(3, requestId, false, SyncCrypto.Base64Url(PairingCrypto.Proof(pairKey, "applicant", transcript))),
                    ct);
            }
            catch { }
            throw new InvalidOperationException("pair_rejected");
        }

        JsonDocument? approved = null;
        for (var attempt = 0; attempt < 60; attempt++)
        {
            var resp = await SendAsync(
                client,
                "/lan/v3/pair/approve",
                new PairApprove(3, requestId, true, SyncCrypto.Base64Url(PairingCrypto.Proof(pairKey, "applicant", transcript))),
                ct);
            var st = resp.RootElement.GetProperty("state").GetString();
            if (st == "approved")
            {
                approved = resp;
                break;
            }
            resp.Dispose();
            if (st != "pending")
                throw new InvalidOperationException("pair_rejected");
            await Task.Delay(1000, ct);
        }
        if (approved is null)
            throw new TimeoutException("pair_approval_timeout");

        using (approved)
        {
            var expires = approved.RootElement.GetProperty("commit_expires_at").GetString()
                ?? throw new InvalidDataException("missing_commit_expiry");
            Rfc3339Milliseconds.Require(expires);
            var envelope = SyncCrypto.FromBase64Url(approved.RootElement.GetProperty("encrypted_bootstrap").GetString()!);
            var hash = Convert.ToHexStringLower(transcript);
            var opened = SyncCrypto.OpenEnvelope(envelope, pairKey, flags =>
            {
                if (flags != 0) throw new CryptographicException("invalid_bootstrap_flags");
                return SyncCrypto.PairBootstrapAadBytes(requestId, hash);
            });
            var bootstrap = ParseBootstrapPayload(opened.Plaintext);
            ValidateBootstrap(bootstrap);
            if (bootstrap.ApproverDeviceId != target.DeviceId
                || !DeviceCertificateStore.FixedPinText(bootstrap.ApproverTlsSpki, target.TlsSpkiSha256))
            {
                throw new InvalidDataException("pair_target_mismatch");
            }

            var pending = new ApplicantCommit(
                requestId, target.BaseUri.AbsoluteUri, target.DeviceId, target.TlsSpkiSha256,
                approverPlatform, pairKey, transcript, "prepared", expires, bootstrap);
            Persist(pending);
            if (beforeSwitch is not null) await beforeSwitch(ct);
            return await CommitAndConfirmAsync(pending, client, afterSwitch, ct);
        }
    }

    public async Task<PairingOutcome?> ResumePendingConfirmAsync(
        Func<CancellationToken, Task>? beforeSwitch,
        Func<PairingOutcome, CancellationToken, Task>? afterSwitch,
        CancellationToken ct = default)
    {
        var pending = Load();
        if (pending is null || pending.State == "confirmed") return null;
        if (DateTimeOffset.ParseExact(pending.ExpiresAt, Rfc3339Milliseconds.Format, CultureInfo.InvariantCulture) < DateTimeOffset.UtcNow)
        {
            // 过期持久化记录立即清理，避免每次重启反复抛 pair_commit_expired 触发双重重建
            _vault.DeleteDeviceSecret(_identity.DeviceId, "pair_applicant_pending");
            return null;
        }

        var uri = SecureEndpoint.RequireHttps(new Uri(pending.BaseUri), "pair_target");
        using var client = CreateClient(uri, pending.TargetPin);
        if (beforeSwitch is not null) await beforeSwitch(ct);
        return await CommitAndConfirmAsync(pending, client, afterSwitch, ct);
    }

    private async Task<PairingOutcome> CommitAndConfirmAsync(
        ApplicantCommit pending,
        HttpClient client,
        Func<PairingOutcome, CancellationToken, Task>? afterSwitch,
        CancellationToken ct)
    {
        var bootstrap = pending.Bootstrap;
        var outcome = new PairingOutcome(
            bootstrap.SpaceId, bootstrap.SpaceName, bootstrap.KeyEpoch,
            bootstrap.ApproverDeviceId, bootstrap.ApproverDeviceName, bootstrap.HubUrl, bootstrap.HubTlsSpkiPin);

        var selfTicketJson = bootstrap.SelfTicket is null
            ? null
            : JsonSerializer.Serialize(bootstrap.SelfTicket, ProtocolV3Constants.JsonOptions);

        if (pending.State == "prepared")
        {
            var currentState = await _database.GetSyncStateAsync(ct);
            var isSameSpace = string.Equals(currentState.SpaceId, bootstrap.SpaceId, StringComparison.OrdinalIgnoreCase);
            var groupKey = SyncCrypto.FromBase64Url(bootstrap.GroupKey);
            var derived = SyncCrypto.DeriveKeys(groupKey, bootstrap.SpaceId, bootstrap.KeyEpoch);
            _vault.PutEpoch(bootstrap.SpaceId, bootstrap.KeyEpoch, groupKey, bootstrap.HubToken);
            if (!isSameSpace)
            {
                await _database.AtomicSwitchSpaceAsync(bootstrap.SpaceId, bootstrap.SpaceName, bootstrap.KeyEpoch, derived, ct, selfTicketJson);
            }
            else
            {
                // 同空间重新配对绝不清空其他有效成员与既有同步进度，仅刷新密钥纪元与入群票据
                if (currentState.KeyEpoch != bootstrap.KeyEpoch && bootstrap.KeyEpoch > currentState.KeyEpoch)
                    await _database.RotateEpochAsync(currentState.KeyEpoch, bootstrap.KeyEpoch, derived, ct);
                if (selfTicketJson is not null)
                    await _database.SetAdmissionTicketAsync(selfTicketJson, ct);
            }
            pending = pending with { State = "local_committed" };
            Persist(pending);
        }

        var platform = string.IsNullOrWhiteSpace(pending.TargetPlatform) ? "windows" : pending.TargetPlatform;
        await _store.UpsertPeerAsync(
            bootstrap.ApproverDeviceId, bootstrap.ApproverDeviceName, platform,
            bootstrap.ApproverTlsSpki, bootstrap.KeyEpoch, ct);
        await _store.RestorePeerAsync(bootstrap.ApproverDeviceId, ct);
        if (bootstrap.RemovedDevices is { Count: > 0 })
        {
            var filteredRemoved = bootstrap.RemovedDevices
                .Where(r => !(string.Equals(r.DeviceId, _identity.DeviceId, StringComparison.OrdinalIgnoreCase)
                              && (r.RestoredAtMs is null || r.RemovedAtMs > r.RestoredAtMs.Value)))
                .ToArray();
            if (filteredRemoved.Length > 0)
                await _store.MergeRemovedPeersAsync(filteredRemoved, ct);
        }
        if (bootstrap.Members is { Count: > 0 })
        {
            foreach (var member in bootstrap.Members)
                await _store.VerifyAndApplySignedMemberAsync(member, allowOverwriteDifferentPin: false, ct);
        }
        await _store.EnsureLocalMemberAttestationsAsync(ct);

        var endpoint = new Uri(pending.BaseUri);
        await _store.RefreshInboundRouteAsync(bootstrap.ApproverDeviceId, endpoint.Host, endpoint.Port, ct);
        if (afterSwitch is not null) await afterSwitch(outcome, ct);
        await ConfirmAsync(client, pending.RequestId, true, pending.PairKey, pending.Transcript, ct);
        Persist(pending with { State = "confirmed" });
        return outcome;
    }

    private static BootstrapPayload ParseBootstrapPayload(byte[] utf8)
    {
        using var doc = JsonDocument.Parse(utf8);
        var root = doc.RootElement;
        var hasApprover = root.TryGetProperty("approver", out var approver) && approver.ValueKind == JsonValueKind.Object;
        string ReadApprover(string canonical, string nested, string flat, string legacy)
        {
            if (root.TryGetProperty(canonical, out var c) && !string.IsNullOrWhiteSpace(c.GetString()))
                return c.GetString()!;
            if (hasApprover && approver.TryGetProperty(nested, out var n) && !string.IsNullOrWhiteSpace(n.GetString()))
                return n.GetString()!;
            if (root.TryGetProperty(flat, out var f) && !string.IsNullOrWhiteSpace(f.GetString()))
                return f.GetString()!;
            if (root.TryGetProperty(legacy, out var l) && !string.IsNullOrWhiteSpace(l.GetString()))
                return l.GetString()!;
            return string.Empty;
        }
        IReadOnlyList<SignedMemberRecord>? members = null;
        if (root.TryGetProperty("members", out var membersEl) && membersEl.ValueKind == JsonValueKind.Array)
            members = JsonSerializer.Deserialize<SignedMemberRecord[]>(membersEl.GetRawText(), ProtocolV3Constants.JsonOptions);
        SignedMemberRecord? selfTicket = null;
        if (root.TryGetProperty("self_ticket", out var ticketEl) && ticketEl.ValueKind == JsonValueKind.Object)
            selfTicket = JsonSerializer.Deserialize<SignedMemberRecord>(ticketEl.GetRawText(), ProtocolV3Constants.JsonOptions);
        IReadOnlyList<HubRemovedPeerWire>? removedDevices = null;
        if (root.TryGetProperty("removed_devices", out var remEl) && remEl.ValueKind == JsonValueKind.Array)
            removedDevices = JsonSerializer.Deserialize<HubRemovedPeerWire[]>(remEl.GetRawText(), ProtocolV3Constants.JsonOptions);

        return new BootstrapPayload(
            root.GetProperty("space_id").GetString() ?? string.Empty,
            root.TryGetProperty("space_name", out var sn) && !string.IsNullOrWhiteSpace(sn.GetString()) ? sn.GetString()! : "我的同步空间",
            root.GetProperty("key_epoch").GetInt64(),
            root.GetProperty("group_key").GetString() ?? string.Empty,
            root.TryGetProperty("hub_url", out var hu) && hu.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(hu.GetString()) ? hu.GetString()!.Trim() : null,
            root.TryGetProperty("hub_token", out var ht) && ht.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(ht.GetString()) ? ht.GetString() : null,
            root.TryGetProperty("hub_tls_spki_sha256", out var hp) && hp.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(hp.GetString()) ? hp.GetString()!.Trim() : null,
            ReadApprover("approver_device_id", "device_id", "device_id", "approver_device_id"),
            ReadApprover("approver_device_name", "device_name", "device_name", "approver_device_name"),
            ReadApprover("approver_tls_spki_sha256", "tls_spki_sha256", "tls_spki_sha256", "approver_tls_spki"),
            members,
            selfTicket,
            removedDevices);
    }

    private static void ValidateBootstrap(BootstrapPayload bootstrap)
    {
        if (!Guid.TryParseExact(bootstrap.SpaceId, "D", out _)
            || bootstrap.KeyEpoch < 1
            || SyncCrypto.FromBase64Url(bootstrap.GroupKey).Length != 32)
        {
            throw new InvalidDataException("invalid_bootstrap");
        }
        if (bootstrap.HubUrl is not null)
        {
            if (!Uri.TryCreate(bootstrap.HubUrl, UriKind.Absolute, out var hubUri))
                throw new InvalidDataException("invalid_hub_url");
            SecureEndpoint.RequireHttps(hubUri, "hub_url");
        }
        if (!string.IsNullOrWhiteSpace(bootstrap.HubTlsSpkiPin))
        {
            DeviceCertificateStore.RequirePin(bootstrap.HubTlsSpkiPin.Trim(), "hub_tls_spki_sha256");
        }
    }

    private HttpClient CreateClient(Uri uri, string pin)
    {
        var handler = DeviceCertificateStore.CreatePinnedHandler(_certificate, pin);
        handler.AllowAutoRedirect = false;
        return new HttpClient(handler)
        {
            BaseAddress = SecureEndpoint.RequireHttps(uri, "pair_target"),
            Timeout = TimeSpan.FromSeconds(30)
        };
    }

    private void Persist(ApplicantCommit value) =>
        _vault.PutDeviceSecret(_identity.DeviceId, PendingPurpose, JsonSerializer.SerializeToUtf8Bytes(value));

    private ApplicantCommit? Load()
    {
        var bytes = _vault.TryGetDeviceSecret(_identity.DeviceId, PendingPurpose);
        return bytes is null ? null : JsonSerializer.Deserialize<ApplicantCommit>(bytes);
    }

    private static async Task ConfirmAsync(
        HttpClient client, string id, bool accepted, byte[] key, byte[] transcript, CancellationToken ct)
    {
        using var _ = await SendAsync(
            client,
            "/lan/v3/pair/confirm",
            new PairConfirm(3, id, accepted, SyncCrypto.Base64Url(PairingCrypto.ConfirmProof(key, id, transcript, accepted))),
            ct);
    }

    private static async Task<JsonDocument> SendAsync<T>(HttpClient client, string path, T body, CancellationToken ct)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, path) { Content = JsonContent.Create(body) };
        request.Headers.Add("X-PurePaste-Protocol", "3");
        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        if (response.StatusCode == System.Net.HttpStatusCode.Forbidden)
            throw new InvalidOperationException("pair_rejected");
        response.EnsureSuccessStatusCode();
        return JsonDocument.Parse(await response.Content.ReadAsByteArrayAsync(ct));
    }

    private sealed record BootstrapPayload(
        [property: JsonPropertyName("space_id")] string SpaceId,
        [property: JsonPropertyName("space_name")] string SpaceName,
        [property: JsonPropertyName("key_epoch")] long KeyEpoch,
        [property: JsonPropertyName("group_key")] string GroupKey,
        [property: JsonPropertyName("hub_url")] string? HubUrl,
        [property: JsonPropertyName("hub_token")] string? HubToken,
        [property: JsonPropertyName("hub_tls_spki_sha256")] string? HubTlsSpkiPin,
        [property: JsonPropertyName("approver_device_id")] string ApproverDeviceId,
        [property: JsonPropertyName("approver_device_name")] string ApproverDeviceName,
        [property: JsonPropertyName("approver_tls_spki")] string ApproverTlsSpki,
        [property: JsonPropertyName("members")] IReadOnlyList<SignedMemberRecord>? Members = null,
        [property: JsonPropertyName("self_ticket")] SignedMemberRecord? SelfTicket = null,
        [property: JsonPropertyName("removed_devices")] IReadOnlyList<HubRemovedPeerWire>? RemovedDevices = null);
}
