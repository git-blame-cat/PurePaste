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

        if (entityKind == "space")
        {
            if (isDeleted || !isProtected)
                throw new InvalidDataException("invalid_space_flags");
            var remote = JsonSerializer.Deserialize<SpaceSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_space_snapshot");
            if (!remote.IsPresent || remote.Space is null)
                throw new InvalidDataException("space_tombstone_forbidden");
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

            var spaceOutcome = await _database.WriteAsync(async (c, tx) =>
            {
                await PurePasteDatabase.ObserveLamportAsync(c, tx, remote.Versions.MaxSeq, now, ct);
                var old = await GetSyncItemTxAsync(c, tx, remote.SyncKey, ct);
                string currentName = string.Empty;
                await using (var q = c.CreateCommand())
                {
                    q.Transaction = tx;
                    q.CommandText = "SELECT space_name FROM sync_state WHERE singleton_id = 1";
                    currentName = await q.ExecuteScalarAsync(ct) as string ?? string.Empty;
                }
                var localContentVer = new CrdtVersion(old?.ContentVerSeq ?? 0, old?.ContentVerDevice ?? "");
                var localPresenceVer = new CrdtVersion(old?.PresenceVerSeq ?? 0, old?.PresenceVerDevice ?? "");
                var cmp = remote.Versions.Content.CompareTo(localContentVer);
                var remoteWins = old is null
                    || cmp > 0
                    || (cmp == 0 && SyncCrypto.CompareUnsignedUtf8(currentName, cleanName) <= 0);
                var finalContentVer = remote.Versions.Content >= localContentVer ? remote.Versions.Content : localContentVer;
                var finalPresenceVer = remote.Versions.Presence >= localPresenceVer ? remote.Versions.Presence : localPresenceVer;

                var nameChanged = remoteWins && !string.Equals(currentName, cleanName, StringComparison.Ordinal);
                if (nameChanged)
                {
                    await using var upd = c.CreateCommand();
                    upd.Transaction = tx;
                    upd.CommandText = "UPDATE sync_state SET space_name = $sname, updated_at = $now WHERE singleton_id = 1";
                    PurePasteDatabase.Add(upd, "$sname", cleanName);
                    PurePasteDatabase.Add(upd, "$now", now);
                    await upd.ExecuteNonQueryAsync(ct);
                }

                var remoteDiffers = old is not null && (
                    !remoteWins
                    || finalContentVer > remote.Versions.Content
                    || finalPresenceVer > remote.Versions.Presence);
                var localChanged = old is null || nameChanged
                    || finalContentVer > localContentVer
                    || finalPresenceVer > localPresenceVer;
                var canReuseSealedLocal = !localChanged && old is not null && old.PrepState == "ready" && old.LocalSeq > 0
                    && await HasPayloadForEpochTxAsync(c, tx, remote.SyncKey, state.KeyEpoch, ct);
                var needsReseal = remoteDiffers && !canReuseSealedLocal;
                var nextSeq = needsReseal || old is null ? await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct) : old.LocalSeq;
                var resolvedHubRev = sourceTargetId == "hub" ? (hubRev ?? 0) : (old?.HubRev ?? 0);
                await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                    remote.SyncKey, "space", normalizedSpaceId, itemKey, "remote", true, false, true,
                    finalContentVer.Seq, finalContentVer.DeviceId, finalPresenceVer.Seq, finalPresenceVer.DeviceId,
                    0, "", 0, "", 0, "", 0, "", 0, "", nextSeq, 0, nowMs, "ready", null, false, true, "defer", "managed", false, now)) with
                {
                    EntityKind = "space",
                    ItemId = normalizedSpaceId,
                    ItemKey = itemKey,
                    IsPresent = true,
                    IsSensitive = false,
                    IsProtected = true,
                    SyncEligible = true,
                    ContentVerSeq = finalContentVer.Seq, ContentVerDevice = finalContentVer.DeviceId,
                    PresenceVerSeq = finalPresenceVer.Seq, PresenceVerDevice = finalPresenceVer.DeviceId,
                    LocalSeq = nextSeq,
                    HubRev = resolvedHubRev,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = needsReseal ? "pending_state" : "ready",
                    PrepError = null,
                    HistoryBackfill = false,
                    UpdatedAt = now,
                }, ct);
                if (!remoteDiffers)
                    await UpsertPayloadTxAsync(c, tx, new SyncItemPayloadRecord(remote.SyncKey, state.KeyEpoch, false, true, envelope, SyncCrypto.Sha256Hex(envelope), now), ct);
                var oldTarget = await GetTargetTxAsync(c, tx, remote.SyncKey, sourceTargetId, ct);
                await UpsertTargetTxAsync(c, tx, new SyncItemTargetRecord(
                    remote.SyncKey, sourceTargetId, "complete",
                    remoteDiffers ? 0 : nextSeq,
                    Math.Max(oldTarget?.RemoteSeq ?? 0, remoteSeq), false, null, 0, null, now), ct);
                return (new RemoteMergeOutcome(remote.SyncKey, "space", nameChanged, nameChanged, true, null, false, NeedRepush: remoteDiffers), needsReseal);
            }, ct);
            if (spaceOutcome.Item2) await SealPendingItemsAsync(4, ct);
            return spaceOutcome.Item1;
        }

        if (entityKind == "group")
        {
            var remote = JsonSerializer.Deserialize<GroupSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
                ?? throw new InvalidDataException("invalid_group_snapshot");
            if (SyncCrypto.ItemKey(remote.SyncKey, keys.ItemKeySecret) != itemKey)
                throw new InvalidDataException("item_key_mismatch");

            var groupOutcome = await _database.WriteAsync(async (c, tx) =>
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
                    await using var cmd = c.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = """
                        INSERT INTO clipboard_groups(id, name, icon, is_hidden, sort_order, created_at, updated_at)
                        VALUES($id, $name, $icon, $hidden, $sort, $created, $updated)
                        ON CONFLICT(id) DO UPDATE SET
                          name = excluded.name, icon = excluded.icon, is_hidden = excluded.is_hidden,
                          sort_order = excluded.sort_order, updated_at = excluded.updated_at
                        """;
                    PurePasteDatabase.Add(cmd, "$id", g.Id);
                    PurePasteDatabase.Add(cmd, "$name", g.Name);
                    PurePasteDatabase.Add(cmd, "$icon", g.Icon);
                    PurePasteDatabase.Add(cmd, "$hidden", g.IsHidden ? 1 : 0);
                    PurePasteDatabase.Add(cmd, "$sort", g.SortOrder);
                    PurePasteDatabase.Add(cmd, "$created", g.CreatedAt);
                    PurePasteDatabase.Add(cmd, "$updated", g.UpdatedAt);
                    await cmd.ExecuteNonQueryAsync(ct);
                }
                else if (!present)
                {
                    await using var del = c.CreateCommand();
                    del.Transaction = tx;
                    del.CommandText = "DELETE FROM clipboard_groups WHERE id = $id";
                    PurePasteDatabase.Add(del, "$id", remote.SyncKey);
                    await del.ExecuteNonQueryAsync(ct);
                }

                // 区分“仅来源端落后”与“本地状态真实变化”：收到旧快照时不递增共享 local_seq，绝不误伤其他已同步通道
                var remoteDiffers = old is not null && (
                    present != remote.IsPresent
                    || presVer > remote.Versions.Presence
                    || finalContentVer > remote.Versions.Content);
                var localChanged = old is null
                    || present != localPresent
                    || presVer > new CrdtVersion(old.PresenceVerSeq, old.PresenceVerDevice)
                    || finalContentVer > localContentVer
                    || (present && localGroup is null);
                var canReuseSealedLocal = !localChanged && old is not null && old.PrepState == "ready" && old.LocalSeq > 0
                    && await HasPayloadForEpochTxAsync(c, tx, remote.SyncKey, state.KeyEpoch, ct);
                var needsReseal = remoteDiffers && !canReuseSealedLocal;
                var nextSeq = needsReseal || old is null ? await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct) : old.LocalSeq;
                var resolvedHubRev = sourceTargetId == "hub" ? (hubRev ?? 0) : (old?.HubRev ?? 0);
                await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                    remote.SyncKey, "group", null, itemKey, "remote", present, false, true,
                    finalContentVer.Seq, finalContentVer.DeviceId, presVer.Seq, presVer.DeviceId,
                    0, "", 0, "", 0, "", 0, "", 0, "", nextSeq, 0, nowMs, "ready", null, false, true, "defer", "managed", false, now)) with
                {
                    ItemId = present ? remote.SyncKey : null,
                    ItemKey = itemKey,
                    IsPresent = present,
                    IsProtected = true,
                    SyncEligible = true,
                    ContentVerSeq = finalContentVer.Seq, ContentVerDevice = finalContentVer.DeviceId,
                    PresenceVerSeq = presVer.Seq, PresenceVerDevice = presVer.DeviceId,
                    LocalSeq = nextSeq,
                    HubRev = resolvedHubRev,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = needsReseal ? "pending_state" : "ready",
                    PrepError = null,
                    UpdatedAt = now,
                }, ct);
                if (!remoteDiffers)
                    await UpsertPayloadTxAsync(c, tx, new SyncItemPayloadRecord(remote.SyncKey, state.KeyEpoch, !present, true, envelope, SyncCrypto.Sha256Hex(envelope), now), ct);
                var oldTarget = await GetTargetTxAsync(c, tx, remote.SyncKey, sourceTargetId, ct);
                await UpsertTargetTxAsync(c, tx, new SyncItemTargetRecord(
                    remote.SyncKey, sourceTargetId, "complete",
                    remoteDiffers ? 0 : nextSeq,
                    Math.Max(oldTarget?.RemoteSeq ?? 0, remoteSeq), false, null, 0, null, now), ct);
                return (new RemoteMergeOutcome(remote.SyncKey, "group", true, contentWins, present, null, false, NeedRepush: remoteDiffers), needsReseal);
            }, ct);
            if (groupOutcome.Item2) await SealPendingItemsAsync(4, ct);
            return groupOutcome.Item1;
        }

        var remoteItem = JsonSerializer.Deserialize<ItemSnapshotPayload>(plain, ProtocolV3Constants.JsonOptions)
            ?? throw new InvalidDataException("invalid_item_snapshot");
        if (SyncCrypto.ItemKey(remoteItem.SyncKey, keys.ItemKeySecret) != itemKey)
            throw new InvalidDataException("item_key_mismatch");

        var outcome = await _database.WriteAsync(async (c, tx) =>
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
            var wasPresent = oldRow is not null;
            var primaryDesc = merged.IsPresent && mergedBody is not null ? merged.Blobs.FirstOrDefault(b => !b.Optional) : null;
            // 非文本快照 mergedBody.Content 恒为 ""，绝不可与本地路径比较，仅比较主 Blob 标识是否变更
            var contentChanged = merged.IsPresent && mergedBody is not null && (
                !wasPresent
                || (mergedBody.Kind == "text"
                    ? (oldRow!.Content != mergedBody.Content || oldRow.RichContent != mergedBody.RichContent || oldRow.SubKind != mergedBody.SubKind)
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
                if (primaryMissingLocal && primaryDesc is not null)
                {
                    var autoPullAllowed = (primaryDesc.Role == "image"
                        || (autoDownloadLimitBytes > 0 && primaryDesc.PlaintextBytes <= autoDownloadLimitBytes))
                        && availableSet.Contains(primaryDesc.BlobId);
                    needsAutoBlobPull = autoPullAllowed || (oldSync?.NeedsBlobPull == true && availableSet.Contains(primaryDesc.BlobId));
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

                var nextRemoteState = primaryMissingLocal
                    ? (oldRow?.RemoteFileState == "failed" ? "failed" : "available")
                    : null;
                finalRow = new ClipboardItemRow(
                    oldRow?.Id ?? Uuid7.NewString(),
                    remoteItem.SyncKey,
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
                await using (var del = c.CreateCommand())
                {
                    del.Transaction = tx;
                    del.CommandText = "DELETE FROM clipboard_items WHERE sync_key = $sk";
                    PurePasteDatabase.Add(del, "$sk", remoteItem.SyncKey);
                    await del.ExecuteNonQueryAsync(ct);
                }
                await using (var delBlobs = c.CreateCommand())
                {
                    delBlobs.Transaction = tx;
                    delBlobs.CommandText = "DELETE FROM sync_item_blobs WHERE sync_key = $sk";
                    PurePasteDatabase.Add(delBlobs, "$sk", remoteItem.SyncKey);
                    await delBlobs.ExecuteNonQueryAsync(ct);
                }
                await PruneUnreferencedBlobsTxAsync(c, tx, ct);
            }

            var mergedDiffers = localSnap is not null && SnapshotNeedsRepush(merged, remoteItem);
            var localChanged = localSnap is null || SnapshotNeedsRepush(merged, localSnap);
            var canReuseSealedLocal = !localChanged && oldSync is not null && oldSync.PrepState == "ready" && oldSync.LocalSeq > 0
                && await HasPayloadForEpochTxAsync(c, tx, remoteItem.SyncKey, state.KeyEpoch, ct);
            var needsReseal = mergedDiffers && !canReuseSealedLocal;
            var nextSeq = needsReseal || oldSync is null ? await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct) : oldSync.LocalSeq;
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
                        if (File.Exists(iconPath))
                        {
                            localPath = iconPath;
                            localAvailable = true;
                        }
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

            if (!mergedDiffers)
                await UpsertPayloadTxAsync(c, tx, new SyncItemPayloadRecord(remoteItem.SyncKey, state.KeyEpoch, !merged.IsPresent, isProt, envelope, SyncCrypto.Sha256Hex(envelope), now), ct);

            var existingTarget = await GetTargetTxAsync(c, tx, remoteItem.SyncKey, sourceTargetId, ct);
            var reqBlobs = merged.Blobs.Where(b => !b.Optional).ToArray();
            var confirmed = !merged.IsPresent || reqBlobs.Length == 0
                ? "complete"
                : reqBlobs.All(b => availableSet.Contains(b.BlobId)) ? "complete" : "metadata";
            await UpsertTargetTxAsync(c, tx, new SyncItemTargetRecord(
                remoteItem.SyncKey, sourceTargetId, confirmed,
                mergedDiffers ? 0 : nextSeq,
                Math.Max(existingTarget?.RemoteSeq ?? 0, remoteSeq), false, null, 0, null, now), ct);
            return (new RemoteMergeOutcome(remoteItem.SyncKey, "item", true, contentChanged, merged.IsPresent, finalRow, needsAutoBlobPull, NeedRepush: mergedDiffers), needsReseal);
        }, ct);

        if (outcome.Item2) await SealPendingItemsAsync(4, ct);
        return outcome.Item1;
    }

    private static async Task<bool> HasPayloadForEpochTxAsync(
        SqliteConnection c,
        SqliteTransaction tx,
        string syncKey,
        long keyEpoch,
        CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "SELECT 1 FROM sync_item_payloads WHERE sync_key = $sk AND key_epoch = $ep LIMIT 1";
        PurePasteDatabase.Add(cmd, "$sk", syncKey);
        PurePasteDatabase.Add(cmd, "$ep", keyEpoch);
        return await cmd.ExecuteScalarAsync(ct) is not null;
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
            if (channel == "hub")
            {
                await UpsertSyncItemTxAsync(c, tx, si with
                {
                    LocalSeq = effectiveSeq,
                    SyncEligible = true,
                    CloudBlobPolicy = "requested",
                    PrepError = null,
                    PrepState = nextPrepState,
                    UpdatedAt = now,
                }, ct);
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
                await UpsertSyncItemTxAsync(c, tx, si with
                {
                    LocalSeq = effectiveSeq,
                    SyncEligible = true,
                    PrepError = null,
                    PrepState = nextPrepState,
                    UpdatedAt = now,
                }, ct);
                var peers = await GetActivePeersTxAsync(c, tx, ct);
                foreach (var p in peers)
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

    public Task<IReadOnlyList<SyncItemRecord>> ItemsToPushAsync(string targetId, long keyEpoch, bool allowSensitive, int limit = 100, CancellationToken ct = default) =>
        _database.ReadAsync(c => QuerySyncItemsAsync(c, $"""
            SELECT {AliasedSyncItemSelectColumns}
            FROM sync_items si
            JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
            LEFT JOIN sync_item_targets t ON t.sync_key = si.sync_key AND t.target_id = $tid
            WHERE si.prep_state = 'ready'
              AND sp.key_epoch = $epoch
              AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
              AND ($allowSens = 1 OR si.is_sensitive = 0 OR si.is_present = 0 OR sp.sealed_deleted = 1)
              AND (t.pushed_local_seq IS NULL OR t.pushed_local_seq < si.local_seq)
              AND (t.next_retry_at IS NULL OR t.next_retry_at <= $now)
            ORDER BY si.history_backfill ASC, si.local_seq ASC
            LIMIT $lim
            """, cmd =>
        {
            PurePasteDatabase.Add(cmd, "$tid", targetId);
            PurePasteDatabase.Add(cmd, "$epoch", keyEpoch);
            PurePasteDatabase.Add(cmd, "$allowSens", allowSensitive ? 1 : 0);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$lim", limit);
        }, ct), ct);

    public Task<IReadOnlyList<SyncItemRecord>> ItemsForPeerPullAsync(long keyEpoch, long sinceSeq, long? beforeSeq, bool allowSensitive, int limit = 100, CancellationToken ct = default) =>
        _database.ReadAsync(c => QuerySyncItemsAsync(c, $"""
            SELECT {AliasedSyncItemSelectColumns}
            FROM sync_items si
            JOIN sync_item_payloads sp ON sp.sync_key = si.sync_key
            WHERE si.prep_state = 'ready'
              AND sp.key_epoch = $epoch
              AND si.local_seq > $since
              AND ($before IS NULL OR si.local_seq < $before)
              AND (si.sync_eligible = 1 OR sp.sealed_deleted = 1)
              AND ($allowSens = 1 OR si.is_sensitive = 0 OR si.is_present = 0 OR sp.sealed_deleted = 1)
            ORDER BY si.local_seq DESC
            LIMIT $lim
            """, cmd =>
        {
            PurePasteDatabase.Add(cmd, "$epoch", keyEpoch);
            PurePasteDatabase.Add(cmd, "$since", sinceSeq);
            PurePasteDatabase.Add(cmd, "$before", beforeSeq);
            PurePasteDatabase.Add(cmd, "$allowSens", allowSensitive ? 1 : 0);
            PurePasteDatabase.Add(cmd, "$lim", limit);
        }, ct), ct);

    /// <summary>纯 Blob 上传队列：按去重后的物理 sync_blobs 筛选待上传分块，不受最近 N 条记录上限遮蔽。</summary>
    public Task<IReadOnlyList<(SyncItemRecord Item, SyncItemBlobRecord Blob)>> PendingHubBlobUploadsAsync(
        bool allowSensitive, long autoUploadLimitBytes, int limit = 64, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<(SyncItemRecord, SyncItemBlobRecord)>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = $"""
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
                """;
            PurePasteDatabase.Add(cmd, "$allowSens", allowSensitive ? 1 : 0);
            PurePasteDatabase.Add(cmd, "$inlineLimit", ProtocolV3Constants.InlineBlobLimitBytes);
            PurePasteDatabase.Add(cmd, "$autoLimit", autoUploadLimitBytes);
            PurePasteDatabase.Add(cmd, "$lim", limit);
            var list = new List<(SyncItemRecord, SyncItemBlobRecord)>();
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
                list.Add((ReadSyncItem(r, 0), ReadBlob(r, 33)));
            return list;
        }, ct);

    public Task<IReadOnlyList<SyncItemRecord>> ItemsNeedingBlobPullAsync(int limit = 32, CancellationToken ct = default) =>
        _database.ReadAsync(c => QuerySyncItemsAsync(c,
            $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE is_present = 1 AND needs_blob_pull = 1 ORDER BY updated_at DESC LIMIT $lim",
            cmd => PurePasteDatabase.Add(cmd, "$lim", limit), ct), ct);

    /// <summary>独立可选来源图标补齐队列（按 blob_id 去重，零权限修改主条目状态）。</summary>
    public Task<IReadOnlyList<SyncItemBlobRecord>> PendingOptionalIconDownloadsAsync(int limit = 8, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncItemBlobRecord>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = $"""
                SELECT {AliasedBlobSelectColumns}
                FROM sync_item_blobs b
                JOIN sync_blobs sb ON sb.blob_id = b.blob_id
                JOIN sync_items si ON si.sync_key = b.sync_key
                WHERE si.is_present = 1 AND b.optional = 1 AND b.local_available = 0
                GROUP BY b.blob_id
                ORDER BY sb.updated_at DESC
                LIMIT $lim
                """;
            PurePasteDatabase.Add(cmd, "$lim", limit);
            var list = new List<SyncItemBlobRecord>();
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) list.Add(ReadBlob(r));
            return list;
        }, ct);

    public Task<IReadOnlySet<string>> CompleteTargetIdsAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlySet<string>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT target_id FROM sync_item_targets WHERE sync_key = $sk AND confirmed_content = 'complete'";
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) set.Add(r.GetString(0));
            return set;
        }, ct);

    /// <summary>Hub/LAN Blob 404 原子自愈：可选图标绝不降级主条目；必选主 Blob 降级源并在无其他在线完整来源时关闭重试循环。</summary>
    public Task HandleBlobNotFoundAsync(
        string syncKey, string blobId, string sourceTargetId, bool isOptional, IReadOnlySet<string> onlinePeerIds, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            if (sourceTargetId == "hub")
            {
                await using (var updB = c.CreateCommand())
                {
                    updB.Transaction = tx;
                    updB.CommandText = "UPDATE sync_blobs SET cloud_available = 0, updated_at = $now WHERE blob_id = $bid";
                    PurePasteDatabase.Add(updB, "$now", now);
                    PurePasteDatabase.Add(updB, "$bid", blobId);
                    await updB.ExecuteNonQueryAsync(ct);
                }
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
            var hasOtherAvailable = false;
            await using (var q = c.CreateCommand())
            {
                q.Transaction = tx;
                q.CommandText = "SELECT target_id FROM sync_item_targets WHERE sync_key = $sk AND target_id <> $exclude AND confirmed_content = 'complete'";
                PurePasteDatabase.Add(q, "$sk", syncKey);
                PurePasteDatabase.Add(q, "$exclude", sourceTargetId);
                await using var r = await q.ExecuteReaderAsync(ct);
                while (await r.ReadAsync(ct))
                {
                    var tid = r.GetString(0);
                    if (tid == "hub")
                    {
                        await using var bq = c.CreateCommand();
                        bq.Transaction = tx;
                        bq.CommandText = "SELECT cloud_available FROM sync_blobs WHERE blob_id = $bid LIMIT 1";
                        PurePasteDatabase.Add(bq, "$bid", blobId);
                        var sc = await bq.ExecuteScalarAsync(ct);
                        if (sc is not null && sc is not DBNull && Convert.ToInt64(sc) != 0) { hasOtherAvailable = true; break; }
                    }
                    else if (tid.StartsWith("peer:", StringComparison.Ordinal))
                    {
                        var peerId = tid["peer:".Length..];
                        if (onlinePeerIds.Contains(peerId)) { hasOtherAvailable = true; break; }
                    }
                }
            }

            if (!hasOtherAvailable)
            {
                await using (var updSi = c.CreateCommand())
                {
                    updSi.Transaction = tx;
                    updSi.CommandText = "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk";
                    PurePasteDatabase.Add(updSi, "$now", now);
                    PurePasteDatabase.Add(updSi, "$sk", syncKey);
                    await updSi.ExecuteNonQueryAsync(ct);
                }
                await using (var updItem = c.CreateCommand())
                {
                    updItem.Transaction = tx;
                    updItem.CommandText = "UPDATE clipboard_items SET remote_file_state = 'failed' WHERE sync_key = $sk AND remote_file_state IS NOT NULL";
                    PurePasteDatabase.Add(updItem, "$sk", syncKey);
                    await updItem.ExecuteNonQueryAsync(ct);
                }
            }
        }, ct);

    public Task HandleHubBlobNotFoundAsync(string syncKey, string blobId, IReadOnlySet<string> onlinePeerIds, CancellationToken ct = default) =>
        HandleBlobNotFoundAsync(syncKey, blobId, "hub", isOptional: false, onlinePeerIds, ct);

    public Task<bool> HasEverSyncedAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = """
                SELECT EXISTS(
                  SELECT 1 FROM sync_item_targets
                  WHERE sync_key = $sk AND (confirmed_content <> 'none' OR pushed_local_seq > 0)
                ) OR EXISTS(
                  SELECT 1 FROM sync_items
                  WHERE sync_key = $sk AND (hub_rev > 0 OR origin = 'remote')
                )
                """;
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            return Convert.ToInt64(await cmd.ExecuteScalarAsync(ct)) > 0;
        }, ct);

    public Task<SyncItemRecord?> GetSyncItemAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetSyncItemTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemRecord?> GetSyncItemByItemKeyAsync(string itemKey, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE item_key = $ik LIMIT 1";
            PurePasteDatabase.Add(cmd, "$ik", itemKey);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            return await r.ReadAsync(ct) ? ReadSyncItem(r) : null;
        }, ct);

    public Task<IReadOnlyList<SyncItemBlobRecord>> BlobsByBlobIdAsync(string blobId, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncItemBlobRecord>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = $"""
                SELECT {AliasedBlobSelectColumns}
                FROM sync_item_blobs b
                JOIN sync_blobs sb ON sb.blob_id = b.blob_id
                WHERE b.blob_id = $bid
                """;
            PurePasteDatabase.Add(cmd, "$bid", blobId);
            var list = new List<SyncItemBlobRecord>();
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) list.Add(ReadBlob(r));
            return list;
        }, ct);

    public Task<ClipboardItemRow?> GetItemBySyncKeyAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetItemBySyncKeyTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemPayloadRecord?> GetPayloadAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT sync_key, key_epoch, sealed_deleted, sealed_protected, envelope, envelope_sha256, updated_at FROM sync_item_payloads WHERE sync_key = $sk LIMIT 1";
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            if (!await r.ReadAsync(ct)) return null;
            return new SyncItemPayloadRecord(r.GetString(0), r.GetInt64(1), r.GetBoolean(2), r.GetBoolean(3), (byte[])r[4], r.GetString(5), r.GetString(6));
        }, ct);

    public Task<IReadOnlyList<SyncItemBlobRecord>> BlobsForItemAsync(string syncKey, CancellationToken ct = default) =>
        _database.ReadAsync(c => BlobsForItemTxAsync(c, null, syncKey, ct), ct);

    public Task<SyncItemBlobRecord?> GetBlobAsync(string syncKey, string blobId, CancellationToken ct = default) =>
        _database.ReadAsync(async c => (await BlobsForItemTxAsync(c, null, syncKey, ct)).FirstOrDefault(b => b.BlobId == blobId), ct);

    public Task<SyncItemBlobRecord?> FindLocalBlobAsync(string blobId, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = $"""
                SELECT {AliasedBlobSelectColumns}
                FROM sync_item_blobs b
                JOIN sync_blobs sb ON sb.blob_id = b.blob_id
                WHERE b.blob_id = $bid AND b.local_available = 1 AND b.local_path IS NOT NULL
                LIMIT 1
                """;
            PurePasteDatabase.Add(cmd, "$bid", blobId);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            return await r.ReadAsync(ct) ? ReadBlob(r) : null;
        }, ct);

    public Task SetBlobCloudAvailableAsync(string blobId, bool available, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var wasCloudAvailable = false;
            if (!available)
            {
                await using var chk = c.CreateCommand();
                chk.Transaction = tx;
                chk.CommandText = "SELECT cloud_available FROM sync_blobs WHERE blob_id = $bid LIMIT 1";
                PurePasteDatabase.Add(chk, "$bid", blobId);
                var scalar = await chk.ExecuteScalarAsync(ct);
                wasCloudAvailable = scalar is not null && scalar is not DBNull && Convert.ToInt64(scalar) != 0;
            }
            await using (var cmd = c.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE sync_blobs SET cloud_available = $avail, updated_at = $now WHERE blob_id = $bid";
                PurePasteDatabase.Add(cmd, "$avail", available ? 1 : 0);
                PurePasteDatabase.Add(cmd, "$now", now);
                PurePasteDatabase.Add(cmd, "$bid", blobId);
                await cmd.ExecuteNonQueryAsync(ct);
            }
            if (wasCloudAvailable && !available)
                await DowngradeCloudEvictedBlobTxAsync(c, tx, blobId, now, ct);
        }, ct);

    internal static async Task DowngradeCloudEvictedBlobTxAsync(SqliteConnection c, SqliteTransaction tx, string blobId, string now, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            UPDATE sync_items SET cloud_blob_policy = 'defer', updated_at = $now
            WHERE cloud_blob_policy IN ('auto', 'requested')
              AND sync_key IN (SELECT sync_key FROM sync_item_blobs WHERE blob_id = $bid AND optional = 0)
            """;
        PurePasteDatabase.Add(cmd, "$now", now);
        PurePasteDatabase.Add(cmd, "$bid", blobId);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    public Task SetBlobLocalAvailableAsync(string syncKey, string blobId, string localPath, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_item_blobs SET local_available = 1, local_path = $p, updated_at = $now WHERE sync_key = $sk AND blob_id = $bid";
            PurePasteDatabase.Add(cmd, "$p", localPath);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            PurePasteDatabase.Add(cmd, "$bid", blobId);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>可选共享 Blob（如 source_icon）下载完成后批量回填全部引用该 blob_id 的条目。</summary>
    public Task SetOptionalBlobLocalAvailableAsync(string blobId, string localPath, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_item_blobs SET local_available = 1, local_path = $p, updated_at = $now WHERE blob_id = $bid AND optional = 1";
            PurePasteDatabase.Add(cmd, "$p", localPath);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$bid", blobId);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>永久性错误（如 Hub 4xx）隔离至 prep_state='failed'，退出自动推队列且绝不阻塞其余条目。</summary>
    public Task MarkPrepFailedAsync(string syncKey, string error, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var trimmed = string.IsNullOrWhiteSpace(error) ? "prep_failed" : error.Trim();
            var msg = trimmed[..Math.Min(200, trimmed.Length)];
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_items SET prep_state = 'failed', prep_error = $err, updated_at = $now WHERE sync_key = $sk";
            PurePasteDatabase.Add(cmd, "$err", msg);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>标记远端文件待拉取，但绝不将瞬态 downloading 持久化进 clipboard_items.remote_file_state。</summary>
    public Task MarkNeedsBlobPullAsync(string syncKey, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await using (var itemCmd = c.CreateCommand())
            {
                itemCmd.Transaction = tx;
                itemCmd.CommandText = "UPDATE clipboard_items SET remote_file_state = 'available' WHERE sync_key = $sk AND remote_file_state IS NOT NULL";
                PurePasteDatabase.Add(itemCmd, "$sk", syncKey);
                await itemCmd.ExecuteNonQueryAsync(ct);
            }
            await using var siCmd = c.CreateCommand();
            siCmd.Transaction = tx;
            siCmd.CommandText = "UPDATE sync_items SET needs_blob_pull = 1, updated_at = $now WHERE sync_key = $sk";
            PurePasteDatabase.Add(siCmd, "$now", now);
            PurePasteDatabase.Add(siCmd, "$sk", syncKey);
            await siCmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>用户主动取消下载时清除待拉取标志，防止后台自动循环立刻复活已取消的下载。</summary>
    public Task ClearNeedsBlobPullAsync(string syncKey, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var siCmd = c.CreateCommand();
            siCmd.Transaction = tx;
            siCmd.CommandText = "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk";
            PurePasteDatabase.Add(siCmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(siCmd, "$sk", syncKey);
            await siCmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task UpdateRemoteFileStateAsync(string syncKey, string? remoteState, string? readyContentPath = null, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            // 禁止将 downloading 持久化落库；仅允许 NULL / 'available' / 'failed'
            var persistedState = remoteState == "downloading" ? "available" : remoteState;
            if (readyContentPath is not null)
            {
                await using var cmd = c.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE clipboard_items SET content = $content, remote_file_state = NULL WHERE sync_key = $sk";
                PurePasteDatabase.Add(cmd, "$content", readyContentPath);
                PurePasteDatabase.Add(cmd, "$sk", syncKey);
                await cmd.ExecuteNonQueryAsync(ct);
            }
            else
            {
                await using var cmd = c.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = "UPDATE clipboard_items SET remote_file_state = $st WHERE sync_key = $sk";
                PurePasteDatabase.Add(cmd, "$st", persistedState);
                PurePasteDatabase.Add(cmd, "$sk", syncKey);
                await cmd.ExecuteNonQueryAsync(ct);
            }
            if (persistedState is null)
            {
                await using var si = c.CreateCommand();
                si.Transaction = tx;
                si.CommandText = "UPDATE sync_items SET needs_blob_pull = 0, local_state = 'managed', updated_at = $now WHERE sync_key = $sk";
                PurePasteDatabase.Add(si, "$now", now);
                PurePasteDatabase.Add(si, "$sk", syncKey);
                await si.ExecuteNonQueryAsync(ct);
            }
            else if (remoteState == "downloading")
            {
                await using var si = c.CreateCommand();
                si.Transaction = tx;
                si.CommandText = "UPDATE sync_items SET needs_blob_pull = 1, updated_at = $now WHERE sync_key = $sk";
                PurePasteDatabase.Add(si, "$now", now);
                PurePasteDatabase.Add(si, "$sk", syncKey);
                await si.ExecuteNonQueryAsync(ct);
            }
            else if (persistedState == "failed")
            {
                await using var si = c.CreateCommand();
                si.Transaction = tx;
                si.CommandText = "UPDATE sync_items SET needs_blob_pull = 0, updated_at = $now WHERE sync_key = $sk";
                PurePasteDatabase.Add(si, "$now", now);
                PurePasteDatabase.Add(si, "$sk", syncKey);
                await si.ExecuteNonQueryAsync(ct);
            }
        }, ct);

    public Task<SyncTargetCursorRecord?> GetCursorAsync(string targetId, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT target_id, synced_seq, window_high, catchup_before, updated_at FROM sync_target_cursors WHERE target_id = $tid LIMIT 1";
            PurePasteDatabase.Add(cmd, "$tid", targetId);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            if (!await r.ReadAsync(ct)) return null;
            return new SyncTargetCursorRecord(r.GetString(0), r.GetInt64(1), r.GetInt64(2), r.IsDBNull(3) ? null : r.GetInt64(3), r.GetString(4));
        }, ct);

    public Task UpsertCursorAsync(SyncTargetCursorRecord cursor, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = """
                INSERT INTO sync_target_cursors(target_id, synced_seq, window_high, catchup_before, updated_at)
                VALUES($tid, $ss, $wh, $cb, $now)
                ON CONFLICT(target_id) DO UPDATE SET
                  synced_seq = excluded.synced_seq,
                  window_high = excluded.window_high,
                  catchup_before = excluded.catchup_before,
                  updated_at = excluded.updated_at
                """;
            PurePasteDatabase.Add(cmd, "$tid", cursor.TargetId);
            PurePasteDatabase.Add(cmd, "$ss", cursor.SyncedSeq);
            PurePasteDatabase.Add(cmd, "$wh", cursor.WindowHigh);
            PurePasteDatabase.Add(cmd, "$cb", cursor.CatchupBefore);
            PurePasteDatabase.Add(cmd, "$now", cursor.UpdatedAt);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task<SyncItemTargetRecord?> GetTargetAsync(string syncKey, string targetId, CancellationToken ct = default) =>
        _database.ReadAsync(c => GetTargetTxAsync(c, null, syncKey, targetId, ct), ct);

    public Task UpsertTargetAsync(SyncItemTargetRecord target, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => UpsertTargetTxAsync(c, tx, target, ct), ct);

    public Task UpdateHubRevAsync(string syncKey, long hubRev, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            // Hub 权威 hub_rev 直接覆写（不做 MAX），防止云端空间重置或淘汰重建后卡死
            cmd.CommandText = "UPDATE sync_items SET hub_rev = $rev, updated_at = $now WHERE sync_key = $sk";
            PurePasteDatabase.Add(cmd, "$rev", hubRev);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task<IReadOnlyList<string>> PendingCompleteAckSyncKeysAsync(string targetId, CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<string>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT sync_key FROM sync_item_targets WHERE target_id = $tid AND pending_complete_ack = 1";
            PurePasteDatabase.Add(cmd, "$tid", targetId);
            var list = new List<string>();
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct)) list.Add(r.GetString(0));
            return list;
        }, ct);
}
