using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 Go Hub HTTP/WSS 同步循环与纯 Blob 上传队列。</summary>
public sealed partial class SyncRuntimeCoordinator
{
    private async Task HubLoopAsync(long hubGeneration, CancellationToken ct)
    {
        var registered = false;
        while (!ct.IsCancellationRequested && HubGeneration == hubGeneration)
        {
            try
            {
                var hub = _hub;
                if (hub is not null && !_hubEpochStale)
                {
                    if (!registered)
                    {
                        try
                        {
                            var ver = typeof(SyncRuntimeCoordinator).Assembly.GetName().Version?.ToString(3) ?? "3.0.0";
                            await hub.RegisterCurrentDeviceAsync(ver, ct);
                            registered = true;
                        }
                        catch (DeviceRevokedException) { break; }
                        catch (KeyEpochStaleException) { EnterHubEpochStaleState(hubGeneration); break; }
                        catch (HubUnauthorizedException) { break; }
                        catch { }
                    }
                    await _store.SealPendingItemsAsync(64, ct);
                    await SyncHubOnceAsync(hub, ct);
                    if (!_hubEpochStale)
                        await SyncHubBlobsAsync(hub, ct);
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch (DeviceRevokedException) { break; }
            catch (KeyEpochStaleException) { EnterHubEpochStaleState(hubGeneration); break; }
            catch (HubUnauthorizedException) { break; }
            catch (Exception ex) { AppLog.Warn("SyncHub", "hub sync loop error", ex); }

            await SyncTransportHelpers.WaitSignalOrDelayAsync(_hubWake, TimeSpan.FromSeconds(15), ct);
        }
    }

    private async Task SyncHubOnceAsync(HubClient hub, CancellationToken ct)
    {
        await _hubSyncGate.WaitAsync(ct);
        try
        {
            var state = await _database.GetSyncStateAsync(ct);
            var keys = await _store.CurrentKeysAsync(ct);
            if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return;
            await EnsureRemovedCursorInitializedAsync(ct);

            var cursorRow = await _store.GetCursorAsync("hub", ct);
            var cursor = new SyncWindowCursor(cursorRow?.SyncedSeq ?? 0, cursorRow?.WindowHigh ?? 0, cursorRow?.CatchupBefore);
            var removedWires = (await _store.ListRemovedPeersAsync(ct))
                .Select(r => new HubRemovedPeerWire(r.DeviceId, r.TlsSpkiSha256, r.RemovedAtMs, r.RestoredAtMs)).ToArray();

            var includeMembers = hub.SupportsMemberEntity;
            for (var pageIdx = 0; pageIdx < 20 && !ct.IsCancellationRequested; pageIdx++)
            {
                var pushRows = await _store.ItemsToPushAsync("hub", state.KeyEpoch, _settings.SyncSensitive, 50, ct, includeMembers: includeMembers);
                var pushItems = new List<HubSyncPushItem>(pushRows.Count);
                var pushLookup = new Dictionary<string, SyncItemRecord>(StringComparer.Ordinal);

                var appVer = typeof(SyncRuntimeCoordinator).Assembly.GetName().Version?.ToString(3) ?? "3.0.0";
                var spkiPin = DeviceCertificateStore.SpkiPin(_certificate);
                foreach (var si in pushRows)
                {
                    var payload = await _store.GetPayloadAsync(si.SyncKey, ct);
                    if (payload is null || string.IsNullOrWhiteSpace(si.ItemKey)) continue;
                    var blobs = payload.SealedDeleted ? [] : await _store.BlobsForItemAsync(si.SyncKey, ct);
                    pushItems.Add(new HubSyncPushItem(
                        si.ItemKey, si.EntityKind, (int)state.KeyEpoch, si.HubRev, payload.SealedDeleted, payload.SealedProtected,
                        blobs.Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                        blobs.Where(b => !b.Optional).Select(b => b.BlobId).OrderBy(id => id, StringComparer.Ordinal).ToArray(),
                        SyncCrypto.Base64Url(payload.Envelope), payload.EnvelopeSha256));
                    pushLookup[si.ItemKey] = si;
                }

                var req = new HubSyncRequest(
                    3, 1, state.SpaceId, (int)state.KeyEpoch, _identity.DeviceId, _identity.DeviceName,
                    "windows", appVer, spkiPin, state.SpaceResetGeneration, pushItems,
                    new SyncPullWindow(cursor.SyncedSeq, cursor.CatchupBefore, 50),
                    pageIdx == 0 ? removedWires : []);
                var resp = await hub.SyncAsync(req, ct);

                if (resp.ResetRequired || resp.SpaceResetGeneration > state.SpaceResetGeneration)
                {
                    await _database.ApplyCloudSpaceResetAsync(resp.SpaceResetGeneration, resp.LatestSeq, resp.PrunedThroughSeq, ct);
                    _onDataChanged?.Invoke();
                    return;
                }

                var now = Rfc3339Milliseconds.Now();
                var anyChanged = false;
                var needRepushAny = false;
                var decodeFailedAny = false;
                var autoDlLimit = AutoDownloadLimitBytes();

                foreach (var acc in resp.Accepted ?? [])
                {
                    if (!pushLookup.TryGetValue(acc.ItemKey, out var si)) continue;
                    await _store.UpdateHubRevAsync(si.SyncKey, acc.HubRev, ct);
                    var blobs = await _store.BlobsForItemAsync(si.SyncKey, ct);
                    var available = new HashSet<string>(acc.AvailableBlobIds ?? [], StringComparer.Ordinal);
                    foreach (var b in blobs)
                    {
                        var isCloud = available.Contains(b.BlobId);
                        if (b.CloudAvailable != isCloud)
                            await _store.SetBlobCloudAvailableAsync(b.BlobId, isCloud, ct);
                    }
                    var reqBlobs = blobs.Where(b => !b.Optional).ToArray();
                    var confirmed = !si.IsPresent || reqBlobs.Length == 0 || reqBlobs.All(b => available.Contains(b.BlobId))
                        ? "complete" : "metadata";
                    await _store.UpsertTargetAsync(new SyncItemTargetRecord(
                        si.SyncKey, "hub", confirmed, si.LocalSeq, acc.Seq, false, null, 0, null, now), ct);
                    anyChanged = true;
                }

                foreach (var conf in resp.Conflicts ?? [])
                {
                    var (merged, repush, failed) = await MergeHubPulledItemAsync(conf.Current, autoDlLimit, ct);
                    if (failed) decodeFailedAny = true;
                    if (merged) anyChanged = true;
                    if (repush) needRepushAny = true;
                }

                foreach (var rej in resp.Rejected ?? [])
                {
                    if (!pushLookup.TryGetValue(rej.ItemKey, out var si)) continue;
                    var reason = $"{rej.Code}: {rej.Message}".Trim();
                    // 所有永久性 4xx 校验拒绝直接隔离为 prep_state='failed'，退出待推队列，绝不阻塞其余条目
                    if (rej.Code is "payload_too_large" or "invalid_envelope" or "invalid_item_key"
                        or "invalid_entity_kind" or "invalid_hub_rev" or "invalid_group_protection"
                        or "invalid_blob_list" or "invalid_blob_id" or "invalid_envelope_sha256"
                        or "invalid_envelope_header" or "envelope_sha256_mismatch")
                    {
                        await _store.MarkPrepFailedAsync(si.SyncKey, reason, ct);
                        anyChanged = true;
                        continue;
                    }
                    var oldT = await _store.GetTargetAsync(si.SyncKey, "hub", ct);
                    var attempts = (oldT?.Attempts ?? 0) + 1;
                    var backoffSec = SyncTransportHelpers.RetryBackoffSeconds[Math.Min(attempts - 1, SyncTransportHelpers.RetryBackoffSeconds.Length - 1)];
                    var retryAt = DateTimeOffset.UtcNow.AddSeconds(backoffSec).ToString(Rfc3339Milliseconds.Format);
                    await _store.UpsertTargetAsync(new SyncItemTargetRecord(
                        si.SyncKey, "hub", oldT?.ConfirmedContent ?? "none", oldT?.PushedLocalSeq ?? 0,
                        oldT?.RemoteSeq ?? 0, false, reason, attempts, retryAt, now), ct);
                    anyChanged = true;
                }

                var pulledMembers = new List<HubSyncPulledItem>();
                foreach (var pull in resp.PullItems ?? [])
                {
                    if (pull.EntityKind == "member")
                    {
                        pulledMembers.Add(pull);
                        continue;
                    }
                    var (merged, repush, _) = await MergeHubPulledItemAsync(pull, autoDlLimit, ct);
                    if (merged) anyChanged = true;
                    if (repush) needRepushAny = true;
                }
                if (pulledMembers.Count > 0)
                {
                    pulledMembers.Sort((a, b) => a.Seq.CompareTo(b.Seq));
                    await SyncTransportHelpers.ApplyMemberFixedPointAsync(pulledMembers, async pull =>
                    {
                        var (merged, _, _) = await MergeHubPulledItemAsync(pull, autoDlLimit, ct);
                        if (merged) anyChanged = true;
                        return merged;
                    });
                }

                long maxRemovedMs = resp.LatestRemovedAtMs;
                if (resp.RemovedDevices is { Count: > 0 })
                {
                    var localRevoked = await _store.MergeRemovedPeersAsync(resp.RemovedDevices, ct);
                    foreach (var rem in resp.RemovedDevices)
                    {
                        if (rem.RemovedAtMs > maxRemovedMs) maxRemovedMs = rem.RemovedAtMs;
                        if (rem.RestoredAtMs is { } res && res > maxRemovedMs) maxRemovedMs = res;
                        if (rem.RestoredAtMs is null || rem.RemovedAtMs > rem.RestoredAtMs.Value)
                            _peerDirectory.MarkOffline(rem.DeviceId);
                    }
                    if (localRevoked)
                    {
                        TriggerLeaveAfterRemoval(state.SpaceId);
                        return;
                    }
                }
                if (maxRemovedMs > 0) AdvanceObservedRemovedAtMs(maxRemovedMs);

                var rewound = cursor.ApplyPullResponse(resp.PreWriteLatestSeq, resp.PrunedThroughSeq, resp.HasMore, resp.NextBeforeSeq, resp.LatestSeq);
                await _store.UpsertCursorAsync(new SyncTargetCursorRecord("hub", cursor.SyncedSeq, cursor.WindowHigh, cursor.CatchupBefore, now), ct);
                var prevApplied = Interlocked.Exchange(ref _hubAppliedSeq, cursor.SyncedSeq);
                var nextLatest = rewound ? resp.LatestSeq : Math.Max(cursor.WindowHigh, resp.LatestSeq);
                var prevLatest = Interlocked.Exchange(ref _hubLatestSeq, nextLatest);
                if (anyChanged || prevApplied != cursor.SyncedSeq || prevLatest != nextLatest)
                    _onDataChanged?.Invoke();

                var hasConflicts = (resp.Conflicts?.Count ?? 0) > 0;
                if (hasConflicts || needRepushAny)
                    await _store.SealPendingItemsAsync(64, ct);
                if (needRepushAny)
                    SignalLan();
                if (decodeFailedAny) break;
                if (!rewound && !resp.HasMore && cursor.CatchupBefore is null && cursor.SyncedSeq >= resp.LatestSeq && !hasConflicts && !needRepushAny)
                {
                    var remaining = await _store.ItemsToPushAsync("hub", state.KeyEpoch, _settings.SyncSensitive, 1, ct, includeMembers: includeMembers);
                    if (remaining.Count == 0) break;
                }
            }
        }
        finally
        {
            _hubSyncGate.Release();
        }
    }

    private async Task SyncHubBlobsAsync(HubClient hub, CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct);
        if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return;

        // 1. 纯 Blob 队列批量秒传检测 + 零拷贝分块上传（同时惰性自愈已删本地源文件）
        var autoLimitBytes = (long)_settings.AutoUploadMb * 1024 * 1024;
        var pendingUploads = await _store.PendingHubBlobUploadsAsync(_settings.SyncSensitive, autoLimitBytes, 64, ct);
        var uploadCandidates = new List<(SyncItemRecord Item, SyncItemBlobRecord Blob)>(pendingUploads.Count);
        var missingUploadBlobs = new List<(string SyncKey, string BlobId)>();
        foreach (var pair in pendingUploads)
        {
            if (BlobTransferRuntime.IsLocalBlobReadable(pair.Blob))
                uploadCandidates.Add(pair);
            else
                missingUploadBlobs.Add((pair.Blob.SyncKey, pair.Blob.BlobId));
        }
        if (missingUploadBlobs.Count > 0)
            await _store.MarkBlobsLocalUnavailableAsync(missingUploadBlobs, ct);

        if (uploadCandidates.Count > 0)
        {
            var ids = uploadCandidates.Select(c => c.Blob.BlobId).Distinct().Take(100).ToArray();
            var (present, _) = await hub.CheckBlobsAsync(ids, ct);
            foreach (var (si, b) in uploadCandidates)
            {
                if (present.Contains(b.BlobId))
                {
                    await _store.SetBlobCloudAvailableAsync(b.BlobId, true, ct);
                    await RefreshHubTargetCompletionAsync(si.SyncKey, ct);
                    continue;
                }
                try
                {
                    var bumpedSeq = await _blobs.UploadBlobToHubAsync(b, state.SpaceId, state.KeyEpoch, keys, hub, ct);
                    if (bumpedSeq > 0)
                    {
                        await _hubSyncGate.WaitAsync(ct);
                        try
                        {
                            var cur = await _store.GetCursorAsync("hub", ct);
                            // 仅当窗口闭合且 bumpedSeq 紧邻当前 syncedSeq（无夹杂他端写入）时顺手推进，严禁跳号丢数据
                            if (cur is not null && cur.CatchupBefore is null && bumpedSeq == cur.SyncedSeq + 1)
                            {
                                await _store.UpsertCursorAsync(cur with
                                {
                                    SyncedSeq = bumpedSeq,
                                    WindowHigh = Math.Max(cur.WindowHigh, bumpedSeq),
                                    UpdatedAt = Rfc3339Milliseconds.Now()
                                }, ct);
                                Interlocked.Exchange(ref _hubAppliedSeq, bumpedSeq);
                                Interlocked.Exchange(ref _hubLatestSeq, Math.Max(Interlocked.Read(ref _hubLatestSeq), bumpedSeq));
                            }
                        }
                        finally { _hubSyncGate.Release(); }
                    }
                    await RefreshHubTargetCompletionAsync(si.SyncKey, ct);
                    _onDataChanged?.Invoke();
                }
                catch (DeviceRevokedException)
                {
                    TriggerLeaveAfterRemoval(state.SpaceId);
                    return;
                }
                catch (KeyEpochStaleException)
                {
                    _hubEpochStale = true;
                    SignalLan();
                    return;
                }
                catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
                {
                    await _store.MarkBlobsLocalUnavailableAsync([(b.SyncKey, b.BlobId)], ct);
                }
                catch { }
            }
        }

        // 2. 自动下载阈值内的远端云端主内容 Blob
        var pullNeeded = await _store.ItemsNeedingBlobPullAsync(16, ct);
        foreach (var si in pullNeeded)
        {
            if (ct.IsCancellationRequested) break;
            try { await DownloadItemBlobsAsync(si.SyncKey, forceManual: false, ct); }
            catch (DeviceRevokedException)
            {
                TriggerLeaveAfterRemoval(state.SpaceId);
                return;
            }
            catch (KeyEpochStaleException)
            {
                _hubEpochStale = true;
                SignalLan();
                return;
            }
            catch { }
        }

        // 3. 装饰性来源图标独立后台尽力补图
        await ProcessOptionalIconDownloadsAsync(ct);
    }

    private async Task RefreshHubTargetCompletionAsync(string syncKey, CancellationToken ct)
    {
        var reqBlobs = (await _store.BlobsForItemAsync(syncKey, ct)).Where(b => !b.Optional).ToArray();
        if (reqBlobs.Length == 0 || reqBlobs.All(b => b.CloudAvailable))
        {
            var t = await _store.GetTargetAsync(syncKey, "hub", ct);
            if (t is not null && t.ConfirmedContent != "complete")
            {
                await _store.UpsertTargetAsync(t with
                {
                    ConfirmedContent = "complete",
                    LastError = null,
                    UpdatedAt = Rfc3339Milliseconds.Now()
                }, ct);
            }
        }
    }

    private async Task EnsureRemovedCursorInitializedAsync(CancellationToken ct)
    {
        if (Volatile.Read(ref _lastObservedRemovedAtMs) > 0) return;
        var removed = await _store.ListRemovedPeersAsync(ct);
        long maxMs = 0;
        foreach (var r in removed)
        {
            if (r.RemovedAtMs > maxMs) maxMs = r.RemovedAtMs;
            if (r.RestoredAtMs is { } res && res > maxMs) maxMs = res;
        }
        if (maxMs > 0) AdvanceObservedRemovedAtMs(maxMs);
    }

    private void AdvanceObservedRemovedAtMs(long candidate)
    {
        while (true)
        {
            var current = Volatile.Read(ref _lastObservedRemovedAtMs);
            if (candidate <= current) return;
            if (Interlocked.CompareExchange(ref _lastObservedRemovedAtMs, candidate, current) == current) return;
        }
    }

    // --- Hub WS Callbacks ---

    private async Task OnHubHelloAsync(HubHelloInfo info, long hubGeneration)
    {
        if (HubGeneration != hubGeneration) return;
        await EnsureRemovedCursorInitializedAsync(CancellationToken.None);
        var state = await _database.GetSyncStateAsync();
        if (info.SpaceResetGeneration > state.SpaceResetGeneration)
        {
            await _database.ApplyCloudSpaceResetAsync(info.SpaceResetGeneration, info.LatestSeq, info.PrunedThroughSeq);
            _onDataChanged?.Invoke();
        }
        else
        {
            // 若云端换库/重建导致 LatestSeq 低于本地游标，先复位游标再触发 HTTP 补拉全量云端记录
            await _hubSyncGate.WaitAsync();
            try
            {
                if (HubGeneration != hubGeneration) return;
                var cursorRow = await _store.GetCursorAsync("hub");
                var cursor = new SyncWindowCursor(cursorRow?.SyncedSeq ?? 0, cursorRow?.WindowHigh ?? 0, cursorRow?.CatchupBefore);
                if (cursor.RewindIfRegressed(info.LatestSeq, info.PrunedThroughSeq))
                {
                    await _store.UpsertCursorAsync(new SyncTargetCursorRecord(
                        "hub", cursor.SyncedSeq, cursor.WindowHigh, cursor.CatchupBefore, Rfc3339Milliseconds.Now()));
                    Interlocked.Exchange(ref _hubAppliedSeq, cursor.SyncedSeq);
                    Interlocked.Exchange(ref _hubLatestSeq, info.LatestSeq);
                    _onDataChanged?.Invoke();
                }
            }
            finally
            {
                _hubSyncGate.Release();
            }
        }
        Signal();
    }

    private async Task OnHubWsChangedAsync(HubWsChange change, long hubGeneration)
    {
        if (HubGeneration != hubGeneration) return;
        await _hubSyncGate.WaitAsync();
        try
        {
            if (HubGeneration != hubGeneration) return;
            await EnsureRemovedCursorInitializedAsync(CancellationToken.None);
            var cursorRow = await _store.GetCursorAsync("hub");
            var cursor = new SyncWindowCursor(cursorRow?.SyncedSeq ?? 0, cursorRow?.WindowHigh ?? 0, cursorRow?.CatchupBefore);
            long? maxInline = null;
            var autoDlLimit = AutoDownloadLimitBytes();
            var needRepushAny = false;

            var inlineMembers = new List<HubSyncPulledItem>();
            foreach (var item in change.InlineItems)
            {
                if (item.EntityKind == "member")
                {
                    inlineMembers.Add(item);
                    continue;
                }
                var (_, repush, failed) = await MergeHubPulledItemAsync(item, autoDlLimit, CancellationToken.None);
                if (repush) needRepushAny = true;
                if (!failed && (maxInline is null || item.Seq > maxInline.Value)) maxInline = item.Seq;
            }
            if (inlineMembers.Count > 0)
            {
                inlineMembers.Sort((a, b) => a.Seq.CompareTo(b.Seq));
                await SyncTransportHelpers.ApplyMemberFixedPointAsync(inlineMembers, async item =>
                {
                    var (merged, _, failed) = await MergeHubPulledItemAsync(item, autoDlLimit, CancellationToken.None);
                    if (!failed && (maxInline is null || item.Seq > maxInline.Value)) maxInline = item.Seq;
                    return merged;
                });
            }

            if (needRepushAny)
                await _store.SealPendingItemsAsync(32);

            var needsPull = cursor.ApplyWsInlineChange(change.CursorFromSeq, change.LatestSeq, change.PrunedThroughSeq, maxInline);
            await _store.UpsertCursorAsync(new SyncTargetCursorRecord(
                "hub", cursor.SyncedSeq, cursor.WindowHigh, cursor.CatchupBefore, Rfc3339Milliseconds.Now()));
            var hasNewRemoval = change.LatestRemovedAtMs > Volatile.Read(ref _lastObservedRemovedAtMs);
            if (needsPull || needRepushAny || change.InlineItems.Count == 0 || hasNewRemoval) SignalHub();
            if (needRepushAny) SignalLan();
        }
        finally
        {
            _hubSyncGate.Release();
        }
    }

    private async Task<(bool Merged, bool NeedRepush, bool Failed)> MergeHubPulledItemAsync(
        HubSyncPulledItem item, long autoDlLimit, CancellationToken ct)
    {
        try
        {
            var env = SyncCrypto.FromBase64Url(item.Envelope);
            var presentSet = new HashSet<string>(item.AvailableBlobIds ?? [], StringComparer.Ordinal);
            var outcome = await _store.MergeRemoteEnvelopeAsync(
                item.EntityKind, item.ItemKey, item.Deleted, item.Protected, env, "hub", item.Seq, item.HubRev, presentSet, autoDlLimit, ct);
            if (outcome is null) return (false, false, false);
            await OnRemoteMergedAsync(outcome);
            return (outcome.Changed, outcome.NeedRepush, false);
        }
        catch (Exception ex)
        {
            AppLog.Warn("SyncHub", $"merge hub item failed kind={item.EntityKind} seq={item.Seq}", ex);
            return (false, false, true);
        }
    }

    private async Task OnHubSpaceResetAsync(HubSpaceResetInfo reset, long hubGeneration)
    {
        if (HubGeneration != hubGeneration) return;
        _lastCloudDevices = null;
        await _database.ApplyCloudSpaceResetAsync(reset.SpaceResetGeneration, reset.LatestSeq, reset.PrunedThroughSeq);
        _onDataChanged?.Invoke();
        SignalHub();
    }
}
