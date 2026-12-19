using System.Collections.Concurrent;

namespace PurePaste.Sync;

/// <summary>局域网已验证在线对端路由单一真相源：仅经真实 mTLS 入站或出站成功才计入在线表；mDNS 发现仅写入候选表供 2s /lan/v3/health 探测核验，绝不将未握手或 DB 历史地址视为在线。</summary>
public sealed class PeerDirectory
{
    public sealed record VerifiedRoute(string DeviceId, string Host, int Port, DateTimeOffset LastVerifiedUtc);

    private static readonly TimeSpan ProbeTtl = TimeSpan.FromSeconds(120);
    private static readonly TimeSpan HardTtl = TimeSpan.FromSeconds(180);
    private readonly ConcurrentDictionary<string, VerifiedRoute> _routes = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, bool> _memberEntityCapable = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, (string SpaceId, string Host, int Port)> _discovered = new(StringComparer.OrdinalIgnoreCase);

    public bool RecordDiscovered(string deviceId, string spaceId, string host, int port)
    {
        if (string.IsNullOrWhiteSpace(deviceId) || string.IsNullOrWhiteSpace(host) || port is < 1 or > 65535)
            return false;
        var trimmedHost = host.Trim();
        var changed = false;
        _discovered.AddOrUpdate(
            deviceId,
            _ =>
            {
                changed = true;
                return (spaceId, trimmedHost, port);
            },
            (_, existing) =>
            {
                var same = string.Equals(existing.SpaceId, spaceId, StringComparison.OrdinalIgnoreCase)
                    && string.Equals(existing.Host, trimmedHost, StringComparison.OrdinalIgnoreCase)
                    && existing.Port == port;
                if (!same) changed = true;
                return (spaceId, trimmedHost, port);
            });
        return changed;
    }

    public bool TryGetDiscovered(string deviceId, string spaceId, out string host, out int port)
    {
        if (!string.IsNullOrWhiteSpace(deviceId)
            && _discovered.TryGetValue(deviceId, out var entry)
            && string.Equals(entry.SpaceId, spaceId, StringComparison.OrdinalIgnoreCase))
        {
            host = entry.Host;
            port = entry.Port;
            return true;
        }
        host = string.Empty;
        port = 0;
        return false;
    }

    public void SetMemberEntityCapable(string deviceId, bool capable)
    {
        if (!string.IsNullOrWhiteSpace(deviceId))
            _memberEntityCapable[deviceId] = capable;
    }

    public bool SupportsMemberEntity(string deviceId) =>
        !string.IsNullOrWhiteSpace(deviceId) && _memberEntityCapable.TryGetValue(deviceId, out var v) && v;

    public bool RecordInboundVerified(string deviceId, string host, int port) => Upsert(deviceId, host, port);

    public bool RecordOutboundSuccess(string deviceId, string host, int port) => Upsert(deviceId, host, port);

    public void MarkOffline(string deviceId) => _routes.TryRemove(deviceId, out _);

    internal void RemoveRoutesMatching(Func<string, bool> leftNetwork)
    {
        foreach (var entry in _routes)
            if (leftNetwork(entry.Value.Host)) _routes.TryRemove(entry);
        foreach (var entry in _discovered)
            if (leftNetwork(entry.Value.Host)) _discovered.TryRemove(entry);
    }

    public void Clear()
    {
        _routes.Clear();
        _memberEntityCapable.Clear();
        _discovered.Clear();
    }

    public bool RenewRoute(string deviceId)
    {
        if (!_routes.TryGetValue(deviceId, out var existing)) return false;
        _routes[deviceId] = existing with { LastVerifiedUtc = DateTimeOffset.UtcNow };
        return true;
    }

    public bool TryGetVerifiedRoute(string deviceId, out VerifiedRoute route)
    {
        if (_routes.TryGetValue(deviceId, out var found))
        {
            if (DateTimeOffset.UtcNow - found.LastVerifiedUtc <= HardTtl)
            {
                route = found;
                return true;
            }
            _routes.TryRemove(deviceId, out _);
        }
        route = default!;
        return false;
    }

    /// <summary>返回已超过 120s 探测阈值的已验证路由，供上层发送 GET /lan/v3/health (2s 超时) 决定续期或标记离线。</summary>
    public IReadOnlyList<VerifiedRoute> GetRoutesNeedingProbe()
    {
        var cutoff = DateTimeOffset.UtcNow - ProbeTtl;
        var list = new List<VerifiedRoute>();
        foreach (var kv in _routes)
        {
            if (kv.Value.LastVerifiedUtc < cutoff)
                list.Add(kv.Value);
        }
        return list;
    }

    /// <summary>清理超过硬上限的僵尸路由。</summary>
    public bool PruneExpiredRoutes()
    {
        var hardCutoff = DateTimeOffset.UtcNow - HardTtl;
        var pruned = false;
        foreach (var kv in _routes)
        {
            if (kv.Value.LastVerifiedUtc < hardCutoff && _routes.TryRemove(kv.Key, out _))
                pruned = true;
        }
        return pruned;
    }

    public IReadOnlySet<string> OnlinePeerIds()
    {
        var hardCutoff = DateTimeOffset.UtcNow - HardTtl;
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var kv in _routes)
        {
            if (kv.Value.LastVerifiedUtc >= hardCutoff)
                set.Add(kv.Key);
            else
                _routes.TryRemove(kv.Key, out _);
        }
        return set;
    }

    public int OnlineCount => OnlinePeerIds().Count;

    private bool Upsert(string deviceId, string host, int port)
    {
        if (string.IsNullOrWhiteSpace(deviceId) || string.IsNullOrWhiteSpace(host) || port is < 1 or > 65535)
            return false;
        var trimmedHost = host.Trim();
        var changed = false;
        _routes.AddOrUpdate(
            deviceId,
            _ =>
            {
                changed = true;
                return new VerifiedRoute(deviceId, trimmedHost, port, DateTimeOffset.UtcNow);
            },
            (_, existing) =>
            {
                var sameEndpoint = string.Equals(existing.Host, trimmedHost, StringComparison.OrdinalIgnoreCase) && existing.Port == port;
                if (!sameEndpoint) changed = true;
                return new VerifiedRoute(deviceId, trimmedHost, port, DateTimeOffset.UtcNow);
            });
        return changed;
    }
}
