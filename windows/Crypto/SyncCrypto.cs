using System.Security.Cryptography;
using System.Text;

namespace PurePaste.Crypto;

public sealed record DerivedKeys(byte[] EncKey, byte[] LanAuthKey, string LanSpaceIdHex);

/// <summary>
/// 严格对齐 spec/sync-protocol.md 与 spec/test-vectors.json 的 Windows 加密与 DPAPI 硬件托管模块。
/// </summary>
public static class SyncCrypto
{
    private static readonly byte[] HkdfSalt = Encoding.UTF8.GetBytes("purepaste-v1");

    public static byte[] GenerateGroupKey() => RandomNumberGenerator.GetBytes(32);

    public static DerivedKeys DeriveKeys(byte[] groupKey)
    {
        if (groupKey.Length != 32) throw new ArgumentException("groupKey must be 32 bytes");
        var encKey = HKDF.DeriveKey(HashAlgorithmName.SHA256, groupKey, 32, HkdfSalt, Encoding.UTF8.GetBytes("purepaste/enc/v1"));
        var lanAuthKey = HKDF.DeriveKey(HashAlgorithmName.SHA256, groupKey, 32, HkdfSalt, Encoding.UTF8.GetBytes("purepaste/lan-auth/v1"));
        var spaceIdBytes = HKDF.DeriveKey(HashAlgorithmName.SHA256, groupKey, 16, HkdfSalt, Encoding.UTF8.GetBytes("purepaste/lan-space/v1"));
        return new DerivedKeys(encKey, lanAuthKey, Convert.ToHexStringLower(spaceIdBytes));
    }

    public static int StableLanPort(string deviceId)
    {
        var digest = SHA256.HashData(Encoding.UTF8.GetBytes($"purepaste-port:{deviceId}"));
        var prefix = (digest[0] << 8) | digest[1];
        return 23000 + (prefix % 26001);
    }

    public static byte[] SealEnvelope(byte[] plaintext, byte[] encKey, byte[] aad, byte flags = 0x00)
    {
        var nonce = RandomNumberGenerator.GetBytes(12);
        var ciphertext = new byte[plaintext.Length];
        var tag = new byte[16];
        using var aes = new AesGcm(encKey, 16);
        aes.Encrypt(nonce, plaintext, ciphertext, tag, aad);

        var output = new byte[2 + 12 + ciphertext.Length + 16];
        output[0] = 0x01;
        output[1] = flags;
        Buffer.BlockCopy(nonce, 0, output, 2, 12);
        Buffer.BlockCopy(ciphertext, 0, output, 14, ciphertext.Length);
        Buffer.BlockCopy(tag, 0, output, 14 + ciphertext.Length, 16);
        return output;
    }

    public static (byte[] Plaintext, byte Flags) OpenEnvelope(byte[] envelope, byte[] encKey, Func<byte, byte[]> aadBuilder)
    {
        if (envelope.Length < 30 || envelope[0] != 0x01) throw new CryptographicException("invalid envelope");
        var flags = envelope[1];
        var nonce = envelope.AsSpan(2, 12);
        var cipherLen = envelope.Length - 30;
        var ciphertext = envelope.AsSpan(14, cipherLen);
        var tag = envelope.AsSpan(14 + cipherLen, 16);
        var plaintext = new byte[cipherLen];
        using var aes = new AesGcm(encKey, 16);
        aes.Decrypt(nonce, ciphertext, tag, plaintext, aadBuilder(flags));
        return (plaintext, flags);
    }

    public static string LanHmacSignature(string method, string path, string timestamp, byte[] lanAuthKey)
    {
        var mac = HMACSHA256.HashData(lanAuthKey, Encoding.UTF8.GetBytes($"{method}{path}{timestamp}"));
        return Convert.ToHexStringLower(mac);
    }

    public static byte[] ProtectLocalSecret(byte[] plain) =>
        ProtectedData.Protect(plain, null, DataProtectionScope.CurrentUser);

    public static byte[] UnprotectLocalSecret(byte[] encrypted) =>
        ProtectedData.Unprotect(encrypted, null, DataProtectionScope.CurrentUser);
}
