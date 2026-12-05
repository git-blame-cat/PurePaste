using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using ZstdSharp;

namespace PurePaste.Crypto;

public sealed record DerivedKeys(byte[] EncKey, byte[] LanAuthKey, byte[] BlobIdKey);

public sealed record EventAad(string SpaceId, long KeyEpoch, string EventId, string SyncKey, string OpType,
    string SenderDeviceId, long SenderSeq, string SourceRevision, string CreatedAt);

public static class SyncCrypto
{
    public const int ProtocolVersion = 2;
    public const int CryptoProfile = 1;
    public const byte EnvelopeVersion = 0x01;
    public const byte ZstdFlag = 0x01;
    public const int MaxEventPlaintextBytes = 1_048_576;
    private const byte KnownFlags = ZstdFlag;

    public static byte[] GenerateGroupKey() => RandomNumberGenerator.GetBytes(32);

    public static DerivedKeys DeriveKeys(ReadOnlySpan<byte> groupKey, string spaceId, long keyEpoch)
    {
        if (groupKey.Length != 32) throw new ArgumentException("group_key 必须为 32 字节", nameof(groupKey));
        if (keyEpoch < 1) throw new ArgumentOutOfRangeException(nameof(keyEpoch));
        spaceId = NormalizeUuid(spaceId);
        var context = $"{spaceId}:{keyEpoch.ToString(CultureInfo.InvariantCulture)}";
        var salt = SHA256.HashData(Encoding.UTF8.GetBytes($"purepaste/kdf-salt/v1:{spaceId}"));
        var key = groupKey.ToArray();
        return new DerivedKeys(
            HKDF.DeriveKey(HashAlgorithmName.SHA256, key, 32, salt, Encoding.UTF8.GetBytes($"purepaste/enc/v1:{context}")),
            HKDF.DeriveKey(HashAlgorithmName.SHA256, key, 32, salt, Encoding.UTF8.GetBytes($"purepaste/lan-auth/v1:{context}")),
            HKDF.DeriveKey(HashAlgorithmName.SHA256, key, 32, salt, Encoding.UTF8.GetBytes($"purepaste/blob-id/v1:{context}")));
    }

    public static int StableLanPort(string deviceId)
    {
        var digest = SHA256.HashData(Encoding.UTF8.GetBytes($"purepaste-port:{NormalizeUuid(deviceId)}"));
        return 23000 + ((((int)digest[0] << 8) | digest[1]) % 26001);
    }

    public static string BlobId(ReadOnlySpan<byte> blobIdKey, string plaintextSha256Hex)
    {
        ValidateLowerHex(plaintextSha256Hex, 64, nameof(plaintextSha256Hex));
        return Convert.ToHexStringLower(HMACSHA256.HashData(blobIdKey, Encoding.UTF8.GetBytes($"blob-id:{plaintextSha256Hex}")));
    }

    public static byte[] EventAadBytes(EventAad value, byte flags) => Aad(
        "purepaste-event-aad-v2", ProtocolVersion, CryptoProfile, NormalizeUuid(value.SpaceId), value.KeyEpoch,
        NormalizeUuid(value.EventId), NormalizeUuid(value.SyncKey), value.OpType, NormalizeUuid(value.SenderDeviceId),
        value.SenderSeq, NormalizeUuid(value.SourceRevision), Rfc3339Milliseconds.Require(value.CreatedAt), flags);

    public static byte[] BlobAadBytes(string spaceId, long keyEpoch, string blobId, int chunkIndex, int chunkCount, byte flags)
    {
        ValidateLowerHex(blobId, 64, nameof(blobId));
        if (chunkIndex < 0 || chunkCount < 1 || chunkIndex >= chunkCount) throw new ArgumentOutOfRangeException(nameof(chunkIndex));
        return Aad("purepaste-blob-aad-v2", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), keyEpoch, blobId, chunkIndex, chunkCount, flags);
    }

    public static byte[] AppIconAadBytes(string spaceId, long keyEpoch, string iconHash, byte flags = 0)
    {
        ValidateLowerHex(iconHash, 64, nameof(iconHash));
        return Aad("purepaste-app-icon-aad-v2", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), keyEpoch, iconHash, flags);
    }

    public static byte[] SealAppIconEnvelope(ReadOnlySpan<byte> plaintext,ReadOnlySpan<byte> encKey,string spaceId,long keyEpoch,string iconHash)
    {
        if(keyEpoch is <1 or >int.MaxValue)throw new ArgumentOutOfRangeException(nameof(keyEpoch));
        if(encKey.Length!=32)throw new ArgumentException("AES-256 key must be 32 bytes",nameof(encKey));
        var nonce=RandomNumberGenerator.GetBytes(12);var ciphertext=new byte[plaintext.Length];var tag=new byte[16];using var aes=new AesGcm(encKey,16);aes.Encrypt(nonce,plaintext,ciphertext,tag,AppIconAadBytes(spaceId,keyEpoch,iconHash,0));var output=new byte[34+plaintext.Length];if(output.Length>131072)throw new ArgumentException("app icon payload too large",nameof(plaintext));output[0]=EnvelopeVersion;output[1]=0;BinaryPrimitives.WriteUInt32BigEndian(output.AsSpan(2,4),(uint)keyEpoch);nonce.CopyTo(output.AsSpan(6,12));ciphertext.CopyTo(output.AsSpan(18));tag.CopyTo(output.AsSpan(18+ciphertext.Length));return output;
    }

    public static byte[] OpenAppIconEnvelope(ReadOnlySpan<byte> envelope,ReadOnlySpan<byte> encKey,string spaceId,long expectedKeyEpoch,string iconHash)
    {
        if(encKey.Length!=32||expectedKeyEpoch is <1 or >int.MaxValue)throw new CryptographicException("invalid app icon key");
        if(envelope.Length is <34 or >131072||envelope[0]!=EnvelopeVersion||envelope[1]!=0)throw new CryptographicException("invalid app icon envelope");
        var keyEpoch=BinaryPrimitives.ReadUInt32BigEndian(envelope.Slice(2,4));if(keyEpoch!=(uint)expectedKeyEpoch)throw new CryptographicException("app icon key epoch mismatch");var cipherLength=envelope.Length-34;var plaintext=new byte[cipherLength];using var aes=new AesGcm(encKey,16);aes.Decrypt(envelope.Slice(6,12),envelope.Slice(18,cipherLength),envelope.Slice(18+cipherLength,16),plaintext,AppIconAadBytes(spaceId,expectedKeyEpoch,iconHash,0));return plaintext;
    }

    public static byte[] KeyRotateAadBytes(string spaceId, long fromEpoch, long toEpoch, string rotationId, string senderDeviceId, string createdAt, byte flags = 0) => Aad(
        "purepaste-key-rotate-aad-v2", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), fromEpoch, toEpoch,
        NormalizeUuid(rotationId), NormalizeUuid(senderDeviceId), Rfc3339Milliseconds.Require(createdAt), flags);

    public static byte[] PairBootstrapAadBytes(string requestId, string transcriptHashHex)
    {
        ValidateLowerHex(transcriptHashHex, 64, nameof(transcriptHashHex));
        return Encoding.UTF8.GetBytes($"pair:2:{NormalizeUuid(requestId)}:{transcriptHashHex}:bootstrap");
    }

    public static byte[] SealEnvelope(ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> encKey, ReadOnlySpan<byte> aad, byte flags = 0) =>
        SealEnvelope(plaintext, encKey, aad, flags, RandomNumberGenerator.GetBytes(12));

    // 固定 nonce 入口用于跨端冻结向量校验；生产调用不传 nonce。
    internal static byte[] SealEnvelope(ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> encKey, ReadOnlySpan<byte> aad, byte flags, ReadOnlySpan<byte> nonce)
    {
        ValidateEnvelopeInputs(encKey, flags, nonce);
        var ciphertext = new byte[plaintext.Length];
        var tag = new byte[16];
        using var aes = new AesGcm(encKey, 16);
        aes.Encrypt(nonce, plaintext, ciphertext, tag, aad);
        var output = new byte[30 + ciphertext.Length];
        output[0] = EnvelopeVersion;
        output[1] = flags;
        nonce.CopyTo(output.AsSpan(2, 12));
        ciphertext.CopyTo(output.AsSpan(14));
        tag.CopyTo(output.AsSpan(14 + ciphertext.Length));
        return output;
    }

    public static (byte[] Plaintext, byte Flags) OpenEnvelope(ReadOnlySpan<byte> envelope, ReadOnlySpan<byte> encKey, Func<byte, byte[]> aadBuilder, int maxPlaintextBytes = MaxEventPlaintextBytes)
    {
        if (encKey.Length != 32) throw new CryptographicException("invalid key length");
        if (envelope.Length < 30 || envelope[0] != EnvelopeVersion) throw new CryptographicException("invalid envelope");
        var flags = envelope[1];
        if ((flags & ~KnownFlags) != 0) throw new CryptographicException("unknown envelope flags");
        var cipherLength = envelope.Length - 30;
        if (cipherLength > maxPlaintextBytes) throw new CryptographicException("encrypted payload too large");
        var plaintext = new byte[cipherLength];
        using var aes = new AesGcm(encKey, 16);
        aes.Decrypt(envelope.Slice(2, 12), envelope.Slice(14, cipherLength), envelope.Slice(14 + cipherLength, 16), plaintext, aadBuilder(flags));
        if ((flags & ZstdFlag) != 0)
        {
            plaintext = DecompressBounded(plaintext, maxPlaintextBytes);
        }
        return (plaintext, flags);
    }

    private static byte[] DecompressBounded(byte[] compressed, int maxPlaintextBytes)
    {
        using var source = new MemoryStream(compressed, writable: false);
        using var decompressor = new DecompressionStream(source);
        using var output = new MemoryStream(Math.Min(maxPlaintextBytes, Math.Max(compressed.Length, 4096)));
        var buffer = new byte[65536];
        var total = 0;
        while (true)
        {
            var read = decompressor.Read(buffer, 0, buffer.Length);
            if (read == 0) break;
            total = checked(total + read);
            if (total > maxPlaintextBytes) throw new CryptographicException("decompressed payload too large");
            output.Write(buffer, 0, read);
        }
        return output.ToArray();
    }

    public static (byte[] Payload, byte Flags) PrepareCompressiblePayload(ReadOnlySpan<byte> plaintext, string? fileName = null, bool multiFileZip = false)
    {
        if (plaintext.Length <= 1024 || multiFileZip || IsAlreadyCompressed(fileName)) return (plaintext.ToArray(), (byte)0);
        using var compressor = new Compressor(3);
        var compressed = compressor.Wrap(plaintext).ToArray();
        return compressed.Length < plaintext.Length ? (compressed, ZstdFlag) : (plaintext.ToArray(), (byte)0);
    }

    public static string LanHmacSignature(string method, string rawPathAndQuery, string timestamp, string deviceId, string spaceId, long keyEpoch, ReadOnlySpan<byte> lanAuthKey)
    {
        if (!long.TryParse(timestamp, NumberStyles.None, CultureInfo.InvariantCulture, out _) || timestamp.Length == 0 || (timestamp.Length > 1 && timestamp[0] == '0')) throw new FormatException("invalid timestamp");
        var canonical = $"{method.ToUpperInvariant()}\n{rawPathAndQuery}\n{timestamp}\n{NormalizeUuid(deviceId)}\n{NormalizeUuid(spaceId)}\n{keyEpoch.ToString(CultureInfo.InvariantCulture)}";
        return Convert.ToHexStringLower(HMACSHA256.HashData(lanAuthKey, Encoding.UTF8.GetBytes(canonical)));
    }

    public static bool VerifyLanHmac(string suppliedLowerHex, string method, string rawPathAndQuery, string timestamp, string deviceId, string spaceId, long keyEpoch, ReadOnlySpan<byte> key, DateTimeOffset now)
    {
        if (!long.TryParse(timestamp, NumberStyles.None, CultureInfo.InvariantCulture, out var seconds) || timestamp.Length == 0 || (timestamp.Length > 1 && timestamp[0] == '0')) return false;
        if (Math.Abs(now.ToUnixTimeSeconds() - seconds) > 30) return false;
        if (!TryDecodeHex(suppliedLowerHex, out var supplied) || supplied.Length != 32) return false;
        var expected = Convert.FromHexString(LanHmacSignature(method, rawPathAndQuery, timestamp, deviceId, spaceId, keyEpoch, key));
        return CryptographicOperations.FixedTimeEquals(supplied, expected);
    }

    public static string Base64Url(ReadOnlySpan<byte> value) => Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[] FromBase64Url(string value)
    {
        var padded = value.Replace('-', '+').Replace('_', '/');
        padded += (padded.Length % 4) switch { 2 => "==", 3 => "=", 0 => "", _ => throw new FormatException("invalid base64url") };
        return Convert.FromBase64String(padded);
    }

    private static byte[] Aad(params object[] values) => Encoding.UTF8.GetBytes(string.Join('\n', values.Select(static value => value switch
    {
        byte b => b.ToString(CultureInfo.InvariantCulture), int i => i.ToString(CultureInfo.InvariantCulture), long l => l.ToString(CultureInfo.InvariantCulture),
        _ => Convert.ToString(value, CultureInfo.InvariantCulture) ?? string.Empty
    })));

    private static bool IsAlreadyCompressed(string? path) => !string.IsNullOrWhiteSpace(path) && Path.GetExtension(path).ToLowerInvariant() is
        (".zip" or ".7z" or ".rar" or ".gz" or ".zst" or ".png" or ".jpg" or ".jpeg" or ".webp" or ".gif" or ".mp4" or ".mov" or ".mkv" or ".mp3" or ".aac" or ".apk" or ".pdf");

    private static void ValidateEnvelopeInputs(ReadOnlySpan<byte> key, byte flags, ReadOnlySpan<byte> nonce)
    {
        if (key.Length != 32) throw new ArgumentException("AES-256 key must be 32 bytes");
        if (nonce.Length != 12) throw new ArgumentException("GCM nonce must be 12 bytes");
        if ((flags & ~KnownFlags) != 0) throw new ArgumentException("unknown envelope flags");
    }

    private static string NormalizeUuid(string value) => Guid.TryParseExact(value, "D", out var guid) ? guid.ToString("D") : throw new FormatException("invalid UUID");

    private static void ValidateLowerHex(string value, int length, string param)
    {
        if (value.Length != length || value.Any(c => !(c is >= '0' and <= '9' or >= 'a' and <= 'f'))) throw new ArgumentException("invalid lower hex", param);
    }

    private static bool TryDecodeHex(string value, out byte[] bytes)
    {
        try { bytes = Convert.FromHexString(value); return value == value.ToLowerInvariant(); }
        catch { bytes = []; return false; }
    }
}

public static class Rfc3339Milliseconds
{
    public const string Format = "yyyy-MM-dd'T'HH:mm:ss.fff'Z'";
    public static string Now() => DateTimeOffset.UtcNow.ToString(Format, CultureInfo.InvariantCulture);
    public static string Require(string value)
    {
        if (string.IsNullOrEmpty(value) || value.Length != 24 || !DateTimeOffset.TryParseExact(value, Format, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out _))
            throw new FormatException("时间必须是 UTC RFC3339 毫秒格式");
        return value;
    }
}
