using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;
using PurePaste.Crypto;

namespace PurePaste.Sync;

public static class ProtocolV3Constants
{
    public const int ProtocolVersion = 3;
    public const int CryptoProfile = 1;
    public const int MaxSnapshotPlaintextBytes = 1_048_576;
    public const int InlineBlobLimitBytes = 512 * 1024;
    public const int LanBundleMaxBlobBytes = 2 * 1024 * 1024;
    public const int BlobChunkBytes = 4 * 1024 * 1024;
    public const string SyncBundleContentType = "application/vnd.purepaste.sync-bundle-v3";
    public const string CapabilitiesHeader = "X-PurePaste-Capabilities";
    public const string MemberEntityCapability = "member_entity";
    public const string MemberTicketHeader = "X-Member-Ticket";

    public static bool HasCapability(string? headerValue, string capability)
    {
        if (string.IsNullOrWhiteSpace(headerValue)) return false;
        foreach (var part in headerValue.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            if (string.Equals(part, capability, StringComparison.OrdinalIgnoreCase))
                return true;
        }
        return false;
    }

    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    };
}

// --- 7 字段 CRDT 向量与无损纯函数合并 ---

public sealed record CrdtVersion(
    [property: JsonPropertyName("seq")] long Seq = 0,
    [property: JsonPropertyName("device_id")] string DeviceId = "") : IComparable<CrdtVersion>
{
    public int CompareTo(CrdtVersion? other)
    {
        if (other is null) return 1;
        if (Seq != other.Seq) return Seq.CompareTo(other.Seq);
        return SyncCrypto.CompareUnsignedUtf8(DeviceId, other.DeviceId);
    }

    public static bool operator >(CrdtVersion a, CrdtVersion b) => a.CompareTo(b) > 0;
    public static bool operator <(CrdtVersion a, CrdtVersion b) => a.CompareTo(b) < 0;
    public static bool operator >=(CrdtVersion a, CrdtVersion b) => a.CompareTo(b) >= 0;
    public static bool operator <=(CrdtVersion a, CrdtVersion b) => a.CompareTo(b) <= 0;
}

public sealed record CrdtItemVersions(
    [property: JsonPropertyName("content")] CrdtVersion Content,
    [property: JsonPropertyName("presence")] CrdtVersion Presence,
    [property: JsonPropertyName("favorite")] CrdtVersion Favorite,
    [property: JsonPropertyName("pinned")] CrdtVersion Pinned,
    [property: JsonPropertyName("note")] CrdtVersion Note,
    [property: JsonPropertyName("group_ref")] CrdtVersion GroupRef,
    [property: JsonPropertyName("sensitive")] CrdtVersion Sensitive)
{
    [JsonIgnore]
    public long MaxSeq => new[] { Content.Seq, Presence.Seq, Favorite.Seq, Pinned.Seq, Note.Seq, GroupRef.Seq, Sensitive.Seq }.Max();
}

public sealed record CrdtGroupVersions(
    [property: JsonPropertyName("content")] CrdtVersion Content,
    [property: JsonPropertyName("presence")] CrdtVersion Presence)
{
    [JsonIgnore]
    public long MaxSeq => Math.Max(Content.Seq, Presence.Seq);
}

// --- 明文快照载荷（payload_version = 3） ---

public sealed record SnapshotSourceApp(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("platform")] string Platform = "windows",
    [property: JsonPropertyName("icon_hash")] string? IconHash = null,
    [property: JsonPropertyName("accent_start")] string AccentStart = "#5B8DEF",
    [property: JsonPropertyName("accent_end")] string AccentEnd = "#3D6CE0");

public sealed record SnapshotBlobDescriptor(
    [property: JsonPropertyName("blob_id")] string BlobId,
    [property: JsonPropertyName("role")] string Role,
    [property: JsonPropertyName("optional")] bool Optional = false,
    [property: JsonPropertyName("plaintext_sha256")] string PlaintextSha256 = "",
    [property: JsonPropertyName("plaintext_bytes")] long PlaintextBytes = 0,
    [property: JsonPropertyName("ciphertext_bytes")] long CiphertextBytes = 0,
    [property: JsonPropertyName("chunk_size")] int ChunkSize = ProtocolV3Constants.BlobChunkBytes,
    [property: JsonPropertyName("chunk_count")] int ChunkCount = 1,
    [property: JsonPropertyName("is_zip")] bool IsZip = false,
    [property: JsonPropertyName("file_name")] string? FileName = null);

public sealed record SnapshotItemBody(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("sub_kind")] string? SubKind,
    [property: JsonPropertyName("group_id")] string? GroupId,
    [property: JsonPropertyName("source_app")] SnapshotSourceApp? SourceApp,
    [property: JsonPropertyName("content_device_id")] string ContentDeviceId,
    [property: JsonPropertyName("content_device_name")] string ContentDeviceName,
    [property: JsonPropertyName("updated_by_device_id")] string UpdatedByDeviceId,
    [property: JsonPropertyName("content")] string Content,
    [property: JsonPropertyName("search_text")] string? SearchText,
    [property: JsonPropertyName("rich_content")] string? RichContent,
    [property: JsonPropertyName("content_hash")] string ContentHash,
    [property: JsonPropertyName("summary")] string Summary,
    [property: JsonPropertyName("text_char_count")] int TextCharCount,
    [property: JsonPropertyName("file_types")] string? FileTypes,
    [property: JsonPropertyName("size_bytes")] long SizeBytes,
    [property: JsonPropertyName("width")] int? Width,
    [property: JsonPropertyName("height")] int? Height,
    [property: JsonPropertyName("use_count")] int UseCount,
    [property: JsonPropertyName("is_favorite")] bool IsFavorite,
    [property: JsonPropertyName("is_pinned")] bool IsPinned,
    [property: JsonPropertyName("is_sensitive")] bool IsSensitive,
    [property: JsonPropertyName("note")] string? Note,
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("meta_updated_at")] string MetaUpdatedAt);

public sealed record SnapshotGroupBody(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("icon")] string Icon,
    [property: JsonPropertyName("is_hidden")] bool IsHidden,
    [property: JsonPropertyName("sort_order")] int SortOrder,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt);

public sealed record ItemSnapshotPayload(
    [property: JsonPropertyName("payload_version")] int PayloadVersion,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("sync_key")] string SyncKey,
    [property: JsonPropertyName("is_present")] bool IsPresent,
    [property: JsonPropertyName("versions")] CrdtItemVersions Versions,
    [property: JsonPropertyName("item")] SnapshotItemBody? Item,
    [property: JsonPropertyName("blobs")] IReadOnlyList<SnapshotBlobDescriptor> Blobs);

public sealed record GroupSnapshotPayload(
    [property: JsonPropertyName("payload_version")] int PayloadVersion,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("sync_key")] string SyncKey,
    [property: JsonPropertyName("is_present")] bool IsPresent,
    [property: JsonPropertyName("versions")] CrdtGroupVersions Versions,
    [property: JsonPropertyName("group")] SnapshotGroupBody? Group);

public sealed record SnapshotSpaceBody(
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("updated_at")] string UpdatedAt);

public sealed record SpaceSnapshotPayload(
    [property: JsonPropertyName("payload_version")] int PayloadVersion,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("sync_key")] string SyncKey,
    [property: JsonPropertyName("is_present")] bool IsPresent,
    [property: JsonPropertyName("versions")] CrdtGroupVersions Versions,
    [property: JsonPropertyName("space")] SnapshotSpaceBody Space,
    [property: JsonPropertyName("blobs")] IReadOnlyList<SnapshotBlobDescriptor> Blobs);

public sealed record SignedMemberRecord(
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("key_epoch")] long KeyEpoch,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("device_name")] string DeviceName,
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("tls_spki_sha256")] string TlsSpkiSha256,
    [property: JsonPropertyName("approver_device_id")] string ApproverDeviceId,
    [property: JsonPropertyName("approver_spki_der")] string ApproverSpkiDer,
    [property: JsonPropertyName("signature")] string Signature,
    [property: JsonPropertyName("updated_at")] string UpdatedAt);

public sealed record MemberSnapshotPayload(
    [property: JsonPropertyName("payload_version")] int PayloadVersion,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("sync_key")] string SyncKey,
    [property: JsonPropertyName("is_present")] bool IsPresent,
    [property: JsonPropertyName("versions")] CrdtGroupVersions Versions,
    [property: JsonPropertyName("member")] SignedMemberRecord Member,
    [property: JsonPropertyName("blobs")] IReadOnlyList<SnapshotBlobDescriptor> Blobs);

public static class CrdtMerge
{
    public static (bool Value, CrdtVersion Ver) MergeBool(bool lVal, CrdtVersion lVer, bool rVal, CrdtVersion rVer)
    {
        var cmp = rVer.CompareTo(lVer);
        if (cmp > 0) return (rVal, rVer);
        if (cmp < 0) return (lVal, lVer);
        return (lVal || rVal, lVer);
    }

    public static (bool Present, CrdtVersion Ver) MergePresence(bool lPresent, CrdtVersion lVer, bool rPresent, CrdtVersion rVer)
    {
        var cmp = rVer.CompareTo(lVer);
        if (cmp > 0) return (rPresent, rVer);
        if (cmp < 0) return (lPresent, lVer);
        return (lPresent && rPresent, lVer);
    }

    public static (string? Value, CrdtVersion Ver) MergeOptionalString(string? lVal, CrdtVersion lVer, string? rVal, CrdtVersion rVer)
    {
        var cmp = rVer.CompareTo(lVer);
        if (cmp > 0) return (rVal, rVer);
        if (cmp < 0) return (lVal, lVer);
        if (lVal is null && rVal is null) return (null, lVer);
        if (lVal is not null && rVal is null) return (lVal, lVer);
        if (lVal is null && rVal is not null) return (rVal, rVer);
        return SyncCrypto.CompareUnsignedUtf8(lVal!, rVal!) < 0 ? (rVal, rVer) : (lVal, lVer);
    }

    public static ItemSnapshotPayload MergeItemSnapshots(ItemSnapshotPayload local, ItemSnapshotPayload remote)
    {
        var (present, presVer) = MergePresence(local.IsPresent, local.Versions.Presence, remote.IsPresent, remote.Versions.Presence);
        var (fav, favVer) = MergeBool(local.Item?.IsFavorite ?? false, local.Versions.Favorite, remote.Item?.IsFavorite ?? false, remote.Versions.Favorite);
        var (pin, pinVer) = MergeBool(local.Item?.IsPinned ?? false, local.Versions.Pinned, remote.Item?.IsPinned ?? false, remote.Versions.Pinned);
        var (note, noteVer) = MergeOptionalString(local.Item?.Note, local.Versions.Note, remote.Item?.Note, remote.Versions.Note);
        var (grp, grpVer) = MergeOptionalString(local.Item?.GroupId, local.Versions.GroupRef, remote.Item?.GroupId, remote.Versions.GroupRef);
        var (sens, sensVer) = MergeBool(local.Item?.IsSensitive ?? false, local.Versions.Sensitive, remote.Item?.IsSensitive ?? false, remote.Versions.Sensitive);
        var maxContentVer = remote.Versions.Content > local.Versions.Content ? remote.Versions.Content : local.Versions.Content;
        var versions = new CrdtItemVersions(maxContentVer, presVer, favVer, pinVer, noteVer, grpVer, sensVer);

        if (!present)
            return new ItemSnapshotPayload(3, "item", local.SyncKey, false, versions, null, []);

        var l = local.Item;
        var r = remote.Item;
        SnapshotItemBody? chosen = null;
        if (l is not null && r is null) chosen = l;
        else if (l is null && r is not null) chosen = r;
        else if (l is not null && r is not null)
        {
            SnapshotItemBody baseBody;
            if (l.Kind == "text" && r.Kind == "text")
            {
                var lRich = (l.SubKind is "html" or "rtf") && !string.IsNullOrEmpty(l.RichContent);
                var rRich = (r.SubKind is "html" or "rtf") && !string.IsNullOrEmpty(r.RichContent);
                if (lRich && !rRich) baseBody = l;
                else if (!lRich && rRich) baseBody = r;
                else if (remote.Versions.Content > local.Versions.Content) baseBody = r;
                else if (local.Versions.Content > remote.Versions.Content) baseBody = l;
                else
                {
                    var lKey = $"{l.SubKind ?? ""}|{l.RichContent ?? ""}";
                    var rKey = $"{r.SubKind ?? ""}|{r.RichContent ?? ""}";
                    baseBody = SyncCrypto.CompareUnsignedUtf8(lKey, rKey) < 0 ? r : l;
                }
            }
            else
            {
                baseBody = remote.Versions.Content > local.Versions.Content ? r : l;
            }

            var originFromLocal = l.CreatedAt != r.CreatedAt
                ? string.CompareOrdinal(l.CreatedAt, r.CreatedAt) < 0
                : SyncCrypto.CompareUnsignedUtf8(l.ContentDeviceId, r.ContentDeviceId) <= 0;
            var originSide = originFromLocal ? l : r;
            var fallbackApp = originFromLocal ? r.SourceApp : l.SourceApp;
            chosen = baseBody with
            {
                CreatedAt = string.CompareOrdinal(l.CreatedAt, r.CreatedAt) <= 0 ? l.CreatedAt : r.CreatedAt,
                UpdatedAt = string.CompareOrdinal(l.UpdatedAt, r.UpdatedAt) >= 0 ? l.UpdatedAt : r.UpdatedAt,
                MetaUpdatedAt = string.CompareOrdinal(l.MetaUpdatedAt, r.MetaUpdatedAt) >= 0 ? l.MetaUpdatedAt : r.MetaUpdatedAt,
                UseCount = Math.Max(l.UseCount, r.UseCount),
                ContentDeviceId = originSide.ContentDeviceId,
                ContentDeviceName = originSide.ContentDeviceName,
                Platform = originSide.Platform,
                SourceApp = originSide.SourceApp ?? fallbackApp,
            };
        }

        var finalBody = chosen is null ? null : chosen with
        {
            IsFavorite = fav,
            IsPinned = pin,
            Note = note,
            GroupId = grp,
            IsSensitive = sens,
        };

        var blobMap = new Dictionary<string, SnapshotBlobDescriptor>(StringComparer.Ordinal);
        foreach (var b in local.Blobs) blobMap[b.BlobId] = b;
        foreach (var b in remote.Blobs) blobMap.TryAdd(b.BlobId, b);

        return new ItemSnapshotPayload(
            3, "item", local.SyncKey, true, versions, finalBody,
            blobMap.Values.OrderBy(b => b.BlobId, StringComparer.Ordinal).ToArray());
    }
}

// --- 三元滑动拉取窗口状态机 ---

public sealed class SyncWindowCursor
{
    public long SyncedSeq { get; set; }
    public long WindowHigh { get; set; }
    public long? CatchupBefore { get; set; }

    public SyncWindowCursor(long syncedSeq = 0, long windowHigh = 0, long? catchupBefore = null)
    {
        SyncedSeq = syncedSeq;
        WindowHigh = windowHigh;
        CatchupBefore = catchupBefore;
    }

    /// <summary>对端序列号回退（如 Hub 换库/重建或 LAN 对端重装）时，将游标安全复位至 prunedThroughSeq 并由调用方立刻补拉全量存活记录。</summary>
    public bool RewindIfRegressed(long remoteLatestSeq, long prunedThroughSeq = 0)
    {
        if (SyncedSeq <= 0 || remoteLatestSeq >= SyncedSeq) return false;
        var baseline = Math.Max(0, Math.Min(prunedThroughSeq, remoteLatestSeq));
        SyncedSeq = baseline;
        WindowHigh = baseline;
        CatchupBefore = null;
        return true;
    }

    public bool ApplyPullResponse(long preWriteLatestSeq, long prunedThroughSeq, bool hasMore, long? nextBeforeSeq, long latestSeq = 0)
    {
        if (RewindIfRegressed(preWriteLatestSeq, prunedThroughSeq)) return true;
        if (prunedThroughSeq > SyncedSeq) SyncedSeq = prunedThroughSeq;
        if (CatchupBefore is null)
            WindowHigh = Math.Max(SyncedSeq, preWriteLatestSeq);
        else if (WindowHigh < SyncedSeq)
            WindowHigh = SyncedSeq;

        if (hasMore && nextBeforeSeq is { } nb && nb > SyncedSeq)
        {
            CatchupBefore = nb;
        }
        else
        {
            // 仅当 WindowHigh >= preWriteLatestSeq（无并发他端写入落在窗口外）时才可连同本次自推 latestSeq 一起推进，严禁跳号丢数据
            var targetSeq = WindowHigh >= preWriteLatestSeq ? Math.Max(WindowHigh, latestSeq) : WindowHigh;
            SyncedSeq = Math.Max(SyncedSeq, targetSeq);
            WindowHigh = SyncedSeq;
            CatchupBefore = null;
        }
        return false;
    }

    public bool ApplyWsInlineChange(long cursorFromSeq, long latestSeq, long prunedThroughSeq, long? maxInlineSeq)
    {
        if (RewindIfRegressed(latestSeq, prunedThroughSeq)) return true;
        if (prunedThroughSeq > SyncedSeq) return true;
        if (CatchupBefore is null && cursorFromSeq <= SyncedSeq && maxInlineSeq is { } max && max == latestSeq)
        {
            SyncedSeq = Math.Max(SyncedSeq, latestSeq);
            WindowHigh = SyncedSeq;
            return false;
        }
        return latestSeq > Math.Max(SyncedSeq, WindowHigh);
    }
}

// --- 两段纯函数卡片状态投影 ---

public enum CardSyncStatus { Idle, Queued, Metadata, Partial, Complete, Syncing, Error }
public enum CardSyncAction { None, Upload, Download, Retry }

public sealed record CardStatusInput(
    bool ChannelEnabled,
    bool IsEligible,
    bool HasOnlinePeer,
    string PrepState = "ready",
    string? PrepError = null,
    string Origin = "local",
    bool HasRequiredBlob = false,
    bool LocalAvailable = true,
    string LocalState = "managed",
    string CloudBlobPolicy = "auto",
    bool CloudBlobAvailable = false,
    bool PushedUpToDate = true,
    string ConfirmedContent = "none",
    bool AllOnlinePeersComplete = true,
    string? AnyPeerError = null,
    string? ActiveTransferDirection = null,
    double? ActiveTransferProgress = null);

public sealed record CardStatusOutput(CardSyncStatus Status, CardSyncAction Action, string Tooltip);

public static class CardStatusProjection
{
    public static CardStatusOutput ProjectLan(CardStatusInput input)
    {
        if (!input.ChannelEnabled || !input.IsEligible)
            return new(CardSyncStatus.Idle, CardSyncAction.None, input.ChannelEnabled ? "局域网：不参与同步" : "局域网：未开启");
        if (!string.IsNullOrEmpty(input.PrepError))
            return new(CardSyncStatus.Error, CardSyncAction.Retry, $"局域网：准备失败（{input.PrepError}），点击重试");
        if (input.ActiveTransferDirection is not null)
        {
            var pct = Math.Clamp((int)((input.ActiveTransferProgress ?? 0d) * 100d), 0, 100);
            return new(CardSyncStatus.Syncing, CardSyncAction.None,
                input.ActiveTransferDirection == "upload" ? $"局域网：正在发送 ({pct}%)" : $"局域网：正在接收 ({pct}%)");
        }
        if (input.Origin == "remote" && input.HasRequiredBlob && !input.LocalAvailable)
        {
            if (input.HasOnlinePeer && input.ConfirmedContent == "complete")
                return new(CardSyncStatus.Metadata, CardSyncAction.Download, "局域网：仅同步元数据，点击高速下载");
            if (!string.IsNullOrEmpty(input.AnyPeerError))
                return new(CardSyncStatus.Error, CardSyncAction.Retry, $"局域网：{input.AnyPeerError}（点击重试）");
            return new(CardSyncStatus.Idle, CardSyncAction.None, "局域网：来源设备暂不在线");
        }
        if (!input.HasOnlinePeer)
        {
            if (input.ConfirmedContent == "complete" && input.PushedUpToDate && (!input.HasRequiredBlob || input.LocalAvailable))
                return new(CardSyncStatus.Complete, CardSyncAction.None, "局域网：已同步到对端");
            if (input.ConfirmedContent == "metadata")
                return new(CardSyncStatus.Metadata, CardSyncAction.None, "局域网：已推送元数据（对端离线）");
            return new(CardSyncStatus.Idle, CardSyncAction.None, "局域网：暂无在线设备");
        }
        if (input.PrepState != "ready" || !input.PushedUpToDate)
        {
            if (!string.IsNullOrEmpty(input.AnyPeerError))
                return new(CardSyncStatus.Error, CardSyncAction.Retry, $"局域网：{input.AnyPeerError}（点击重试）");
            return new(CardSyncStatus.Queued, CardSyncAction.None, "局域网：排队同步中");
        }
        if (!input.HasRequiredBlob)
        {
            if (input.ConfirmedContent == "complete")
                return input.AllOnlinePeersComplete
                    ? new(CardSyncStatus.Complete, CardSyncAction.None, "局域网：已同步")
                    : new(CardSyncStatus.Partial, CardSyncAction.None, "局域网：部分设备已同步");
            return new(CardSyncStatus.Queued, CardSyncAction.None, "局域网：等待对端确认");
        }
        if (input.ConfirmedContent == "complete")
            return input.AllOnlinePeersComplete
                ? new(CardSyncStatus.Complete, CardSyncAction.None, "局域网：文件已就绪")
                : new(CardSyncStatus.Partial, CardSyncAction.None, "局域网：部分设备已获取文件");
        if (input.ConfirmedContent == "metadata")
            return new(CardSyncStatus.Metadata, CardSyncAction.None, "局域网：已送达卡片元数据，等待对端拉取文件");
        return new(CardSyncStatus.Queued, CardSyncAction.None, "局域网：等待同步");
    }

    public static CardStatusOutput ProjectHub(CardStatusInput input)
    {
        if (!input.ChannelEnabled || !input.IsEligible)
            return new(CardSyncStatus.Idle, CardSyncAction.None, input.ChannelEnabled ? "云端：不参与同步" : "云端：未开启");
        if (!string.IsNullOrEmpty(input.PrepError))
            return new(CardSyncStatus.Error, CardSyncAction.Retry, $"云端：准备失败（{input.PrepError}），点击重试");
        if (input.ActiveTransferDirection is not null)
        {
            var pct = Math.Clamp((int)((input.ActiveTransferProgress ?? 0d) * 100d), 0, 100);
            return new(CardSyncStatus.Syncing, CardSyncAction.None,
                input.ActiveTransferDirection == "upload" ? $"云端：正在上传 ({pct}%)" : $"云端：正在下载 ({pct}%)");
        }
        if (!string.IsNullOrEmpty(input.AnyPeerError) || input.CloudBlobPolicy == "blocked")
            return new(CardSyncStatus.Error, CardSyncAction.Retry, $"云端：{input.AnyPeerError ?? "文件不可用"}（点击重试）");
        if (input.Origin == "remote" && input.HasRequiredBlob && !input.LocalAvailable)
        {
            return input.CloudBlobAvailable
                ? new(CardSyncStatus.Complete, CardSyncAction.Download, "云端：文件已上传，点击下载")
                : new(CardSyncStatus.Idle, CardSyncAction.None, "云端：仅记录元数据，来源端未上传文件");
        }
        if (input.PrepState != "ready" || !input.PushedUpToDate)
            return new(CardSyncStatus.Queued, CardSyncAction.None, "云端：排队同步中");
        if (input.ConfirmedContent == "none")
            return new(CardSyncStatus.Idle, CardSyncAction.Upload, "云端：未上传到云端（点击手动上传）");
        if (!input.HasRequiredBlob)
            return input.ConfirmedContent == "complete"
                ? new(CardSyncStatus.Complete, CardSyncAction.None, "云端：已同步")
                : new(CardSyncStatus.Queued, CardSyncAction.None, "云端：等待确认");
        if (input.ConfirmedContent == "complete" && input.CloudBlobAvailable)
            return new(CardSyncStatus.Complete, CardSyncAction.None, "云端：文件已同步");
        if (input.CloudBlobPolicy is "defer" or "canceled")
            return new(CardSyncStatus.Metadata, CardSyncAction.Upload, "云端：已同步记录，点击手动上传大文件");
        if (input.CloudBlobPolicy is "requested" or "auto")
            return input.LocalAvailable
                ? new(CardSyncStatus.Queued, CardSyncAction.None, "云端：排队上传文件")
                : new(CardSyncStatus.Metadata, CardSyncAction.None, "云端：仅记录元数据");
        return new(CardSyncStatus.Metadata, CardSyncAction.Upload, "云端：已同步元数据，点击上传文件");
    }
}

// --- 零 Base64 二进制附带包编码器 ---

public static class SyncBundleCodec
{
    public static byte[] Encode(byte[] jsonBytes, IReadOnlyList<byte[]> blobs)
    {
        var total = 4 + jsonBytes.Length + blobs.Sum(b => b.Length);
        var buffer = new byte[total];
        BinaryPrimitives.WriteInt32BigEndian(buffer.AsSpan(0, 4), jsonBytes.Length);
        jsonBytes.CopyTo(buffer, 4);
        var offset = 4 + jsonBytes.Length;
        foreach (var b in blobs)
        {
            b.CopyTo(buffer, offset);
            offset += b.Length;
        }
        return buffer;
    }

    public static (byte[] Json, List<byte[]> Blobs) Decode(byte[] body, IReadOnlyList<int> blobSizes)
    {
        if (body.Length < 4) throw new InvalidDataException("invalid_bundle");
        var jsonLen = BinaryPrimitives.ReadInt32BigEndian(body.AsSpan(0, 4));
        if (jsonLen < 0 || 4 + jsonLen > body.Length) throw new InvalidDataException("invalid_bundle");
        var json = body.AsSpan(4, jsonLen).ToArray();
        var offset = 4 + jsonLen;
        var blobs = new List<byte[]>(blobSizes.Count);
        foreach (var sz in blobSizes)
        {
            if (sz < 0 || offset + sz > body.Length) throw new InvalidDataException("invalid_bundle");
            blobs.Add(body.AsSpan(offset, sz).ToArray());
            offset += sz;
        }
        return (json, blobs);
    }

    public static byte[] ExtractJsonPrefix(byte[] body)
    {
        if (body.Length < 4) throw new InvalidDataException("invalid_bundle");
        var jsonLen = BinaryPrimitives.ReadInt32BigEndian(body.AsSpan(0, 4));
        if (jsonLen < 0 || 4 + jsonLen > body.Length) throw new InvalidDataException("invalid_bundle");
        return body.AsSpan(4, jsonLen).ToArray();
    }
}

// --- Hub & LAN v3 Wire DTOs（与 Go Hub v3 / macOS / Android 100% 字节级对齐） ---

public sealed record SyncPullWindow(
    [property: JsonPropertyName("after_seq")] long AfterSeq = 0,
    [property: JsonPropertyName("before_seq")] long? BeforeSeq = null,
    [property: JsonPropertyName("limit")] int Limit = 100);

public sealed record HubSyncPushItem(
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("expected_hub_rev")] long ExpectedHubRev,
    [property: JsonPropertyName("deleted")] bool Deleted,
    [property: JsonPropertyName("protected")] bool Protected,
    [property: JsonPropertyName("blob_ids")] IReadOnlyList<string> BlobIds,
    [property: JsonPropertyName("required_blob_ids")] IReadOnlyList<string> RequiredBlobIds,
    [property: JsonPropertyName("envelope")] string Envelope,
    [property: JsonPropertyName("envelope_sha256")] string EnvelopeSha256,
    [property: JsonPropertyName("available_blob_ids")] IReadOnlyList<string>? AvailableBlobIds = null);

public sealed record HubRemovedPeerWire(
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("tls_spki_sha256")] string? TlsSpkiSha256,
    [property: JsonPropertyName("removed_at_ms")] long RemovedAtMs,
    [property: JsonPropertyName("restored_at_ms")] long? RestoredAtMs);

public sealed record HubSyncRequest(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("device_name")] string DeviceName,
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("app_version")] string AppVersion,
    [property: JsonPropertyName("tls_spki_sha256")] string TlsSpkiSha256,
    [property: JsonPropertyName("space_reset_generation")] long SpaceResetGeneration,
    [property: JsonPropertyName("push_items")] IReadOnlyList<HubSyncPushItem> PushItems,
    [property: JsonPropertyName("pull")] SyncPullWindow Pull,
    [property: JsonPropertyName("removed_devices")] IReadOnlyList<HubRemovedPeerWire> RemovedDevices);

public sealed record HubSyncAcceptedItem(
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("hub_rev")] long HubRev,
    [property: JsonPropertyName("seq")] long Seq,
    [property: JsonPropertyName("available_blob_ids")] IReadOnlyList<string>? AvailableBlobIds);

public sealed record HubSyncPulledItem(
    [property: JsonPropertyName("seq")] long Seq,
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("entity_kind")] string EntityKind,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("hub_rev")] long HubRev,
    [property: JsonPropertyName("deleted")] bool Deleted,
    [property: JsonPropertyName("protected")] bool Protected,
    [property: JsonPropertyName("blob_ids")] IReadOnlyList<string>? BlobIds,
    [property: JsonPropertyName("required_blob_ids")] IReadOnlyList<string>? RequiredBlobIds,
    [property: JsonPropertyName("available_blob_ids")] IReadOnlyList<string>? AvailableBlobIds,
    [property: JsonPropertyName("envelope")] string Envelope,
    [property: JsonPropertyName("envelope_sha256")] string EnvelopeSha256,
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null);

public sealed record HubSyncConflictItem(
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("current")] HubSyncPulledItem Current);

public sealed record HubSyncRejectedItem(
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("message")] string? Message);

public sealed record HubSyncResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("space_reset_generation")] long SpaceResetGeneration,
    [property: JsonPropertyName("reset_required")] bool ResetRequired,
    [property: JsonPropertyName("pre_write_latest_seq")] long PreWriteLatestSeq,
    [property: JsonPropertyName("latest_seq")] long LatestSeq,
    [property: JsonPropertyName("pruned_through_seq")] long PrunedThroughSeq,
    [property: JsonPropertyName("accepted")] IReadOnlyList<HubSyncAcceptedItem>? Accepted,
    [property: JsonPropertyName("conflicts")] IReadOnlyList<HubSyncConflictItem>? Conflicts,
    [property: JsonPropertyName("rejected")] IReadOnlyList<HubSyncRejectedItem>? Rejected,
    [property: JsonPropertyName("pull_items")] IReadOnlyList<HubSyncPulledItem>? PullItems,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_before_seq")] long? NextBeforeSeq,
    [property: JsonPropertyName("removed_devices")] IReadOnlyList<HubRemovedPeerWire>? RemovedDevices,
    [property: JsonPropertyName("latest_removed_at_ms")] long LatestRemovedAtMs = 0);

public sealed record HubHealthQuota(
    [property: JsonPropertyName("max_bytes")] long MaxBytes,
    [property: JsonPropertyName("max_items")] int MaxItems,
    [property: JsonPropertyName("retention_days")] int RetentionDays,
    [property: JsonPropertyName("blob_ttl_days")] int BlobTtlDays);

public sealed record HubHealthResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("envelope_version")] int EnvelopeVersion,
    [property: JsonPropertyName("server_time")] string ServerTime,
    [property: JsonPropertyName("quota")] HubHealthQuota? Quota,
    [property: JsonPropertyName("server_version")] string? ServerVersion = null,
    [property: JsonPropertyName("capabilities")] Dictionary<string, bool>? Capabilities = null);

public sealed record HubDeviceItem(
    [property: JsonPropertyName("device_id")] string DeviceId,
    [property: JsonPropertyName("device_name")] string DeviceName,
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("app_version")] string AppVersion,
    [property: JsonPropertyName("last_seen_at")] string LastSeenAt,
    [property: JsonPropertyName("online")] bool Online);

public sealed record HubSpaceStatus(
    [property: JsonPropertyName("space_id")] string? SpaceId,
    [property: JsonPropertyName("key_epoch")] long KeyEpoch,
    [property: JsonPropertyName("space_reset_generation")] long SpaceResetGeneration,
    [property: JsonPropertyName("latest_seq")] long LatestSeq,
    [property: JsonPropertyName("pruned_through_seq")] long PrunedThroughSeq,
    [property: JsonPropertyName("item_count")] int ItemCount,
    [property: JsonPropertyName("blob_count")] int BlobCount,
    [property: JsonPropertyName("used_bytes")] long UsedBytes,
    [property: JsonPropertyName("max_bytes")] long MaxBytes,
    [property: JsonPropertyName("max_items")] int MaxItems,
    [property: JsonPropertyName("retention_days")] int RetentionDays);

public sealed record HubDevicesResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("devices")] IReadOnlyList<HubDeviceItem>? Devices,
    [property: JsonPropertyName("hub_status")] HubSpaceStatus? HubStatus);

public sealed record HubRecordsResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("records")] IReadOnlyList<HubSyncPulledItem>? Records,
    [property: JsonPropertyName("total")] int Total,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_before_seq")] long? NextBeforeSeq,
    [property: JsonPropertyName("hub_status")] HubSpaceStatus? HubStatus);

public sealed record DecryptedCloudRecord(
    long Seq,
    string ItemKey,
    string SyncKey,
    string Kind,
    string? SubKind,
    string Summary,
    string Content,
    string ContentDeviceName,
    string Platform,
    string CreatedAt,
    long SizeBytes,
    bool IsSensitive,
    bool IsFavorite,
    bool IsPinned,
    string? Note,
    string? FileName,
    string? ImageBlobId,
    bool ImageBlobAvailable,
    string? ImagePlaintextSha256,
    int ImageChunkCount);

public sealed record CloudRecordsPage(
    IReadOnlyList<DecryptedCloudRecord> Records,
    int Total,
    bool HasMore,
    long? NextBeforeSeq,
    HubSpaceStatus HubStatus);

// --- LAN v3 Sync Wire DTOs（与 macOS / Android 100% 互通） ---

public sealed record LanSidecarBlobMeta(
    [property: JsonPropertyName("blob_id")] string BlobId,
    [property: JsonPropertyName("chunk_count")] int ChunkCount,
    [property: JsonPropertyName("ciphertext_bytes")] int CiphertextBytes,
    [property: JsonPropertyName("chunk_sha256")] string ChunkSha256);

public sealed record LanSyncAckItem(
    [property: JsonPropertyName("item_key")] string ItemKey,
    [property: JsonPropertyName("confirmed_content")] string ConfirmedContent);

public sealed record LanSyncRequest(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("sender_device_id")] string SenderDeviceId,
    [property: JsonPropertyName("sender_device_name")] string SenderDeviceName,
    [property: JsonPropertyName("sender_platform")] string SenderPlatform,
    [property: JsonPropertyName("sender_lan_port")] int SenderLanPort,
    [property: JsonPropertyName("items")] IReadOnlyList<HubSyncPushItem> Items,
    [property: JsonPropertyName("inline_blobs")] IReadOnlyList<LanSidecarBlobMeta> InlineBlobs,
    [property: JsonPropertyName("pull")] SyncPullWindow Pull,
    [property: JsonPropertyName("acks")] IReadOnlyList<LanSyncAckItem> Acks,
    [property: JsonPropertyName("removed_devices")] IReadOnlyList<HubRemovedPeerWire> RemovedDevices);

public sealed record LanSyncResponse(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("crypto_profile")] int CryptoProfile,
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("peer_device_id")] string PeerDeviceId,
    [property: JsonPropertyName("pre_write_latest_seq")] long PreWriteLatestSeq,
    [property: JsonPropertyName("latest_seq")] long LatestSeq,
    [property: JsonPropertyName("acks")] IReadOnlyList<LanSyncAckItem> Acks,
    [property: JsonPropertyName("pull_items")] IReadOnlyList<HubSyncPulledItem> PullItems,
    [property: JsonPropertyName("inline_blobs")] IReadOnlyList<LanSidecarBlobMeta> InlineBlobs,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_before_seq")] long? NextBeforeSeq,
    [property: JsonPropertyName("removed_devices")] IReadOnlyList<HubRemovedPeerWire> RemovedDevices,
    [property: JsonPropertyName("peer_device_name")] string? PeerDeviceName = null);

public sealed record LanAcksRequest(
    [property: JsonPropertyName("protocol_version")] int ProtocolVersion,
    [property: JsonPropertyName("space_id")] string SpaceId,
    [property: JsonPropertyName("key_epoch")] int KeyEpoch,
    [property: JsonPropertyName("acks")] IReadOnlyList<LanSyncAckItem> Acks);

public sealed record LiveTransferState(
    string TransferId,
    string SyncKey,
    string BlobId,
    string Direction,
    string SourceKind,
    string State,
    long PlaintextBytes,
    int DoneChunks,
    int TotalChunks,
    string? LastError = null,
    long BytesPerSecond = 0,
    long DoneBytes = -1,
    long UpdatedAtMs = 0)
{
    public double Progress => State == "completed"
        ? 1d
        : DoneBytes >= 0 && PlaintextBytes > 0
            ? Math.Clamp((double)DoneBytes / PlaintextBytes, 0d, 1d)
            : TotalChunks <= 0 ? 0d : Math.Clamp((double)DoneChunks / TotalChunks, 0d, 1d);

    public string? FormattedSpeed()
    {
        if (BytesPerSecond < 1024) return null;
        return BytesPerSecond >= 1_048_576
            ? $"{BytesPerSecond / 1_048_576.0:0.0} MB/s"
            : $"{BytesPerSecond / 1024.0:0} KB/s";
    }
}

public sealed record PeerRoute(string DeviceId, string Host, int Port, string SpkiPin, long AuthenticatedEpoch);

public sealed record ActivePeerDetail(string DeviceId, string DeviceName, string Platform, string SpkiPin, long AuthenticatedEpoch);

public sealed record HubConfiguration
{
    public Uri BaseUri { get; }
    public string Token { get; }
    public string? TlsSpkiPin { get; }

    public HubConfiguration(Uri baseUri, string token, string? tlsSpkiPin = null)
    {
        BaseUri = SecureEndpoint.RequireHttps(baseUri, nameof(baseUri));
        if (string.IsNullOrWhiteSpace(token)) throw new ArgumentException("hub_token_required", nameof(token));
        Token = token;
        var pin = string.IsNullOrWhiteSpace(tlsSpkiPin) ? null : tlsSpkiPin.Trim();
        if (pin is not null) DeviceCertificateStore.RequirePin(pin, nameof(tlsSpkiPin));
        TlsSpkiPin = pin;
    }
}

public static class SecureEndpoint
{
    public static Uri RequireHttps(Uri value, string name)
    {
        if (!value.IsAbsoluteUri || !string.Equals(value.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrEmpty(value.UserInfo) || !string.IsNullOrEmpty(value.Fragment))
            throw new ArgumentException("https_required", name);
        return value;
    }

    public static HttpClientHandler NoRedirectHandler() => new() { AllowAutoRedirect = false };

    public static HttpClientHandler CreateHubHandler(string? tlsSpkiPin)
    {
        var handler = NoRedirectHandler();
        var pin = string.IsNullOrWhiteSpace(tlsSpkiPin) ? null : tlsSpkiPin.Trim();
        if (pin is null) return handler;
        if (!DeviceCertificateStore.IsCanonicalPin(pin, out var expected))
            throw new ArgumentException("invalid_spki_pin", nameof(tlsSpkiPin));
        handler.ServerCertificateCustomValidationCallback = (_, cert, _, _) =>
        {
            if (cert is null) return false;
            try
            {
                byte[] spki;
                if (cert is System.Security.Cryptography.X509Certificates.X509Certificate2 cert2)
                    spki = cert2.PublicKey.ExportSubjectPublicKeyInfo();
                else
                {
                    using var copy = new System.Security.Cryptography.X509Certificates.X509Certificate2(cert);
                    spki = copy.PublicKey.ExportSubjectPublicKeyInfo();
                }
                var actual = System.Security.Cryptography.SHA256.HashData(spki);
                return System.Security.Cryptography.CryptographicOperations.FixedTimeEquals(actual, expected);
            }
            catch { return false; }
        };
        return handler;
    }
}
