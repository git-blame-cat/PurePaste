using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 同步入站合并、待推/待拉/纯 Blob 队列与 404 自愈操作。</summary>
public sealed partial class SyncStore
{
    public async Task<RemoteMergeOutcome?> MergeRemoteEnvelopeAsync(
        string entityKind,
        string itemKey,
        bool isDeleted,
        bool isProtected,
        byte[] envelope,
        string sourceTargetId,
        long remoteSeq,
        long? hubRev,
        ISet<string>? availableBlobs = null,
        long autoDownloadLimitBytes = 100L * 1024 * 1024,
        CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await CurrentKeysAsync(ct);
        if (keys is null) return null;
        var availableSet = availableBlobs ?? new HashSet<string>(StringComparer.Ordinal);
        var isHub = string.Equals(sourceTargetId, "hub", StringComparison.Ordinal);

        var (plain, _) = SyncCrypto.OpenEnvelope(envelope, keys.EncKey, f =>
            SyncCrypto.ItemSnapshotAadBytes(state.SpaceId, state.KeyEpoch, itemKey, entityKind, isDeleted, isProtected, f));
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        (RemoteMergeOutcome Outcome, bool NeedsReseal) result;
        if (entityKind == "member")
        {
            if (isDeleted || !isProtected) throw new InvalidDataException("invalid_member_flags");
            var remote = JsonSerializer.Deserialize<MemberSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_member_snapshot");
            if (!remote.IsPresent || remote.Member is null) throw new InvalidDataException("member_tombstone_forbidden");
            var expectedSyncKey = SyncCrypto.MemberSyncKey(state.SpaceId, remote.Member.DeviceId, remote.Member.ApproverDeviceId);
            if (!string.Equals(remote.SyncKey, expectedSyncKey, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("member_sync_key_mismatch");
            if (SyncCrypto.ItemKey(remote.SyncKey, keys.ItemKeySecret) != itemKey)
                throw new InvalidDataException("item_key_mismatch");
            await _database.WriteAsync(async (c, tx) =>
            {
                await PurePasteDatabase.ObserveLamportAsync(c, tx, remote.Versions.MaxSeq, now, ct);
                if (sourceTargetId == "hub" && hubRev is > 0)
                {
                    // 若本机持有同 sync_key 的成员背书（如撤销后恢复重签导致 Hub CAS 冲突），同步推进 hub_rev 避免死循环
                    await PurePasteDatabase.ExecAsync(c, tx,
                        "UPDATE sync_items SET hub_rev = MAX(hub_rev, $rev), updated_at = $now WHERE sync_key = $sk AND entity_kind = 'member'",
                        ct, ("$rev", hubRev.Value), ("$now", now), ("$sk", remote.SyncKey));
                }
            }, ct);
            var appliedPeer = await VerifyAndApplySignedMemberAsync(remote.Member, allowOverwriteDifferentPin: false, ct);
            return new RemoteMergeOutcome(remote.SyncKey, "member", appliedPeer is not null, appliedPeer is not null, true, null, false, NeedRepush: false);
        }
        else if (entityKind == "space")
        {
            if (isDeleted || !isProtected) throw new InvalidDataException("invalid_space_flags");
            var remote = JsonSerializer.Deserialize<SpaceSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_space_snapshot");
            if (!remote.IsPresent || remote.Space is null) throw new InvalidDataException("space_tombstone_forbidden");
            var normalizedSpaceId = state.SpaceId.ToLowerInvariant();
            if (!string.Equals(remote.Space.SpaceId, normalizedSpaceId, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("space_id_mismatch");
            if (!string.Equals(remote.SyncKey, SyncCrypto.SpaceSyncKey(normalizedSpaceId), StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("space_sync_key_mismatch");
            if (SyncCrypto.ItemKey(remote.SyncKey, keys.ItemKeySecret) != itemKey)
                throw new InvalidDataException("item_key_mismatch");
            var cleanName = (remote.Space.Name ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(cleanName) || cleanName.Length > 80)
                throw new InvalidDataException("invalid_space_name");

            result = await _database.WriteAsync(async (c, tx) =>
            {
                await PurePasteDatabase.ObserveLamportAsync(c, tx, remote.Versions.MaxSeq, now, ct);
                var old = await GetSyncItemTxAsync(c, tx, remote.SyncKey, ct);
                var currentName = await PurePasteDatabase.ScalarAsync<string>(c, tx, "SELECT space_name FROM sync_state WHERE singleton_id = 1", ct) ?? string.Empty;
                var localContentVer = new CrdtVersion(old?.ContentVerSeq ?? 0, old?.ContentVerDevice ?? "");
                var localPresenceVer = new CrdtVersion(old?.PresenceVerSeq ?? 0, old?.PresenceVerDevice ?? "");
                var cmp = remote.Versions.Content.CompareTo(localContentVer);
                var remoteWins = old is null || cmp > 0 || (cmp == 0 && SyncCrypto.CompareUnsignedUtf8(currentName, cleanName) <= 0);
                var finalContentVer = remote.Versions.Content >= localContentVer ? remote.Versions.Content : localContentVer;
                var finalPresenceVer = remote.Versions.Presence >= localPresenceVer ? remote.Versions.Presence : localPresenceVer;

                var nameChanged = remoteWins && !string.Equals(currentName, cleanName, StringComparison.Ordinal);
                if (nameChanged)
                {
                    await PurePasteDatabase.ExecAsync(c, tx,
                        "UPDATE sync_state SET space_name = $sname, updated_at = $now WHERE singleton_id = 1",
                        ct, ("$sname", cleanName), ("$now", now));
                }

                var remoteDiffers = old is not null && (!remoteWins || finalContentVer > remote.Versions.Content || finalPresenceVer > remote.Versions.Presence);
                var localChanged = old is null || nameChanged || finalContentVer > localContentVer || finalPresenceVer > localPresenceVer;
                var (nextSeq, needsReseal) = await ResolveMergeSeqTxAsync(c, tx, remote.SyncKey, old, state.KeyEpoch, localChanged, remoteDiffers, now, ct);
                await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                    remote.SyncKey, "space", normalizedSpaceId, itemKey, "remote", true, false, true,
                    finalContentVer.Seq, finalContentVer.DeviceId, finalPresenceVer.Seq, finalPresenceVer.DeviceId,
                    0, "", 0, "", 0, "", 0, "", 0, "", nextSeq, 0, nowMs, "ready", null, false, true, "defer", "managed", false, now)) with
                {
                    EntityKind = "space", ItemId = normalizedSpaceId, ItemKey = itemKey,
                    IsPresent = true, IsSensitive = false, IsProtected = true, SyncEligible = true,
                    ContentVerSeq = finalContentVer.Seq, ContentVerDevice = finalContentVer.DeviceId,
                    PresenceVerSeq = finalPresenceVer.Seq, PresenceVerDevice = finalPresenceVer.DeviceId,
                    LocalSeq = nextSeq, HubRev = isHub ? (hubRev ?? 0) : (old?.HubRev ?? 0), PayloadUpdatedAtMs = nowMs,
                    PrepState = needsReseal ? "pending_state" : "ready", PrepError = null, HistoryBackfill = false, UpdatedAt = now,
                }, ct);
                await RecordMergedPayloadAndTargetTxAsync(c, tx, remote.SyncKey, state.KeyEpoch, true, true, envelope, sourceTargetId, "complete", remoteDiffers, nextSeq, remoteSeq, now, ct);
                return (new RemoteMergeOutcome(remote.SyncKey, "space", nameChanged, nameChanged, true, null, false, NeedRepush: remoteDiffers), needsReseal);
            }, ct);
        }
        else if (entityKind == "group")
        {
            var remote = JsonSerializer.Deserialize<GroupSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_group_snapshot");
            if (SyncCrypto.ItemKey(remote.SyncKey, keys.ItemKeySecret) != itemKey)
                throw new InvalidDataException("item_key_mismatch");

            result = await _database.WriteAsync(async (c, tx) =>
            {
                await PurePasteDatabase.ObserveLamportAsync(c, tx, remote.Versions.MaxSeq, now, ct);
                var old = await GetSyncItemTxAsync(c, tx, remote.SyncKey, ct);
                var localGroup = await GetGroupTxAsync(c, tx, remote.SyncKey, ct);
                var localPresent = old?.IsPresent ?? (localGroup is not null);
                var (present, presVer) = CrdtMerge.MergePresence(
                    localPresent, new(old?.PresenceVerSeq ?? 0, old?.PresenceVerDevice ?? ""),
                    remote.IsPresent, remote.Versions.Presence);
                var localContentVer = new CrdtVersion(old?.ContentVerSeq ?? 0, old?.ContentVerDevice ?? "");
                var contentWins = remote.Versions.Content >= localContentVer;
                var finalContentVer = contentWins ? remote.Versions.Content : localContentVer;

                if (present && remote.Group is { } g && (localGroup is null || contentWins))
                {
                    await UpsertGroupTxAsync(c, tx, new GroupUpsertInput(g.Id, g.Name, g.Icon, g.IsHidden, g.SortOrder, g.CreatedAt, g.UpdatedAt), ct);
                }
                else if (!present)
                {
                    await PurePasteDatabase.ExecAsync(c, tx, "DELETE FROM clipboard_groups WHERE id = $id", ct, ("$id", remote.SyncKey));
                }

                // 区分“仅来源端落后”与“本地状态真实变化”：收到旧快照时不递增共享 local_seq，绝不误伤其他已同步通道
                var remoteDiffers = old is not null && (present != remote.IsPresent || presVer > remote.Versions.Presence || finalContentVer > remote.Versions.Content);
                var localChanged = old is null || present != localPresent || presVer > new CrdtVersion(old.PresenceVerSeq, old.PresenceVerDevice) || finalContentVer > localContentVer || (present && localGroup is null);
                var (nextSeq, needsReseal) = await ResolveMergeSeqTxAsync(c, tx, remote.SyncKey, old, state.KeyEpoch, localChanged, remoteDiffers, now, ct);
                await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                    remote.SyncKey, "group", null, itemKey, "remote", present, false, true,
                    finalContentVer.Seq, finalContentVer.DeviceId, presVer.Seq, presVer.DeviceId,
                    0, "", 0, "", 0, "", 0, "", 0, "", nextSeq, 0, nowMs, "ready", null, false, true, "defer", "managed", false, now)) with
                {
                    ItemId = present ? remote.SyncKey : null, ItemKey = itemKey,
                    IsPresent = present, IsProtected = true, SyncEligible = true,
                    ContentVerSeq = finalContentVer.Seq, ContentVerDevice = finalContentVer.DeviceId,
                    PresenceVerSeq = presVer.Seq, PresenceVerDevice = presVer.DeviceId,
                    LocalSeq = nextSeq, HubRev = isHub ? (hubRev ?? 0) : (old?.HubRev ?? 0), PayloadUpdatedAtMs = nowMs,
                    PrepState = needsReseal ? "pending_state" : "ready", PrepError = null, UpdatedAt = now,
                }, ct);
                await RecordMergedPayloadAndTargetTxAsync(c, tx, remote.SyncKey, state.KeyEpoch, present, true, envelope, sourceTargetId, "complete", remoteDiffers, nextSeq, remoteSeq, now, ct);
                return (new RemoteMergeOutcome(remote.SyncKey, "group", true, contentWins, present, null, false, NeedRepush: remoteDiffers), needsReseal);
            }, ct);
        }
        else
        {
            var remoteItem = JsonSerializer.Deserialize<ItemSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_item_snapshot");
            if (SyncCrypto.ItemKey(remoteItem.SyncKey, keys.ItemKeySecret) != itemKey)
                throw new InvalidDataException("item_key_mismatch");

            result = await _database.WriteAsync(async (c, tx) =>
            {
                await PurePasteDatabase.ObserveLamportAsync(c, tx, remoteItem.Versions.MaxSeq, now, ct);
                var oldSync = await GetSyncItemTxAsync(c, tx, remoteItem.SyncKey, ct);
                var oldRow = await GetItemBySyncKeyTxAsync(c, tx, remoteItem.SyncKey, ct);
                var oldBlobs = await BlobsForItemTxAsync(c, tx, remoteItem.SyncKey, ct);
                var localSnap = await BuildLocalSnapshotTxAsync(c, tx, remoteItem.SyncKey, oldSync, oldRow, oldBlobs, ct);
                // 自身转敏外发的远端墓碑回声自保护：禁止平局物理删除本机应保留的敏感卡片
                if (oldSync is { IsPresent: true, IsSensitive: true, SyncEligible: false }
                    && !remoteItem.IsPresent && localSnap is not null && remoteItem.Versions.Presence == localSnap.Versions.Presence)
                {
                    if (isHub && hubRev is { } hr)
                        await UpsertSyncItemTxAsync(c, tx, oldSync with { HubRev = hr, UpdatedAt = now }, ct);
                    var prevTarget = await GetTargetTxAsync(c, tx, remoteItem.SyncKey, sourceTargetId, ct);
                    await UpsertTargetTxAsync(c, tx, new SyncItemTargetRecord(
                        remoteItem.SyncKey, sourceTargetId, "complete",
                        Math.Max(prevTarget?.PushedLocalSeq ?? 0, oldSync.LocalSeq),
                        Math.Max(prevTarget?.RemoteSeq ?? 0, remoteSeq), false, null, 0, null, now), ct);
                    return (new RemoteMergeOutcome(remoteItem.SyncKey, "item", false, false, true, oldRow, false, NeedRepush: false), false);
                }

                var merged = localSnap is not null ? CrdtMerge.MergeItemSnapshots(localSnap, remoteItem) : remoteItem;
                var mergedBody = merged.Item;
                var primaryDesc = merged.IsPresent && mergedBody is not null ? merged.Blobs.FirstOrDefault(b => !b.Optional) : null;
                // 非文本快照 mergedBody.Content 恒为 ""，绝不可与本地路径比较，仅比较主 Blob 标识是否变更
                var contentChanged = merged.IsPresent && mergedBody is not null && (
                    oldRow is null
                    || (mergedBody.Kind == "text"
                        ? (oldRow.Content != mergedBody.Content || oldRow.RichContent != mergedBody.RichContent || oldRow.SubKind != mergedBody.SubKind)
                        : (oldBlobs.FirstOrDefault(b => !b.Optional)?.BlobId != primaryDesc?.BlobId)));

                ClipboardItemRow? finalRow = null;
                var primaryMissingLocal = false;
                var needsAutoBlobPull = false;

                if (merged.IsPresent && mergedBody is not null)
                {
                    if (mergedBody.SourceApp is { } app)
                        await UpsertAppTxAsync(c, tx, app.Id, app.Name, app.IconHash, app.AccentStart, app.AccentEnd, app.Platform, now, ct);

                    var existingPrimary = primaryDesc is null ? null : oldBlobs.FirstOrDefault(b => b.BlobId == primaryDesc.BlobId);
                    var localBlobReady = primaryDesc is null
                        || (existingPrimary?.LocalAvailable == true && !string.IsNullOrWhiteSpace(existingPrimary.LocalPath) && File.Exists(existingPrimary.LocalPath));
                    primaryMissingLocal = primaryDesc is not null && !localBlobReady;

                    // 仅当本次来源确实持有主 Blob 时才置 needs_blob_pull，避免 Hub 淘汰广播(available=[])复活下载循环
                    if (primaryMissingLocal && primaryDesc is not null && availableSet.Contains(primaryDesc.BlobId))
                    {
                        var autoPullAllowed = primaryDesc.Role == "image"
                            || (autoDownloadLimitBytes > 0 && primaryDesc.PlaintextBytes <= autoDownloadLimitBytes);
                        needsAutoBlobPull = autoPullAllowed || oldSync?.NeedsBlobPull == true;
                    }

                    var resolvedContent = mergedBody.Kind == "text"
                        ? mergedBody.Content
                        : mergedBody.Kind == "image"
                            ? (existingPrimary?.LocalPath is { } lp ? Path.GetRelativePath(_dataRoot, lp) : oldRow?.Content ?? Path.Combine("content", remoteItem.SyncKey + ".png"))
                            : (localBlobReady && oldRow is not null && !string.IsNullOrWhiteSpace(oldRow.Content)
                                ? oldRow.Content
                                : (!string.IsNullOrWhiteSpace(mergedBody.Content)
                                    ? mergedBody.Content
                                    : (oldRow?.Content ?? JsonSerializer.Serialize(new[] { primaryDesc?.FileName ?? mergedBody.Summary }))));

                    var nextRemoteState = primaryMissingLocal ? (oldRow?.RemoteFileState == "failed" ? "failed" : "available") : null;
                    finalRow = new ClipboardItemRow(
                        oldRow?.Id ?? Uuid7.NewString(), remoteItem.SyncKey,
                        mergedBody.Kind, mergedBody.SubKind, mergedBody.GroupId, mergedBody.SourceApp?.Id,
                        oldRow?.SourceRevision ?? Uuid7.NewString(),
                        mergedBody.ContentDeviceId, mergedBody.ContentDeviceName, mergedBody.UpdatedByDeviceId,
                        resolvedContent, mergedBody.RichContent, mergedBody.ContentHash, oldRow?.PerceptualHash,
                        mergedBody.Summary, mergedBody.TextCharCount, mergedBody.SearchText, mergedBody.FileTypes,
                        mergedBody.SizeBytes, mergedBody.Width, mergedBody.Height, oldRow?.ThumbnailFile,
                        mergedBody.UseCount, mergedBody.IsFavorite, mergedBody.IsPinned, mergedBody.IsSensitive,
                        mergedBody.Note, nextRemoteState,
                        mergedBody.Platform, mergedBody.CreatedAt, mergedBody.UpdatedAt, mergedBody.MetaUpdatedAt);
                    await UpsertItemTxAsync(c, tx, finalRow, ct);
                }
                else
                {
                    await PurePasteDatabase.ExecAsync(c, tx, "DELETE FROM clipboard_items WHERE sync_key = $sk", ct, ("$sk", remoteItem.SyncKey));
                    await PurePasteDatabase.ExecAsync(c, tx, "DELETE FROM sync_item_blobs WHERE sync_key = $sk", ct, ("$sk", remoteItem.SyncKey));
                    await PurePasteDatabase.PruneUnreferencedBlobsTxAsync(c, tx, ct);
                }

                var mergedDiffers = localSnap is not null && SnapshotNeedsRepush(merged, remoteItem);
                var localChanged = localSnap is null || SnapshotNeedsRepush(merged, localSnap);
                var (nextSeq, needsReseal) = await ResolveMergeSeqTxAsync(c, tx, remoteItem.SyncKey, oldSync, state.KeyEpoch, localChanged, mergedDiffers, now, ct);
                var isProt = merged.IsPresent && (mergedBody?.IsFavorite == true || mergedBody?.IsPinned == true);
                await UpsertSyncItemTxAsync(c, tx, new SyncItemRecord(
                    remoteItem.SyncKey, "item", finalRow?.Id, itemKey,
                    oldSync?.Origin ?? "remote", merged.IsPresent, mergedBody?.IsSensitive ?? false, isProt,
                    merged.Versions.Content.Seq, merged.Versions.Content.DeviceId,
                    merged.Versions.Presence.Seq, merged.Versions.Presence.DeviceId,
                    merged.Versions.Favorite.Seq, merged.Versions.Favorite.DeviceId,
                    merged.Versions.Pinned.Seq, merged.Versions.Pinned.DeviceId,
                    merged.Versions.Note.Seq, merged.Versions.Note.DeviceId,
                    merged.Versions.GroupRef.Seq, merged.Versions.GroupRef.DeviceId,
                    merged.Versions.Sensitive.Seq, merged.Versions.Sensitive.DeviceId,
                    nextSeq, isHub ? (hubRev ?? 0) : (oldSync?.HubRev ?? 0), nowMs,
                    needsReseal ? "pending_state" : "ready", null, false, oldSync?.SyncEligible ?? true,
                    oldSync?.CloudBlobPolicy ?? "defer", (!merged.IsPresent || !primaryMissingLocal) ? "managed" : "metadata",
                    (!merged.IsPresent || !primaryMissingLocal) ? false : ((oldSync?.NeedsBlobPull == true) || needsAutoBlobPull), now), ct);

                if (merged.IsPresent && mergedBody is not null)
                {
                    foreach (var desc in merged.Blobs)
                    {
                        var prev = oldBlobs.FirstOrDefault(b => b.BlobId == desc.BlobId);
                        var localPath = prev?.LocalPath;
                        var localAvailable = prev?.LocalAvailable == true;
                        // 跨条目复用本机已缓存的应用图标（source_icon）
                        if (!localAvailable && desc.Role == "source_icon")
                        {
                            var iconPath = Path.Combine(_dataRoot, "app-icons", desc.PlaintextSha256.ToLowerInvariant() + ".png");
                            if (File.Exists(iconPath)) { localPath = iconPath; localAvailable = true; }
                        }
                        // 仅 Hub 权威来源允许覆盖 cloud_available（支持 1→0 淘汰降级）；LAN 绝不写 cloud_available
                        var inCloud = isHub ? availableSet.Contains(desc.BlobId) : (prev?.CloudAvailable == true);
                        await UpsertBlobTxAsync(c, tx, new SyncItemBlobRecord(
                            remoteItem.SyncKey, desc.BlobId, desc.Role, desc.Optional, desc.PlaintextSha256,
                            prev?.ChunkHashesJson ?? "[]", desc.PlaintextBytes, desc.CiphertextBytes,
                            desc.ChunkSize, desc.ChunkCount, desc.IsZip, desc.FileName,
                            localPath, inCloud, localAvailable, now), authoritativeCloud: isHub, ct);
                    }
                }

                var reqBlobs = merged.Blobs.Where(b => !b.Optional).ToArray();
                var confirmed = !merged.IsPresent || reqBlobs.Length == 0 || reqBlobs.All(b => availableSet.Contains(b.BlobId)) ? "complete" : "metadata";
                await RecordMergedPayloadAndTargetTxAsync(c, tx, remoteItem.SyncKey, state.KeyEpoch, merged.IsPresent, isProt, envelope, sourceTargetId, confirmed, mergedDiffers, nextSeq, remoteSeq, now, ct);
                return (new RemoteMergeOutcome(remoteItem.SyncKey, "item", true, contentChanged, merged.IsPresent, finalRow, needsAutoBlobPull, NeedRepush: mergedDiffers), needsReseal);
            }, ct);
        }

        if (result.NeedsReseal) await SealPendingItemsAsync(4, ct);
        return result.Outcome;
    }

    private static async Task<(long NextSeq, bool NeedsReseal)> ResolveMergeSeqTxAsync(
        SqliteConnection c, SqliteTransaction tx, string syncKey, SyncItemRecord? old, long keyEpoch,
        bool localChanged, bool remoteDiffers, string now, CancellationToken ct)
    {
        var canReuseSealedLocal = !localChanged && old is not null && old.PrepState == "ready" && old.LocalSeq > 0
            && await PurePasteDatabase.ScalarAsync<long?>(c, tx,
                "SELECT 1 FROM sync_item_payloads WHERE sync_key = $sk AND key_epoch = $ep LIMIT 1",
                ct, ("$sk", syncKey), ("$ep", keyEpoch)) is not null;
        var needsReseal = remoteDiffers && !canReuseSealedLocal;
        var nextSeq = needsReseal || old is null ? await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct) : old.LocalSeq;
        return (nextSeq, needsReseal);
    }

    private static async Task RecordMergedPayloadAndTargetTxAsync(
        SqliteConnection c, SqliteTransaction tx, string syncKey, long keyEpoch, bool isPresent, bool isProtected,
        byte[] envelope, string sourceTargetId, string confirmedContent, bool remoteDiffers, long nextSeq, long remoteSeq,
        string now, CancellationToken ct)
    {
        if (!remoteDiffers)
            await UpsertPayloadTxAsync(c, tx, new SyncItemPayloadRecord(syncKey, keyEpoch, !isPresent, isProtected, envelope, SyncCrypto.Sha256Hex(envelope), now), ct);
        var oldTarget = await GetTargetTxAsync(c, tx, syncKey, sourceTargetId, ct);
        await UpsertTargetTxAsync(c, tx, new SyncItemTargetRecord(
            syncKey, sourceTargetId, confirmedContent,
            remoteDiffers ? 0 : nextSeq,
            Math.Max(oldTarget?.RemoteSeq ?? 0, remoteSeq), false, null, 0, null, now), ct);
    }

    public async Task RequestManualSyncAsync(string syncKey, string channel, CancellationToken ct = default)
    {
        var needsReseal = false;
        await _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var si = await GetSyncItemTxAsync(c, tx, syncKey, ct);
            // 尚未完成内容哈希的草稿或未定稿失败草稿不可手动触发推送
            if (si is null || si.PrepState == "pending_content"
                || (si.PrepState == "failed" && string.IsNullOrEmpty(si.ItemKey)))
                return;
            // 单通道正交隔离：不推进共享 local_seq，避免手动操作一侧通道把另一侧绿标打灰
            needsReseal = si.PrepState == "failed" || !si.SyncEligible;
            var effectiveSeq = si.LocalSeq > 0 ? si.LocalSeq : await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
            var nextPrepState = needsReseal ? "pending_state" : si.PrepState;
            var updatedSi = si with
            {
                LocalSeq = effectiveSeq,
                SyncEligible = true,
                CloudBlobPolicy = channel == "hub" ? "requested" : si.CloudBlobPolicy,
                PrepError = null,
                PrepState = nextPrepState,
                UpdatedAt = now,
            };
            await UpsertSyncItemTxAsync(c, tx, updatedSi, ct);

            if (channel == "hub")
            {
                var oldT = await GetTargetTxAsync(c, tx, syncKey, "hub", ct);
                var needMetadataRepush = needsReseal || oldT is null || oldT.ConfirmedContent == "none" || !string.IsNullOrEmpty(oldT.LastError);
                await UpsertTargetTxAsync(c, tx, (oldT ?? new SyncItemTargetRecord(syncKey, "hub", "none", 0, 0, false, null, 0, null, now)) with
                {
                    PushedLocalSeq = needMetadataRepush ? 0 : oldT!.PushedLocalSeq,
                    LastError = null,
                    NextRetryAt = null,
                    UpdatedAt = now,
                }, ct);
            }
            else
            {
                foreach (var p in await GetActivePeersTxAsync(c, tx, ct))
                {
                    var tid = "peer:" + p.DeviceId;
                    var oldT = await GetTargetTxAsync(c, tx, syncKey, tid, ct);
                    await UpsertTargetTxAsync(c, tx, (oldT ?? new SyncItemTargetRecord(syncKey, tid, "none", 0, 0, false, null, 0, null, now)) with
                    {
                        PushedLocalSeq = 0, LastError = null, NextRetryAt = null, UpdatedAt = now,
                    }, ct);
                }
            }
        }, ct);
        if (needsReseal) await SealPendingItemsAsync(4, ct);
    }

    public Task<IReadOnlyList<SyncItemRecord>> ItemsToPushAsync(string targetId, long keyEpoch, bool allowSensitive, int limit = 100, CancellationToken ct = default, bool includeMembers = false) =>
        _database.ReadAsync<IReadOnlyList<SyncItemRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null, $"""
            SELECT {AliasedSyncItemSelectColumns}
            FROM sync_items si
            JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
            LEFT JOIN sync_item_targets t ON t.sync_key = si.sync_key AND t.target_id = $tid
            WHERE si.prep_state = 'ready'
              AND sp.key_epoch = $epoch
              AND ($incMembers = 1 OR si.entity_kind <> 'member')
              AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
              AND ($allowSens = 1 OR si.is_sensitive = 0 OR si.is_present = 0 OR sp.sealed_deleted = 1)
              AND (t.pushed_local_seq IS NULL OR t.pushed_local_seq < si.local_seq)
              AND (t.next_retry_at IS NULL OR t.next_retry_at <= $now)
            ORDER BY si.history_backfill ASC, si.local_seq ASC
            LIMIT $lim
            """, r => ReadSyncItem(r), ct,
            ("$tid", targetId), ("$epoch", keyEpoch), ("$incMembers", includeMembers ? 1 : 0),
            ("$allowSens", allowSensitive ? 1 : 0), ("$now", Rfc3339Milliseconds.Now()), ("$lim", limit)), ct);

    public Task<IReadOnlyList<SyncItemRecord>> ItemsForPeerPullAsync(long keyEpoch, long sinceSeq, long? beforeSeq, bool allowSensitive, int limit = 100, CancellationToken ct = default, bool includeMembers = false) =>
        _database.ReadAsync<IReadOnlyList<SyncItemRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null, $"""
            SELECT {AliasedSyncItemSelectColumns}
            FROM sync_items si
            JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
            WHERE si.prep_state = 'ready'
              AND sp.key_epoch = $epoch
              AND ($incMembers = 1 OR si.entity_kind <> 'member')
              AND si.local_seq > $since
              AND ($before IS NULL OR si.local_seq < $before)
              AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
              AND ($allowSens = 1 OR si.is_sensitive = 0 OR si.is_present = 0 OR sp.sealed_deleted = 1)
            ORDER BY si.local_seq DESC
            LIMIT $lim
            """, r => ReadSyncItem(r), ct,
            ("$epoch", keyEpoch), ("$incMembers", includeMembers ? 1 : 0),
            ("$since", sinceSeq), ("$before", beforeSeq), ("$allowSens", allowSensitive ? 1 : 0), ("$lim", limit)), ct);

    /// <summary>纯 Blob 上传队列：按去重后的物理 sync_blobs 筛选待上传分块，不受最近 N 条记录上限遮蔽。</summary>
    public Task<IReadOnlyList<(SyncItemRecord Item, SyncItemBlobRecord Blob)>> PendingHubBlobUploadsAsync(
        bool allowSensitive, long autoUploadLimitBytes, int limit = 64, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<(SyncItemRecord, SyncItemBlobRecord)>>(async c => await PurePasteDatabase.QueryListAsync(c, null, $"""
            SELECT {AliasedSyncItemSelectColumns}, {AliasedBlobSelectColumns}
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            JOIN sync_items si ON si.sync_key = b.sync_key
            WHERE si.entity_kind = 'item'
              AND si.is_present = 1
              AND si.prep_state = 'ready'
              AND si.sync_eligible = 1
              AND ($allowSens = 1 OR si.is_sensitive = 0)
              AND b.local_available = 1
              AND sb.cloud_available = 0
              AND b.local_path IS NOT NULL
              AND (
                si.cloud_blob_policy = 'requested'
                OR b.optional = 1
                OR (b.role = 'image' AND sb.plaintext_bytes <= $inlineLimit)
                OR (si.cloud_blob_policy = 'auto' AND $autoLimit > 0 AND sb.plaintext_bytes <= $autoLimit)
              )
            GROUP BY b.blob_id
            ORDER BY CASE WHEN si.cloud_blob_policy = 'requested' THEN 0 ELSE 1 END ASC, si.local_seq DESC
            LIMIT $lim
            """, r => (ReadSyncItem(r, 0), ReadBlob(r, 33)), ct,
            ("$allowSens", allowSensitive ? 1 : 0), ("$inlineLimit", ProtocolV3Constants.InlineBlobLimitBytes),
            ("$autoLimit", autoUploadLimitBytes), ("$lim", limit)), ct);

    public Task<IReadOnlyList<SyncItemRecord>> ItemsNeedingBlobPullAsync(int limit = 32, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncItemRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null,
            $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE is_present = 1 AND needs_blob_pull = 1 ORDER BY updated_at DESC LIMIT $lim",
            r => ReadSyncItem(r), ct, ("$lim", limit)), ct);

    /// <summary>独立可选来源图标补齐队列（按 blob_id 去重，零权限修改主条目状态）。</summary>
    public Task<IReadOnlyList<SyncItemBlobRecord>> PendingOptionalIconDownloadsAsync(int limit = 8, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncItemBlobRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null, $"""
            SELECT {AliasedBlobSelectColumns}
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            JOIN sync_items si ON si.sync_key = b.sync_key
            WHERE si.is_present = 1 AND b.optional = 1 AND b.local_available = 0
            GROUP BY b.blob_id
            ORDER BY sb.updated_at DESC
            LIMIT $lim
            """, r => ReadBlob(r), ct, ("$lim", limit)), ct);

    public Task<IReadOnlySet<string>> CompleteTargetIdsAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlySet<string>>(async c =>
        {
            var ids = await PurePasteDatabase.QueryListAsync(c, null,
                "SELECT target_id FROM sync_item_targets WHERE sync_key = $sk AND confirmed_content = 'complete'",
                r => r.GetString(0), ct, ("$sk", syncKey));
            return new HashSet<string>(ids, StringComparer.OrdinalIgnoreCase);
        }, ct);

    /// <summary>Hub/LAN Blob 404 原子自愈：可选图标绝不降级主条目；必选主 Blob 降级源并在无其他在线完整来源时关闭重试循环。</summary>
    public Task HandleBlobNotFoundAsync(
        string syncKey, string blobId, string sourceTargetId, bool isOptional, IReadOnlySet<string> onlinePeerIds, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            if (sourceTargetId == "hub")
            {
                await PurePasteDatabase.ExecAsync(c, tx,
                    "UPDATE sync_blobs SET cloud_available = 0, updated_at = $now WHERE blob_id = $bid",
                    ct, ("$now", now), ("$bid", blobId));
                await DowngradeCloudEvictedBlobTxAsync(c, tx, blobId, now, ct);
            }
            if (isOptional) return;

            var target = await GetTargetTxAsync(c, tx, syncKey, sourceTargetId, ct);
            if (target is not null && target.ConfirmedContent == "complete")
            {
                await UpsertTargetTxAsync(c, tx, target with
                {
                    ConfirmedContent = "metadata",
                    LastError = sourceTargetId == "hub" ? "hub_blob_not_found" : "lan_blob_not_found",
                    UpdatedAt = now
                }, ct);
            }

            // 检查是否还有 Hub（仍 cloud_available=1）或其他在线 LAN 对端完整持有该条目
            var otherTargets = await PurePasteDatabase.QueryListAsync(c, tx,
                "SELECT target_id FROM sync_item_targets WHERE sync_key = $sk AND target_id <> $exclude AND confirmed_content = 'complete'",
                r => r.GetString(0), ct, ("$sk", syncKey), ("$exclude", sourceTargetId));

            var hasOtherAvailable = false;
            foreach (var tid in otherTargets)
            {
                if (tid == "hub" && await IsBlobCloudAvailableTxAsync(c, tx, blobId, ct))
                {
                    hasOtherAvailable = true;
                    break;
                }
                if (tid.StartsWith("peer:", StringComparison.Ordinal) && onlinePeerIds.Contains(tid["peer:".Length..]))
                {
                    hasOtherAvailable = true;
                    break;
                }
            }

            if (!hasOtherAvailable)
            {
                await PurePasteDatabase.ExecAsync(c, tx, "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk", ct, ("$now", now), ("$sk", syncKey));
                await PurePasteDatabase.ExecAsync(c, tx, "UPDATE clipboard_items SET remote_file_state = 'failed' WHERE sync_key = $sk AND remote_file_state IS NOT NULL", ct, ("$sk", syncKey));
            }
        }, ct);

    public Task<bool> HasEverSyncedAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(async c => await PurePasteDatabase.ScalarAsync<long>(c, null, """
            SELECT EXISTS(
              SELECT 1 FROM sync_item_targets
              WHERE sync_key = $sk AND (confirmed_content <> 'none' OR pushed_local_seq > 0)
            ) OR EXISTS(
              SELECT 1 FROM sync_items
              WHERE sync_key = $sk AND (hub_rev > 0 OR origin = 'remote')
            )
            """, ct, ("$sk", syncKey)) > 0, ct);

    public Task<SyncItemRecord?> GetSyncItemAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetSyncItemTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemRecord?> GetSyncItemByItemKeyAsync(string itemKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null,
            $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE item_key = $ik LIMIT 1",
            r => ReadSyncItem(r), ct, ("$ik", itemKey)), ct);

    public Task<IReadOnlyList<SyncItemBlobRecord>> BlobsByBlobIdAsync(string blobId, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncItemBlobRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null, $"""
            SELECT {AliasedBlobSelectColumns}
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            WHERE b.blob_id = $bid
            """, r => ReadBlob(r), ct, ("$bid", blobId)), ct);

    public Task<ClipboardItemRow?> GetItemBySyncKeyAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetItemBySyncKeyTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemPayloadRecord?> GetPayloadAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null,
            "SELECT sync_key, key_epoch, sealed_deleted, sealed_protected, envelope, envelope_sha256, updated_at FROM sync_item_payloads WHERE sync_key = $sk LIMIT 1",
            r => new SyncItemPayloadRecord(r.GetString(0), r.GetInt64(1), r.GetBoolean(2), r.GetBoolean(3), (byte[])r[4], r.GetString(5), r.GetString(6)),
            ct, ("$sk", syncKey)), ct);

    public Task<IReadOnlyList<SyncItemBlobRecord>> BlobsForItemAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => BlobsForItemTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemBlobRecord?> FindLocalBlobAsync(string blobId, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null, $"""
            SELECT {AliasedBlobSelectColumns}
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            WHERE b.blob_id = $bid AND b.local_available = 1 AND b.local_path IS NOT NULL
            LIMIT 1
            """, r => ReadBlob(r), ct, ("$bid", blobId)), ct);

    public Task SetBlobCloudAvailableAsync(string blobId, bool available, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var wasCloudAvailable = !available && await IsBlobCloudAvailableTxAsync(c, tx, blobId, ct);
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE sync_blobs SET cloud_available = $avail, updated_at = $now WHERE blob_id = $bid",
                ct, ("$avail", available ? 1 : 0), ("$now", now), ("$bid", blobId));
            if (wasCloudAvailable)
                await DowngradeCloudEvictedBlobTxAsync(c, tx, blobId, now, ct);
        }, ct);

    internal static Task DowngradeCloudEvictedBlobTxAsync(SqliteConnection c, SqliteTransaction tx, string blobId, string now, CancellationToken ct) =>
        PurePasteDatabase.ExecAsync(c, tx, """
            UPDATE sync_items SET cloud_blob_policy = 'defer', updated_at = $now
            WHERE cloud_blob_policy IN ('auto', 'requested')
              AND sync_key IN (SELECT sync_key FROM sync_item_blobs WHERE blob_id = $bid AND optional = 0)
            """, ct, ("$now", now), ("$bid", blobId));

    public Task SetBlobLocalAvailableAsync(string syncKey, string blobId, string localPath, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_item_blobs SET local_available = 1, local_path = $p, updated_at = $now WHERE sync_key = $sk AND blob_id = $bid",
            ct, ("$p", localPath), ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey), ("$bid", blobId)), ct);

    /// <summary>惰性将磁盘已缺失的本地 Blob 降级为 local_available=0（仅更新 sync_item_blobs，不污染本机卡片状态）。</summary>
    public Task MarkBlobsLocalUnavailableAsync(IReadOnlyList<(string SyncKey, string BlobId)> pairs, CancellationToken ct = default)
    {
        if (pairs.Count == 0) return Task.CompletedTask;
        return _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            foreach (var (syncKey, blobId) in pairs)
            {
                await PurePasteDatabase.ExecAsync(c, tx,
                    "UPDATE sync_item_blobs SET local_available = 0, updated_at = $now WHERE sync_key = $sk AND blob_id = $bid AND local_available = 1",
                    ct, ("$now", now), ("$sk", syncKey), ("$bid", blobId));
            }
        }, ct);
    }

    /// <summary>外置保存大文件落盘标记（单文件保持 local_available=1，多文件 ZIP 解包后置 0 避免误当原归档 seek）。</summary>
    public Task SetBlobExternalReadyAsync(string syncKey, string blobId, string localPath, bool localAvailable, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_item_blobs SET local_available = $la, local_path = $p, updated_at = $now WHERE sync_key = $sk AND blob_id = $bid",
            ct, ("$la", localAvailable ? 1 : 0), ("$p", localPath), ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey), ("$bid", blobId)), ct);

    /// <summary>外置文件被用户在资源管理器删除后自动降级为 external_missing 并恢复可重新下载态。</summary>
    public Task MarkExternalFileMissingAsync(string syncKey, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE sync_items SET local_state = 'external_missing', needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk",
                ct, ("$now", now), ("$sk", syncKey));
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE sync_item_blobs SET local_available = 0, updated_at = $now WHERE sync_key = $sk AND optional = 0",
                ct, ("$now", now), ("$sk", syncKey));
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE clipboard_items SET remote_file_state = 'available' WHERE sync_key = $sk",
                ct, ("$sk", syncKey));
        }, ct);

    /// <summary>可选共享 Blob（如 source_icon）下载完成后批量回填全部引用该 blob_id 的条目。</summary>
    public Task SetOptionalBlobLocalAvailableAsync(string blobId, string localPath, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_item_blobs SET local_available = 1, local_path = $p, updated_at = $now WHERE blob_id = $bid AND optional = 1",
            ct, ("$p", localPath), ("$now", Rfc3339Milliseconds.Now()), ("$bid", blobId)), ct);

    /// <summary>永久性错误（如 Hub 4xx）隔离至 prep_state='failed'，退出自动推队列且绝不阻塞其余条目。</summary>
    public Task MarkPrepFailedAsync(string syncKey, string error, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) =>
        {
            var trimmed = string.IsNullOrWhiteSpace(error) ? "prep_failed" : error.Trim();
            return PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE sync_items SET prep_state = 'failed', prep_error = $err, updated_at = $now WHERE sync_key = $sk",
                ct, ("$err", trimmed[..Math.Min(200, trimmed.Length)]), ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey));
        }, ct);

    /// <summary>标记远端文件待拉取，但绝不将瞬态 downloading 持久化进 clipboard_items.remote_file_state。</summary>
    public Task MarkNeedsBlobPullAsync(string syncKey, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE clipboard_items SET remote_file_state = 'available' WHERE sync_key = $sk AND remote_file_state IS NOT NULL",
                ct, ("$sk", syncKey));
            await PurePasteDatabase.ExecAsync(c, tx,
                "UPDATE sync_items SET needs_blob_pull = 1, updated_at = $now WHERE sync_key = $sk",
                ct, ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey));
        }, ct);

    /// <summary>用户主动取消下载时清除待拉取标志，防止后台自动循环立刻复活已取消的下载。</summary>
    public Task ClearNeedsBlobPullAsync(string syncKey, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk",
            ct, ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey)), ct);

    public Task UpdateRemoteFileStateAsync(string syncKey, string? remoteState, string? readyContentPath = null, string localState = "managed", CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            // 禁止将 downloading 持久化落库；仅允许 NULL / 'available' / 'failed'
            var persistedState = remoteState == "downloading" ? "available" : remoteState;
            if (readyContentPath is not null)
                await PurePasteDatabase.ExecAsync(c, tx, "UPDATE clipboard_items SET content = $content, remote_file_state = NULL WHERE sync_key = $sk", ct, ("$content", readyContentPath), ("$sk", syncKey));
            else
                await PurePasteDatabase.ExecAsync(c, tx, "UPDATE clipboard_items SET remote_file_state = $st WHERE sync_key = $sk", ct, ("$st", persistedState), ("$sk", syncKey));

            if (persistedState is null)
            {
                await PurePasteDatabase.ExecAsync(c, tx,
                    "UPDATE sync_items SET needs_blob_pull = 0, local_state = $ls, updated_at = $now WHERE sync_key = $sk",
                    ct, ("$ls", localState), ("$now", now), ("$sk", syncKey));
            }
            else if (remoteState == "downloading")
            {
                await PurePasteDatabase.ExecAsync(c, tx,
                    "UPDATE sync_items SET needs_blob_pull = 1, updated_at = $now WHERE sync_key = $sk",
                    ct, ("$now", now), ("$sk", syncKey));
            }
            else if (persistedState == "failed")
            {
                await PurePasteDatabase.ExecAsync(c, tx,
                    "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk",
                    ct, ("$now", now), ("$sk", syncKey));
            }
        }, ct);

    public Task<SyncTargetCursorRecord?> GetCursorAsync(string targetId, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null,
            "SELECT target_id, synced_seq, window_high, catchup_before, updated_at FROM sync_target_cursors WHERE target_id = $tid LIMIT 1",
            r => new SyncTargetCursorRecord(r.GetString(0), r.GetInt64(1), r.GetInt64(2), PurePasteDatabase.NullableLong(r, 3), r.GetString(4)),
            ct, ("$tid", targetId)), ct);

    public Task UpsertCursorAsync(SyncTargetCursorRecord cursor, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            INSERT INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
            VALUES($tid, $ss, $wh, $cb, $now)
            ON CONFLICT(target_id) DO UPDATE SET
              synced_seq = excluded.synced_seq,
              window_high = excluded.window_high,
              catchup_before = excluded.catchup_before,
              updated_at = excluded.updated_at
            """, ct,
            ("$tid", cursor.TargetId), ("$ss", cursor.SyncedSeq), ("$wh", cursor.WindowHigh),
            ("$cb", cursor.CatchupBefore), ("$now", cursor.UpdatedAt)), ct);

    public Task<SyncItemTargetRecord?> GetTargetAsync(string syncKey, string targetId, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetTargetTxAsync(c, null, syncKey, targetId, ct), ct);

    public Task UpsertTargetAsync(SyncItemTargetRecord target, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => UpsertTargetTxAsync(c, tx, target, ct), ct);

    public Task UpdateHubRevAsync(string syncKey, long hubRev, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            // Hub 权威 hub_rev 直接覆写（不做 MAX），防止云端空间重置或淘汰重建后卡死
            "UPDATE sync_items SET hub_rev = $rev, updated_at = $now WHERE sync_key = $sk",
            ct, ("$rev", hubRev), ("$now", Rfc3339Milliseconds.Now()), ("$sk", syncKey)), ct);

    public Task<IReadOnlyList<string>> PendingCompleteAckSyncKeysAsync(string targetId, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<string>>(async c => await PurePasteDatabase.QueryListAsync(c, null,
            "SELECT sync_key FROM sync_item_targets WHERE target_id = $tid AND pending_complete_ack = 1",
            r => r.GetString(0), ct, ("$tid", targetId)), ct);
}
