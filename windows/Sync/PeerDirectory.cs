using System.Collections.Concurrent;

namespace PurePaste.Sync;

/// <summary>局域网已验证在线对端路由单一真相源：mDNS 路由按 120s 续期清理，非 mDNS 入站/出站路由到期前先执行一次 GET /lan/v3/health 探测再决定续期或离线，绝不将 DB 历史 lan_host/lan_port 视为在线。</summary>
public sealed class PeerDirectory
{
    public sealed record VerifiedRoute(string DeviceId, string Host, int Port, DateTimeOffset LastVerifiedUtc, bool FromMdns);

    private static readonly TimeSpan InboundTtl = TimeSpan.FromSeconds(120);
    private static readonly TimeSpan NonMdnsHardTtl = TimeSpan.FromSeconds(180);
    private readonly ConcurrentDictionary<string, VerifiedRoute> _routes = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, bool> _memberEntityCapable = new(StringComparer.OrdinalIgnoreCase);
    private readonly ConcurrentDictionary<string, (string SpaceId, string Host, int Port)> _discovered = new(StringComparer.OrdinalIgnoreCase);

    public void RecordDiscovered(string deviceId, string spaceId, string host, int port)
    {
        if (!string.IsNullOrWhiteSpace(deviceId) && !string.IsNullOrWhiteSpace(host) && port is >= 1 and <= 65535)
            _discovered[deviceId] = (spaceId, host, port);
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

    public bool RecordMdns(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: true);

    public bool RecordInboundVerified(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: false);

    public bool RecordOutboundSuccess(string deviceId, string host, int port) => Upsert(deviceId, host, port, fromMdns: false);

    public void MarkOffline(string deviceId) => _routes.TryRemove(deviceId, out _);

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
            var ttl = found.FromMdns ? InboundTtl : NonMdnsHardTtl;
            if (DateTimeOffset.UtcNow - found.LastVerifiedUtc <= ttl)
            {
                route = found;
                return true;
            }
            _routes.TryRemove(deviceId, out _);
        }
        route = default!;
        return false;
    }

    /// <summary>返回已超过 120s 探测阈值的非 mDNS 路由，供上层发送 GET /lan/v3/health (2s 超时) 决定续期或标记离线。</summary>
    public IReadOnlyList<VerifiedRoute> GetExpiredNonMdnsRoutes()
    {
        var cutoff = DateTimeOffset.UtcNow - InboundTtl;
        var list = new List<VerifiedRoute>();
        foreach (var kv in _routes)
        {
            if (!kv.Value.FromMdns && kv.Value.LastVerifiedUtc < cutoff)
                list.Add(kv.Value);
        }
        return list;
    }

    /// <summary>清理已超过 120s TTL 的 mDNS 路由及超过硬上限的非 mDNS 僵尸路由。</summary>
    public bool PruneExpiredMdnsRoutes()
    {
        var now = DateTimeOffset.UtcNow;
        var mdnsCutoff = now - InboundTtl;
        var hardCutoff = now - NonMdnsHardTtl;
        var pruned = false;
        foreach (var kv in _routes)
        {
            var expired = kv.Value.FromMdns
                ? kv.Value.LastVerifiedUtc < mdnsCutoff
                : kv.Value.LastVerifiedUtc < hardCutoff;
            if (expired && _routes.TryRemove(kv.Key, out _))
                pruned = true;
        }
        return pruned;
    }

    public IReadOnlySet<string> OnlinePeerIds()
    {
        var now = DateTimeOffset.UtcNow;
        var mdnsCutoff = now - InboundTtl;
        var hardCutoff = now - NonMdnsHardTtl;
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var kv in _routes)
        {
            var cutoff = kv.Value.FromMdns ? mdnsCutoff : hardCutoff;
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
