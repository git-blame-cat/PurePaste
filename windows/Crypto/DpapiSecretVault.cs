using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using PurePaste.Platform;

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
        var plaintext = secret.ToArray();
        try
        {
            var protectedBytes = ProtectedData.Protect(
                plaintext,
                Encoding.UTF8.GetBytes(alias),
                DataProtectionScope.CurrentUser);
            AtomicWrite(PathFor(alias), protectedBytes);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plaintext);
        }
    }

    public byte[]? TryGet(string spaceId, long keyEpoch, string purpose)
    {
        var alias = Alias(spaceId, keyEpoch, purpose);
        var path = PathFor(alias);
        if (!File.Exists(path)) return null;
        try
        {
            return ProtectedData.Unprotect(
                File.ReadAllBytes(path),
                Encoding.UTF8.GetBytes(alias),
                DataProtectionScope.CurrentUser);
        }
        catch (CryptographicException ex)
        {
            // 重装系统或更换用户配置后旧 DPAPI 密文无法解密，清理失效文件避免拖垮启动与本地采集
            AppLog.Warn("Crypto", $"DPAPI 密文无法解密，已清理失效文件 {Path.GetFileName(path)}", ex);
            try { File.Delete(path); } catch { }
            return null;
        }
    }

    /// <summary>DPAPI 密钥失效恢复时，清空全部不可解密的旧密文文件。</summary>
    public void ClearAllSecrets()
    {
        if (!Directory.Exists(_directory)) return;
        foreach (var file in Directory.EnumerateFiles(_directory, "*.dpapi"))
        {
            try { File.Delete(file); } catch { }
        }
    }

    public void Delete(string spaceId, long keyEpoch, string purpose)
    {
        var alias = Alias(spaceId, keyEpoch, purpose);
        var path = PathFor(alias);
        if (File.Exists(path)) File.Delete(path);
    }

    /// <summary>离开空间时清理该空间所有历史 epoch 的全部密钥材料，避免旧代次凭据长期残留。</summary>
    public void DeleteSpaceSecrets(string spaceId, long maxEpoch)
    {
        if (string.IsNullOrWhiteSpace(spaceId) || maxEpoch < 1) return;
        string[] purposes = ["group_key", "enc_key", "lan_auth_key", "blob_id_key", "item_key_secret", "hub_token"];
        for (var ep = 1L; ep <= maxEpoch; ep++)
        {
            foreach (var p in purposes)
            {
                try { Delete(spaceId, ep, p); } catch { }
            }
        }
    }

    public void PutEpoch(string spaceId, long keyEpoch, ReadOnlySpan<byte> groupKey, string? hubToken = null)
    {
        var keys = SyncCrypto.DeriveKeys(groupKey, spaceId, keyEpoch);
        try
        {
            Put(spaceId, keyEpoch, "group_key", groupKey);
            Put(spaceId, keyEpoch, "enc_key", keys.EncKey);
            Put(spaceId, keyEpoch, "lan_auth_key", keys.LanAuthKey);
            Put(spaceId, keyEpoch, "blob_id_key", keys.BlobIdKey);
            Put(spaceId, keyEpoch, "item_key_secret", keys.ItemKeySecret);
            if (!string.IsNullOrWhiteSpace(hubToken))
                Put(spaceId, keyEpoch, "hub_token", Encoding.UTF8.GetBytes(hubToken));
        }
        finally
        {
            CryptographicOperations.ZeroMemory(keys.EncKey);
            CryptographicOperations.ZeroMemory(keys.LanAuthKey);
            CryptographicOperations.ZeroMemory(keys.BlobIdKey);
            CryptographicOperations.ZeroMemory(keys.ItemKeySecret);
        }
    }

    public DerivedKeys? TryGetDerivedKeys(string spaceId, long keyEpoch)
    {
        if (string.IsNullOrWhiteSpace(spaceId) || keyEpoch < 1) return null;
        var enc = TryGet(spaceId, keyEpoch, "enc_key");
        var lan = TryGet(spaceId, keyEpoch, "lan_auth_key");
        var blob = TryGet(spaceId, keyEpoch, "blob_id_key");
        var item = TryGet(spaceId, keyEpoch, "item_key_secret");
        if (enc is not null && lan is not null && blob is not null && item is not null)
            return new DerivedKeys(enc, lan, blob, item);
        var group = TryGet(spaceId, keyEpoch, "group_key");
        if (group is null) return null;
        var derived = SyncCrypto.DeriveKeys(group, spaceId, keyEpoch);
        try { Put(spaceId, keyEpoch, "item_key_secret", derived.ItemKeySecret); } catch { }
        return derived;
    }

    public void PutDeviceSecret(string deviceId, string purpose, ReadOnlySpan<byte> secret) =>
        Put(deviceId, 0, $"device_{purpose}", secret);

    public byte[]? TryGetDeviceSecret(string deviceId, string purpose) =>
        TryGet(deviceId, 0, $"device_{purpose}");

    public void DeleteDeviceSecret(string deviceId, string purpose) =>
        Delete(deviceId, 0, $"device_{purpose}");

    public T? TryReadDeviceJson<T>(string deviceId, string purpose)
    {
        var bytes = TryGetDeviceSecret(deviceId, purpose);
        return bytes is null ? default : JsonSerializer.Deserialize<T>(bytes);
    }

    public void PutDeviceJson<T>(string deviceId, string purpose, T value) =>
        PutDeviceSecret(deviceId, purpose, JsonSerializer.SerializeToUtf8Bytes(value));

    private static string Alias(string scopeId, long epoch, string purpose)
    {
        if (!Guid.TryParseExact(scopeId, "D", out var id))
            throw new ArgumentException("invalid scope id");
        if (purpose.Length is < 1 or > 64 || purpose.Any(c => !(char.IsAsciiLetterOrDigit(c) || c == '_')))
            throw new ArgumentException("invalid purpose");
        return $"com.purepaste.app:{id:D}:{epoch}:{purpose}";
    }

    private string PathFor(string alias) =>
        Path.Combine(_directory, Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(alias))) + ".dpapi");

    private static void AtomicWrite(string destination, byte[] bytes)
    {
        var temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
        File.WriteAllBytes(temp, bytes);
        File.Move(temp, destination, true);
    }
}
