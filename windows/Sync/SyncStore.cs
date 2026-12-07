using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using PurePaste.Clipboard;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 Per-Item State + 7 字段 CRDT 同步存储引擎（核心采集、本地变更、封包与事务工具）。</summary>
public sealed partial class SyncStore
{
    internal const string SyncItemSelectColumns = """
        sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
        content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
        favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
        note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
        sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
        prep_state, prep_error, history_backfill, sync_eligible,
        cloud_blob_policy, local_state, needs_blob_pull, updated_at
        """;

    internal const string AliasedSyncItemSelectColumns = """
        si.sync_key, si.entity_kind, si.item_id, si.item_key, si.origin, si.is_present, si.is_sensitive, si.is_protected,
        si.content_ver_seq, si.content_ver_device, si.presence_ver_seq, si.presence_ver_device,
        si.favorite_ver_seq, si.favorite_ver_device, si.pinned_ver_seq, si.pinned_ver_device,
        si.note_ver_seq, si.note_ver_device, si.group_ref_ver_seq, si.group_ref_ver_device,
        si.sensitive_ver_seq, si.sensitive_ver_device, si.local_seq, si.hub_rev, si.payload_updated_at_ms,
        si.prep_state, si.prep_error, si.history_backfill, si.sync_eligible,
        si.cloud_blob_policy, si.local_state, si.needs_blob_pull, si.updated_at
        """;

    internal const string AliasedBlobSelectColumns = """
        b.sync_key, b.blob_id, b.role, b.optional, sb.plaintext_sha256, sb.chunk_hashes_json,
        sb.plaintext_bytes, sb.ciphertext_bytes, sb.chunk_size, sb.chunk_count, b.is_zip, b.file_name,
        b.local_path, sb.cloud_available, b.local_available, b.updated_at
        """;

    internal const string ClipboardItemSelectColumns = """
        id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
        content_device_id, content_device_name, updated_by_device_id,
        content, rich_content, content_hash, perceptual_hash, summary,
        text_char_count, search_text, file_types, size_bytes, width, height,
        thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive,
        note, remote_file_state, platform, created_at, updated_at, meta_updated_at
        """;

    private readonly PurePasteDatabase _database;
    private readonly DpapiSecretVault _vault;
    private readonly string _deviceId;
    private readonly string _dataRoot;

    public SyncStore(PurePasteDatabase database, DpapiSecretVault vault, string deviceId, string dataRoot)
    {
        _database = database;
        _vault = vault;
        _deviceId = deviceId;
        _dataRoot = dataRoot;
    }

    public async Task<DerivedKeys?> CurrentKeysAsync(CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        if (string.IsNullOrWhiteSpace(state.SpaceId) || state.KeyEpoch < 1) return null;
        return _vault.TryGetDerivedKeys(state.SpaceId, state.KeyEpoch);
    }

    public async Task<ClipboardItemRow> SaveLocalCaptureAsync(
        ClipboardItemDraft draft,
        BlobTransferRuntime blobs,
        long autoUploadLimitBytes,
        bool allowAutoUpload,
        bool autoFavorite,
        bool allowSensitiveSync = false,
        CancellationToken ct = default)
    {
        var keys = await CurrentKeysAsync(ct);
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var preBlobs = new List<SyncItemBlobRecord>();

        if (!draft.IsPendingContent && keys is not null)
        {
            if (!string.IsNullOrWhiteSpace(draft.LocalBlobFilePath) && File.Exists(draft.LocalBlobFilePath))
            {
                var role = draft.Kind == "image" ? "image" : "file";
                preBlobs.Add(await blobs.IndexLocalFileAsync(
                    draft.SyncKey, draft.LocalBlobFilePath, role, false, draft.IsZip,
                    draft.Kind == "files" ? draft.Summary : Path.GetFileName(draft.LocalBlobFilePath), keys, ct));
            }
            if (!string.IsNullOrWhiteSpace(draft.SourceIconPath) && File.Exists(draft.SourceIconPath))
            {
                preBlobs.Add(await blobs.IndexLocalFileAsync(
                    draft.SyncKey, draft.SourceIconPath, "source_icon", true, false,
                    Path.GetFileName(draft.SourceIconPath), keys, ct));
            }
        }

        var primaryBlob = preBlobs.FirstOrDefault(b => !b.Optional);
        var primaryBytes = primaryBlob?.PlaintextBytes ?? draft.SizeBytes;
        var localState = (draft.Kind == "files" && !draft.IsZip) ? "external" : "managed";
        var cloudPolicy = primaryBlob is null
            ? "auto"
            : (draft.Kind == "image" && primaryBytes <= ProtocolV3Constants.InlineBlobLimitBytes)
                ? "auto"
                : (!allowAutoUpload || autoUploadLimitBytes <= 0 || primaryBytes > autoUploadLimitBytes)
                    ? "defer"
                    : "auto";

        var saved = await _database.WriteAsync(async (c, tx) =>
        {
            if (!string.IsNullOrWhiteSpace(draft.SourceAppId))
            {
                await UpsertAppTxAsync(c, tx, draft.SourceAppId, draft.SourceAppName ?? Path.GetFileNameWithoutExtension(draft.SourceAppId),
                    draft.SourceIconHash, null, null, "windows", now, ct);
            }

            var existing = await GetItemBySyncKeyTxAsync(c, tx, draft.SyncKey, ct);
            var existingSync = await GetSyncItemTxAsync(c, tx, draft.SyncKey, ct);
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);

            ClipboardItemRow finalRow;
            SyncItemRecord nextSync;
            if (!draft.IsPendingContent && existing is not null && existingSync is not null && existingSync.IsPresent)
            {
                var keepRich = (existing.SubKind is "html" or "rtf") && !string.IsNullOrEmpty(existing.RichContent);
                var newRich = (draft.SubKind is "html" or "rtf") && !string.IsNullOrEmpty(draft.RichContent);
                finalRow = existing with
                {
                    SubKind = newRich ? draft.SubKind : keepRich ? existing.SubKind : (draft.SubKind ?? existing.SubKind),
                    RichContent = newRich ? draft.RichContent : existing.RichContent,
                    SourceAppId = draft.SourceAppId ?? existing.SourceAppId,
                    UseCount = existing.UseCount + 1,
                    UpdatedAt = now,
                    RemoteFileState = null,
                };
                await UpsertItemTxAsync(c, tx, finalRow, ct);
                var isProt = finalRow.IsFavorite || finalRow.IsPinned;
                var nextEligible = existingSync.SyncEligible && (!finalRow.IsSensitive || allowSensitiveSync);
                nextSync = existingSync with
                {
                    ItemId = finalRow.Id,
                    IsPresent = true,
                    IsSensitive = finalRow.IsSensitive,
                    IsProtected = isProt,
                    SyncEligible = nextEligible,
                    ContentVerSeq = lamport,
                    ContentVerDevice = _deviceId,
                    LocalSeq = localSeq,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = "pending_state",
                    PrepError = null,
                    HistoryBackfill = false,
                    CloudBlobPolicy = existingSync.CloudBlobPolicy == "requested" ? "requested" : cloudPolicy,
                    LocalState = localState,
                    UpdatedAt = now,
                };
            }
            else
            {
                finalRow = new ClipboardItemRow(
                    draft.Id, draft.SyncKey, draft.Kind, draft.SubKind, null, draft.SourceAppId, draft.SourceRevision,
                    draft.ContentDeviceId, draft.ContentDeviceName, _deviceId, draft.Content, draft.RichContent,
                    draft.ContentHash, draft.PerceptualHash, draft.Summary,
                    draft.Kind == "text" ? draft.Content.EnumerateRunes().Count() : 0,
                    draft.SearchText, draft.FileTypes, draft.SizeBytes, draft.Width, draft.Height, null,
                    0, autoFavorite, false, draft.IsSensitive, null, null,
                    "windows", draft.CreatedAt, now, now);
                await UpsertItemTxAsync(c, tx, finalRow, ct);
                var eligible = !finalRow.IsSensitive || allowSensitiveSync;
                nextSync = new SyncItemRecord(
                    finalRow.SyncKey, "item", finalRow.Id,
                    (draft.IsPendingContent || keys is null) ? null : SyncCrypto.ItemKey(finalRow.SyncKey, keys.ItemKeySecret),
                    "local", true, finalRow.IsSensitive, autoFavorite,
                    lamport, _deviceId, lamport, _deviceId, lamport, _deviceId, lamport, _deviceId,
                    lamport, _deviceId, lamport, _deviceId, lamport, _deviceId,
                    localSeq, existingSync?.HubRev ?? 0, nowMs,
                    draft.IsPendingContent ? "pending_content" : "pending_state",
                    null, false, eligible,
                    cloudPolicy, localState, false, now);
            }

            await UpsertSyncItemTxAsync(c, tx, nextSync, ct);
            foreach (var b in preBlobs) await UpsertBlobTxAsync(c, tx, b, authoritativeCloud: false, ct);
            return finalRow;
        }, ct);

        if (!draft.IsPendingContent) await SealPendingItemsAsync(16, ct);
        return saved;
    }

    /// <summary>大文件/目录后台完成流式哈希与 ZIP 打包后，单事务将临时 UUIDv7 草稿原子升级或合并到确定性 UUIDv5 sync_key。</summary>
    public async Task<ClipboardItemRow> UpgradePendingContentDraftAsync(
        string draftSyncKey,
        ClipboardItemDraft finalDraft,
        BlobTransferRuntime blobs,
        long autoUploadLimitBytes,
        bool allowAutoUpload,
        bool allowSensitiveSync,
        CancellationToken ct = default)
    {
        var keys = await CurrentKeysAsync(ct);
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var preBlobs = new List<SyncItemBlobRecord>();

        if (keys is not null)
        {
            if (!string.IsNullOrWhiteSpace(finalDraft.LocalBlobFilePath) && File.Exists(finalDraft.LocalBlobFilePath))
            {
                preBlobs.Add(await blobs.IndexLocalFileAsync(
                    finalDraft.SyncKey, finalDraft.LocalBlobFilePath, "file", false, finalDraft.IsZip,
                    finalDraft.Summary, keys, ct));
            }
            if (!string.IsNullOrWhiteSpace(finalDraft.SourceIconPath) && File.Exists(finalDraft.SourceIconPath))
            {
                preBlobs.Add(await blobs.IndexLocalFileAsync(
                    finalDraft.SyncKey, finalDraft.SourceIconPath, "source_icon", true, false,
                    Path.GetFileName(finalDraft.SourceIconPath), keys, ct));
            }
        }

        var primaryBlob = preBlobs.FirstOrDefault(b => !b.Optional);
        var primaryBytes = primaryBlob?.PlaintextBytes ?? finalDraft.SizeBytes;
        var localState = (finalDraft.Kind == "files" && !finalDraft.IsZip) ? "external" : "managed";
        var cloudPolicy = primaryBlob is null
            ? "auto"
            : (!allowAutoUpload || autoUploadLimitBytes <= 0 || primaryBytes > autoUploadLimitBytes)
                ? "defer"
                : "auto";

        var saved = await _database.WriteAsync(async (c, tx) =>
        {
            var draftRow = await GetItemBySyncKeyTxAsync(c, tx, draftSyncKey, ct);
            var existingTarget = await GetItemBySyncKeyTxAsync(c, tx, finalDraft.SyncKey, ct);
            var existingSync = await GetSyncItemTxAsync(c, tx, finalDraft.SyncKey, ct);
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);

            // 清理临时草稿行（sync_items 级联删除并清理孤儿 sync_blobs）
            if (draftSyncKey != finalDraft.SyncKey)
            {
                await using (var delItem = c.CreateCommand())
                {
                    delItem.Transaction = tx;
                    delItem.CommandText = "DELETE FROM clipboard_items WHERE sync_key = $sk";
                    PurePasteDatabase.Add(delItem, "$sk", draftSyncKey);
                    await delItem.ExecuteNonQueryAsync(ct);
                }
                await using (var delSync = c.CreateCommand())
                {
                    delSync.Transaction = tx;
                    delSync.CommandText = "DELETE FROM sync_items WHERE sync_key = $sk";
                    PurePasteDatabase.Add(delSync, "$sk", draftSyncKey);
                    await delSync.ExecuteNonQueryAsync(ct);
                }
                await PruneUnreferencedBlobsTxAsync(c, tx, ct);
            }

            ClipboardItemRow finalRow;
            SyncItemRecord nextSync;
            if (existingTarget is not null && existingSync is not null && existingSync.IsPresent)
            {
                finalRow = existingTarget with
                {
                    Content = finalDraft.Content,
                    ContentHash = finalDraft.ContentHash,
                    SizeBytes = finalDraft.SizeBytes,
                    Summary = finalDraft.Summary,
                    SearchText = finalDraft.SearchText,
                    FileTypes = finalDraft.FileTypes,
                    UseCount = existingTarget.UseCount + 1,
                    UpdatedAt = now,
                    RemoteFileState = null,
                };
                await UpsertItemTxAsync(c, tx, finalRow, ct);
                var isProt = finalRow.IsFavorite || finalRow.IsPinned;
                var nextEligible = existingSync.SyncEligible && (!finalRow.IsSensitive || allowSensitiveSync);
                nextSync = existingSync with
                {
                    ItemId = finalRow.Id,
                    IsPresent = true,
                    IsSensitive = finalRow.IsSensitive,
                    IsProtected = isProt,
                    SyncEligible = nextEligible,
                    ContentVerSeq = lamport,
                    ContentVerDevice = _deviceId,
                    LocalSeq = localSeq,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = "pending_state",
                    PrepError = null,
                    HistoryBackfill = false,
                    CloudBlobPolicy = existingSync.CloudBlobPolicy == "requested" ? "requested" : cloudPolicy,
                    LocalState = localState,
                    UpdatedAt = now,
                };
            }
            else
            {
                // 保留用户在草稿期间可能添加的收藏/置顶/备注/分组
                var fav = draftRow?.IsFavorite ?? false;
                var pin = draftRow?.IsPinned ?? false;
                var note = draftRow?.Note;
                var groupId = draftRow?.GroupId;
                finalRow = new ClipboardItemRow(
                    draftRow?.Id ?? finalDraft.Id,
                    finalDraft.SyncKey, "files", null, groupId, finalDraft.SourceAppId, finalDraft.SourceRevision,
                    finalDraft.ContentDeviceId, finalDraft.ContentDeviceName, _deviceId,
                    finalDraft.Content, null, finalDraft.ContentHash, null,
                    finalDraft.Summary, 0, finalDraft.SearchText, finalDraft.FileTypes,
                    finalDraft.SizeBytes, null, null, null,
                    0, fav, pin, finalDraft.IsSensitive, note, null,
                    "windows", draftRow?.CreatedAt ?? finalDraft.CreatedAt, now, now);
                await UpsertItemTxAsync(c, tx, finalRow, ct);
                var eligible = !finalRow.IsSensitive || allowSensitiveSync;
                nextSync = new SyncItemRecord(
                    finalRow.SyncKey, "item", finalRow.Id,
                    keys is null ? null : SyncCrypto.ItemKey(finalRow.SyncKey, keys.ItemKeySecret),
                    "local", true, finalRow.IsSensitive, fav || pin,
                    lamport, _deviceId, lamport, _deviceId, lamport, _deviceId, lamport, _deviceId,
                    lamport, _deviceId, lamport, _deviceId, lamport, _deviceId,
                    localSeq, existingSync?.HubRev ?? 0, nowMs,
                    "pending_state", null, false, eligible,
                    cloudPolicy, localState, false, now);
            }

            await UpsertSyncItemTxAsync(c, tx, nextSync, ct);
            foreach (var b in preBlobs) await UpsertBlobTxAsync(c, tx, b, authoritativeCloud: false, ct);
            return finalRow;
        }, ct);

        await SealPendingItemsAsync(16, ct);
        return saved;
    }

    /// <summary>后台大文件草稿哈希/打包失败时显式进入 failed 状态，避免永久卡死在 pending_content。</summary>
    public Task MarkDraftPrepErrorAsync(string syncKey, string error, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var trimmed = string.IsNullOrWhiteSpace(error) ? "draft_preparation_failed" : error.Trim();
            var msg = trimmed[..Math.Min(200, trimmed.Length)];
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_items SET prep_state = 'failed', prep_error = $err, updated_at = $now WHERE sync_key = $sk AND prep_state = 'pending_content'";
            PurePasteDatabase.Add(cmd, "$err", msg);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$sk", syncKey);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>记录卡片重用；开启“复制/粘贴后刷新时间”时同步推进 content CRDT 版本并触发重封推送。</summary>
    public async Task<bool> RecordReuseAsync(string idOrSyncKey, bool refreshUpdatedAt, CancellationToken ct = default)
    {
        var needsSync = await _database.WriteAsync(async (c, tx) =>
        {
            var cur = await GetItemByIdOrSyncKeyTxAsync(c, tx, idOrSyncKey, ct);
            if (cur is null) return false;
            var now = Rfc3339Milliseconds.Now();
            if (!refreshUpdatedAt)
            {
                await using var cntCmd = c.CreateCommand();
                cntCmd.Transaction = tx;
                cntCmd.CommandText = "UPDATE clipboard_items SET use_count = use_count + 1 WHERE id = $id";
                PurePasteDatabase.Add(cntCmd, "$id", cur.Id);
                await cntCmd.ExecuteNonQueryAsync(ct);
                return false;
            }

            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            await using (var updItem = c.CreateCommand())
            {
                updItem.Transaction = tx;
                updItem.CommandText = "UPDATE clipboard_items SET use_count = use_count + 1, updated_at = $now, updated_by_device_id = $dev WHERE id = $id";
                PurePasteDatabase.Add(updItem, "$now", now);
                PurePasteDatabase.Add(updItem, "$dev", _deviceId);
                PurePasteDatabase.Add(updItem, "$id", cur.Id);
                await updItem.ExecuteNonQueryAsync(ct);
            }

            var oldSync = await GetSyncItemTxAsync(c, tx, cur.SyncKey, ct);
            if (oldSync is null || !oldSync.IsPresent || oldSync.PrepState == "pending_content"
                || (oldSync.PrepState == "failed" && string.IsNullOrEmpty(oldSync.ItemKey)))
            {
                return false;
            }

            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
            await UpsertSyncItemTxAsync(c, tx, oldSync with
            {
                ContentVerSeq = lamport,
                ContentVerDevice = _deviceId,
                LocalSeq = localSeq,
                PayloadUpdatedAtMs = nowMs,
                PrepState = "pending_state",
                PrepError = null,
                HistoryBackfill = false,
                UpdatedAt = now,
            }, ct);
            return true;
        }, ct);

        if (needsSync) await SealPendingItemsAsync(4, ct);
        return needsSync;
    }

    public async Task<bool> MutateMetadataAsync(
        string idOrSyncKey,
        IReadOnlyDictionary<string, object?> changes,
        bool allowSensitiveSync = false,
        CancellationToken ct = default)
    {
        if (changes.Count == 0) return false;
        var updated = await _database.WriteAsync(async (c, tx) =>
        {
            var cur = await GetItemByIdOrSyncKeyTxAsync(c, tx, idOrSyncKey, ct);
            if (cur is null) return false;
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
            var oldSync = await GetSyncItemTxAsync(c, tx, cur.SyncKey, ct) ?? new SyncItemRecord(
                cur.SyncKey, "item", cur.Id, null, "local", true, cur.IsSensitive, cur.IsFavorite || cur.IsPinned,
                1, cur.ContentDeviceId, 1, cur.ContentDeviceId, 0, "", 0, "", 0, "", 0, "", 0, "",
                0, 0, nowMs, "pending_state", null, false, !cur.IsSensitive || allowSensitiveSync,
                "auto", "managed", false, now);

            var nextItem = cur with { UpdatedByDeviceId = _deviceId, MetaUpdatedAt = now };
            var nextSync = oldSync;
            var becameIneligibleSensitive = false;
            foreach (var (k, v) in changes)
            {
                switch (k)
                {
                    case "is_favorite":
                        nextItem = nextItem with { IsFavorite = Convert.ToBoolean(v) };
                        nextSync = nextSync with { FavoriteVerSeq = lamport, FavoriteVerDevice = _deviceId };
                        break;
                    case "is_pinned":
                        nextItem = nextItem with { IsPinned = Convert.ToBoolean(v) };
                        nextSync = nextSync with { PinnedVerSeq = lamport, PinnedVerDevice = _deviceId };
                        break;
                    case "note":
                        var text = v is string s && !string.IsNullOrWhiteSpace(s) ? s.Trim() : null;
                        nextItem = nextItem with { Note = text };
                        nextSync = nextSync with { NoteVerSeq = lamport, NoteVerDevice = _deviceId };
                        break;
                    case "group_id":
                        nextItem = nextItem with { GroupId = v as string };
                        nextSync = nextSync with { GroupRefVerSeq = lamport, GroupRefVerDevice = _deviceId };
                        break;
                    case "is_sensitive":
                        var nextSens = Convert.ToBoolean(v);
                        nextItem = nextItem with { IsSensitive = nextSens };
                        nextSync = nextSync with { SensitiveVerSeq = lamport, SensitiveVerDevice = _deviceId };
                        if (nextSens && !allowSensitiveSync)
                        {
                            becameIneligibleSensitive = true;
                            nextSync = nextSync with { PresenceVerSeq = lamport, PresenceVerDevice = _deviceId };
                        }
                        break;
                }
            }
            await UpsertItemTxAsync(c, tx, nextItem, ct);
            var isProt = nextItem.IsFavorite || nextItem.IsPinned;
            var nextEligible = becameIneligibleSensitive ? false : oldSync.SyncEligible;
            await UpsertSyncItemTxAsync(c, tx, nextSync with
            {
                ItemId = nextItem.Id,
                IsPresent = true,
                IsSensitive = nextItem.IsSensitive,
                IsProtected = isProt,
                SyncEligible = nextEligible,
                LocalSeq = localSeq,
                PayloadUpdatedAtMs = nowMs,
                PrepState = "pending_state",
                PrepError = null,
                HistoryBackfill = false,
                UpdatedAt = now,
            }, ct);
            return true;
        }, ct);

        if (updated) await SealPendingItemsAsync(8, ct);
        return updated;
    }

    public async Task<bool> DeleteItemAsync(
        string idOrSyncKey, bool deleteFavorites, bool onlyInFavoriteGroup, bool currentScopeIsFavorite, CancellationToken ct = default)
    {
        var (deleted, syncKeyToClean, paths) = await _database.WriteAsync(async (c, tx) =>
        {
            var cur = await GetItemByIdOrSyncKeyTxAsync(c, tx, idOrSyncKey, ct);
            if (cur is null) return (false, string.Empty, new List<string>());
            if (cur.IsFavorite && (!deleteFavorites || (onlyInFavoriteGroup && !currentScopeIsFavorite)))
                return (false, string.Empty, new List<string>());

            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);

            // 仅清理非共享内容 Blob（绝不删除其他条目共享的 source_icon）
            var localPaths = (await BlobsForItemTxAsync(c, tx, cur.SyncKey, ct))
                .Where(b => !b.Optional && !string.IsNullOrWhiteSpace(b.LocalPath))
                .Select(b => b.LocalPath!)
                .ToList();
            if (cur.Kind == "image") localPaths.Add(Path.Combine(_dataRoot, cur.Content));
            if (!string.IsNullOrWhiteSpace(cur.ThumbnailFile)) localPaths.Add(Path.Combine(_dataRoot, cur.ThumbnailFile));

            await using (var del = c.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM clipboard_items WHERE id = $id";
                PurePasteDatabase.Add(del, "$id", cur.Id);
                await del.ExecuteNonQueryAsync(ct);
            }
            await using (var clearBlobs = c.CreateCommand())
            {
                clearBlobs.Transaction = tx;
                clearBlobs.CommandText = "DELETE FROM sync_item_blobs WHERE sync_key = $sk";
                PurePasteDatabase.Add(clearBlobs, "$sk", cur.SyncKey);
                await clearBlobs.ExecuteNonQueryAsync(ct);
            }
            await PruneUnreferencedBlobsTxAsync(c, tx, ct);

            var old = await GetSyncItemTxAsync(c, tx, cur.SyncKey, ct) ?? new SyncItemRecord(
                cur.SyncKey, "item", null, null, "local", false, false, false,
                0, "", 0, "", 0, "", 0, "", 0, "", 0, "", 0, "",
                0, 0, nowMs, "pending_state", null, false, true, "auto", "managed", false, now);
            await UpsertSyncItemTxAsync(c, tx, old with
            {
                ItemId = null,
                IsPresent = false,
                IsProtected = false,
                PresenceVerSeq = lamport,
                PresenceVerDevice = _deviceId,
                LocalSeq = localSeq,
                PayloadUpdatedAtMs = nowMs,
                PrepState = "pending_state",
                PrepError = null,
                HistoryBackfill = false,
                NeedsBlobPull = false,
                UpdatedAt = now,
            }, ct);
            return (true, cur.SyncKey, localPaths);
        }, ct);

        if (deleted)
        {
            var iconsPrefix = Path.GetFullPath(Path.Combine(_dataRoot, "app-icons")) + Path.DirectorySeparatorChar;
            foreach (var p in paths)
            {
                var full = Path.GetFullPath(p);
                if (!full.StartsWith(iconsPrefix, StringComparison.OrdinalIgnoreCase))
                    TryDeleteOwnedFile(full);
            }
            // 删除整棵 received/<syncKey>/（同时包含 archive.zip 与 extracted/）
            if (!string.IsNullOrWhiteSpace(syncKeyToClean))
                TryDeleteOwnedFile(Path.Combine(_dataRoot, "received", syncKeyToClean));
            await SealPendingItemsAsync(8, ct);
        }
        return deleted;
    }

    public async Task UpsertGroupAsync(GroupUpsertInput group, CancellationToken ct = default)
    {
        await _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);

            await using (var cmd = c.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = """
                    INSERT INTO clipboard_groups(id, name, icon, is_hidden, sort_order, created_at, updated_at)
                    VALUES($id, $name, $icon, $hidden, $sort, $created, $updated)
                    ON CONFLICT(id) DO UPDATE SET
                      name = excluded.name, icon = excluded.icon, is_hidden = excluded.is_hidden,
                      sort_order = excluded.sort_order, updated_at = excluded.updated_at
                    """;
                PurePasteDatabase.Add(cmd, "$id", group.Id);
                PurePasteDatabase.Add(cmd, "$name", group.Name);
                PurePasteDatabase.Add(cmd, "$icon", group.Icon);
                PurePasteDatabase.Add(cmd, "$hidden", group.IsHidden ? 1 : 0);
                PurePasteDatabase.Add(cmd, "$sort", group.SortOrder);
                PurePasteDatabase.Add(cmd, "$created", group.CreatedAt);
                PurePasteDatabase.Add(cmd, "$updated", group.UpdatedAt);
                await cmd.ExecuteNonQueryAsync(ct);
            }
            var old = await GetSyncItemTxAsync(c, tx, group.Id, ct);
            await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                group.Id, "group", group.Id, null, "local", true, false, true,
                lamport, _deviceId, lamport, _deviceId, 0, "", 0, "", 0, "", 0, "", 0, "",
                localSeq, 0, nowMs, "pending_state", null, false, true, "auto", "managed", false, now)) with
            {
                ItemId = group.Id,
                IsPresent = true,
                IsProtected = true,
                SyncEligible = true,
                ContentVerSeq = lamport,
                ContentVerDevice = _deviceId,
                PresenceVerSeq = old is null || !old.IsPresent ? lamport : old.PresenceVerSeq,
                PresenceVerDevice = old is null || !old.IsPresent ? _deviceId : old.PresenceVerDevice,
                LocalSeq = localSeq,
                PayloadUpdatedAtMs = nowMs,
                PrepState = "pending_state",
                PrepError = null,
                HistoryBackfill = false,
                UpdatedAt = now,
            }, ct);
        }, ct);
        await SealPendingItemsAsync(8, ct);
    }

    public async Task<bool> DeleteGroupAsync(string groupId, CancellationToken ct = default)
    {
        var deleted = await _database.WriteAsync(async (c, tx) =>
        {
            await using (var del = c.CreateCommand())
            {
                del.Transaction = tx;
                del.CommandText = "DELETE FROM clipboard_groups WHERE id = $id";
                PurePasteDatabase.Add(del, "$id", groupId);
                if (await del.ExecuteNonQueryAsync(ct) == 0) return false;
            }
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
            var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
            var old = await GetSyncItemTxAsync(c, tx, groupId, ct);
            await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                groupId, "group", null, null, "local", false, false, true,
                0, "", lamport, _deviceId, 0, "", 0, "", 0, "", 0, "", 0, "",
                localSeq, 0, nowMs, "pending_state", null, false, true, "auto", "managed", false, now)) with
            {
                ItemId = null,
                IsPresent = false,
                IsProtected = true,
                SyncEligible = true,
                PresenceVerSeq = lamport,
                PresenceVerDevice = _deviceId,
                LocalSeq = localSeq,
                PayloadUpdatedAtMs = nowMs,
                PrepState = "pending_state",
                PrepError = null,
                HistoryBackfill = false,
                UpdatedAt = now,
            }, ct);
            return true;
        }, ct);
        if (deleted) await SealPendingItemsAsync(8, ct);
        return deleted;
    }

    /// <summary>更新当前同步空间显示名并写入 `entity_kind = 'space'` 端到端加密快照元数据。</summary>
    public async Task<string> UpdateSpaceNameAsync(string rawName, CancellationToken ct = default)
    {
        var trimmed = (rawName ?? string.Empty).Trim();
        if (trimmed.Length > 80) trimmed = trimmed[..80];
        var effective = string.IsNullOrWhiteSpace(trimmed) ? "我的同步空间" : trimmed;
        var keys = await CurrentKeysAsync(ct);

        await _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            string spaceId = string.Empty;
            await using (var q = c.CreateCommand())
            {
                q.Transaction = tx;
                q.CommandText = "SELECT space_id FROM sync_state WHERE singleton_id = 1";
                spaceId = (await q.ExecuteScalarAsync(ct) as string ?? string.Empty).Trim().ToLowerInvariant();
            }
            await using (var upd = c.CreateCommand())
            {
                upd.Transaction = tx;
                upd.CommandText = "UPDATE sync_state SET space_name = $sname, updated_at = $now WHERE singleton_id = 1";
                PurePasteDatabase.Add(upd, "$sname", effective);
                PurePasteDatabase.Add(upd, "$now", now);
                await upd.ExecuteNonQueryAsync(ct);
            }
            if (!string.IsNullOrEmpty(spaceId))
            {
                var syncKey = SyncCrypto.SpaceSyncKey(spaceId);
                var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
                var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
                var old = await GetSyncItemTxAsync(c, tx, syncKey, ct);
                var itemKey = keys is not null ? SyncCrypto.ItemKey(syncKey, keys.ItemKeySecret) : old?.ItemKey;
                await UpsertSyncItemTxAsync(c, tx, (old ?? new SyncItemRecord(
                    syncKey, "space", spaceId, itemKey, "local", true, false, true,
                    lamport, _deviceId, lamport, _deviceId, 0, "", 0, "", 0, "", 0, "", 0, "",
                    localSeq, 0, nowMs, "pending_state", null, false, true, "auto", "managed", false, now)) with
                {
                    EntityKind = "space",
                    ItemId = spaceId,
                    ItemKey = itemKey,
                    IsPresent = true,
                    IsSensitive = false,
                    IsProtected = true,
                    SyncEligible = true,
                    ContentVerSeq = lamport,
                    ContentVerDevice = _deviceId,
                    PresenceVerSeq = lamport,
                    PresenceVerDevice = _deviceId,
                    LocalSeq = localSeq,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = "pending_state",
                    PrepError = null,
                    HistoryBackfill = false,
                    UpdatedAt = now,
                }, ct);
            }
        }, ct);

        await SealPendingItemsAsync(4, ct);
        return effective;
    }

    public async Task<int> SealPendingItemsAsync(int limit = 64, CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await CurrentKeysAsync(ct);
        if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return 0;

        var pending = await _database.ReadAsync(c => QuerySyncItemsAsync(
            c, $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE prep_state = 'pending_state' ORDER BY local_seq ASC LIMIT $lim",
            cmd => PurePasteDatabase.Add(cmd, "$lim", limit), ct), ct);
        if (pending.Count == 0) return 0;

        var sealedCount = 0;
        foreach (var si in pending)
        {
            var now = Rfc3339Milliseconds.Now();
            try
            {
                var itemKey = SyncCrypto.ItemKey(si.SyncKey, keys.ItemKeySecret);
                byte[] plainBytes;
                bool sealedDeleted;
                bool sealedProtected;

                if (si.EntityKind == "space")
                {
                    var sid = state.SpaceId.ToLowerInvariant();
                    if (string.IsNullOrEmpty(sid) || !string.Equals(si.SyncKey, SyncCrypto.SpaceSyncKey(sid), StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException("space_sync_key_mismatch");
                    var effectiveName = (state.SpaceName ?? string.Empty).Trim();
                    if (effectiveName.Length > 80) effectiveName = effectiveName[..80];
                    if (string.IsNullOrWhiteSpace(effectiveName)) effectiveName = "我的同步空间";
                    var payload = new SpaceSnapshotPayload(
                        3, "space", si.SyncKey, true,
                        new CrdtGroupVersions(new(si.ContentVerSeq, si.ContentVerDevice), new(si.PresenceVerSeq, si.PresenceVerDevice)),
                        new SnapshotSpaceBody(sid, effectiveName, now),
                        Array.Empty<SnapshotBlobDescriptor>());
                    plainBytes = JsonSerializer.SerializeToUtf8Bytes(payload, ProtocolV3Constants.JsonOptions);
                    sealedDeleted = false;
                    sealedProtected = true;
                }
                else if (si.EntityKind == "group")
                {
                    var grp = si.IsPresent ? await GetGroupAsync(si.SyncKey, ct) : null;
                    var present = si.IsPresent && grp is not null;
                    var payload = new GroupSnapshotPayload(
                        3, "group", si.SyncKey, present,
                        new CrdtGroupVersions(new(si.ContentVerSeq, si.ContentVerDevice), new(si.PresenceVerSeq, si.PresenceVerDevice)),
                        grp is null ? null : new SnapshotGroupBody(grp.Id, grp.Name, grp.Icon, grp.IsHidden, grp.SortOrder, grp.CreatedAt, grp.UpdatedAt));
                    plainBytes = JsonSerializer.SerializeToUtf8Bytes(payload, ProtocolV3Constants.JsonOptions);
                    sealedDeleted = !present;
                    sealedProtected = true;
                }
                else
                {
                    var row = si.IsPresent ? await GetItemBySyncKeyAsync(si.SyncKey, ct) : null;
                    // 已同步过的条目在关闭敏感同步时转为敏感：向远端封墓碑（保留本地卡片）
                    var remoteTombstoneForSensitive = si.IsPresent && !si.SyncEligible && await HasEverSyncedAsync(si.SyncKey, ct);
                    var present = si.IsPresent && row is not null && !remoteTombstoneForSensitive;
                    var blobs = present
                        ? (await BlobsForItemAsync(si.SyncKey, ct)).Select(b => new SnapshotBlobDescriptor(
                            b.BlobId, b.Role, b.Optional, b.PlaintextSha256, b.PlaintextBytes, b.CiphertextBytes, b.ChunkSize, b.ChunkCount, b.IsZip, b.FileName))
                            .OrderBy(b => b.BlobId, StringComparer.Ordinal).ToArray()
                        : Array.Empty<SnapshotBlobDescriptor>();
                    SnapshotItemBody? body = null;
                    if (present && row is not null)
                    {
                        var app = row.SourceAppId is null ? null : await GetAppAsync(row.SourceAppId, ct);
                        body = new SnapshotItemBody(
                            row.Kind, row.SubKind, row.GroupId, app,
                            row.ContentDeviceId, row.ContentDeviceName, row.UpdatedByDeviceId,
                            row.Kind == "text" ? row.Content : string.Empty,
                            row.SearchText, row.RichContent, row.ContentHash, row.Summary, row.TextCharCount,
                            row.FileTypes, row.SizeBytes, row.Width, row.Height, row.UseCount,
                            row.IsFavorite, row.IsPinned, row.IsSensitive, row.Note, row.Platform,
                            row.CreatedAt, row.UpdatedAt, row.MetaUpdatedAt);
                    }
                    var payload = new ItemSnapshotPayload(
                        3, "item", si.SyncKey, present,
                        new CrdtItemVersions(
                            new(si.ContentVerSeq, si.ContentVerDevice), new(si.PresenceVerSeq, si.PresenceVerDevice),
                            new(si.FavoriteVerSeq, si.FavoriteVerDevice), new(si.PinnedVerSeq, si.PinnedVerDevice),
                            new(si.NoteVerSeq, si.NoteVerDevice), new(si.GroupRefVerSeq, si.GroupRefVerDevice),
                            new(si.SensitiveVerSeq, si.SensitiveVerDevice)),
                        body, blobs);
                    plainBytes = JsonSerializer.SerializeToUtf8Bytes(payload, ProtocolV3Constants.JsonOptions);
                    sealedDeleted = !present;
                    sealedProtected = present && si.IsProtected;
                }

                if (plainBytes.Length > ProtocolV3Constants.MaxSnapshotPlaintextBytes)
                {
                    await _database.WriteAsync((c, tx) => UpsertSyncItemTxAsync(c, tx, si with
                    {
                        ItemKey = itemKey,
                        PrepState = "failed",
                        PrepError = "payload_too_large",
                        UpdatedAt = now
                    }, ct), ct);
                    continue;
                }

                var (prepared, flags) = SyncCrypto.PrepareCompressiblePayload(plainBytes);
                var aad = SyncCrypto.ItemSnapshotAadBytes(state.SpaceId, state.KeyEpoch, itemKey, si.EntityKind, sealedDeleted, sealedProtected, flags);
                var envelope = SyncCrypto.SealEnvelope(prepared, keys.EncKey, aad, flags);
                var sha = SyncCrypto.Sha256Hex(envelope);

                await _database.WriteAsync(async (c, tx) =>
                {
                    var seq = si.LocalSeq > 0 ? si.LocalSeq : await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
                    await UpsertSyncItemTxAsync(c, tx, si with
                    {
                        ItemKey = itemKey,
                        LocalSeq = seq,
                        PrepState = "ready",
                        PrepError = null,
                        UpdatedAt = now,
                    }, ct);
                    await UpsertPayloadTxAsync(c, tx, new SyncItemPayloadRecord(si.SyncKey, state.KeyEpoch, sealedDeleted, sealedProtected, envelope, sha, now), ct);
                }, ct);
                sealedCount++;
            }
            catch (Exception ex)
            {
                var rawErr = string.IsNullOrWhiteSpace(ex.Message) ? ex.GetType().Name : ex.Message;
                await _database.WriteAsync((c, tx) => UpsertSyncItemTxAsync(c, tx, si with
                {
                    PrepState = "failed",
                    PrepError = rawErr[..Math.Min(200, rawErr.Length)],
                    UpdatedAt = now
                }, ct), ct);
            }
        }
        return sealedCount;
    }

    // --- Shared Tx Helpers & Readers ---

    private async Task<ItemSnapshotPayload?> BuildLocalSnapshotTxAsync(
        SqliteConnection c, SqliteTransaction tx, string syncKey, SyncItemRecord? si, ClipboardItemRow? row,
        IReadOnlyList<SyncItemBlobRecord> blobs, CancellationToken ct)
    {
        if (si is null) return null;
        var present = si.IsPresent && row is not null;
        SnapshotItemBody? body = null;
        if (row is not null)
        {
            var app = row.SourceAppId is null ? null : await GetAppTxAsync(c, tx, row.SourceAppId, ct);
            body = new SnapshotItemBody(
                row.Kind, row.SubKind, row.GroupId, app,
                row.ContentDeviceId, row.ContentDeviceName, row.UpdatedByDeviceId,
                row.Kind == "text" ? row.Content : string.Empty,
                row.SearchText, row.RichContent, row.ContentHash, row.Summary, row.TextCharCount,
                row.FileTypes, row.SizeBytes, row.Width, row.Height, row.UseCount,
                row.IsFavorite, row.IsPinned, row.IsSensitive, row.Note, row.Platform,
                row.CreatedAt, row.UpdatedAt, row.MetaUpdatedAt);
        }
        return new ItemSnapshotPayload(
            3, "item", syncKey, present,
            new CrdtItemVersions(
                new(si.ContentVerSeq, si.ContentVerDevice), new(si.PresenceVerSeq, si.PresenceVerDevice),
                new(si.FavoriteVerSeq, si.FavoriteVerDevice), new(si.PinnedVerSeq, si.PinnedVerDevice),
                new(si.NoteVerSeq, si.NoteVerDevice), new(si.GroupRefVerSeq, si.GroupRefVerDevice),
                new(si.SensitiveVerSeq, si.SensitiveVerDevice)),
            body,
            blobs.Select(b => new SnapshotBlobDescriptor(
                b.BlobId, b.Role, b.Optional, b.PlaintextSha256, b.PlaintextBytes, b.CiphertextBytes, b.ChunkSize, b.ChunkCount, b.IsZip, b.FileName))
                .OrderBy(b => b.BlobId, StringComparer.Ordinal).ToArray());
    }

    /// <summary>仅当 CRDT 合并产物确实携带 remote 缺失的语义状态时才触发重封重推，杜绝跨端平局乒乓。</summary>
    private static bool SnapshotNeedsRepush(ItemSnapshotPayload merged, ItemSnapshotPayload remote)
    {
        if (merged.IsPresent != remote.IsPresent || merged.Versions != remote.Versions) return true;
        if (!merged.Blobs.Select(b => b.BlobId).SequenceEqual(remote.Blobs.Select(b => b.BlobId), StringComparer.Ordinal)) return true;
        if (!merged.IsPresent) return false;
        if (merged.Item is null) return false;
        if (remote.Item is null) return true;
        var m = merged.Item;
        var r = remote.Item;
        if (m.IsFavorite != r.IsFavorite || m.IsPinned != r.IsPinned || m.Note != r.Note ||
            m.GroupId != r.GroupId || m.IsSensitive != r.IsSensitive)
            return true;
        if (m.Kind == "text" && (m.Content != r.Content || m.RichContent != r.RichContent || m.SubKind != r.SubKind))
            return true;
        return false;
    }

    private void TryDeleteOwnedFile(string path)
    {
        try
        {
            var full = Path.GetFullPath(path);
            if (!full.StartsWith(Path.GetFullPath(_dataRoot) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) return;
            if (File.Exists(full)) File.Delete(full);
            else if (Directory.Exists(full)) Directory.Delete(full, true);
        }
        catch { }
    }

    private static async Task UpsertAppTxAsync(
        SqliteConnection c, SqliteTransaction tx, string id, string name, string? iconHash, string? start, string? end, string platform, string now, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT INTO clipboard_apps(id, name, icon_hash, accent_start, accent_end, platform, created_at, updated_at)
            VALUES($id, $name, $hash, $s, $e, $plat, $now, $now)
            ON CONFLICT(id) DO UPDATE SET
              name = excluded.name,
              icon_hash = COALESCE(excluded.icon_hash, clipboard_apps.icon_hash),
              accent_start = COALESCE(excluded.accent_start, clipboard_apps.accent_start),
              accent_end = COALESCE(excluded.accent_end, clipboard_apps.accent_end),
              updated_at = excluded.updated_at
            """;
        PurePasteDatabase.Add(cmd, "$id", id);
        PurePasteDatabase.Add(cmd, "$name", string.IsNullOrWhiteSpace(name) ? id : name);
        PurePasteDatabase.Add(cmd, "$hash", iconHash);
        PurePasteDatabase.Add(cmd, "$s", start);
        PurePasteDatabase.Add(cmd, "$e", end);
        PurePasteDatabase.Add(cmd, "$plat", platform is "macos" or "windows" or "android" ? platform : "windows");
        PurePasteDatabase.Add(cmd, "$now", now);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task UpsertItemTxAsync(SqliteConnection c, SqliteTransaction tx, ClipboardItemRow r, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT INTO clipboard_items(
              id, sync_key, kind, sub_kind, group_id, source_app_id, source_revision,
              content_device_id, content_device_name, updated_by_device_id,
              content, rich_content, content_hash, perceptual_hash, summary,
              text_char_count, search_text, file_types, size_bytes, width, height,
              thumbnail_file, use_count, is_favorite, is_pinned, is_sensitive,
              note, remote_file_state, platform, created_at, updated_at, meta_updated_at)
            VALUES(
              $id, $sk, $kind, $sub, $gid, $app, $rev,
              $cdev, $cname, $udev,
              $content, $rich, $chash, $phash, $sum,
              $chars, $search, $ftypes, $sz, $w, $h,
              $thumb, $use, $fav, $pin, $sens,
              $note, $rfs, $plat, $cat, $uat, $mat)
            ON CONFLICT(sync_key) DO UPDATE SET
              sub_kind = excluded.sub_kind, group_id = excluded.group_id, source_app_id = excluded.source_app_id,
              content_device_id = excluded.content_device_id, content_device_name = excluded.content_device_name,
              updated_by_device_id = excluded.updated_by_device_id,
              content = excluded.content, rich_content = excluded.rich_content, content_hash = excluded.content_hash,
              summary = excluded.summary, text_char_count = excluded.text_char_count, search_text = excluded.search_text,
              file_types = excluded.file_types, size_bytes = excluded.size_bytes,
              width = COALESCE(excluded.width, clipboard_items.width),
              height = COALESCE(excluded.height, clipboard_items.height),
              thumbnail_file = COALESCE(excluded.thumbnail_file, clipboard_items.thumbnail_file),
              use_count = excluded.use_count, is_favorite = excluded.is_favorite, is_pinned = excluded.is_pinned,
              is_sensitive = excluded.is_sensitive, note = excluded.note,
              remote_file_state = excluded.remote_file_state, platform = excluded.platform,
              created_at = excluded.created_at, updated_at = excluded.updated_at, meta_updated_at = excluded.meta_updated_at
            """;
        PurePasteDatabase.Add(cmd, "$id", r.Id);
        PurePasteDatabase.Add(cmd, "$sk", r.SyncKey);
        PurePasteDatabase.Add(cmd, "$kind", r.Kind);
        PurePasteDatabase.Add(cmd, "$sub", r.SubKind);
        PurePasteDatabase.Add(cmd, "$gid", r.GroupId);
        PurePasteDatabase.Add(cmd, "$app", r.SourceAppId);
        PurePasteDatabase.Add(cmd, "$rev", r.SourceRevision);
        PurePasteDatabase.Add(cmd, "$cdev", r.ContentDeviceId);
        PurePasteDatabase.Add(cmd, "$cname", r.ContentDeviceName);
        PurePasteDatabase.Add(cmd, "$udev", r.UpdatedByDeviceId);
        PurePasteDatabase.Add(cmd, "$content", r.Content);
        PurePasteDatabase.Add(cmd, "$rich", r.RichContent);
        PurePasteDatabase.Add(cmd, "$chash", r.ContentHash);
        PurePasteDatabase.Add(cmd, "$phash", r.PerceptualHash);
        PurePasteDatabase.Add(cmd, "$sum", r.Summary);
        PurePasteDatabase.Add(cmd, "$chars", r.TextCharCount);
        PurePasteDatabase.Add(cmd, "$search", r.SearchText);
        PurePasteDatabase.Add(cmd, "$ftypes", r.FileTypes);
        PurePasteDatabase.Add(cmd, "$sz", r.SizeBytes);
        PurePasteDatabase.Add(cmd, "$w", r.Width);
        PurePasteDatabase.Add(cmd, "$h", r.Height);
        PurePasteDatabase.Add(cmd, "$thumb", r.ThumbnailFile);
        PurePasteDatabase.Add(cmd, "$use", r.UseCount);
        PurePasteDatabase.Add(cmd, "$fav", r.IsFavorite ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$pin", r.IsPinned ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$sens", r.IsSensitive ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$note", r.Note);
        PurePasteDatabase.Add(cmd, "$rfs", r.RemoteFileState == "downloading" ? "available" : r.RemoteFileState);
        PurePasteDatabase.Add(cmd, "$plat", r.Platform is "macos" or "windows" or "android" ? r.Platform : "windows");
        PurePasteDatabase.Add(cmd, "$cat", r.CreatedAt);
        PurePasteDatabase.Add(cmd, "$uat", r.UpdatedAt);
        PurePasteDatabase.Add(cmd, "$mat", r.MetaUpdatedAt);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task UpsertSyncItemTxAsync(SqliteConnection c, SqliteTransaction tx, SyncItemRecord s, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT INTO sync_items(
              sync_key, entity_kind, item_id, item_key, origin, is_present, is_sensitive, is_protected,
              content_ver_seq, content_ver_device, presence_ver_seq, presence_ver_device,
              favorite_ver_seq, favorite_ver_device, pinned_ver_seq, pinned_ver_device,
              note_ver_seq, note_ver_device, group_ref_ver_seq, group_ref_ver_device,
              sensitive_ver_seq, sensitive_ver_device, local_seq, hub_rev, payload_updated_at_ms,
              prep_state, prep_error, history_backfill, sync_eligible,
              cloud_blob_policy, local_state, needs_blob_pull, updated_at)
            VALUES(
              $sk, $ek, $iid, $ik, $org, $pres, $sens, $prot,
              $cs, $cd, $ps, $pd, $fs, $fd, $pis, $pid, $ns, $nd, $gs, $gd, $ss, $sd,
              $ls, $hr, $pms, $pst, $perr, $hb, $elig, $cbp, $lst, $nbp, $uat)
            ON CONFLICT(sync_key) DO UPDATE SET
              item_id = excluded.item_id, item_key = excluded.item_key, origin = excluded.origin,
              is_present = excluded.is_present, is_sensitive = excluded.is_sensitive, is_protected = excluded.is_protected,
              content_ver_seq = excluded.content_ver_seq, content_ver_device = excluded.content_ver_device,
              presence_ver_seq = excluded.presence_ver_seq, presence_ver_device = excluded.presence_ver_device,
              favorite_ver_seq = excluded.favorite_ver_seq, favorite_ver_device = excluded.favorite_ver_device,
              pinned_ver_seq = excluded.pinned_ver_seq, pinned_ver_device = excluded.pinned_ver_device,
              note_ver_seq = excluded.note_ver_seq, note_ver_device = excluded.note_ver_device,
              group_ref_ver_seq = excluded.group_ref_ver_seq, group_ref_ver_device = excluded.group_ref_ver_device,
              sensitive_ver_seq = excluded.sensitive_ver_seq, sensitive_ver_device = excluded.sensitive_ver_device,
              local_seq = excluded.local_seq, hub_rev = excluded.hub_rev, payload_updated_at_ms = excluded.payload_updated_at_ms,
              prep_state = excluded.prep_state, prep_error = excluded.prep_error,
              history_backfill = excluded.history_backfill,
              sync_eligible = excluded.sync_eligible,
              cloud_blob_policy = excluded.cloud_blob_policy, local_state = excluded.local_state,
              needs_blob_pull = excluded.needs_blob_pull, updated_at = excluded.updated_at
            """;
        PurePasteDatabase.Add(cmd, "$sk", s.SyncKey);
        PurePasteDatabase.Add(cmd, "$ek", s.EntityKind);
        PurePasteDatabase.Add(cmd, "$iid", s.ItemId);
        PurePasteDatabase.Add(cmd, "$ik", s.ItemKey);
        PurePasteDatabase.Add(cmd, "$org", s.Origin);
        PurePasteDatabase.Add(cmd, "$pres", s.IsPresent ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$sens", s.IsSensitive ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$prot", s.IsProtected ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$cs", s.ContentVerSeq); PurePasteDatabase.Add(cmd, "$cd", s.ContentVerDevice);
        PurePasteDatabase.Add(cmd, "$ps", s.PresenceVerSeq); PurePasteDatabase.Add(cmd, "$pd", s.PresenceVerDevice);
        PurePasteDatabase.Add(cmd, "$fs", s.FavoriteVerSeq); PurePasteDatabase.Add(cmd, "$fd", s.FavoriteVerDevice);
        PurePasteDatabase.Add(cmd, "$pis", s.PinnedVerSeq); PurePasteDatabase.Add(cmd, "$pid", s.PinnedVerDevice);
        PurePasteDatabase.Add(cmd, "$ns", s.NoteVerSeq); PurePasteDatabase.Add(cmd, "$nd", s.NoteVerDevice);
        PurePasteDatabase.Add(cmd, "$gs", s.GroupRefVerSeq); PurePasteDatabase.Add(cmd, "$gd", s.GroupRefVerDevice);
        PurePasteDatabase.Add(cmd, "$ss", s.SensitiveVerSeq); PurePasteDatabase.Add(cmd, "$sd", s.SensitiveVerDevice);
        PurePasteDatabase.Add(cmd, "$ls", s.LocalSeq);
        PurePasteDatabase.Add(cmd, "$hr", s.HubRev);
        PurePasteDatabase.Add(cmd, "$pms", s.PayloadUpdatedAtMs);
        PurePasteDatabase.Add(cmd, "$pst", s.PrepState);
        PurePasteDatabase.Add(cmd, "$perr", s.PrepError);
        PurePasteDatabase.Add(cmd, "$hb", s.HistoryBackfill ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$elig", s.SyncEligible ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$cbp", s.CloudBlobPolicy);
        PurePasteDatabase.Add(cmd, "$lst", s.LocalState);
        PurePasteDatabase.Add(cmd, "$nbp", s.NeedsBlobPull ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$uat", s.UpdatedAt);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task UpsertPayloadTxAsync(SqliteConnection c, SqliteTransaction tx, SyncItemPayloadRecord p, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT INTO sync_item_payloads(sync_key, key_epoch, sealed_deleted, sealed_protected, envelope, envelope_sha256, updated_at)
            VALUES($sk, $ep, $del, $prot, $env, $sha, $now)
            ON CONFLICT(sync_key) DO UPDATE SET
              key_epoch = excluded.key_epoch, sealed_deleted = excluded.sealed_deleted,
              sealed_protected = excluded.sealed_protected, envelope = excluded.envelope,
              envelope_sha256 = excluded.envelope_sha256, updated_at = excluded.updated_at
            """;
        PurePasteDatabase.Add(cmd, "$sk", p.SyncKey);
        PurePasteDatabase.Add(cmd, "$ep", p.KeyEpoch);
        PurePasteDatabase.Add(cmd, "$del", p.SealedDeleted ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$prot", p.SealedProtected ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$env", p.Envelope);
        PurePasteDatabase.Add(cmd, "$sha", p.EnvelopeSha256);
        PurePasteDatabase.Add(cmd, "$now", p.UpdatedAt);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    /// <summary>先写物理实体表 sync_blobs，再写条目引用表 sync_item_blobs（满足外键约束）；仅 Hub 权威来源允许覆盖 cloud_available。</summary>
    private static async Task UpsertBlobTxAsync(
        SqliteConnection c, SqliteTransaction tx, SyncItemBlobRecord b, bool authoritativeCloud, CancellationToken ct)
    {
        var wasCloudAvailable = false;
        if (authoritativeCloud && !b.CloudAvailable)
        {
            await using var chk = c.CreateCommand();
            chk.Transaction = tx;
            chk.CommandText = "SELECT cloud_available FROM sync_blobs WHERE blob_id = $bid LIMIT 1";
            PurePasteDatabase.Add(chk, "$bid", b.BlobId);
            var scalar = await chk.ExecuteScalarAsync(ct);
            wasCloudAvailable = scalar is not null && scalar is not DBNull && Convert.ToInt64(scalar) != 0;
        }
        await using (var blobCmd = c.CreateCommand())
        {
            blobCmd.Transaction = tx;
            blobCmd.CommandText = """
                INSERT INTO sync_blobs(
                  blob_id, plaintext_sha256, chunk_hashes_json, plaintext_bytes,
                  ciphertext_bytes, chunk_size, chunk_count, cloud_available, updated_at)
                VALUES($bid, $sha, $ch, $pb, $cb, $cs, $cc, $ca, $now)
                ON CONFLICT(blob_id) DO UPDATE SET
                  chunk_hashes_json = CASE WHEN excluded.chunk_hashes_json <> '[]' THEN excluded.chunk_hashes_json ELSE sync_blobs.chunk_hashes_json END,
                  ciphertext_bytes = CASE WHEN excluded.ciphertext_bytes > 0 THEN excluded.ciphertext_bytes ELSE sync_blobs.ciphertext_bytes END,
                  cloud_available = CASE WHEN $authCloud = 1 THEN excluded.cloud_available ELSE MAX(sync_blobs.cloud_available, excluded.cloud_available) END,
                  updated_at = excluded.updated_at
                """;
            PurePasteDatabase.Add(blobCmd, "$bid", b.BlobId);
            PurePasteDatabase.Add(blobCmd, "$sha", b.PlaintextSha256);
            PurePasteDatabase.Add(blobCmd, "$ch", b.ChunkHashesJson);
            PurePasteDatabase.Add(blobCmd, "$pb", b.PlaintextBytes);
            PurePasteDatabase.Add(blobCmd, "$cb", b.CiphertextBytes);
            PurePasteDatabase.Add(blobCmd, "$cs", b.ChunkSize);
            PurePasteDatabase.Add(blobCmd, "$cc", b.ChunkCount);
            PurePasteDatabase.Add(blobCmd, "$ca", b.CloudAvailable ? 1 : 0);
            PurePasteDatabase.Add(blobCmd, "$authCloud", authoritativeCloud ? 1 : 0);
            PurePasteDatabase.Add(blobCmd, "$now", b.UpdatedAt);
            await blobCmd.ExecuteNonQueryAsync(ct);
        }
        if (wasCloudAvailable)
            await DowngradeCloudEvictedBlobTxAsync(c, tx, b.BlobId, b.UpdatedAt, ct);

        await using var linkCmd = c.CreateCommand();
        linkCmd.Transaction = tx;
        linkCmd.CommandText = """
            INSERT INTO sync_item_blobs(
              sync_key, blob_id, role, optional, is_zip, file_name, local_path, local_available, updated_at)
            VALUES($sk, $bid, $role, $opt, $zip, $fn, $lp, $la, $now)
            ON CONFLICT(sync_key, blob_id) DO UPDATE SET
              is_zip = excluded.is_zip,
              file_name = COALESCE(excluded.file_name, sync_item_blobs.file_name),
              local_path = COALESCE(excluded.local_path, sync_item_blobs.local_path),
              local_available = MAX(sync_item_blobs.local_available, excluded.local_available),
              updated_at = excluded.updated_at
            """;
        PurePasteDatabase.Add(linkCmd, "$sk", b.SyncKey);
        PurePasteDatabase.Add(linkCmd, "$bid", b.BlobId);
        PurePasteDatabase.Add(linkCmd, "$role", b.Role);
        PurePasteDatabase.Add(linkCmd, "$opt", b.Optional ? 1 : 0);
        PurePasteDatabase.Add(linkCmd, "$zip", b.IsZip ? 1 : 0);
        PurePasteDatabase.Add(linkCmd, "$fn", b.FileName);
        PurePasteDatabase.Add(linkCmd, "$lp", b.LocalPath);
        PurePasteDatabase.Add(linkCmd, "$la", b.LocalAvailable ? 1 : 0);
        PurePasteDatabase.Add(linkCmd, "$now", b.UpdatedAt);
        await linkCmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task PruneUnreferencedBlobsTxAsync(SqliteConnection c, SqliteTransaction tx, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "DELETE FROM sync_blobs WHERE NOT EXISTS (SELECT 1 FROM sync_item_blobs b WHERE b.blob_id = sync_blobs.blob_id)";
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task UpsertTargetTxAsync(SqliteConnection c, SqliteTransaction tx, SyncItemTargetRecord t, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            INSERT INTO sync_item_targets(sync_key, target_id, confirmed_content, pushed_local_seq, remote_seq, pending_complete_ack, last_error, attempts, next_retry_at, updated_at)
            VALUES($sk, $tid, $cc, $pls, $rs, $pca, $err, $att, $nra, $now)
            ON CONFLICT(sync_key, target_id) DO UPDATE SET
              confirmed_content = excluded.confirmed_content, pushed_local_seq = excluded.pushed_local_seq,
              remote_seq = excluded.remote_seq, pending_complete_ack = excluded.pending_complete_ack,
              last_error = excluded.last_error, attempts = excluded.attempts, next_retry_at = excluded.next_retry_at,
              updated_at = excluded.updated_at
            """;
        PurePasteDatabase.Add(cmd, "$sk", t.SyncKey);
        PurePasteDatabase.Add(cmd, "$tid", t.TargetId);
        PurePasteDatabase.Add(cmd, "$cc", t.ConfirmedContent);
        PurePasteDatabase.Add(cmd, "$pls", t.PushedLocalSeq);
        PurePasteDatabase.Add(cmd, "$rs", t.RemoteSeq);
        PurePasteDatabase.Add(cmd, "$pca", t.PendingCompleteAck ? 1 : 0);
        PurePasteDatabase.Add(cmd, "$err", t.LastError);
        PurePasteDatabase.Add(cmd, "$att", t.Attempts);
        PurePasteDatabase.Add(cmd, "$nra", t.NextRetryAt);
        PurePasteDatabase.Add(cmd, "$now", t.UpdatedAt);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task<SyncItemTargetRecord?> GetTargetTxAsync(SqliteConnection c, SqliteTransaction? tx, string syncKey, string targetId, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "SELECT sync_key, target_id, confirmed_content, pushed_local_seq, remote_seq, pending_complete_ack, last_error, attempts, next_retry_at, updated_at FROM sync_item_targets WHERE sync_key = $sk AND target_id = $tid LIMIT 1";
        PurePasteDatabase.Add(cmd, "$sk", syncKey);
        PurePasteDatabase.Add(cmd, "$tid", targetId);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) return null;
        return new SyncItemTargetRecord(r.GetString(0), r.GetString(1), r.GetString(2), r.GetInt64(3), r.GetInt64(4), r.GetBoolean(5), r.IsDBNull(6) ? null : r.GetString(6), r.GetInt32(7), r.IsDBNull(8) ? null : r.GetString(8), r.GetString(9));
    }

    private static async Task<SyncItemRecord?> GetSyncItemTxAsync(SqliteConnection c, SqliteTransaction? tx, string syncKey, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"SELECT {SyncItemSelectColumns} FROM sync_items WHERE sync_key = $sk LIMIT 1";
        PurePasteDatabase.Add(cmd, "$sk", syncKey);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        return await r.ReadAsync(ct) ? ReadSyncItem(r) : null;
    }

    private static async Task<IReadOnlyList<SyncItemRecord>> QuerySyncItemsAsync(SqliteConnection c, string sql, Action<SqliteCommand> bind, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.CommandText = sql;
        bind(cmd);
        var list = new List<SyncItemRecord>();
        await using var r = await cmd.ExecuteReaderAsync(ct);
        while (await r.ReadAsync(ct)) list.Add(ReadSyncItem(r));
        return list;
    }

    private static async Task<IReadOnlyList<SyncItemBlobRecord>> BlobsForItemTxAsync(SqliteConnection c, SqliteTransaction? tx, string syncKey, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"""
            SELECT {AliasedBlobSelectColumns}
            FROM sync_item_blobs b
            JOIN sync_blobs sb ON sb.blob_id = b.blob_id
            WHERE b.sync_key = $sk
            ORDER BY b.optional ASC, b.blob_id ASC
            """;
        PurePasteDatabase.Add(cmd, "$sk", syncKey);
        var list = new List<SyncItemBlobRecord>();
        await using var r = await cmd.ExecuteReaderAsync(ct);
        while (await r.ReadAsync(ct)) list.Add(ReadBlob(r));
        return list;
    }

    private static async Task<ClipboardItemRow?> GetItemBySyncKeyTxAsync(SqliteConnection c, SqliteTransaction? tx, string syncKey, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"SELECT {ClipboardItemSelectColumns} FROM clipboard_items WHERE sync_key = $sk LIMIT 1";
        PurePasteDatabase.Add(cmd, "$sk", syncKey);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        return await r.ReadAsync(ct) ? ReadItem(r) : null;
    }

    private static async Task<ClipboardItemRow?> GetItemByIdOrSyncKeyTxAsync(SqliteConnection c, SqliteTransaction? tx, string idOrKey, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = $"SELECT {ClipboardItemSelectColumns} FROM clipboard_items WHERE id = $k OR sync_key = $k LIMIT 1";
        PurePasteDatabase.Add(cmd, "$k", idOrKey);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        return await r.ReadAsync(ct) ? ReadItem(r) : null;
    }

    private Task<GroupUpsertInput?> GetGroupAsync(string id, CancellationToken ct) =>
        _database.ReadAsync(c => GetGroupTxAsync(c, null, id, ct), ct);

    private static async Task<GroupUpsertInput?> GetGroupTxAsync(SqliteConnection c, SqliteTransaction? tx, string id, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "SELECT id, name, icon, is_hidden, sort_order, created_at, updated_at FROM clipboard_groups WHERE id = $id LIMIT 1";
        PurePasteDatabase.Add(cmd, "$id", id);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        return await r.ReadAsync(ct) ? new GroupUpsertInput(r.GetString(0), r.GetString(1), r.GetString(2), r.GetBoolean(3), r.GetInt32(4), r.GetString(5), r.GetString(6)) : null;
    }

    private Task<SnapshotSourceApp?> GetAppAsync(string id, CancellationToken ct) =>
        _database.ReadAsync(c => GetAppTxAsync(c, null, id, ct), ct);

    private static async Task<SnapshotSourceApp?> GetAppTxAsync(SqliteConnection c, SqliteTransaction? tx, string id, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = "SELECT id, name, platform, icon_hash, accent_start, accent_end FROM clipboard_apps WHERE id = $id LIMIT 1";
        PurePasteDatabase.Add(cmd, "$id", id);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) return null;
        var rawId = r.GetString(0);
        var platform = r.GetString(2);
        // 防御性脱敏：Windows 历史完整路径绝不外泄进跨端快照
        var safeId = platform == "windows" && !rawId.StartsWith("win:", StringComparison.OrdinalIgnoreCase) && (rawId.Contains('\\') || rawId.Contains(':'))
            ? (ClipboardCaptureService.NormalizeWindowsSourceAppId(rawId) ?? rawId)
            : rawId;
        return new SnapshotSourceApp(safeId, r.GetString(1), platform, r.IsDBNull(3) ? null : r.GetString(3),
            r.IsDBNull(4) ? "#5B8DEF" : r.GetString(4), r.IsDBNull(5) ? "#3D6CE0" : r.GetString(5));
    }

    private static SyncItemRecord ReadSyncItem(SqliteDataReader r, int offset = 0) => new(
        r.GetString(offset + 0), r.GetString(offset + 1), Str(r, offset + 2), Str(r, offset + 3),
        r.GetString(offset + 4), r.GetBoolean(offset + 5), r.GetBoolean(offset + 6), r.GetBoolean(offset + 7),
        r.GetInt64(offset + 8), r.GetString(offset + 9), r.GetInt64(offset + 10), r.GetString(offset + 11),
        r.GetInt64(offset + 12), r.GetString(offset + 13), r.GetInt64(offset + 14), r.GetString(offset + 15),
        r.GetInt64(offset + 16), r.GetString(offset + 17), r.GetInt64(offset + 18), r.GetString(offset + 19),
        r.GetInt64(offset + 20), r.GetString(offset + 21), r.GetInt64(offset + 22), r.GetInt64(offset + 23),
        r.GetInt64(offset + 24), r.GetString(offset + 25), Str(r, offset + 26), r.GetBoolean(offset + 27),
        r.GetBoolean(offset + 28), r.GetString(offset + 29), r.GetString(offset + 30),
        r.GetBoolean(offset + 31), r.GetString(offset + 32));

    private static SyncItemBlobRecord ReadBlob(SqliteDataReader r, int offset = 0) => new(
        r.GetString(offset + 0), r.GetString(offset + 1), r.GetString(offset + 2), r.GetBoolean(offset + 3),
        r.GetString(offset + 4), r.GetString(offset + 5), r.GetInt64(offset + 6), r.GetInt64(offset + 7),
        r.GetInt32(offset + 8), r.GetInt32(offset + 9), r.GetBoolean(offset + 10), Str(r, offset + 11),
        Str(r, offset + 12), r.GetBoolean(offset + 13), r.GetBoolean(offset + 14), r.GetString(offset + 15));

    private static ClipboardItemRow ReadItem(SqliteDataReader r) => new(
        r.GetString(0), r.GetString(1), r.GetString(2), Str(r, 3), Str(r, 4), Str(r, 5), r.GetString(6),
        r.GetString(7), r.GetString(8), r.GetString(9), r.GetString(10), Str(r, 11), r.GetString(12), Str(r, 13),
        r.GetString(14), r.GetInt32(15), Str(r, 16), Str(r, 17), r.GetInt64(18),
        r.IsDBNull(19) ? null : r.GetInt32(19), r.IsDBNull(20) ? null : r.GetInt32(20), Str(r, 21),
        r.GetInt32(22), r.GetBoolean(23), r.GetBoolean(24), r.GetBoolean(25), Str(r, 26), Str(r, 27),
        r.GetString(28), r.GetString(29), r.GetString(30), r.GetString(31));

    private static string? Str(SqliteDataReader r, int i) => r.IsDBNull(i) ? null : r.GetString(i);
}
