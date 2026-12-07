using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;

namespace PurePaste.Sync;

public sealed record DiscoveredPeer(
    string DeviceId, string SpaceId, string Name, string Platform, string Host, int Port);

public static class LanInterfaces
{
    private static readonly string[] Rejected =
    [
        "wsl", "hyper-v", "vethernet", "docker", "vpn", "virtual", "tunnel",
        "loopback", "vmware", "vbox", "tailscale", "wireguard", "zerotier",
        "nordlynx", "hamachi", "radmin", "teredo", "isatap", "utun"
    ];

    public static IReadOnlyList<(IPAddress Address, IPAddress Mask)> ValidIpv4Subnets()
    {
        var result = new List<(IPAddress Address, IPAddress Mask)>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up
                || nic.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel)
            {
                continue;
            }
            var text = (nic.Name + " " + nic.Description).ToLowerInvariant();
            if (Rejected.Any(text.Contains)) continue;
            foreach (var u in nic.GetIPProperties().UnicastAddresses)
            {
                var ip = u.Address;
                var bytes = ip.GetAddressBytes();
                if (ip.AddressFamily == AddressFamily.InterNetwork
                    && !IPAddress.IsLoopback(ip)
                    && !(bytes[0] == 169 && bytes[1] == 254))
                {
                    var mask = u.IPv4Mask ?? IPAddress.Parse("255.255.255.0");
                    result.Add((ip, mask));
                }
            }
        }
        return result;
    }

    public static IReadOnlyList<IPAddress> ValidIpv4() =>
        ValidIpv4Subnets().Select(s => s.Address).Distinct().ToArray();

    /// <summary>获取当前活跃物理网卡的默认 IPv4 网关列表（用于手机热点/USB 共享 1-RTT 直连探测）。</summary>
    public static IReadOnlyList<IPAddress> DefaultIpv4Gateways()
    {
        var result = new List<IPAddress>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up
                || nic.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel)
            {
                continue;
            }
            var text = (nic.Name + " " + nic.Description).ToLowerInvariant();
            if (Rejected.Any(text.Contains)) continue;
            foreach (var gw in nic.GetIPProperties().GatewayAddresses)
            {
                var ip = gw.Address;
                if (ip.AddressFamily != AddressFamily.InterNetwork) continue;
                var bytes = ip.GetAddressBytes();
                if (IPAddress.IsLoopback(ip)
                    || ip.Equals(IPAddress.Any)
                    || (bytes[0] == 169 && bytes[1] == 254))
                {
                    continue;
                }
                result.Add(ip);
            }
        }
        return result.Distinct().ToArray();
    }

    public static bool IsSameSubnet(string? candidateHost, IReadOnlyList<(IPAddress Address, IPAddress Mask)> subnets)
    {
        if (string.IsNullOrWhiteSpace(candidateHost)
            || !IPAddress.TryParse(candidateHost.Trim(), out var candidate)
            || candidate.AddressFamily != AddressFamily.InterNetwork)
        {
            return false;
        }
        var c = candidate.GetAddressBytes();
        foreach (var (addr, mask) in subnets)
        {
            var a = addr.GetAddressBytes();
            var m = mask.GetAddressBytes();
            if ((m[0] | m[1] | m[2] | m[3]) == 0) continue;
            if ((c[0] & m[0]) == (a[0] & m[0])
                && (c[1] & m[1]) == (a[1] & m[1])
                && (c[2] & m[2]) == (a[2] & m[2])
                && (c[3] & m[3]) == (a[3] & m[3]))
            {
                return true;
            }
        }
        return false;
    }

    public static string NetworkFingerprint()
    {
        var ips = ValidIpv4().Select(a => a.ToString()).OrderBy(x => x, StringComparer.Ordinal);
        var gws = DefaultIpv4Gateways().Select(a => a.ToString()).OrderBy(x => x, StringComparer.Ordinal);
        return string.Join(",", ips) + "|" + string.Join(",", gws);
    }
}

public sealed class LanDiscoveryService : IAsyncDisposable
{
    private const string Service = "_purepaste._tcp.local";
    private static readonly IPEndPoint Multicast = new(IPAddress.Parse("224.0.0.251"), 5353);

    private sealed record Binding(UdpClient Client, IPAddress Address);

    private readonly string _deviceId;
    private readonly string _spaceId;
    private readonly string _name;
    private readonly int _port;
    private readonly Action<DiscoveredPeer> _onPeer;
    private readonly CancellationTokenSource _shutdown = new();
    private readonly List<Binding> _bindings = [];
    private Task[] _workers = [];

    public LanDiscoveryService(
        string deviceId, string spaceId, string name, int port, Action<DiscoveredPeer> onPeer)
    {
        _deviceId = deviceId;
        _spaceId = spaceId;
        _name = name;
        _port = port;
        _onPeer = onPeer;
    }

    public void Start()
    {
        foreach (var address in LanInterfaces.ValidIpv4())
        {
            try
            {
                var c = new UdpClient(AddressFamily.InterNetwork);
                c.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                c.Client.Bind(new IPEndPoint(IPAddress.Any, 5353));
                c.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, address.GetAddressBytes());
                c.JoinMulticastGroup(Multicast.Address, address);
                _bindings.Add(new Binding(c, address));
            }
            catch { }
        }
        _workers = _bindings
            .SelectMany(b => new[] { ReceiveAsync(b, _shutdown.Token), PublishAsync(b, _shutdown.Token) })
            .ToArray();
    }

    private async Task PublishAsync(Binding binding, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await binding.Client.SendAsync(DnsSdCodec.Query(Service), Multicast, ct);
                await binding.Client.SendAsync(BuildResponse(binding.Address), Multicast, ct);
                await Task.Delay(TimeSpan.FromSeconds(20), ct);
            }
            catch (OperationCanceledException) { break; }
            catch { await Task.Delay(2000, ct); }
        }
    }

    private async Task ReceiveAsync(Binding binding, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                var packet = await binding.Client.ReceiveAsync(ct);
                var message = DnsSdCodec.Parse(packet.Buffer);
                var instance = $"{_deviceId}.{Service}";
                var host = $"{_deviceId}.local";
                if (message.Questions.Any(q =>
                    (q.Name == Service && q.Type == 12)
                    || (q.Name == instance && q.Type is 16 or 33)
                    || (q.Name == host && q.Type == 1)))
                {
                    await binding.Client.SendAsync(BuildResponse(binding.Address), Multicast, ct);
                }

                var discovered = message.ToDiscovery(packet.RemoteEndPoint.Address);
                if (discovered is not null && discovered.DeviceId != _deviceId)
                    _onPeer(discovered);
            }
            catch (OperationCanceledException) { break; }
            catch { }
        }
    }

    private byte[] BuildResponse(IPAddress address)
    {
        var instance = $"{_deviceId}.{Service}";
        var host = $"{_deviceId}.local";
        var txt = new[]
        {
            "v=3",
            $"sid={_spaceId}",
            $"did={_deviceId}",
            $"name={_name}",
            "plat=windows",
            $"port={_port}"
        };
        return DnsSdCodec.Response(Service, instance, host, address, _port, txt);
    }

    public async ValueTask DisposeAsync()
    {
        _shutdown.Cancel();
        foreach (var binding in _bindings) binding.Client.Dispose();
        try { await Task.WhenAll(_workers); }
        catch { }
        _shutdown.Dispose();
    }
}

internal sealed record DnsQuestion(string Name, ushort Type);
internal sealed record DnsRecord(string Name, ushort Type, byte[] Data, string? PointerName = null, ushort Port = 0);

internal sealed class DnsMessage
{
    public List<DnsQuestion> Questions { get; } = [];
    public List<DnsRecord> Records { get; } = [];

    public DiscoveredPeer? ToDiscovery(IPAddress fallback)
    {
        var ptr = Records.FirstOrDefault(r => r.Type == 12 && r.Name == "_purepaste._tcp.local");
        var instance = ptr?.PointerName;
        if (instance is null) return null;

        var srv = Records.FirstOrDefault(r => r.Type == 33 && r.Name == instance);
        var txt = Records.FirstOrDefault(r => r.Type == 16 && r.Name == instance);
        if (srv is null || txt is null) return null;

        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        for (var i = 0; i < txt.Data.Length;)
        {
            var length = txt.Data[i++];
            if (i + length > txt.Data.Length) return null;
            var value = Encoding.UTF8.GetString(txt.Data, i, length);
            i += length;
            var equal = value.IndexOf('=');
            if (equal > 0) values[value[..equal]] = value[(equal + 1)..];
        }

        if (values.GetValueOrDefault("v") != "3"
            || !values.TryGetValue("did", out var did)
            || !values.TryGetValue("sid", out var sid)
            || !int.TryParse(values.GetValueOrDefault("port"), out var port)
            || port != srv.Port)
        {
            return null;
        }

        var host = fallback.IsIPv4MappedToIPv6 ? fallback.MapToIPv4().ToString() : fallback.ToString();
        var a = Records.FirstOrDefault(r => r.Type == 1 && r.Name == srv.PointerName && r.Data.Length == 4);
        if (a is not null) host = new IPAddress(a.Data).ToString();

        return new DiscoveredPeer(
            did, sid, values.GetValueOrDefault("name") ?? did, values.GetValueOrDefault("plat") ?? "", host, port);
    }
}

internal static class DnsSdCodec
{
    public static byte[] Query(string service)
    {
        var w = new Writer();
        w.U16(0); w.U16(0); w.U16(1); w.U16(0); w.U16(0); w.U16(0);
        w.Name(service); w.U16(12); w.U16(1);
        return w.Bytes();
    }

    public static byte[] Response(
        string service, string instance, string host, IPAddress address, int port, string[] txt)
    {
        var w = new Writer();
        w.U16(0); w.U16(0x8400); w.U16(0); w.U16(4); w.U16(0); w.U16(0);
        w.RecordName(service, 12, 120, false, data => data.Name(instance));
        w.RecordName(instance, 33, 120, true, data =>
        {
            data.U16(0); data.U16(0); data.U16((ushort)port); data.Name(host);
        });
        w.RecordBytes(instance, 16, 120, true, BuildTxt(txt));
        w.RecordBytes(host, 1, 120, true, address.GetAddressBytes());
        return w.Bytes();
    }

    public static DnsMessage Parse(byte[] bytes)
    {
        var message = new DnsMessage();
        if (bytes.Length < 12) return message;
        var offset = 4;
        var questions = ReadU16(bytes, ref offset);
        var answers = ReadU16(bytes, ref offset);
        var authorities = ReadU16(bytes, ref offset);
        var additional = ReadU16(bytes, ref offset);

        for (var i = 0; i < questions; i++)
        {
            var name = ReadName(bytes, ref offset);
            var type = ReadU16(bytes, ref offset);
            ReadU16(bytes, ref offset);
            message.Questions.Add(new DnsQuestion(name, type));
        }

        for (var i = 0; i < answers + authorities + additional; i++)
        {
            var name = ReadName(bytes, ref offset);
            var type = ReadU16(bytes, ref offset);
            ReadU16(bytes, ref offset);
            offset += 4;
            var length = ReadU16(bytes, ref offset);
            var start = offset;
            if (start + length > bytes.Length) break;

            string? target = null;
            ushort port = 0;
            if (type == 12)
            {
                var p = start;
                target = ReadName(bytes, ref p);
            }
            else if (type == 33 && length >= 6)
            {
                var p = start + 4;
                port = ReadU16(bytes, ref p);
                target = ReadName(bytes, ref p);
            }

            var data = bytes.AsSpan(start, length).ToArray();
            offset = start + length;
            message.Records.Add(new DnsRecord(name, type, data, target, port));
        }
        return message;
    }

    private static byte[] BuildTxt(string[] values)
    {
        using var m = new MemoryStream();
        foreach (var value in values)
        {
            var b = Encoding.UTF8.GetBytes(value);
            if (b.Length > 255) continue;
            m.WriteByte((byte)b.Length);
            m.Write(b);
        }
        return m.ToArray();
    }

    private static ushort ReadU16(byte[] b, ref int offset)
    {
        if (offset + 2 > b.Length) { offset = b.Length; return 0; }
        var value = BinaryPrimitives.ReadUInt16BigEndian(b.AsSpan(offset, 2));
        offset += 2;
        return value;
    }

    private static string ReadName(byte[] b, ref int offset)
    {
        var labels = new List<string>();
        var cursor = offset;
        var jumped = false;
        var guard = 0;
        while (cursor < b.Length && guard++ < 128)
        {
            var length = b[cursor++];
            if (length == 0)
            {
                if (!jumped) offset = cursor;
                break;
            }
            if ((length & 0xC0) == 0xC0)
            {
                if (cursor >= b.Length) break;
                var pointer = ((length & 0x3F) << 8) | b[cursor++];
                if (!jumped) offset = cursor;
                cursor = pointer;
                jumped = true;
                continue;
            }
            if (cursor + length > b.Length) break;
            labels.Add(Encoding.UTF8.GetString(b, cursor, length));
            cursor += length;
            if (!jumped) offset = cursor;
        }
        return string.Join('.', labels).ToLowerInvariant();
    }

    private sealed class Writer
    {
        private readonly MemoryStream _stream = new();
        private readonly Dictionary<string, ushort> _names = new(StringComparer.OrdinalIgnoreCase);

        public byte[] Bytes() => _stream.ToArray();

        public void U16(ushort value)
        {
            Span<byte> b = stackalloc byte[2];
            BinaryPrimitives.WriteUInt16BigEndian(b, value);
            _stream.Write(b);
        }

        public void U32(uint value)
        {
            Span<byte> b = stackalloc byte[4];
            BinaryPrimitives.WriteUInt32BigEndian(b, value);
            _stream.Write(b);
        }

        public void Name(string value)
        {
            var labels = value.TrimEnd('.').Split('.');
            for (var i = 0; i < labels.Length; i++)
            {
                var suffix = string.Join('.', labels[i..]);
                if (_names.TryGetValue(suffix, out var pointer))
                {
                    U16((ushort)(0xC000 | pointer));
                    return;
                }
                _names[suffix] = (ushort)_stream.Position;
                var bytes = Encoding.UTF8.GetBytes(labels[i]);
                _stream.WriteByte((byte)bytes.Length);
                _stream.Write(bytes);
            }
            _stream.WriteByte(0);
        }

        public void RecordName(string owner, ushort type, uint ttl, bool cacheFlush, Action<Writer> payload) =>
            Record(owner, type, ttl, cacheFlush, payload);

        public void RecordBytes(string owner, ushort type, uint ttl, bool cacheFlush, byte[] bytes) =>
            Record(owner, type, ttl, cacheFlush, w => w._stream.Write(bytes));

        private void Record(string owner, ushort type, uint ttl, bool cacheFlush, Action<Writer> payload)
        {
            Name(owner);
            U16(type);
            U16(cacheFlush ? (ushort)0x8001 : (ushort)1);
            U32(ttl);
            var lengthPosition = _stream.Position;
            U16(0);
            var start = _stream.Position;
            payload(this);
            var end = _stream.Position;
            _stream.Position = lengthPosition;
            U16((ushort)(end - start));
            _stream.Position = end;
        }
    }
}
