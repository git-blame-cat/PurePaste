using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 对端设备管理、全空间撤销 CRDT 与独立空间重建。</summary>
public sealed partial class SyncStore
{
    private const string ActivePeerSelectSql = """
        SELECT p.device_id, COALESCE(p.lan_host,''), COALESCE(p.lan_port,0), p.tls_spki_sha256, p.authenticated_epoch
        FROM sync_peers p
        LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
        WHERE (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
        """;

    private static PeerRoute ReadPeerRoute(SqliteDataReader r) =>
        new(r.GetString(0), r.GetString(1), r.GetInt32(2), r.GetString(3), r.GetInt64(4));

    public Task<IReadOnlyList<PeerRoute>> GetPeerRoutesAsync(CancellationToken ct = default) =>
        _database.ReadAsync(c => GetActivePeersTxAsync(c, null, ct), ct);

    public Task<PeerRoute?> FindPeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null,
            $"{ActivePeerSelectSql} AND lower(p.device_id) = lower($id) LIMIT 1",
            ReadPeerRoute, ct, ("$id", deviceId)), ct);

    public Task<IReadOnlyList<ActivePeerDetail>> ListActivePeersDetailedAsync(CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<ActivePeerDetail>>(async c => await PurePasteDatabase.QueryListAsync(c, null, """
            SELECT p.device_id, p.device_name, p.platform, p.tls_spki_sha256, p.authenticated_epoch
            FROM sync_peers p
            LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
            WHERE (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
            """,
            r => new ActivePeerDetail(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4)), ct), ct);

    public Task<ActivePeerDetail?> FindActivePeerDetailAsync(string deviceId, CancellationToken ct = default) =>
        _database.ReadAsync(c => PurePasteDatabase.QueryOneAsync(c, null, """
            SELECT p.device_id, p.device_name, p.platform, p.tls_spki_sha256, p.authenticated_epoch
            FROM sync_peers p
            LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
            WHERE (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
              AND lower(p.device_id) = lower($id)
            LIMIT 1
            """,
            r => new ActivePeerDetail(r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3), r.GetInt64(4)), ct, ("$id", deviceId)), ct);

    public SignedMemberRecord BuildSignedMemberRecord(
        string spaceId, long keyEpoch, string targetDeviceId, string targetDeviceName, string targetPlatform, string targetSpkiPin, string now)
    {
        if (_localCertificate is null) throw new InvalidOperationException("local_certificate_missing");
        var normSpace = spaceId.Trim().ToLowerInvariant();
        var normTarget = targetDeviceId.Trim().ToLowerInvariant();
        var normSelf = _deviceId.Trim().ToLowerInvariant();
        var cleanName = string.IsNullOrWhiteSpace(targetDeviceName) ? normTarget[..Math.Min(8, normTarget.Length)] : targetDeviceName.Trim();
        if (cleanName.Length > 80) cleanName = cleanName[..80];
        var plat = targetPlatform is "macos" or "windows" or "android" ? targetPlatform : "windows";
        var (spkiDerB64, sigB64) = SyncCrypto.SignMemberAdmission(_localCertificate, normSpace, keyEpoch, normTarget, targetSpkiPin, normSelf);
        return new SignedMemberRecord(normSpace, keyEpoch, normTarget, cleanName, plat, targetSpkiPin, normSelf, spkiDerB64, sigB64, now);
    }

    /// <summary>为本机所有有效 sync_peers 确保存在当前纪元的 entity_kind='member' 背书记录，并清理已撤销成员的旧背书。</summary>
    public async Task<bool> EnsureLocalMemberAttestationsAsync(CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        var keys = await CurrentKeysAsync(ct);
        if (keys is null || _localCertificate is null || string.IsNullOrWhiteSpace(state.SpaceId) || state.KeyEpoch < 1)
            return false;

        var activePeers = await ListActivePeersDetailedAsync(ct);
        var normSpace = state.SpaceId.ToLowerInvariant();
        var normSelf = _deviceId.ToLowerInvariant();
        var now = Rfc3339Milliseconds.Now();
        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var expectedKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        var anyQueued = await _database.WriteAsync(async (c, tx) =>
        {
            var queued = false;
            foreach (var p in activePeers)
            {
                if (string.Equals(p.DeviceId, normSelf, StringComparison.OrdinalIgnoreCase)) continue;
                var syncKey = SyncCrypto.MemberSyncKey(normSpace, p.DeviceId, normSelf);
                expectedKeys.Add(syncKey);
                var existing = await GetSyncItemTxAsync(c, tx, syncKey, ct);
                long? existingPayload = existing is null ? null : await PurePasteDatabase.ScalarAsync<long?>(c, tx,
                    "SELECT key_epoch FROM sync_item_payloads WHERE sync_key = $sk LIMIT 1", ct, ("$sk", syncKey));
                if (existing is not null && existing.PrepState == "ready" && existingPayload == state.KeyEpoch)
                    continue;

                var lamport = await PurePasteDatabase.NextLamportAsync(c, tx, now, ct);
                var localSeq = await PurePasteDatabase.NextLocalSeqAsync(c, tx, now, ct);
                var itemKey = SyncCrypto.ItemKey(syncKey, keys.ItemKeySecret);
                await UpsertSyncItemTxAsync(c, tx, (existing ?? new SyncItemRecord(
                    syncKey, "member", p.DeviceId.ToLowerInvariant(), itemKey, "local", true, false, true,
                    lamport, normSelf, lamport, normSelf, 0, "", 0, "", 0, "", 0, "", 0, "",
                    localSeq, 0, nowMs, "pending_state", null, false, true, "auto", "managed", false, now)) with
                {
                    EntityKind = "member",
                    ItemId = p.DeviceId.ToLowerInvariant(),
                    ItemKey = itemKey,
                    IsPresent = true,
                    IsSensitive = false,
                    IsProtected = true,
                    SyncEligible = true,
                    ContentVerSeq = lamport,
                    ContentVerDevice = normSelf,
                    PresenceVerSeq = lamport,
                    PresenceVerDevice = normSelf,
                    LocalSeq = localSeq,
                    PayloadUpdatedAtMs = nowMs,
                    PrepState = "pending_state",
                    PrepError = null,
                    HistoryBackfill = false,
                    UpdatedAt = now,
                }, ct);
                queued = true;
            }

            // 清理已撤销或不再属于当前空间/成员表的 member 背书
            var existingMemberKeys = await PurePasteDatabase.QueryListAsync(c, tx,
                "SELECT sync_key FROM sync_items WHERE entity_kind = 'member'", r => r.GetString(0), ct);
            foreach (var sk in existingMemberKeys)
            {
                if (!expectedKeys.Contains(sk))
                    await PurePasteDatabase.ExecAsync(c, tx, "DELETE FROM sync_items WHERE sync_key = $sk", ct, ("$sk", sk));
            }
            return queued;
        }, ct);

        if (anyQueued) await SealPendingItemsAsync(32, ct);
        return anyQueued;
    }

    /// <summary>唯一成员背书验签与落库入口（同时供 entity_kind='member' 入站同步、bootstrap.members 与 X-Member-Ticket 调用）。</summary>
    public async Task<PeerRoute?> VerifyAndApplySignedMemberAsync(
        SignedMemberRecord record,
        bool allowOverwriteDifferentPin = false,
        CancellationToken ct = default)
    {
        var state = await _database.GetSyncStateAsync(ct);
        if (string.IsNullOrWhiteSpace(state.SpaceId) || state.KeyEpoch < 1) return null;
        var normSpace = state.SpaceId.ToLowerInvariant();
        var normTarget = (record.DeviceId ?? string.Empty).Trim().ToLowerInvariant();
        var normApprover = (record.ApproverDeviceId ?? string.Empty).Trim().ToLowerInvariant();
        var normSelf = _deviceId.Trim().ToLowerInvariant();
        if (!string.Equals(record.SpaceId?.Trim(), normSpace, StringComparison.OrdinalIgnoreCase)
            || record.KeyEpoch != state.KeyEpoch
            || string.IsNullOrEmpty(normTarget) || string.IsNullOrEmpty(normApprover)
            || string.Equals(normTarget, normApprover, StringComparison.OrdinalIgnoreCase)
            || string.Equals(normTarget, normSelf, StringComparison.OrdinalIgnoreCase)
            || !DeviceCertificateStore.IsCanonicalPin(record.TlsSpkiSha256 ?? string.Empty, out _))
        {
            if (!string.Equals(normTarget, normSelf, StringComparison.OrdinalIgnoreCase))
                AppLog.Warn("SyncMember", $"rejected invalid_fields target={normTarget} approver={normApprover} epoch={record.KeyEpoch}/{state.KeyEpoch}");
            return null;
        }

        // 批准方必须在本机有效 sync_peers 中且未撤销
        var approver = await FindPeerAsync(normApprover, ct);
        if (approver is null)
        {
            AppLog.Warn("SyncMember", $"deferred approver_unknown target={normTarget} approver={normApprover}");
            return null;
        }

        if (!SyncCrypto.VerifyMemberAdmission(
                normSpace, state.KeyEpoch, normTarget, record.TlsSpkiSha256!,
                normApprover, approver.SpkiPin, record.ApproverSpkiDer ?? string.Empty, record.Signature ?? string.Empty))
        {
            AppLog.Warn("SyncMember", $"rejected signature_invalid target={normTarget} approver={normApprover}");
            return null;
        }

        var now = Rfc3339Milliseconds.Now();
        var cleanName = string.IsNullOrWhiteSpace(record.DeviceName) ? normTarget[..Math.Min(8, normTarget.Length)] : record.DeviceName.Trim();
        if (cleanName.Length > 80) cleanName = cleanName[..80];
        var plat = record.Platform is "macos" or "windows" or "android" ? record.Platform : "windows";

        var applied = await _database.WriteAsync(async (c, tx) =>
        {
            // 活跃撤销态永远压制成员记录，防止已踢设备复活
            var targetRevoked = await PurePasteDatabase.ScalarAsync<long?>(c, tx, """
                SELECT 1 FROM sync_removed_peers
                WHERE lower(device_id) = $id AND (restored_at_ms IS NULL OR removed_at_ms > restored_at_ms)
                LIMIT 1
                """, ct, ("$id", normTarget)) is not null;
            if (targetRevoked)
            {
                AppLog.Warn("SyncMember", $"rejected target_revoked target={normTarget}");
                return (PeerRoute?)null;
            }

            var existingPeer = await PurePasteDatabase.QueryOneStructAsync(c, tx,
                "SELECT tls_spki_sha256, authenticated_epoch FROM sync_peers WHERE lower(device_id) = $id LIMIT 1",
                r => (Pin: r.GetString(0), Epoch: r.GetInt64(1)), ct, ("$id", normTarget));
            if (existingPeer is { } existing)
            {
                var samePin = DeviceCertificateStore.FixedPinText(existing.Pin, record.TlsSpkiSha256!);
                if (!samePin && !allowOverwriteDifferentPin)
                {
                    AppLog.Warn("SyncMember", $"rejected pin_conflict target={normTarget}");
                    return (PeerRoute?)null;
                }
                // 已存在、未撤销且指纹与代次均已对齐：跳过冗余写库，避免旧背书覆盖最新设备名或触发无效重刷
                if (samePin && existing.Epoch >= state.KeyEpoch)
                    return (PeerRoute?)null;
            }

            await PurePasteDatabase.ExecAsync(c, tx, """
                INSERT INTO sync_peers(device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, last_seen_at)
                VALUES($id, $name, $plat, $pin, $epoch, $now)
                ON CONFLICT(device_id) DO UPDATE SET
                  device_name = excluded.device_name,
                  platform = excluded.platform,
                  tls_spki_sha256 = excluded.tls_spki_sha256,
                  authenticated_epoch = excluded.authenticated_epoch,
                  last_seen_at = COALESCE(sync_peers.last_seen_at, excluded.last_seen_at)
                """, ct,
                ("$id", normTarget), ("$name", cleanName), ("$plat", plat),
                ("$pin", record.TlsSpkiSha256), ("$epoch", state.KeyEpoch), ("$now", now));

            return await PurePasteDatabase.QueryOneAsync(c, tx,
                $"{ActivePeerSelectSql} AND lower(p.device_id) = $id LIMIT 1",
                ReadPeerRoute, ct, ("$id", normTarget));
        }, ct);

        if (applied is not null)
        {
            AppLog.Info("SyncMember", $"admitted target={normTarget} ({cleanName}/{plat}) approver={normApprover}");
            await EnsureLocalMemberAttestationsAsync(ct);
        }
        return applied;
    }

    public Task UpsertPeerAsync(string deviceId, string deviceName, string platform, string spki, long epoch, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            INSERT INTO sync_peers(device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, last_seen_at)
            VALUES($id, $name, $plat, $pin, $epoch, $now)
            ON CONFLICT(device_id) DO UPDATE SET
              device_name = excluded.device_name, platform = excluded.platform,
              tls_spki_sha256 = excluded.tls_spki_sha256, authenticated_epoch = excluded.authenticated_epoch,
              last_seen_at = excluded.last_seen_at
            """, ct,
            ("$id", deviceId), ("$name", deviceName),
            ("$plat", platform is "macos" or "windows" or "android" ? platform : "windows"),
            ("$pin", spki), ("$epoch", epoch), ("$now", Rfc3339Milliseconds.Now())), ct);

    public Task RefreshInboundRouteAsync(string deviceId, string host, int port, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_peers SET lan_host = $host, lan_port = $port, last_seen_at = $now WHERE device_id = $id",
            ct, ("$host", host), ("$port", port), ("$now", Rfc3339Milliseconds.Now()), ("$id", deviceId)), ct);

    /// <summary>收到对端最新设备名（mDNS / LAN 同步 / Hub 设备列表）时刷新本地已配对设备显示名。</summary>
    public Task<bool> UpdatePeerDeviceNameAsync(string deviceId, string deviceName, CancellationToken ct = default)
    {
        var trimmed = (deviceName ?? string.Empty).Trim();
        if (trimmed.Length > 80) trimmed = trimmed[..80];
        if (string.IsNullOrWhiteSpace(trimmed)) return Task.FromResult(false);
        return _database.WriteAsync(async (c, tx) => await PurePasteDatabase.ExecAsync(c, tx,
            "UPDATE sync_peers SET device_name = $name WHERE lower(device_id) = lower($id) AND device_name <> $name",
            ct, ("$name", trimmed), ("$id", deviceId)) > 0, ct);
    }

    public Task<IReadOnlyList<SyncRemovedPeerRecord>> ListRemovedPeersAsync(CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncRemovedPeerRecord>>(async c => await PurePasteDatabase.QueryListAsync(c, null,
            "SELECT device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at FROM sync_removed_peers",
            r => new SyncRemovedPeerRecord(r.GetString(0), Str(r, 1), r.GetInt64(2), PurePasteDatabase.NullableLong(r, 3), r.GetString(4)), ct), ct);

    /// <summary>合并全空间撤销设备 CRDT；若本机自身处于活跃撤销态，返回 true 以触发自动退出至独立本地空间。</summary>
    public Task<bool> MergeRemovedPeersAsync(IEnumerable<HubRemovedPeerWire> remotes, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            foreach (var rem in remotes)
            {
                await PurePasteDatabase.ExecAsync(c, tx, """
                    INSERT INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
                    VALUES($id, $pin, $rem, $res, $now)
                    ON CONFLICT(device_id) DO UPDATE SET
                      tls_spki_sha256 = COALESCE(excluded.tls_spki_sha256, sync_removed_peers.tls_spki_sha256),
                      removed_at_ms = MAX(sync_removed_peers.removed_at_ms, excluded.removed_at_ms),
                      restored_at_ms = CASE
                        WHEN sync_removed_peers.restored_at_ms IS NULL THEN excluded.restored_at_ms
                        WHEN excluded.restored_at_ms IS NULL THEN sync_removed_peers.restored_at_ms
                        ELSE MAX(sync_removed_peers.restored_at_ms, excluded.restored_at_ms)
                      END,
                      updated_at = excluded.updated_at
                    """, ct, ("$id", rem.DeviceId), ("$pin", rem.TlsSpkiSha256), ("$rem", rem.RemovedAtMs), ("$res", rem.RestoredAtMs), ("$now", now));
            }

            return await PurePasteDatabase.ScalarAsync<long?>(c, tx, """
                SELECT 1 FROM sync_removed_peers
                WHERE lower(device_id) = lower($self)
                  AND (restored_at_ms IS NULL OR removed_at_ms > restored_at_ms)
                LIMIT 1
                """, ct, ("$self", _deviceId)) is not null;
        }, ct);

    public async Task RevokePeerAsync(string deviceId, CancellationToken ct = default)
    {
        await _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            INSERT INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
            VALUES($id, (SELECT tls_spki_sha256 FROM sync_peers WHERE device_id = $id), $ms, NULL, $now)
            ON CONFLICT(device_id) DO UPDATE SET
              removed_at_ms = MAX($ms, COALESCE(sync_removed_peers.restored_at_ms, 0) + 1),
              updated_at = $now
            """, ct, ("$id", deviceId), ("$ms", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("$now", Rfc3339Milliseconds.Now())), ct);
        await EnsureLocalMemberAttestationsAsync(ct);
    }

    public async Task RestorePeerAsync(string deviceId, CancellationToken ct = default)
    {
        await _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            UPDATE sync_removed_peers
            SET restored_at_ms = MAX($ms, removed_at_ms + 1), updated_at = $now
            WHERE device_id = $id
            """, ct, ("$id", deviceId), ("$ms", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("$now", Rfc3339Milliseconds.Now())), ct);
        await EnsureLocalMemberAttestationsAsync(ct);
    }

    /// <summary>退回全新独立本地空间（UUIDv7, epoch=1），清理旧空间全部历史 epoch 密钥与未完轮换计划，100% 保留本地剪贴板历史。</summary>
    public async Task<string> LeaveToFreshLocalSpaceAsync(CancellationToken ct = default)
    {
        var previous = await _database.GetSyncStateAsync(ct);
        if (!string.IsNullOrWhiteSpace(previous.SpaceId) && previous.KeyEpoch >= 1)
            _vault.DeleteSpaceSecrets(previous.SpaceId, previous.KeyEpoch);
        _vault.DeleteDeviceSecret(_deviceId, "rotation_pending");
        _vault.DeleteDeviceSecret(_deviceId, "hub_token_handoff");

        var newSpaceId = Uuid7.NewString();
        var newGroupKey = SyncCrypto.GenerateGroupKey();
        var newKeys = SyncCrypto.DeriveKeys(newGroupKey, newSpaceId, 1);
        _vault.PutEpoch(newSpaceId, 1, newGroupKey, hubToken: null);
        await _database.AtomicSwitchSpaceAsync(newSpaceId, "本地空间", 1, newKeys, ct);
        return newSpaceId;
    }

    private static async Task<IReadOnlyList<PeerRoute>> GetActivePeersTxAsync(SqliteConnection c, SqliteTransaction? tx, CancellationToken ct) =>
        await PurePasteDatabase.QueryListAsync(c, tx, ActivePeerSelectSql, ReadPeerRoute, ct);
}
