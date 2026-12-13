using System.Collections.Concurrent;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record PairRequest(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("device_name")] string DeviceName,
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("app_version")] string AppVersion,
    [property: JsonPropertyName("ephemeral_public_key")] string EphemeralPublicKey,
    [property: JsonPropertyName("nonce_commitment")] string NonceCommitment,
    [property: JsonPropertyName("tls_spki_sha256")] string TlsSpkiSha256,
    [property: JsonPropertyName("replace_existing_space")] bool ReplaceExistingSpace);

public sealed record PairReveal(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("applicant_nonce")] string ApplicantNonce);

public sealed record PairApprove(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("sas_confirmed")] bool SasConfirmed,
    [property: JsonPropertyName("applicant_proof")] string ApplicantProof);

public sealed record PairConfirm(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("request_id")] string RequestId,
    [property: JsonPropertyName("accepted")] bool Accepted,
    [property: JsonPropertyName("confirm_proof")] string ConfirmProof);

public sealed record PairBootstrap(
    string SpaceId,
    string SpaceName,
    long KeyEpoch,
    byte[] GroupKey,
    string? HubUrl,
    string? HubToken,
    string? HubTlsSpkiPin,
    string ApproverDeviceId,
    string ApproverDeviceName,
    string ApproverTlsSpki);

public sealed record IncomingPairApproval(
    string RequestId, string DeviceId, string DeviceName, string Platform, string Sas);

public sealed record PairApproveResult(int StatusCode, object Body);

public static class PairingCrypto
{
    public static byte[] PublicSec1(ECDiffieHellman key)
    {
        var p = key.ExportParameters(false);
        var result = new byte[65];
        result[0] = 4;
        p.Q.X!.CopyTo(result, 1);
        p.Q.Y!.CopyTo(result, 33);
        return result;
    }

    public static ECDiffieHellman ImportPublic(ReadOnlySpan<byte> sec1)
    {
        if (sec1.Length != 65 || sec1[0] != 4) throw new CryptographicException("invalid_public_key");
        var key = ECDiffieHellman.Create();
        key.ImportParameters(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = sec1.Slice(1, 32).ToArray(), Y = sec1.Slice(33, 32).ToArray() }
        });
        return key;
    }

    public static string Binding(
        string role, string requestId, string deviceId, string publicKey, string nonce, string pin) =>
        string.Join('\n', "3", role, requestId, deviceId, publicKey, nonce, pin);

    public static byte[] Commitment(string binding) =>
        SHA256.HashData(Concat(Encoding.UTF8.GetBytes("purepaste/pair-commit/v3"), [0], Encoding.UTF8.GetBytes(binding)));

    public static byte[] Transcript(string applicantBinding, string approverBinding) =>
        SHA256.HashData(Concat(
            Encoding.UTF8.GetBytes("purepaste/pair-transcript/v3"), [0],
            Encoding.UTF8.GetBytes(applicantBinding), [0],
            Encoding.UTF8.GetBytes(approverBinding)));

    public static byte[] PairKey(
        ECDiffieHellman local,
        ReadOnlySpan<byte> remoteSec1,
        ReadOnlySpan<byte> applicantNonce,
        ReadOnlySpan<byte> approverNonce,
        string requestId,
        ReadOnlySpan<byte> transcript)
    {
        using var remote = ImportPublic(remoteSec1);
        var secret = local.DeriveRawSecretAgreement(remote.PublicKey);
        var salt = SHA256.HashData(Concat(applicantNonce.ToArray(), approverNonce.ToArray()));
        var hash = Convert.ToHexStringLower(transcript);
        return HKDF.DeriveKey(
            HashAlgorithmName.SHA256, secret, 32, salt,
            Encoding.UTF8.GetBytes($"purepaste/pair/v3:{requestId}:{hash}"));
    }

    public static string Sas(ReadOnlySpan<byte> pairKey, ReadOnlySpan<byte> transcript)
    {
        var mac = HMACSHA256.HashData(pairKey, Encoding.UTF8.GetBytes("sas:" + Convert.ToHexStringLower(transcript)));
        var n = ((uint)mac[0] << 24) | ((uint)mac[1] << 16) | ((uint)mac[2] << 8) | mac[3];
        return (n % 1_000_000).ToString("D6");
    }

    public static byte[] Proof(ReadOnlySpan<byte> pairKey, string role, ReadOnlySpan<byte> transcript) =>
        HMACSHA256.HashData(pairKey, Encoding.UTF8.GetBytes($"possess:{role}:{Convert.ToHexStringLower(transcript)}"));

    public static byte[] ConfirmProof(
        ReadOnlySpan<byte> pairKey, string requestId, ReadOnlySpan<byte> transcript, bool accepted) =>
        HMACSHA256.HashData(
            pairKey,
            Encoding.UTF8.GetBytes($"confirm:{requestId}:{Convert.ToHexStringLower(transcript)}:{accepted.ToString().ToLowerInvariant()}"));

    private static byte[] Concat(params byte[][] parts)
    {
        var result = new byte[parts.Sum(p => p.Length)];
        var offset = 0;
        foreach (var part in parts)
        {
            part.CopyTo(result, offset);
            offset += part.Length;
        }
        return result;
    }
}

public sealed class PairingService
{
    private sealed class Session : IDisposable
    {
        public required PairRequest Request;
        public required ECDiffieHellman LocalKey;
        public required byte[] LocalNonce;
        public required string LocalPublic;
        public required string LocalCommitment;
        public DateTimeOffset Expires = DateTimeOffset.UtcNow.AddSeconds(60);
        public int Failures;
        public bool LocalApproved;
        public bool LocalRejected;
        public byte[]? PairKey;
        public byte[]? Transcript;
        public byte[]? Bootstrap;

        public void Dispose()
        {
            LocalKey.Dispose();
            if (PairKey is not null) CryptographicOperations.ZeroMemory(PairKey);
        }
    }

    private sealed record CommitRecord(
        string RequestId,
        string TranscriptHash,
        string DeviceId,
        string DeviceName,
        string Platform,
        string Pin,
        byte[] Bootstrap,
        string ApplicantProofHash,
        string TrueProofHash,
        string FalseProofHash,
        string SpaceId,
        long KeyEpoch,
        string State,
        string ExpiresAt,
        string? RetainUntil = null);

    private readonly ConcurrentDictionary<string, Session> _sessions = new();
    private readonly DpapiSecretVault _vault;
    private readonly LocalIdentity _identity;
    private readonly string _localPin;
    private readonly Func<PairBootstrap> _bootstrap;
    private readonly SyncStore _store;
    private readonly ConcurrentDictionary<string, ConcurrentQueue<DateTimeOffset>> _rate = new();
    private readonly ConcurrentDictionary<string, DateTimeOffset> _lastRequest = new();

    public event Action<IncomingPairApproval>? ApprovalRequested;

    public PairingService(
        DpapiSecretVault vault, LocalIdentity identity, string localPin, Func<PairBootstrap> bootstrap, SyncStore store)
    {
        _vault = vault;
        _identity = identity;
        _localPin = localPin;
        _bootstrap = bootstrap;
        _store = store;
    }

    public object Request(PairRequest request, string sourceIp)
    {
        if (request.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        if (!Guid.TryParseExact(request.RequestId, "D", out _) || !Guid.TryParseExact(request.DeviceId, "D", out _))
            throw new InvalidDataException("invalid_request");
        try { DeviceCertificateStore.RequirePin(request.TlsSpkiSha256, nameof(request.TlsSpkiSha256)); }
        catch (ArgumentException) { throw new InvalidDataException("invalid_spki_pin"); }
        if (!request.ReplaceExistingSpace) throw new InvalidOperationException("space_replacement_not_confirmed");

        if (_sessions.TryGetValue(request.RequestId, out var existing))
        {
            if (JsonSerializer.Serialize(existing.Request) != JsonSerializer.Serialize(request))
                throw new InvalidOperationException("request_id_conflict");
            return RequestResponse(existing);
        }

        EnforceRate(sourceIp);
        if (_sessions.Values.Any(s =>
            s.Request.DeviceId == request.DeviceId
            && s.Request.RequestId != request.RequestId
            && !s.LocalRejected
            && s.Expires > DateTimeOffset.UtcNow))
        {
            throw new InvalidOperationException("pair_request_in_progress");
        }

        var key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
        var nonce = RandomNumberGenerator.GetBytes(32);
        var publicKey = SyncCrypto.Base64Url(PairingCrypto.PublicSec1(key));
        var binding = PairingCrypto.Binding(
            "approver", request.RequestId, _identity.DeviceId, publicKey, SyncCrypto.Base64Url(nonce), _localPin);
        var session = new Session
        {
            Request = request,
            LocalKey = key,
            LocalNonce = nonce,
            LocalPublic = publicKey,
            LocalCommitment = SyncCrypto.Base64Url(PairingCrypto.Commitment(binding))
        };
        if (!_sessions.TryAdd(request.RequestId, session))
        {
            session.Dispose();
            return Request(request, sourceIp);
        }
        return RequestResponse(session);
    }

    public object Reveal(PairReveal reveal)
    {
        if (reveal.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var s = Get(reveal.RequestId);
        try
        {
            var applicantNonce = SyncCrypto.FromBase64Url(reveal.ApplicantNonce);
            if (applicantNonce.Length != 32) throw new CryptographicException();
            var applicantBinding = PairingCrypto.Binding(
                "applicant", s.Request.RequestId, s.Request.DeviceId,
                s.Request.EphemeralPublicKey, reveal.ApplicantNonce, s.Request.TlsSpkiSha256);
            var expected = PairingCrypto.Commitment(applicantBinding);
            if (!CryptographicOperations.FixedTimeEquals(expected, SyncCrypto.FromBase64Url(s.Request.NonceCommitment)))
                throw new CryptographicException();

            var approverBinding = PairingCrypto.Binding(
                "approver", s.Request.RequestId, _identity.DeviceId,
                s.LocalPublic, SyncCrypto.Base64Url(s.LocalNonce), _localPin);
            s.Transcript = PairingCrypto.Transcript(applicantBinding, approverBinding);
            s.PairKey = PairingCrypto.PairKey(
                s.LocalKey, SyncCrypto.FromBase64Url(s.Request.EphemeralPublicKey),
                applicantNonce, s.LocalNonce, s.Request.RequestId, s.Transcript);
            var sas = PairingCrypto.Sas(s.PairKey, s.Transcript);
            ApprovalRequested?.Invoke(new IncomingPairApproval(
                s.Request.RequestId, s.Request.DeviceId, s.Request.DeviceName, s.Request.Platform, sas));
            return new
            {
                protocol_version = 3,
                request_id = reveal.RequestId,
                approver_nonce = SyncCrypto.Base64Url(s.LocalNonce),
                approver_proof = SyncCrypto.Base64Url(PairingCrypto.Proof(s.PairKey, "approver", s.Transcript)),
                sas
            };
        }
        catch
        {
            Fail(s);
            throw new InvalidDataException("invalid_proof");
        }
    }

    public void ConfirmLocally(string requestId, bool accepted)
    {
        var s = Get(requestId);
        if (!accepted)
        {
            // 保留已拒绝标记直至申请方下一次轮询拿到 403 pair_rejected，再移除会话
            s.LocalRejected = true;
            return;
        }
        s.LocalApproved = true;
    }

    public PairApproveResult Approve(PairApprove approve)
    {
        if (approve.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");

        if (!_sessions.TryGetValue(approve.RequestId, out var s) || s.Expires < DateTimeOffset.UtcNow)
            return ApprovePersisted(approve, Load(approve.RequestId) ?? throw new KeyNotFoundException("pair_request_not_found"));
        if (s.PairKey is null || s.Transcript is null)
            throw new InvalidOperationException("pair_not_revealed");

        if (!CryptographicOperations.FixedTimeEquals(
            SyncCrypto.FromBase64Url(approve.ApplicantProof),
            PairingCrypto.Proof(s.PairKey, "applicant", s.Transcript)))
        {
            Fail(s);
            throw new InvalidDataException("invalid_proof");
        }

        if (!approve.SasConfirmed || s.LocalRejected)
        {
            _sessions.TryRemove(approve.RequestId, out _);
            s.Dispose();
            throw new InvalidOperationException("pair_rejected");
        }

        if (!s.LocalApproved)
            return new PairApproveResult(202, new { protocol_version = 3, state = "pending" });

        CommitRecord record;
        if (s.Bootstrap is null)
        {
            var data = _bootstrap();
            if (data.HubUrl is not null)
            {
                if (!Uri.TryCreate(data.HubUrl, UriKind.Absolute, out var hubUri))
                    throw new InvalidDataException("invalid_hub_url");
                SecureEndpoint.RequireHttps(hubUri, "hub_url");
            }
            var now = Rfc3339Milliseconds.Now();
            var activePeers = _store.ListActivePeersDetailedAsync().GetAwaiter().GetResult();
            var members = new List<SignedMemberRecord>();
            foreach (var p in activePeers)
            {
                if (string.Equals(p.DeviceId, s.Request.DeviceId, StringComparison.OrdinalIgnoreCase)
                    || string.Equals(p.DeviceId, _identity.DeviceId, StringComparison.OrdinalIgnoreCase))
                    continue;
                members.Add(_store.BuildSignedMemberRecord(data.SpaceId, data.KeyEpoch, p.DeviceId, p.DeviceName, p.Platform, p.SpkiPin, now));
            }
            var selfTicket = _store.BuildSignedMemberRecord(
                data.SpaceId, data.KeyEpoch, s.Request.DeviceId, s.Request.DeviceName, s.Request.Platform, s.Request.TlsSpkiSha256, now);
            var removedDevices = _store.ListRemovedPeersAsync().GetAwaiter().GetResult()
                .Where(r => !(string.Equals(r.DeviceId, s.Request.DeviceId, StringComparison.OrdinalIgnoreCase)
                              && (r.RestoredAtMs is null || r.RemovedAtMs > r.RestoredAtMs.Value)))
                .Select(r => new HubRemovedPeerWire(r.DeviceId, r.TlsSpkiSha256, r.RemovedAtMs, r.RestoredAtMs))
                .ToArray();

            var plain = JsonSerializer.SerializeToUtf8Bytes(new
            {
                space_id = data.SpaceId,
                space_name = data.SpaceName,
                key_epoch = data.KeyEpoch,
                group_key = SyncCrypto.Base64Url(data.GroupKey),
                hub_url = data.HubUrl,
                hub_token = data.HubToken,
                hub_tls_spki_sha256 = data.HubTlsSpkiPin,
                approver = new
                {
                    device_id = data.ApproverDeviceId,
                    device_name = data.ApproverDeviceName,
                    platform = "windows",
                    tls_spki_sha256 = data.ApproverTlsSpki
                },
                device_id = data.ApproverDeviceId,
                device_name = data.ApproverDeviceName,
                platform = "windows",
                tls_spki_sha256 = data.ApproverTlsSpki,
                approver_device_id = data.ApproverDeviceId,
                approver_device_name = data.ApproverDeviceName,
                approver_platform = "windows",
                approver_tls_spki_sha256 = data.ApproverTlsSpki,
                approver_tls_spki = data.ApproverTlsSpki,
                members,
                self_ticket = selfTicket,
                removed_devices = removedDevices
            });
            var transcriptHex = Convert.ToHexStringLower(s.Transcript);
            s.Bootstrap = SyncCrypto.SealEnvelope(
                plain, s.PairKey, SyncCrypto.PairBootstrapAadBytes(s.Request.RequestId, transcriptHex));

            record = new CommitRecord(
                s.Request.RequestId, transcriptHex, s.Request.DeviceId, s.Request.DeviceName,
                s.Request.Platform, s.Request.TlsSpkiSha256, s.Bootstrap,
                Convert.ToHexStringLower(SHA256.HashData(PairingCrypto.Proof(s.PairKey, "applicant", s.Transcript))),
                Convert.ToHexStringLower(SHA256.HashData(PairingCrypto.ConfirmProof(s.PairKey, s.Request.RequestId, s.Transcript, true))),
                Convert.ToHexStringLower(SHA256.HashData(PairingCrypto.ConfirmProof(s.PairKey, s.Request.RequestId, s.Transcript, false))),
                data.SpaceId, data.KeyEpoch, "pending",
                DateTimeOffset.UtcNow.AddMinutes(10).ToString(Rfc3339Milliseconds.Format));
            Persist(record);
        }
        else
        {
            return ApprovePersisted(approve, Load(s.Request.RequestId) ?? throw new InvalidOperationException("pair_commit_missing"));
        }

        RequireCommitOpen(record);
        return ApprovedResponse(record);
    }

    public async Task<object> ConfirmAsync(PairConfirm confirm, CancellationToken ct)
    {
        if (confirm.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
        var record = Load(confirm.RequestId) ?? throw new KeyNotFoundException("pair_request_not_found");

        // 先验 ConfirmProof 再暴露或变更状态；终态幂等重放受 24h RetainUntil 保护（不误用 10 分钟 pending ExpiresAt）
        var proofHash = Convert.ToHexStringLower(SHA256.HashData(SyncCrypto.FromBase64Url(confirm.ConfirmProof)));
        var expected = confirm.Accepted ? record.TrueProofHash : record.FalseProofHash;
        if (!FixedHex(proofHash, expected)) throw new InvalidDataException("invalid_proof");

        var requestedState = confirm.Accepted ? "committed" : "aborted";
        if (record.State != "pending")
        {
            if (string.IsNullOrWhiteSpace(record.RetainUntil)
                || DateTimeOffset.ParseExact(record.RetainUntil, Rfc3339Milliseconds.Format, CultureInfo.InvariantCulture) < DateTimeOffset.UtcNow)
                throw new KeyNotFoundException("pair_request_not_found");
            if (record.State != requestedState) throw new InvalidOperationException("confirm_conflict");
            return new { protocol_version = 3, status = record.State, state = record.State };
        }
        RequireCommitOpen(record);

        if (confirm.Accepted)
        {
            var current = _bootstrap();
            if (current.SpaceId != record.SpaceId || current.KeyEpoch != record.KeyEpoch)
                throw new InvalidOperationException("pair_bootstrap_epoch_changed_repair_required");
            await _store.UpsertPeerAsync(record.DeviceId, record.DeviceName, record.Platform, record.Pin, record.KeyEpoch, ct);
            await _store.RestorePeerAsync(record.DeviceId, ct);
            await _store.EnsureLocalMemberAttestationsAsync(ct);
        }

        var updated = record with
        {
            State = requestedState,
            RetainUntil = DateTimeOffset.UtcNow.AddHours(24).ToString(Rfc3339Milliseconds.Format)
        };
        Persist(updated);
        if (_sessions.TryRemove(confirm.RequestId, out var session)) session.Dispose();
        return new { protocol_version = 3, status = updated.State, state = updated.State };
    }

    private PairApproveResult ApprovePersisted(PairApprove approve, CommitRecord persisted)
    {
        var supplied = Convert.ToHexStringLower(SHA256.HashData(SyncCrypto.FromBase64Url(approve.ApplicantProof)));
        if (!FixedHex(supplied, persisted.ApplicantProofHash)) throw new InvalidDataException("invalid_proof");
        if (!approve.SasConfirmed || persisted.State == "aborted")
            throw new InvalidOperationException("pair_rejected");
        RequireCommitOpen(persisted);
        if (persisted.State != "pending")
            return new PairApproveResult(200, new { protocol_version = 3, request_id = persisted.RequestId, state = persisted.State });
        return ApprovedResponse(persisted);
    }

    private static PairApproveResult ApprovedResponse(CommitRecord record) => new(
        200,
        new
        {
            protocol_version = 3,
            request_id = record.RequestId,
            state = "approved",
            transcript_hash = record.TranscriptHash,
            encrypted_bootstrap = SyncCrypto.Base64Url(record.Bootstrap),
            commit_expires_at = record.ExpiresAt
        });

    private static void RequireCommitOpen(CommitRecord record)
    {
        if (DateTimeOffset.ParseExact(record.ExpiresAt, Rfc3339Milliseconds.Format, CultureInfo.InvariantCulture) < DateTimeOffset.UtcNow)
            throw new InvalidOperationException("pair_commit_expired");
    }

    private object RequestResponse(Session s) => new
    {
        protocol_version = 3,
        request_id = s.Request.RequestId,
        device_id = _identity.DeviceId,
        device_name = _identity.DeviceName,
        platform = "windows",
        ephemeral_public_key = s.LocalPublic,
        approver_nonce_commitment = s.LocalCommitment,
        tls_spki_sha256 = _localPin,
        expires_at = s.Expires.ToString(Rfc3339Milliseconds.Format),
        poll_after_ms = 1000
    };

    private Session Get(string id) =>
        _sessions.TryGetValue(id, out var s) && s.Expires >= DateTimeOffset.UtcNow
            ? s
            : throw new KeyNotFoundException("pair_request_not_found");

    private void Fail(Session s)
    {
        if (++s.Failures < 3) return;
        _sessions.TryRemove(s.Request.RequestId, out _);
        s.Dispose();
    }

    private void EnforceRate(string ip)
    {
        var now = DateTimeOffset.UtcNow;
        if (_lastRequest.TryGetValue(ip, out var last) && now - last < TimeSpan.FromSeconds(5))
            throw new PairRateLimitException();
        var queue = _rate.GetOrAdd(ip, _ => new ConcurrentQueue<DateTimeOffset>());
        while (queue.TryPeek(out var value) && now - value > TimeSpan.FromSeconds(120))
            queue.TryDequeue(out _);
        if (queue.Count >= 5) throw new PairRateLimitException();
        queue.Enqueue(now);
        _lastRequest[ip] = now;
    }

    private static string Purpose(string id) =>
        "pair_" + Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(id)))[..32];

    private void Persist(CommitRecord r) =>
        _vault.PutDeviceSecret(_identity.DeviceId, Purpose(r.RequestId), JsonSerializer.SerializeToUtf8Bytes(r));

    private CommitRecord? Load(string id)
    {
        var bytes = _vault.TryGetDeviceSecret(_identity.DeviceId, Purpose(id));
        return bytes is null ? null : JsonSerializer.Deserialize<CommitRecord>(bytes);
    }

    private static bool FixedHex(string left, string right) =>
        left.Length == right.Length
        && CryptographicOperations.FixedTimeEquals(Convert.FromHexString(left), Convert.FromHexString(right));
}

public sealed class PairRateLimitException : Exception;
