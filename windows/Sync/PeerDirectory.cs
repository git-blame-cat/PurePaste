using System.Collections.Concurrent;

namespace PurePaste.Sync;

/// <summary>局域网已验证在线对端路由单一真相源：mDNS 路由由事件驱动，非 mDNS 入站/出站路由按 120s TTL 到期清理，绝不将 DB 历史 lan_host/lan_port 视为在线。</summary>
public sealed class PeerDirectory
{
    public sealed record VerifiedRoute(string DeviceId, string Host, int Port, DateTimeOffset LastVerifiedUtc, bool FromMdns);

    private static readonly TimeSpan InboundTtl = TimeSpan.FromSeconds(120);
    private readonly ConcurrentDictionary<string, VerifiedRoute> _routes = new(StringComparer.OrdinalIgnoreCase);

    public bool RecordMdns(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: true);

    public bool RecordInboundVerified(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: false);

    public bool RecordOutboundSuccess(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: false);

    public void MarkOffline(string deviceId) => _routes.TryRemove(deviceId, out _);

    public void Clear() => _routes.Clear();

    // Windows LanDiscoveryService 无 mDNS goodbye 回调，所有路由统一按 120s 刷新 TTL 到期清理（对端每 20s 广播会自动续期）
    public bool TryGetVerifiedRoute(string deviceId, out VerifiedRoute route)
    {
        if (_routes.TryGetValue(deviceId, out var found))
        {
            if (DateTimeOffset.UtcNow - found.LastVerifiedUtc <= InboundTtl)
            {
                route = found;
                return true;
            }
            _routes.TryRemove(deviceId, out _);
        }
        route = default!;
        return false;
    }

    public bool PruneExpiredInboundRoutes()
    {
        var cutoff = DateTimeOffset.UtcNow - InboundTtl;
        var pruned = false;
        foreach (var kv in _routes)
        {
            if (kv.Value.LastVerifiedUtc < cutoff && _routes.TryRemove(kv.Key, out _))
                pruned = true;
        }
        return pruned;
    }

    public IReadOnlySet<string> OnlinePeerIds()
    {
        var cutoff = DateTimeOffset.UtcNow - InboundTtl;
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var kv in _routes)
        {
            if (kv.Value.LastVerifiedUtc >= cutoff)
                set.Add(kv.Key);
            else
                _routes.TryRemove(kv.Key, out _);
        }
        return set;
    }

    public int OnlineCount => OnlinePeerIds().Count;

    private bool Upsert(string deviceId, string host, int port, bool fromMdns)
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
                return new VerifiedRoute(deviceId, trimmedHost, port, DateTimeOffset.UtcNow, fromMdns);
            },
            (_, existing) =>
            {
                var sameEndpoint = string.Equals(existing.Host, trimmedHost, StringComparison.OrdinalIgnoreCase) && existing.Port == port;
                if (!sameEndpoint) changed = true;
                var keepMdns = fromMdns || (existing.FromMdns && sameEndpoint);
                return new VerifiedRoute(deviceId, trimmedHost, port, DateTimeOffset.UtcNow, keepMdns);
            });
        return changed;
    }
}
