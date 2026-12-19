using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 局域网纯 HTTP/1.1 Keep-Alive mTLS 同步循环与 mDNS 发现集成。</summary>
public sealed partial class SyncRuntimeCoordinator
{
    private async Task LanLoopAsync(long generation, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested && Generation == generation)
        {
            try
            {
                if (_lanServer is not null && _discovery is { } discovery)
                {
                    // 探测与当前发现服务共用生命周期，已建立的同步仍由 LAN 服务管理。
                    using var probes = CancellationTokenSource.CreateLinkedTokenSource(ct, discovery.Lifetime);
                    if (await PruneAndProbeExpiredRoutesAsync(probes.Token))
                        _onDataChanged?.Invoke();
                    await _store.SealPendingItemsAsync(64, ct);
                    // 对轮换期间离线的 LAN 对端自动补发密钥轮换包
                    await _rotation.RetryPendingLanDistributionsAsync(_store, _peerDirectory, _certificate, _lanServer.Port, ct);

                    var syncState = await _database.GetSyncStateAsync(ct);
                    var spaceId = syncState.SpaceId;
                    var peers = await _store.GetPeerRoutesAsync(ct);
                    var subnets = discovery.Subnets;
                    var gateways = LanInterfaces.DefaultIpv4Gateways();
                    var localIps = subnets.Select(s => s.Address.ToString()).ToHashSet(StringComparer.OrdinalIgnoreCase);

                    // 并发同步所有局域网对端：在线路由直接同步；离线设备优先按「mDNS 候选地址 → 默认网关 → 同子网历史 IP」做 2s 真实 mTLS 探测
                    using var peerSem = new SemaphoreSlim(4, 4);
                    var peerTasks = peers.Select(async peer =>
                    {
                        if (probes.IsCancellationRequested || Generation != generation) return;
                        await peerSem.WaitAsync(ct);
                        try
                        {
                            PeerRoute effectiveRoute;
                            if (_peerDirectory.TryGetVerifiedRoute(peer.DeviceId, out var live))
                            {
                                effectiveRoute = peer with { Host = live.Host, Port = live.Port };
                            }
                            else
                            {
                                var probed = await ProbeOfflinePeerRouteAsync(peer, spaceId, gateways, subnets, localIps, probes.Token);
                                if (probed is null || probes.IsCancellationRequested) return;
                                effectiveRoute = probed;
                                _peerDirectory.RecordOutboundSuccess(effectiveRoute.DeviceId, effectiveRoute.Host, effectiveRoute.Port);
                                await _store.RefreshInboundRouteAsync(effectiveRoute.DeviceId, effectiveRoute.Host, effectiveRoute.Port, ct);
                                _onDataChanged?.Invoke();
                            }

                            await SyncPeerOnceAsync(effectiveRoute, ct);
                            if (probes.IsCancellationRequested) return;
                            _peerDirectory.RecordOutboundSuccess(effectiveRoute.DeviceId, effectiveRoute.Host, effectiveRoute.Port);
                        }
                        catch (Exception) when (probes.IsCancellationRequested) { }
                        catch (Exception ex)
                        {
                            var wasOnline = _peerDirectory.TryGetVerifiedRoute(peer.DeviceId, out var failedRoute);
                            _peerDirectory.MarkOffline(peer.DeviceId);
                            if (_peerClients.TryRemove(peer.DeviceId, out var stale)) stale.Dispose();
                            if (wasOnline)
                            {
                                AppLog.Warn("SyncLan", $"peer went offline peer={peer.DeviceId}", ex);
                                _onDataChanged?.Invoke();
                                // 若 mDNS 已发现不同于失败端点的新地址/端口，立即单次边沿唤醒走 2s 实测探测完成秒切
                                if (!string.IsNullOrWhiteSpace(spaceId)
                                    && _peerDirectory.TryGetDiscovered(peer.DeviceId, spaceId, out var dHost, out var dPort)
                                    && (!string.Equals(dHost, failedRoute.Host, StringComparison.OrdinalIgnoreCase) || dPort != failedRoute.Port))
                                {
                                    SignalLan();
                                }
                            }
                        }
                        finally
                        {
                            peerSem.Release();
                        }
                    }).ToArray();
                    await Task.WhenAll(peerTasks);

                    // 拉取需要下载且在线 LAN 对端可用的 Blob
                    var pullNeeded = await _store.ItemsNeedingBlobPullAsync(16, ct);
                    foreach (var si in pullNeeded)
                    {
                        if (ct.IsCancellationRequested || Generation != generation) break;
                        try { await DownloadItemBlobsAsync(si.SyncKey, forceManual: false, ct); }
                        catch { }
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { break; }
            catch { }

            await SyncTransportHelpers.WaitSignalOrDelayAsync(_lanWake, TimeSpan.FromSeconds(15), ct);
        }
    }

    /// <summary>对离线已配对设备按「mDNS 候选地址 → 默认 IPv4 网关 → 同子网历史 IP」执行 2s 单播探测（SPKI Pin + device_id 双重核验）。</summary>
    private async Task<PeerRoute?> ProbeOfflinePeerRouteAsync(
        PeerRoute peer,
        string? spaceId,
        IReadOnlyList<IPAddress> gateways,
        IReadOnlyList<(IPAddress Address, IPAddress Mask)> subnets,
        HashSet<string> localIps,
        CancellationToken ct)
    {
        var candidates = new List<(string Host, int Port)>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var stablePort = SyncCrypto.StableLanPort(peer.DeviceId);
        var primaryPort = peer.Port is >= 1 and <= 65535 ? peer.Port : stablePort;

        void AddCandidate(string? host, int port)
        {
            if (string.IsNullOrWhiteSpace(host) || port is < 1 or > 65535) return;
            var clean = host.Trim();
            if (localIps.Contains(clean)) return;
            if (seen.Add($"{clean}:{port}")) candidates.Add((clean, port));
        }

        if (!string.IsNullOrWhiteSpace(spaceId)
            && _peerDirectory.TryGetDiscovered(peer.DeviceId, spaceId, out var mdnsHost, out var mdnsPort))
        {
            AddCandidate(mdnsHost, mdnsPort);
        }

        foreach (var gw in gateways)
        {
            var gwStr = gw.ToString();
            AddCandidate(gwStr, primaryPort);
            if (stablePort != primaryPort) AddCandidate(gwStr, stablePort);
        }
        if (LanInterfaces.IsSameSubnet(peer.Host, subnets))
        {
            AddCandidate(peer.Host, primaryPort);
        }

        foreach (var (host, port) in candidates)
        {
            if (ct.IsCancellationRequested) return null;
            var candidateRoute = peer with { Host = host, Port = port };
            try
            {
                var client = GetOrCreatePeerClient(candidateRoute);
                using var probeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                probeCts.CancelAfter(TimeSpan.FromSeconds(2));
                using var req = new HttpRequestMessage(HttpMethod.Get, "/lan/v3/health");
                req.Headers.Add("X-PurePaste-Protocol", "3");
                using var resp = await client.SendAsync(req, HttpCompletionOption.ResponseContentRead, probeCts.Token);
                if (!resp.IsSuccessStatusCode) continue;
                var json = await resp.Content.ReadAsByteArrayAsync(probeCts.Token);
                using var doc = JsonDocument.Parse(json);
                if (!doc.RootElement.TryGetProperty("device_id", out var didEl)) continue;
                var respDid = didEl.GetString();
                if (!string.Equals(respDid, peer.DeviceId, StringComparison.OrdinalIgnoreCase)) continue;
                if (doc.RootElement.TryGetProperty("device_name", out var nameEl))
                {
                    var respName = nameEl.GetString();
                    if (!string.IsNullOrWhiteSpace(respName))
                        await _store.UpdatePeerDeviceNameAsync(peer.DeviceId, respName, ct);
                }
                return candidateRoute;
            }
            catch (Exception) when (ct.IsCancellationRequested) { return null; }
            catch
            {
                if (_peerClients.TryRemove(peer.DeviceId, out var failed)) failed.Dispose();
            }
        }
        return null;
    }

    private async Task SyncPeerOnceAsync(PeerRoute peer, CancellationToken ct)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await _store.CurrentKeysAsync(ct);
        if (keys is null || _lanServer is null || string.IsNullOrWhiteSpace(state.SpaceId)) return;

        var targetId = "peer:" + peer.DeviceId;
        var cursorRow = await _store.GetCursorAsync(targetId, ct);
        var cursor = new SyncWindowCursor(cursorRow?.SyncedSeq ?? 0, cursorRow?.WindowHigh ?? 0, cursorRow?.CatchupBefore);
        var removedWires = (await _store.ListRemovedPeersAsync(ct))
            .Select(r => new HubRemovedPeerWire(r.DeviceId, r.TlsSpkiSha256, r.RemovedAtMs, r.RestoredAtMs)).ToArray();
        var completedKeys = await _store.PendingCompleteAckSyncKeysAsync(targetId, ct);
        var outAcks = new List<LanSyncAckItem>(completedKeys.Count);
        foreach (var ck in completedKeys)
        {
            var si = await _store.GetSyncItemAsync(ck, ct);
            var ik = si?.ItemKey ?? SyncCrypto.ItemKey(ck, keys.ItemKeySecret);
            outAcks.Add(new LanSyncAckItem(ik, "complete"));
        }

        var client = GetOrCreatePeerClient(peer);
        var autoDlLimit = AutoDownloadLimitBytes();
        for (var pageIdx = 0; pageIdx < 20 && !ct.IsCancellationRequested; pageIdx++)
        {
            var peerSupportsMemberEntity = _peerDirectory.SupportsMemberEntity(peer.DeviceId);
            var pushRows = await _store.ItemsToPushAsync(targetId, state.KeyEpoch, _settings.SyncSensitive, 50, ct, includeMembers: peerSupportsMemberEntity);
            var (pushWires, sidecarMeta, sidecarBytes) = await _lanServer.BuildLanPushWireBatchAsync(
                pushRows, state.SpaceId, state.KeyEpoch, keys, ct);

            var reqObj = new LanSyncRequest(
                3, 1, state.SpaceId, (int)state.KeyEpoch,
                _identity.DeviceId, _identity.DeviceName, "windows", _lanServer.Port,
                pushWires, sidecarMeta,
                new SyncPullWindow(cursor.SyncedSeq, cursor.CatchupBefore, 50),
                pageIdx == 0 ? outAcks : [],
                pageIdx == 0 ? removedWires : []);
            var reqJson = JsonSerializer.SerializeToUtf8Bytes(reqObj, ProtocolV3Constants.JsonOptions);

            const string path = "/lan/v3/sync";
            using var msg = new HttpRequestMessage(HttpMethod.Post, path);
            if (sidecarBytes.Count > 0)
            {
                msg.Content = new ByteArrayContent(SyncBundleCodec.Encode(reqJson, sidecarBytes));
                msg.Content.Headers.ContentType = new MediaTypeHeaderValue(ProtocolV3Constants.SyncBundleContentType);
            }
            else
            {
                msg.Content = new ByteArrayContent(reqJson);
                msg.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
            }
            AddLanHeaders(msg, "POST", path, state.SpaceId, state.KeyEpoch, keys.LanAuthKey);
            msg.Headers.TryAddWithoutValidation(ProtocolV3Constants.CapabilitiesHeader, ProtocolV3Constants.MemberEntityCapability);
            if (cursor.SyncedSeq == 0 && !string.IsNullOrWhiteSpace(state.AdmissionTicket))
            {
                msg.Headers.TryAddWithoutValidation(
                    ProtocolV3Constants.MemberTicketHeader,
                    SyncCrypto.Base64Url(Encoding.UTF8.GetBytes(state.AdmissionTicket)));
            }

            using var resp = await client.SendAsync(msg, HttpCompletionOption.ResponseHeadersRead, ct);
            if (resp.StatusCode == HttpStatusCode.UpgradeRequired)
                throw new InvalidDataException("unsupported_protocol_version");
            if (resp.StatusCode == HttpStatusCode.Forbidden)
            {
                var errText = string.Empty;
                try { errText = await resp.Content.ReadAsStringAsync(ct); } catch { }
                if (errText.Contains("device_revoked", StringComparison.OrdinalIgnoreCase))
                {
                    TriggerLeaveAfterRemoval(state.SpaceId);
                    return;
                }
                _peerDirectory.MarkOffline(peer.DeviceId);
                return;
            }
            if (resp.StatusCode == HttpStatusCode.Conflict)
            {
                // 对端已切至新代次并正在异步补发 /lan/v3/key-rotate，保持路由在线等待推送
                return;
            }
            resp.EnsureSuccessStatusCode();
            var respCapHeader = resp.Headers.TryGetValues(ProtocolV3Constants.CapabilitiesHeader, out var capVals)
                ? string.Join(",", capVals) : null;
            var respSupportsMember = ProtocolV3Constants.HasCapability(respCapHeader, ProtocolV3Constants.MemberEntityCapability);
            _peerDirectory.SetMemberEntityCapable(peer.DeviceId, respSupportsMember);

            var rawResp = await resp.Content.ReadAsByteArrayAsync(ct);
            var (parsed, respSidecars) = SyncTransportHelpers.DecodeSyncBundle<LanSyncResponse>(
                rawResp, resp.Content.Headers.ContentType?.MediaType, r => r.InlineBlobs, "invalid_lan_sync_response");

            if (parsed.ProtocolVersion != 3) throw new InvalidDataException("unsupported_protocol_version");
            var now = Rfc3339Milliseconds.Now();
            var anyChanged = false;
            if (!string.IsNullOrWhiteSpace(parsed.PeerDeviceName)
                && await _store.UpdatePeerDeviceNameAsync(peer.DeviceId, parsed.PeerDeviceName, ct))
            {
                anyChanged = true;
            }

            if (pageIdx == 0 && completedKeys.Count > 0)
            {
                foreach (var ck in completedKeys)
                {
                    var oldT = await _store.GetTargetAsync(ck, targetId, ct);
                    if (oldT is not null && oldT.PendingCompleteAck)
                        await _store.UpsertTargetAsync(oldT with { PendingCompleteAck = false, UpdatedAt = now }, ct);
                }
            }

            var pushedByItemKey = pushRows.ToDictionary(x => x.ItemKey ?? SyncCrypto.ItemKey(x.SyncKey, keys.ItemKeySecret), StringComparer.Ordinal);
            foreach (var ack in parsed.Acks)
            {
                var si = pushedByItemKey.TryGetValue(ack.ItemKey, out var found)
                    ? found
                    : await _store.GetSyncItemByItemKeyAsync(ack.ItemKey, ct);
                if (si is null) continue;
                var oldT = await _store.GetTargetAsync(si.SyncKey, targetId, ct);
                await _store.UpsertTargetAsync(new SyncItemTargetRecord(
                    si.SyncKey, targetId, ack.ConfirmedContent, Math.Max(oldT?.PushedLocalSeq ?? 0, si.LocalSeq),
                    oldT?.RemoteSeq ?? 0, false, null, 0, null, now), ct);
                anyChanged = true;
            }

            var pulledMembers = new List<HubSyncPulledItem>();
            foreach (var pull in parsed.PullItems)
            {
                if (pull.EntityKind == "member")
                {
                    pulledMembers.Add(pull);
                    continue;
                }
                try
                {
                    var env = SyncCrypto.FromBase64Url(pull.Envelope);
                    var available = new HashSet<string>(pull.AvailableBlobIds ?? [], StringComparer.Ordinal);
                    var outcome = await _store.MergeRemoteEnvelopeAsync(
                        pull.EntityKind, pull.ItemKey, pull.Deleted, pull.Protected, env, targetId, pull.Seq, null, available, autoDlLimit, ct);
                    if (outcome is not null)
                    {
                        await OnRemoteMergedAsync(outcome);
                        anyChanged = true;
                    }
                }
                catch (Exception ex)
                {
                    AppLog.Warn("SyncLan", $"merge pulled item failed kind={pull.EntityKind} peer={peer.DeviceId}", ex);
                }
            }
            if (pulledMembers.Count > 0)
            {
                pulledMembers.Sort((a, b) => a.Seq.CompareTo(b.Seq));
                await SyncTransportHelpers.ApplyMemberFixedPointAsync(pulledMembers, async pull =>
                {
                    try
                    {
                        var env = SyncCrypto.FromBase64Url(pull.Envelope);
                        var outcome = await _store.MergeRemoteEnvelopeAsync(
                            pull.EntityKind, pull.ItemKey, pull.Deleted, pull.Protected, env, targetId, pull.Seq, null, new HashSet<string>(), autoDlLimit, ct);
                        if (outcome is not null && outcome.Changed)
                        {
                            await OnRemoteMergedAsync(outcome);
                            anyChanged = true;
                            return true;
                        }
                    }
                    catch (Exception ex)
                    {
                        AppLog.Warn("SyncLan", $"merge pulled member failed peer={peer.DeviceId}", ex);
                    }
                    return false;
                });
            }

            var readySidecarKeys = await SyncTransportHelpers.IngestSidecarBlobsAsync(
                _store, _blobs, parsed.InlineBlobs, respSidecars, state.SpaceId, state.KeyEpoch, keys, ct);
            foreach (var sk in readySidecarKeys)
            {
                await OnItemBlobsReadyAsync(sk, autoWriteEligible: true);
                anyChanged = true;
            }

            if (parsed.RemovedDevices.Count > 0)
            {
                var localRevoked = await _store.MergeRemovedPeersAsync(parsed.RemovedDevices, ct);
                foreach (var rem in parsed.RemovedDevices)
                {
                    if (rem.RestoredAtMs is null || rem.RemovedAtMs > rem.RestoredAtMs.Value)
                        _peerDirectory.MarkOffline(rem.DeviceId);
                }
                if (localRevoked)
                {
                    TriggerLeaveAfterRemoval(state.SpaceId);
                    return;
                }
            }

            var rewound = cursor.ApplyPullResponse(parsed.PreWriteLatestSeq, 0, parsed.HasMore, parsed.NextBeforeSeq);
            await _store.UpsertCursorAsync(new SyncTargetCursorRecord(targetId, cursor.SyncedSeq, cursor.WindowHigh, cursor.CatchupBefore, now), ct);
            if (anyChanged) _onDataChanged?.Invoke();

            if (!rewound && !parsed.HasMore && cursor.CatchupBefore is null)
            {
                var remaining = await _store.ItemsToPushAsync(targetId, state.KeyEpoch, _settings.SyncSensitive, 1, ct, includeMembers: _peerDirectory.SupportsMemberEntity(peer.DeviceId));
                if (remaining.Count == 0) break;
            }
        }
    }

    /// <summary>LAN 下载完成后直发轻量 POST /lan/v3/acks，毫秒级点亮源端 Wi-Fi 绿标；失败时由调用方退回 pending_complete_ack。</summary>
    private async Task<bool> SendLanCompleteAckNowAsync(string peerId, string syncKey, CancellationToken ct)
    {
        try
        {
            if (!_peerDirectory.TryGetVerifiedRoute(peerId, out var live)) return false;
            var peer = await _store.FindPeerAsync(peerId, ct);
            if (peer is null) return false;
            var state = await _database.GetSyncStateAsync(ct);
            var keys = await _store.CurrentKeysAsync(ct);
            if (keys is null || string.IsNullOrWhiteSpace(state.SpaceId)) return false;
            var si = await _store.GetSyncItemAsync(syncKey, ct);
            var itemKey = si?.ItemKey ?? SyncCrypto.ItemKey(syncKey, keys.ItemKeySecret);

            var route = peer with { Host = live.Host, Port = live.Port };
            var client = GetOrCreatePeerClient(route);
            const string path = "/lan/v3/acks";
            var payload = JsonSerializer.SerializeToUtf8Bytes(
                new LanAcksRequest(3, state.SpaceId, (int)state.KeyEpoch, [new LanSyncAckItem(itemKey, "complete")]),
                ProtocolV3Constants.JsonOptions);
            using var msg = new HttpRequestMessage(HttpMethod.Post, path);
            msg.Content = new ByteArrayContent(payload);
            msg.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
            AddLanHeaders(msg, "POST", path, state.SpaceId, state.KeyEpoch, keys.LanAuthKey);
            using var resp = await client.SendAsync(msg, HttpCompletionOption.ResponseHeadersRead, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>清理超时僵尸路由；对超过 120s 未复验的在线路由发一次轻量 GET /lan/v3/health (2s 超时)，存活则续期，不可达则标记离线。</summary>
    private async Task<bool> PruneAndProbeExpiredRoutesAsync(CancellationToken ct)
    {
        var changed = _peerDirectory.PruneExpiredRoutes();
        var staleRoutes = _peerDirectory.GetRoutesNeedingProbe();
        if (staleRoutes.Count == 0) return changed;

        var probeChanged = 0;
        var tasks = staleRoutes.Select(async route =>
        {
            try
            {
                var peer = await _store.FindPeerAsync(route.DeviceId, ct);
                if (peer is null)
                {
                    _peerDirectory.MarkOffline(route.DeviceId);
                    if (_peerClients.TryRemove(route.DeviceId, out var removed)) removed.Dispose();
                    Interlocked.Exchange(ref probeChanged, 1);
                    return;
                }

                var client = GetOrCreatePeerClient(peer with { Host = route.Host, Port = route.Port });
                using var probeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                probeCts.CancelAfter(TimeSpan.FromSeconds(2));
                using var req = new HttpRequestMessage(HttpMethod.Get, "/lan/v3/health");
                req.Headers.Add("X-PurePaste-Protocol", "3");
                using var resp = await client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, probeCts.Token);
                if (ct.IsCancellationRequested) return;
                if (resp.IsSuccessStatusCode)
                {
                    _peerDirectory.RenewRoute(route.DeviceId);
                }
                else
                {
                    _peerDirectory.MarkOffline(route.DeviceId);
                    if (_peerClients.TryRemove(route.DeviceId, out var stale)) stale.Dispose();
                    Interlocked.Exchange(ref probeChanged, 1);
                }
            }
            catch (Exception) when (ct.IsCancellationRequested) { }
            catch
            {
                _peerDirectory.MarkOffline(route.DeviceId);
                if (_peerClients.TryRemove(route.DeviceId, out var stale)) stale.Dispose();
                Interlocked.Exchange(ref probeChanged, 1);
            }
        }).ToArray();

        await Task.WhenAll(tasks);
        return changed || Volatile.Read(ref probeChanged) != 0;
    }

    private void OnDiscovered(DiscoveredPeer peer, string spaceId, long generation)
    {
        if (Generation != generation) return;
        PeerDiscovered?.Invoke(peer);
        if (!string.Equals(peer.SpaceId, spaceId, StringComparison.OrdinalIgnoreCase)) return;
        var discoveredChanged = _peerDirectory.RecordDiscovered(peer.DeviceId, peer.SpaceId, peer.Host, peer.Port);
        _ = Task.Run(async () =>
        {
            try
            {
                var known = await _store.FindPeerAsync(peer.DeviceId, CancellationToken.None);
                if (known is null || Generation != generation) return;
                if (!string.IsNullOrWhiteSpace(peer.Name)
                    && await _store.UpdatePeerDeviceNameAsync(peer.DeviceId, peer.Name, CancellationToken.None))
                {
                    _onDataChanged?.Invoke();
                }
                // 仅在发现新地址/端口变更且当前尚未在该端点在线时唤醒 LAN 2s 实测探测，不将未验证 mDNS 广播直接标为在线
                var alreadyOnEndpoint = _peerDirectory.TryGetVerifiedRoute(peer.DeviceId, out var live)
                    && string.Equals(live.Host, peer.Host, StringComparison.OrdinalIgnoreCase)
                    && live.Port == peer.Port;
                if (discoveredChanged && !alreadyOnEndpoint)
                {
                    SignalLan();
                }
            }
            catch { }
        });
    }

    private HttpClient GetOrCreatePeerClient(PeerRoute peer)
    {
        if (_peerClients.TryGetValue(peer.DeviceId, out var existing))
        {
            if (existing.Host == peer.Host && existing.Port == peer.Port && existing.SpkiPin == peer.SpkiPin)
                return existing.Client;
            if (_peerClients.TryRemove(peer.DeviceId, out var stale)) stale.Dispose();
        }
        var handler = DeviceCertificateStore.CreatePinnedHandler(_certificate, peer.SpkiPin);
        var client = new HttpClient(handler)
        {
            BaseAddress = new Uri($"https://{SyncTransportHelpers.FormatHost(peer.Host)}:{peer.Port}"),
            Timeout = TimeSpan.FromSeconds(30)
        };
        var cached = new CachedPeerClient(peer.Host, peer.Port, peer.SpkiPin, client);
        _peerClients[peer.DeviceId] = cached;
        return client;
    }

    private void AddLanHeaders(HttpRequestMessage request, string method, string rawTarget, string spaceId, long keyEpoch, byte[] lanAuthKey) =>
        SyncTransportHelpers.AddLanAuthHeaders(request, method, rawTarget, _identity.DeviceId, spaceId, keyEpoch, LocalPort, lanAuthKey);
}
