using System.Security.Cryptography;
using System.Text;

namespace PurePaste.Crypto;

public sealed class DpapiSecretVault
{
    private readonly string _directory;

    public DpapiSecretVault(string rootDirectory)
    {
        _directory = Path.Combine(rootDirectory, "Secrets");
        Directory.CreateDirectory(_directory);
    }

    public void Put(string spaceId, long keyEpoch, string purpose, ReadOnlySpan<byte> secret)
    {
        if (secret.IsEmpty) throw new ArgumentException("secret cannot be empty", nameof(secret));
        var alias = Alias(spaceId, keyEpoch, purpose);
        var protectedBytes = ProtectedData.Protect(secret.ToArray(), Encoding.UTF8.GetBytes(alias), DataProtectionScope.CurrentUser);
        AtomicWrite(PathFor(alias), protectedBytes);
        CryptographicOperations.ZeroMemory(protectedBytes);
    }

    public byte[]? TryGet(string spaceId, long keyEpoch, string purpose)
    {
        var alias = Alias(spaceId, keyEpoch, purpose);
        var path = PathFor(alias);
        if (!File.Exists(path)) return null;
        return ProtectedData.Unprotect(File.ReadAllBytes(path), Encoding.UTF8.GetBytes(alias), DataProtectionScope.CurrentUser);
    }

    public void PutEpoch(string spaceId, long keyEpoch, ReadOnlySpan<byte> groupKey, string? hubToken = null)
    {
        var keys = SyncCrypto.DeriveKeys(groupKey, spaceId, keyEpoch);
        Put(spaceId, keyEpoch, "group_key", groupKey);
        Put(spaceId, keyEpoch, "enc_key", keys.EncKey);
        Put(spaceId, keyEpoch, "lan_auth_key", keys.LanAuthKey);
        Put(spaceId, keyEpoch, "blob_id_key", keys.BlobIdKey);
        if (!string.IsNullOrWhiteSpace(hubToken)) Put(spaceId, keyEpoch, "hub_token", Encoding.UTF8.GetBytes(hubToken));
        CryptographicOperations.ZeroMemory(keys.EncKey);
        CryptographicOperations.ZeroMemory(keys.LanAuthKey);
        CryptographicOperations.ZeroMemory(keys.BlobIdKey);
    }

    public void PutDeviceSecret(string deviceId, string purpose, ReadOnlySpan<byte> secret) => Put(deviceId, 0, $"device_{purpose}", secret);
    public byte[]? TryGetDeviceSecret(string deviceId, string purpose) => TryGet(deviceId, 0, $"device_{purpose}");
    public void DeleteDeviceSecret(string deviceId, string purpose)
    {
        var alias = Alias(deviceId, 0, $"device_{purpose}");
        var path = PathFor(alias);
        if (File.Exists(path)) File.Delete(path);
    }

    private static string Alias(string scopeId, long epoch, string purpose)
    {
        if (!Guid.TryParseExact(scopeId, "D", out var id)) throw new ArgumentException("invalid scope id");
        if (purpose.Length is < 1 or > 64 || purpose.Any(c => !(char.IsAsciiLetterOrDigit(c) || c == '_'))) throw new ArgumentException("invalid purpose");
        return $"com.purepaste.app:{id:D}:{epoch}:{purpose}";
    }

    private string PathFor(string alias) => Path.Combine(_directory, Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(alias))) + ".dpapi");

    private static void AtomicWrite(string destination, byte[] bytes)
    {
        var temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
        File.WriteAllBytes(temp, bytes);
        File.Move(temp, destination, true);
    }
}
