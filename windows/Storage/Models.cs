using System.Text.Json.Serialization;

namespace PurePaste.Storage;

public sealed record ClipboardItemDraft(
    string Kind,
    string? SubKind,
    string Content,
    string? RichContent,
    string ContentHash,
    string? PerceptualHash,
    string? GraySamplesBase64,
    string Summary,
    string? SearchText,
    string? FileTypes,
    long SizeBytes,
    int? Width,
    int? Height,
    string? SourceAppId,
    string? SourceAppName,
    string? SourceIconPath,
    string? SourceIconHash,
    string? LocalBlobFilePath,
    bool IsZip,
    string ContentDeviceId,
    string ContentDeviceName,
    bool IsSensitive,
    string SourceRevision,
    string Id,
    string SyncKey,
    string CreatedAt,
    bool IsPendingContent = false,
    string? SourceAccentStart = null,
    string? SourceAccentEnd = null);

public sealed record GroupUpsertInput(
    string Id,
    string Name,
    string Icon,
    bool IsHidden,
    int SortOrder,
    string CreatedAt,
    string UpdatedAt);

public sealed record SyncState(
    string SpaceId,
    string SpaceName,
    long KeyEpoch,
    long LamportHighWater,
    long LocalSeqHighWater,
    long SpaceResetGeneration,
    long StorageGeneration,
    string? AdmissionTicket = null);

public sealed record SyncItemRecord(
    string SyncKey,
    string EntityKind,
    string? ItemId,
    string? ItemKey,
    string Origin,
    bool IsPresent,
    bool IsSensitive,
    bool IsProtected,
    long ContentVerSeq, string ContentVerDevice,
    long PresenceVerSeq, string PresenceVerDevice,
    long FavoriteVerSeq, string FavoriteVerDevice,
    long PinnedVerSeq, string PinnedVerDevice,
    long NoteVerSeq, string NoteVerDevice,
    long GroupRefVerSeq, string GroupRefVerDevice,
    long SensitiveVerSeq, string SensitiveVerDevice,
    long LocalSeq,
    long HubRev,
    long PayloadUpdatedAtMs,
    string PrepState,
    string? PrepError,
    bool HistoryBackfill,
    bool SyncEligible,
    string CloudBlobPolicy,
    string LocalState,
    bool NeedsBlobPull,
    string UpdatedAt);

public sealed record SyncItemPayloadRecord(
    string SyncKey,
    long KeyEpoch,
    bool SealedDeleted,
    bool SealedProtected,
    byte[] Envelope,
    string EnvelopeSha256,
    string UpdatedAt);

public sealed record SyncItemBlobRecord(
    string SyncKey,
    string BlobId,
    string Role,
    bool Optional,
    string PlaintextSha256,
    string ChunkHashesJson,
    long PlaintextBytes,
    long CiphertextBytes,
    int ChunkSize,
    int ChunkCount,
    bool IsZip,
    string? FileName,
    string? LocalPath,
    bool CloudAvailable,
    bool LocalAvailable,
    string UpdatedAt);

public sealed record SyncItemTargetRecord(
    string SyncKey,
    string TargetId,
    string ConfirmedContent,
    long PushedLocalSeq,
    long RemoteSeq,
    bool PendingCompleteAck,
    string? LastError,
    int Attempts,
    string? NextRetryAt,
    string UpdatedAt);

public sealed record SyncTargetCursorRecord(
    string TargetId,
    long SyncedSeq,
    long WindowHigh,
    long? CatchupBefore,
    string UpdatedAt);

public sealed record SyncRemovedPeerRecord(
    string DeviceId,
    string? TlsSpkiSha256,
    long RemovedAtMs,
    long? RestoredAtMs,
    string UpdatedAt);

public sealed record ClipboardItemRow(
    string Id,
    string SyncKey,
    string Kind,
    string? SubKind,
    string? GroupId,
    string? SourceAppId,
    string SourceRevision,
    string ContentDeviceId,
    string ContentDeviceName,
    string UpdatedByDeviceId,
    string Content,
    string? RichContent,
    string ContentHash,
    string? PerceptualHash,
    string Summary,
    int TextCharCount,
    string? SearchText,
    string? FileTypes,
    long SizeBytes,
    int? Width,
    int? Height,
    string? ThumbnailFile,
    int UseCount,
    bool IsFavorite,
    bool IsPinned,
    bool IsSensitive,
    string? Note,
    string? RemoteFileState,
    string Platform,
    string CreatedAt,
    string UpdatedAt,
    string MetaUpdatedAt);

public sealed record RemoteMergeOutcome(
    string SyncKey,
    string EntityKind,
    bool Changed,
    bool ContentChanged,
    bool IsPresent,
    ClipboardItemRow? Item,
    bool NeedsBlobPull,
    bool NeedRepush = false);
