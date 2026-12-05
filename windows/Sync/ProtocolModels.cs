using System.Text.Json.Serialization;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record EventBatch(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("events")] IReadOnlyList<EventRecord> Events);

public sealed record EventAck(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("event_id")] string EventId,
    [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
    [property: JsonPropertyName("sender_seq")] long SenderSeq,
    [property: JsonPropertyName("sync_key")] string SyncKey,
    [property: JsonPropertyName("source_revision")] string SourceRevision,
    [property: JsonPropertyName("route")] string Route,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("committed_at")] string CommittedAt,
    [property: JsonPropertyName("hub_seq")] long? HubSeq = null,
    [property: JsonPropertyName("peer_device_id")] string? PeerDeviceId = null);

public sealed record EventBatchResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("acks")] IReadOnlyList<EventAck> Acks,
    [property: JsonPropertyName("rejected")] IReadOnlyList<EventRejection> Rejected);

public sealed record EventRejection(
    [property: JsonPropertyName("event_id")] string EventId,
    [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
    [property: JsonPropertyName("sender_seq")] long SenderSeq,
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("message")] string Message);

public sealed record BackfillPage(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("events")] IReadOnlyList<BackfillEvent> Events,
    [property: JsonPropertyName("next_seq")] long NextSeq,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("latest_seq")] long LatestSeq,
    [property: JsonPropertyName("min_available_seq")] long MinAvailableSeq,
    [property: JsonPropertyName("trimmed")] bool Trimmed = false);

public sealed record BackfillEvent([property: JsonPropertyName("hub_seq")] long HubSeq, [property: JsonPropertyName("record")] EventRecord Record);

public sealed record PendingDelivery(long OutboxId, string TargetScope, int Attempts, string EventId, string SpaceId,
    long KeyEpoch, long SenderSeq, string SyncKey, string OpType, string SourceRevision, string CreatedAt, byte[] Envelope, string EnvelopeSha256);

public sealed record PeerRoute(string DeviceId, string Host, int Port, string SpkiPin, long AuthenticatedEpoch);

public sealed record HealthResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("supported_protocol_versions")] int[] SupportedProtocolVersions,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("envelope_version")] int EnvelopeVersion,
    [property: JsonPropertyName("tls_min")] string TlsMin,
    [property: JsonPropertyName("transports")] string[] Transports,
    [property: JsonPropertyName("limits")] object Limits,
    [property: JsonPropertyName("capabilities")] HealthCapabilities Capabilities,
    [property: JsonPropertyName("server_time")] string ServerTime);

public sealed record HealthCapabilities(
    [property: JsonPropertyName("hub_apply_ack")] bool HubApplyAck,
    [property: JsonPropertyName("frozen_blob_complete")] bool FrozenBlobComplete,
    [property: JsonPropertyName("pairing_commit_reveal")] bool PairingCommitReveal);

public sealed record HubConfiguration
{
    public Uri BaseUri{get;}public string Token{get;}
    public HubConfiguration(Uri baseUri,string token){BaseUri=SecureEndpoint.RequireHttps(baseUri,nameof(baseUri));if(string.IsNullOrWhiteSpace(token))throw new ArgumentException("hub_token_required",nameof(token));Token=token;}
}

public static class SecureEndpoint
{
    public static Uri RequireHttps(Uri value,string name){if(!value.IsAbsoluteUri||!string.Equals(value.Scheme,Uri.UriSchemeHttps,StringComparison.OrdinalIgnoreCase)||!string.IsNullOrEmpty(value.UserInfo)||!string.IsNullOrEmpty(value.Fragment))throw new ArgumentException("https_required",name);return value;}
    public static HttpClientHandler NoRedirectHandler()=>new(){AllowAutoRedirect=false};
}
