using Microsoft.Data.Sqlite;
using PurePaste.Crypto;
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
            $"{ActivePeerSelectSql} AND p.device_id = $id LIMIT 1",
            ReadPeerRoute, ct, ("$id", deviceId)), ct);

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

    public Task RevokePeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            INSERT INTO sync_removed_peers(device_id, tls_spki_sha256, removed_at_ms, restored_at_ms, updated_at)
            VALUES($id, (SELECT tls_spki_sha256 FROM sync_peers WHERE device_id = $id), $ms, NULL, $now)
            ON CONFLICT(device_id) DO UPDATE SET
              removed_at_ms = MAX($ms, COALESCE(sync_removed_peers.restored_at_ms, 0) + 1),
              updated_at = $now
            """, ct, ("$id", deviceId), ("$ms", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("$now", Rfc3339Milliseconds.Now())), ct);

    public Task RestorePeerAsync(string deviceId, CancellationToken ct = default) =>
        _database.WriteAsync((c, tx) => PurePasteDatabase.ExecAsync(c, tx, """
            UPDATE sync_removed_peers
            SET restored_at_ms = MAX($ms, removed_at_ms + 1), updated_at = $now
            WHERE device_id = $id
            """, ct, ("$id", deviceId), ("$ms", DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()), ("$now", Rfc3339Milliseconds.Now())), ct);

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
