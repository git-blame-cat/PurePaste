using System.Net.Http.Headers;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public interface IRequestAuthenticator
{
    Task ApplyAsync(HttpRequestMessage request, string rawPathAndQuery, long keyEpoch, CancellationToken ct);
}

public sealed class HubRequestAuthenticator : IRequestAuthenticator
{
    private readonly LocalIdentity _identity;
    private readonly string _spaceId;
    private readonly string _token;

    public HubRequestAuthenticator(LocalIdentity identity, string spaceId, string token)
    {
        _identity = identity;
        _spaceId = spaceId;
        _token = token;
    }

    public Task ApplyAsync(HttpRequestMessage request, string rawPathAndQuery, long keyEpoch, CancellationToken ct)
    {
        request.Headers.Add("X-PurePaste-Protocol", "3");
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", _token);
        request.Headers.Add("X-Device-Id", _identity.DeviceId);
        request.Headers.Add("X-Space-Id", _spaceId);
        request.Headers.Add("X-Key-Epoch", keyEpoch.ToString());
        return Task.CompletedTask;
    }
}

public sealed class LanRequestAuthenticator : IRequestAuthenticator
{
    private readonly LocalIdentity _identity;
    private readonly string _spaceId;
    private readonly byte[] _key;
    private readonly int _localPort;

    public LanRequestAuthenticator(LocalIdentity identity, string spaceId, byte[] key, int localPort)
    {
        _identity = identity;
        _spaceId = spaceId;
        _key = key;
        _localPort = localPort;
    }

    public Task ApplyAsync(HttpRequestMessage request, string rawPathAndQuery, long keyEpoch, CancellationToken ct)
    {
        var timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
        request.Headers.Add("X-PurePaste-Protocol", "3");
        request.Headers.Add("X-Device-Id", _identity.DeviceId);
        request.Headers.Add("X-Space-Id", _spaceId);
        request.Headers.Add("X-Key-Epoch", keyEpoch.ToString());
        request.Headers.Add("X-Timestamp", timestamp);
        request.Headers.Add("X-Lan-Port", _localPort.ToString());
        request.Headers.Add("X-Lan-Signature", SyncCrypto.LanHmacSignature(
            request.Method.Method, rawPathAndQuery, timestamp, _identity.DeviceId, _spaceId, keyEpoch, _key));
        return Task.CompletedTask;
    }
}
