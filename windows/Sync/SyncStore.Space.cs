using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 对端设备管理、全空间撤销 CRDT 与独立空间重建。</summary>
public sealed partial class SyncStore
{
    public Task<IReadOnlyList<PeerRoute>> GetPeerRoutesAsync(CancellationToken ct = default) =>
        _database.ReadAsync(c => GetActivePeersTxAsync(c, null, ct), ct);

    public Task<PeerRoute?> FindPeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.ReadAsync(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = """
                SELECT p.device_id, COALESCE(p.lan_host,''), COALESCE(p.lan_port,0), p.tls_spki_sha256, p.authenticated_epoch
                FROM sync_peers p
                LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
                WHERE p.device_id = $id
                  AND (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
                LIMIT 1
                """;
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            await using var r = await cmd.ExecuteReaderAsync(ct);
            return await r.ReadAsync(ct) ? new PeerRoute(r.GetString(0), r.GetString(1), r.GetInt32(2), r.GetString(3), r.GetInt64(4)) : null;
        }, ct);

    public Task UpsertPeerAsync(string deviceId, string deviceName, string platform, string spki, long epoch, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = """
                INSERT INTO sync_peers(device_id, device_name, platform, tls_spki_sha256, authenticated_epoch, last_seen_at)
                VALUES($id, $name, $plat, $pin, $epoch, $now)
                ON CONFLICT(device_id) DO UPDATE SET
                  device_name = excluded.device_name, platform = excluded.platform,
                  tls_spki_sha256 = excluded.tls_spki_sha256, authenticated_epoch = excluded.authenticated_epoch,
                  last_seen_at = excluded.last_seen_at
                """;
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            PurePasteDatabase.Add(cmd, "$name", deviceName);
            PurePasteDatabase.Add(cmd, "$plat", platform is "macos" or "windows" or "android" ? platform : "windows");
            PurePasteDatabase.Add(cmd, "$pin", spki);
            PurePasteDatabase.Add(cmd, "$epoch", epoch);
            PurePasteDatabase.Add(cmd, "$now", now);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task RefreshInboundRouteAsync(string deviceId, string host, int port, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_peers SET lan_host = $host, lan_port = $port, last_seen_at = $now WHERE device_id = $id";
            PurePasteDatabase.Add(cmd, "$host", host);
            PurePasteDatabase.Add(cmd, "$port", port);
            PurePasteDatabase.Add(cmd, "$now", Rfc3339Milliseconds.Now());
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    /// <summary>收到对端最新设备名（mDNS / LAN 同步 / Hub 设备列表）时刷新本地已配对设备显示名。</summary>
    public Task<bool> UpdatePeerDeviceNameAsync(string deviceId, string deviceName, CancellationToken ct = default)
    {
        var trimmed = (deviceName ?? string.Empty).Trim();
        if (trimmed.Length > 80) trimmed = trimmed[..80];
        if (string.IsNullOrWhiteSpace(trimmed)) return Task.FromResult(false);
        return _database.WriteAsync(async (c, tx) =>
        {
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = "UPDATE sync_peers SET device_name = $name WHERE lower(device_id) = lower($id) AND device_name <> $name";
            PurePasteDatabase.Add(cmd, "$name", trimmed);
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            return await cmd.ExecuteNonQueryAsync(ct) > 0;
        }, ct);
    }

    public Task<IReadOnlyList<SyncRemovedPeerRecord>> ListRemovedPeersAsync(CancellationToken ct = default) =>
        _database.ReadAsync<IReadOnlyList<SyncRemovedPeerRecord>>(async c =>
        {
            await using var cmd = c.CreateCommand();
            cmd.CommandText = "SELECT device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at FROM sync_removed_peers";
            var list = new List<SyncRemovedPeerRecord>();
            await using var r = await cmd.ExecuteReaderAsync(ct);
            while (await r.ReadAsync(ct))
                list.Add(new SyncRemovedPeerRecord(r.GetString(0), r.IsDBNull(1) ? null : r.GetString(1), r.GetInt64(2), r.IsDBNull(3) ? null : r.GetInt64(3), r.GetString(4)));
            return list;
        }, ct);

    /// <summary>合并全空间撤销设备 CRDT；若本机自身处于活跃撤销态，返回 true 以触发自动退出至独立本地空间。</summary>
    public Task<bool> MergeRemovedPeersAsync(IEnumerable<HubRemovedPeerWire> remotes, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            foreach (var rem in remotes)
            {
                await using var cmd = c.CreateCommand();
                cmd.Transaction = tx;
                cmd.CommandText = """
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
                    """;
                PurePasteDatabase.Add(cmd, "$id", rem.DeviceId);
                PurePasteDatabase.Add(cmd, "$pin", rem.TlsSpkiSha256);
                PurePasteDatabase.Add(cmd, "$rem", rem.RemovedAtMs);
                PurePasteDatabase.Add(cmd, "$res", rem.RestoredAtMs);
                PurePasteDatabase.Add(cmd, "$now", now);
                await cmd.ExecuteNonQueryAsync(ct);
            }

            await using var checkSelf = c.CreateCommand();
            checkSelf.Transaction = tx;
            checkSelf.CommandText = """
                SELECT 1 FROM sync_removed_peers
                WHERE lower(device_id) = lower($self)
                  AND (restored_at_ms IS NULL OR removed_at_ms > restored_at_ms)
                LIMIT 1
                """;
            PurePasteDatabase.Add(checkSelf, "$self", _deviceId);
            return await checkSelf.ExecuteScalarAsync(ct) is not null;
        }, ct);

    public Task RevokePeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = """
                INSERT INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
                VALUES($id, (SELECT tls_spki_sha256 FROM sync_peers WHERE device_id = $id), $ms, NULL, $now)
                ON CONFLICT(device_id) DO UPDATE SET
                  removed_at_ms = MAX($ms, COALESCE(sync_removed_peers.restored_at_ms, 0) + 1),
                  updated_at = $now
                """;
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            PurePasteDatabase.Add(cmd, "$ms", nowMs);
            PurePasteDatabase.Add(cmd, "$now", now);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

    public Task RestorePeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.WriteAsync(async (c, tx) =>
        {
            var now = Rfc3339Milliseconds.Now();
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            await using var cmd = c.CreateCommand();
            cmd.Transaction = tx;
            cmd.CommandText = """
                UPDATE sync_removed_peers
                SET restored_at_ms = MAX($ms, removed_at_ms + 1), updated_at = $now
                WHERE device_id = $id
                """;
            PurePasteDatabase.Add(cmd, "$id", deviceId);
            PurePasteDatabase.Add(cmd, "$ms", nowMs);
            PurePasteDatabase.Add(cmd, "$now", now);
            await cmd.ExecuteNonQueryAsync(ct);
        }, ct);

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

    private static async Task<IReadOnlyList<PeerRoute>> GetActivePeersTxAsync(SqliteConnection c, SqliteTransaction? tx, CancellationToken ct)
    {
        await using var cmd = c.CreateCommand();
        cmd.Transaction = tx;
        cmd.CommandText = """
            SELECT p.device_id, COALESCE(p.lan_host,''), COALESCE(p.lan_port,0), p.tls_spki_sha256, p.authenticated_epoch
            FROM sync_peers p
            LEFT JOIN sync_removed_peers r ON r.device_id = p.device_id
            WHERE (r.device_id IS NULL OR (r.restored_at_ms IS NOT NULL AND r.restored_at_ms >= r.removed_at_ms))
            """;
        var list = new List<PeerRoute>();
        await using var r = await cmd.ExecuteReaderAsync(ct);
        while (await r.ReadAsync(ct))
            list.Add(new PeerRoute(r.GetString(0), r.GetString(1), r.GetInt32(2), r.GetString(3), r.GetInt64(4)));
        return list;
    }
}
