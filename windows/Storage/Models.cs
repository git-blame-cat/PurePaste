using System.Text.Json;
using System.Text.Json.Serialization;

namespace PurePaste.Storage;

public sealed record ClipboardItemDraft(
    string Kind,string? SubKind,string Content,string? RichContent,string ContentHash,
    string? PerceptualHash,string? GraySamplesBase64,string Summary,string? SearchText,
    string? FileTypes,long? SizeBytes,int? Width,int? Height,string? SourceAppId,
    string ContentDeviceId,string ContentDeviceName,bool IsSensitive,
    string SourceRevision,string Id,string CreatedAt);

public sealed record ClipboardListItem(
    string Id,string SyncKey,string Kind,string? SubKind,string Summary,string? SourceAppId,
    string ContentDeviceName,long? SizeBytes,int? Width,int? Height,string? ThumbnailFile,
    int UseCount,bool IsFavorite,bool IsPinned,bool IsSensitive,string? Note,
    string UpdatedAt,string MetaUpdatedAt,string? DeletedAt);

public sealed record PendingOutboxEvent(
    string EventId,string SpaceId,long KeyEpoch,string DeviceId,string OpType,string Lane,
    byte[] Envelope,string EnvelopeSha256,IReadOnlyList<string> Targets,string SourceRevision);

public sealed record PendingBlobTransfer(
    string TransferId,string SpaceId,long KeyEpoch,string SyncKey,string BlobId,string PlaintextSha256,
    string SnapshotFile,string EncryptedChunksDirectory,long PlaintextBytes,long CiphertextBytes,
    int ChunkCount,string ManifestJson,string QuotaLeaseId);

public sealed record EventRecord(
    [property:JsonPropertyName("protocol_version")]int ProtocolVersion,
    [property:JsonPropertyName("crypto_profile")]int CryptoProfile,
    [property:JsonPropertyName("event_id")]string EventId,
    [property:JsonPropertyName("space_id")]string SpaceId,
    [property:JsonPropertyName("key_epoch")]long KeyEpoch,
    [property:JsonPropertyName("sender_device_id")]string SenderDeviceId,
    [property:JsonPropertyName("sender_seq")]long SenderSeq,
    [property:JsonPropertyName("sync_key")]string SyncKey,
    [property:JsonPropertyName("op_type")]string OpType,
    [property:JsonPropertyName("source_revision")]string SourceRevision,
    [property:JsonPropertyName("created_at")]string CreatedAt,
    [property:JsonPropertyName("envelope")]string Envelope,
    [property:JsonPropertyName("envelope_sha256")]string EnvelopeSha256);

public sealed record SourceAppPayload(
    [property:JsonPropertyName("id")]string Id,[property:JsonPropertyName("name")]string Name,
    [property:JsonPropertyName("icon_hash")]string? IconHash,[property:JsonPropertyName("accent_start")]string? AccentStart,
    [property:JsonPropertyName("accent_end")]string? AccentEnd);

public sealed record BlobPayload(
    [property:JsonPropertyName("blob_id")]string BlobId,[property:JsonPropertyName("plaintext_sha256_hex")]string PlaintextSha256Hex,
    [property:JsonPropertyName("plaintext_bytes")]long PlaintextBytes,[property:JsonPropertyName("chunk_size")]int ChunkSize,
    [property:JsonPropertyName("chunk_count")]int ChunkCount,[property:JsonPropertyName("is_zip")]bool IsZip);

public sealed record ItemPayload(
    [property:JsonPropertyName("id")]string Id,[property:JsonPropertyName("kind")]string Kind,[property:JsonPropertyName("sub_kind")]string? SubKind,
    [property:JsonPropertyName("group_id")]string? GroupId,[property:JsonPropertyName("source_app")]SourceAppPayload? SourceApp,
    [property:JsonPropertyName("content_device_id")]string ContentDeviceId,[property:JsonPropertyName("content_device_name")]string ContentDeviceName,
    [property:JsonPropertyName("updated_by_device_id")]string UpdatedByDeviceId,[property:JsonPropertyName("content")]string Content,
    [property:JsonPropertyName("search_text")]string? SearchText,[property:JsonPropertyName("rich_content")]string? RichContent,
    [property:JsonPropertyName("content_hash")]string ContentHash,[property:JsonPropertyName("summary")]string? Summary,
    [property:JsonPropertyName("text_char_count")]int TextCharCount,[property:JsonPropertyName("file_types")]string? FileTypes,
    [property:JsonPropertyName("size_bytes")]long SizeBytes,[property:JsonPropertyName("width")]int? Width,[property:JsonPropertyName("height")]int? Height,
    [property:JsonPropertyName("blob")]BlobPayload? Blob,[property:JsonPropertyName("use_count")]int UseCount,
    [property:JsonPropertyName("is_favorite")]bool IsFavorite,[property:JsonPropertyName("is_pinned")]bool IsPinned,
    [property:JsonPropertyName("is_sensitive")]bool IsSensitive,[property:JsonPropertyName("note")]string? Note,
    [property:JsonPropertyName("platform")]string Platform,[property:JsonPropertyName("created_at")]string CreatedAt,
    [property:JsonPropertyName("updated_at")]string UpdatedAt,[property:JsonPropertyName("meta_updated_at")]string MetaUpdatedAt,
    [property:JsonPropertyName("deleted_at")]string? DeletedAt);

public abstract record EventPayload([property:JsonPropertyName("payload_version")]int PayloadVersion);
public sealed record UpsertItemPayload([property:JsonPropertyName("item")]ItemPayload Item):EventPayload(2);
public sealed record UpdateMetaPayload(
    [property:JsonPropertyName("updated_by_device_id")]string UpdatedByDeviceId,
    [property:JsonPropertyName("meta_updated_at")]string MetaUpdatedAt,
    [property:JsonPropertyName("changes")]Dictionary<string,JsonElement> Changes):EventPayload(2);
public sealed record LegacyUpdateMetaPayload(
    string UpdatedByDeviceId,string MetaUpdatedAt,Dictionary<string,JsonElement> Changes):EventPayload(2);
public sealed record DeleteItemPayload(
    [property:JsonPropertyName("updated_by_device_id")]string UpdatedByDeviceId,
    [property:JsonPropertyName("meta_updated_at")]string MetaUpdatedAt,
    [property:JsonPropertyName("deleted_at")]string DeletedAt):EventPayload(2);
public sealed record GroupPayload(
    [property:JsonPropertyName("id")]string Id,[property:JsonPropertyName("name")]string Name,[property:JsonPropertyName("icon")]string Icon,
    [property:JsonPropertyName("is_hidden")]bool IsHidden,[property:JsonPropertyName("sort_order")]int SortOrder,
    [property:JsonPropertyName("created_at")]string CreatedAt,[property:JsonPropertyName("updated_at")]string UpdatedAt,
    [property:JsonPropertyName("deleted_at"),JsonIgnore(Condition=JsonIgnoreCondition.Never)]string? DeletedAt);
public sealed record UpsertGroupPayload(
    [property:JsonPropertyName("group")]GroupPayload Group,
    [property:JsonPropertyName("deleted_at"),JsonIgnore(Condition=JsonIgnoreCondition.Never)]string? DeletedAt=null):EventPayload(2);
public sealed record DeleteGroupPayload(
    [property:JsonPropertyName("group")]GroupPayload Group,
    [property:JsonPropertyName("deleted_at")]string DeletedAt):EventPayload(2);
public sealed record LegacyDeleteGroupPayload(
    string UpdatedByDeviceId,string MetaUpdatedAt,string DeletedAt):EventPayload(2);

public sealed record SyncState(string SpaceId,string SpaceName,long KeyEpoch,long SenderSeqHighWater,
    long HubObservedLatestSeq,long HubAppliedSeq,long HubMinAvailableSeq,long StorageGeneration);

public enum InboundCommitResult{Committed,IdempotentReplay,SenderSequenceConflict,LwwIgnored}
