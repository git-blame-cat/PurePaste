using System.Net;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 统一 LAN 优先 + Hub 回退分块下载、404 原子自愈与 ZIP 解包视图就绪回调。</summary>
public sealed partial class SyncRuntimeCoordinator
{
    private async Task DownloadItemBlobsAsync(string syncKey, bool forceManual, CancellationToken ct, string? externalDestination = null)
    {
        // 并发下载合并（coalescing）：避免自动拉取与手动点击或双通道循环重复下载同一 syncKey
        while (true)
        {
            if (_inFlightDownloads.TryGetValue(syncKey, out var existing))
            {
                if (existing.ForceManual || !forceManual)
                {
                    await existing.Done.WaitAsync(ct);
                    return;
                }
                try { await existing.Done.WaitAsync(ct); }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
                catch { }
                var blobsAfter = await _store.BlobsForItemAsync(syncKey, ct);
                if (blobsAfter.Where(b => !b.Optional).All(b => b.LocalAvailable && !string.IsNullOrWhiteSpace(b.LocalPath) && File.Exists(b.LocalPath)))
                    return;
                continue;
            }

            var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            _ = tcs.Task.ContinueWith(static t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
            if (!_inFlightDownloads.TryAdd(syncKey, (tcs.Task, forceManual))) continue;
            try
            {
                await DownloadItemBlobsCoreAsync(syncKey, forceManual, ct, externalDestination);
                tcs.TrySetResult();
                return;
            }
            catch (Exception ex)
            {
                tcs.TrySetException(ex);
                throw;
            }
            finally
            {
                _inFlightDownloads.TryRemove(syncKey, out _);
            }
        }
    }

    private async Task DownloadItemBlobsCoreAsync(string syncKey, bool forceManual, CancellationToken ct, string? externalDestination = null)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct);
        if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return;

        // 严格只下载主内容 Blob（optional == false），装饰性 source_icon 走独立后台补图
        var blobs = (await _store.BlobsForItemAsync(syncKey, ct)).Where(b => !b.Optional).ToArray();
        var autoLimitBytes = AutoDownloadLimitBytes();
        var downloadedPrimary = false;
        var missingRequired = false;
        string[]? externalPaths = null;

        var peers = await _store.GetPeerRoutesAsync(ct);
        foreach (var blob in blobs)
        {
            if (externalDestination is null && blob.LocalAvailable && !string.IsNullOrWhiteSpace(blob.LocalPath) && File.Exists(blob.LocalPath))
                continue;
            if (!forceManual && blob.Role != "image"
                && (autoLimitBytes <= 0 || blob.PlaintextBytes > autoLimitBytes))
            {
                missingRequired = true;
                continue;
            }

            var (ok, downloadedFromPeer, result) = await TryDownloadBlobFromSourcesAsync(blob, state, keys, peers, forceManual, ct, externalDestination);
            if (ok)
            {
                downloadedPrimary = true;
                if (result?.ExternalPaths is not null) externalPaths = result.ExternalPaths;
                if (downloadedFromPeer is not null)
                {
                    var tid = "peer:" + downloadedFromPeer;
                    var ackSent = await SendLanCompleteAckNowAsync(downloadedFromPeer, syncKey, ct);
                    var curLocalSeq = (await _store.GetSyncItemAsync(syncKey, ct))?.LocalSeq ?? 0;
                    var oldT = await _store.GetTargetAsync(syncKey, tid, ct);
                    await _store.UpsertTargetAsync((oldT ?? new SyncItemTargetRecord(
                        syncKey, tid, "complete", curLocalSeq, 0, !ackSent, null, 0, null, Rfc3339Milliseconds.Now())) with
                    {
                        ConfirmedContent = "complete",
                        PushedLocalSeq = Math.Max(oldT?.PushedLocalSeq ?? 0, curLocalSeq),
                        PendingCompleteAck = !ackSent,
                        UpdatedAt = Rfc3339Milliseconds.Now()
                    }, ct);
                    // 仅当直发 ACK 未送达时再唤醒整轮 LAN 同步兜底补发
                    if (!ackSent) SignalLan();
                }
            }
            else
            {
                missingRequired = true;
            }
        }

        if (downloadedPrimary)
        {
            if (externalPaths is not null)
            {
                var readyContent = JsonSerializer.Serialize(externalPaths);
                await _store.UpdateRemoteFileStateAsync(syncKey, null, readyContent, localState: "external");
                _onDataChanged?.Invoke();
            }
            else
            {
                await OnItemBlobsReadyAsync(syncKey, autoWriteEligible: !forceManual);
                _quota.ScheduleCleanup(forceMeasure: true);
            }
        }
        else if (forceManual && missingRequired)
        {
            throw new IOException("远端文件当前不可用（对端离线或云端未上传）");
        }
    }

    private async Task<(bool Ok, string? DownloadedFromPeer, BlobDownloadResult? Result)> TryDownloadBlobFromSourcesAsync(
        SyncItemBlobRecord blob, SyncState state, DerivedKeys keys, IReadOnlyList<PeerRoute> peers, bool forceManual, CancellationToken ct, string? externalDestination = null)
    {
        var completeTargets = await _store.CompleteTargetIdsAsync(blob.SyncKey, ct);
        // 1. 优先从 PeerDirectory 已验证在线且持有完整 Blob 的 LAN 对端 4 路并发满速拉取
        foreach (var peer in peers)
        {
            var tid = "peer:" + peer.DeviceId;
            if (!forceManual && !completeTargets.Contains(tid)) continue;
            if (!_peerDirectory.TryGetVerifiedRoute(peer.DeviceId, out var live)) continue;
            try
            {
                var client = GetOrCreatePeerClient(peer with { Host = live.Host, Port = live.Port });
                var res = await _blobs.DownloadBlobAsync(blob, state.SpaceId, state.KeyEpoch, keys, "lan",
                    (idx, onDelta, token) => FetchLanBlobChunkAsync(client, blob.BlobId, idx, state.SpaceId, state.KeyEpoch, keys.LanAuthKey, onDelta, token),
                    ct, externalDestination);
                return (true, peer.DeviceId, res);
            }
            catch (OperationCanceledException) when (!blob.Optional) { throw; }
            catch (KeyNotFoundException) when (!blob.Optional)
            {
                await _store.HandleBlobNotFoundAsync(blob.SyncKey, blob.BlobId, tid, isOptional: false, _peerDirectory.OnlinePeerIds(), ct);
                _onDataChanged?.Invoke();
            }
            catch { }
        }

        // 2. 回退到 Go Hub 4 路并发拉取（遇 404 原子自愈，无其他在线完整来源时立即停止循环重试）
        if (!_hubEpochStale && _hub is { } hub && (blob.CloudAvailable || forceManual))
        {
            try
            {
                var res = await _blobs.DownloadBlobAsync(blob, state.SpaceId, state.KeyEpoch, keys, "hub",
                    (idx, onDelta, token) => hub.GetBlobChunkAsync(blob.BlobId, idx, onDelta, token),
                    ct, externalDestination);
                return (true, null, res);
            }
            catch (KeyNotFoundException)
            {
                await _store.HandleBlobNotFoundAsync(blob.SyncKey, blob.BlobId, "hub", isOptional: blob.Optional, _peerDirectory.OnlinePeerIds(), ct);
                if (!blob.Optional) _onDataChanged?.Invoke();
            }
            catch when (blob.Optional) { }
        }
        return (false, null, null);
    }

    private async Task ProcessOptionalIconDownloadsAsync(CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct);
        if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return;
        var icons = await _store.PendingOptionalIconDownloadsAsync(8, ct);
        if (icons.Count == 0) return;

        var peers = await _store.GetPeerRoutesAsync(ct);
        foreach (var icon in icons)
        {
            if (ct.IsCancellationRequested) break;
            var tries = _optionalIconAttempts.GetValueOrDefault(icon.BlobId, 0);
            if (tries >= 2) continue;
            _optionalIconAttempts[icon.BlobId] = tries + 1;

            var (ok, _, _) = await TryDownloadBlobFromSourcesAsync(icon, state, keys, peers, forceManual: false, ct);
            if (ok)
            {
                _optionalIconAttempts.TryRemove(icon.BlobId, out _);
                _onDataChanged?.Invoke();
            }
        }
    }

    private async Task<DownloadedBlobChunk> FetchLanBlobChunkAsync(
        HttpClient client, string blobId, int index, string spaceId, long keyEpoch, byte[] lanAuthKey, Action<int>? onBytesRead, CancellationToken ct)
    {
        var path = $"/lan/v3/blobs/{blobId}/chunks/{index}";
        using var req = new HttpRequestMessage(HttpMethod.Get, path);
        AddLanHeaders(req, "GET", path, spaceId, keyEpoch, lanAuthKey);
        using var resp = await client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (resp.StatusCode == HttpStatusCode.NotFound) throw new KeyNotFoundException("lan_blob_not_found");
        resp.EnsureSuccessStatusCode();
        return await SyncTransportHelpers.ReadDownloadedChunkAsync(resp, onBytesRead, ct);
    }

    private async Task OnRemoteMergedAsync(RemoteMergeOutcome outcome)
    {
        if (!outcome.Changed) return;
        if (outcome.EntityKind == "member")
        {
            try
            {
                var state = await _database.GetSyncStateAsync();
                if (!string.IsNullOrWhiteSpace(state.SpaceId))
                {
                    var peers = await _store.GetPeerRoutesAsync();
                    foreach (var p in peers)
                    {
                        if (_peerDirectory.TryGetDiscovered(p.DeviceId, state.SpaceId, out var host, out var port)
                            && _peerDirectory.RecordMdns(p.DeviceId, host, port))
                        {
                            await _store.RefreshInboundRouteAsync(p.DeviceId, host, port);
                        }
                    }
                }
            }
            catch { }
            SignalLan();
            _onDataChanged?.Invoke();
            return;
        }
        if (outcome.EntityKind == "item" && outcome.IsPresent && outcome.Item is { } item)
        {
            if (outcome.NeedsBlobPull)
            {
                Signal();
            }
            else if (outcome.ContentChanged)
            {
                try { await _onAutoWriteItem(item); } catch { }
            }
            _quota.ScheduleCleanup(item.SizeBytes);
        }
        _onDataChanged?.Invoke();
    }

    private async Task OnItemBlobsReadyAsync(string syncKey, bool autoWriteEligible)
    {
        var item = await _store.GetItemBySyncKeyAsync(syncKey);
        if (item is null) { _onDataChanged?.Invoke(); return; }
        var blobs = await _store.BlobsForItemAsync(syncKey);
        var primary = blobs.FirstOrDefault(b => !b.Optional && b.LocalAvailable && !string.IsNullOrWhiteSpace(b.LocalPath));
        if (primary is null)
        {
            _onDataChanged?.Invoke();
            return;
        }

        string readyContent;
        if (item.Kind == "image")
        {
            readyContent = Path.GetRelativePath(_dataRoot, primary.LocalPath!);
        }
        else if (item.Kind == "files")
        {
            // local_path 恒为 archive.zip，文件列表视图指向同级 extracted/ 目录内容
            string[] paths;
            if (primary.IsZip)
            {
                var extracted = BlobTransferRuntime.ExtractedDirForZipBlob(primary.LocalPath!);
                paths = Directory.Exists(extracted) ? Directory.GetFileSystemEntries(extracted) : [primary.LocalPath!];
            }
            else
            {
                paths = [primary.LocalPath!];
            }
            if (paths.Length == 0) paths = [primary.LocalPath!];
            readyContent = JsonSerializer.Serialize(paths);
        }
        else
        {
            readyContent = item.Content;
        }

        await _store.UpdateRemoteFileStateAsync(syncKey, null, readyContent);
        try { await _onBlobDownloaded(syncKey, item.Kind, readyContent, autoWriteEligible); } catch { }
        _onDataChanged?.Invoke();
    }
}
