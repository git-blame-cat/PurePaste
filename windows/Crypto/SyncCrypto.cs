using System.Buffers.Binary;
using System.Globalization;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using ZstdSharp;

namespace PurePaste.Crypto;

public sealed record DerivedKeys(byte[] EncKey, byte[] LanAuthKey, byte[] BlobIdKey, byte[] ItemKeySecret);

public sealed record FilesTreeManifestEntry(string RelativePath, bool IsDirectory, long SizeBytes, string? Sha256Hex);

public static class SyncCrypto
{
    public const int ProtocolVersion = 3;
    public const int CryptoProfile = 1;
    public const byte EnvelopeVersion = 0x01;
    public const byte ZstdFlag = 0x01;
    public const int MaxSnapshotPlaintextBytes = 1_048_576;
    private const byte KnownFlags = ZstdFlag;

    private static readonly byte[] SyncKeyNamespaceBytes = Convert.FromHexString("6f8c2a1d9b4e4c7a8d3f2e5b1a9c0d4e");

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
            HKDF.DeriveKey(HashAlgorithmName.SHA256, key, 32, salt, Encoding.UTF8.GetBytes($"purepaste/blob-id/v1:{context}")),
            HKDF.DeriveKey(HashAlgorithmName.SHA256, key, 32, salt, Encoding.UTF8.GetBytes($"purepaste/item-key/v3:{context}")));
    }

    public static int StableLanPort(string deviceId)
    {
        var digest = SHA256.HashData(Encoding.UTF8.GetBytes($"purepaste-port:{NormalizeUuid(deviceId)}"));
        return 23000 + ((((int)digest[0] << 8) | digest[1]) % 26001);
    }

    public static string SyncKeyV5(string kind, string contentHashHex)
    {
        var normalizedKind = kind.ToLowerInvariant();
        if (normalizedKind is not ("text" or "image" or "files"))
            throw new ArgumentException("invalid kind", nameof(kind));
        ValidateLowerHex(contentHashHex, 64, nameof(contentHashHex));
        return UuidV5($"{normalizedKind}:{contentHashHex}");
    }

    public static string SpaceSyncKey(string spaceId) =>
        UuidV5($"space:{NormalizeUuid(spaceId)}");

    public static string MemberSyncKey(string spaceId, string targetDeviceId, string approverDeviceId) =>
        UuidV5($"member:{NormalizeUuid(spaceId)}:{NormalizeUuid(targetDeviceId)}:{NormalizeUuid(approverDeviceId)}");

    public static byte[] MemberAdmissionSigningInput(
        string spaceId, long keyEpoch, string targetDeviceId, string targetTlsSpkiSha256,
        string approverDeviceId, string approverTlsSpkiSha256) =>
        Encoding.UTF8.GetBytes(string.Join('\n',
            "purepaste-member-admission-v3",
            ProtocolVersion.ToString(CultureInfo.InvariantCulture),
            NormalizeUuid(spaceId),
            keyEpoch.ToString(CultureInfo.InvariantCulture),
            NormalizeUuid(targetDeviceId),
            targetTlsSpkiSha256,
            NormalizeUuid(approverDeviceId),
            approverTlsSpkiSha256));

    public static (string ApproverSpkiDerB64, string SignatureB64) SignMemberAdmission(
        X509Certificate2 localCertificate,
        string spaceId, long keyEpoch, string targetDeviceId, string targetTlsSpkiSha256, string approverDeviceId)
    {
        using var pub = localCertificate.GetECDsaPublicKey() ?? throw new CryptographicException("device_certificate_not_p256");
        using var priv = localCertificate.GetECDsaPrivateKey() ?? throw new CryptographicException("device_private_key_missing");
        var spkiDer = pub.ExportSubjectPublicKeyInfo();
        var approverPin = Base64Url(SHA256.HashData(spkiDer));
        var msg = MemberAdmissionSigningInput(spaceId, keyEpoch, targetDeviceId, targetTlsSpkiSha256, approverDeviceId, approverPin);
        var sig = priv.SignData(msg, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        return (Base64Url(spkiDer), Base64Url(sig));
    }

    public static bool VerifyMemberAdmission(
        string spaceId, long keyEpoch, string targetDeviceId, string targetTlsSpkiSha256,
        string approverDeviceId, string expectedApproverPin, string approverSpkiDerB64, string signatureB64)
    {
        if (string.IsNullOrWhiteSpace(spaceId) || keyEpoch < 1
            || string.IsNullOrWhiteSpace(targetDeviceId) || string.IsNullOrWhiteSpace(approverDeviceId)
            || string.Equals(targetDeviceId, approverDeviceId, StringComparison.OrdinalIgnoreCase))
            return false;
        try
        {
            var spkiDer = FromBase64Url(approverSpkiDerB64);
            var sig = FromBase64Url(signatureB64);
            var expectedPinBytes = FromBase64Url(expectedApproverPin);
            if (expectedPinBytes.Length != 32 || spkiDer.Length == 0 || sig.Length == 0) return false;
            var actualPinBytes = SHA256.HashData(spkiDer);
            if (!CryptographicOperations.FixedTimeEquals(actualPinBytes, expectedPinBytes)) return false;

            using var key = ECDsa.Create();
            key.ImportSubjectPublicKeyInfo(spkiDer, out var read);
            if (read != spkiDer.Length) return false;
            var parameters = key.ExportParameters(false);
            if (key.KeySize != 256 || parameters.Curve.Oid.Value != "1.2.840.10045.3.1.7") return false;
            var msg = MemberAdmissionSigningInput(spaceId, keyEpoch, targetDeviceId, targetTlsSpkiSha256, approverDeviceId, expectedApproverPin);
            return key.VerifyData(msg, sig, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
        }
        catch
        {
            return false;
        }
    }

    private static string UuidV5(string name)
    {
        var nameBytes = Encoding.UTF8.GetBytes(name);
        var input = new byte[SyncKeyNamespaceBytes.Length + nameBytes.Length];
        SyncKeyNamespaceBytes.CopyTo(input, 0);
        nameBytes.CopyTo(input, SyncKeyNamespaceBytes.Length);
        var digest = SHA1.HashData(input);
        Span<byte> uuid = stackalloc byte[16];
        digest.AsSpan(0, 16).CopyTo(uuid);
        uuid[6] = (byte)((uuid[6] & 0x0F) | 0x50);
        uuid[8] = (byte)((uuid[8] & 0x3F) | 0x80);
        var hex = Convert.ToHexStringLower(uuid);
        return $"{hex[..8]}-{hex[8..12]}-{hex[12..16]}-{hex[16..20]}-{hex[20..32]}";
    }

    public static string TextContentHash(string plainText) =>
        Sha256Hex(Encoding.UTF8.GetBytes("text:" + plainText));

    public static string FilesTreeContentHash(IEnumerable<FilesTreeManifestEntry> entries)
    {
        var sorted = entries.OrderBy(e => e.RelativePath, UnsignedUtf8Comparer.Instance).ToArray();
        var sb = new StringBuilder("files-tree-v3\n");
        foreach (var e in sorted)
        {
            if (e.IsDirectory)
                sb.Append("D\t").Append(e.RelativePath).Append("\t\n");
            else
                sb.Append("F\t").Append(e.RelativePath).Append('\t')
                  .Append((e.Sha256Hex ?? string.Empty).ToLowerInvariant()).Append('\n');
        }
        return Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(sb.ToString())));
    }

    public static string ItemKey(string syncKey, ReadOnlySpan<byte> itemKeySecret)
    {
        var normalized = NormalizeUuid(syncKey);
        return Base64Url(HMACSHA256.HashData(itemKeySecret, Encoding.UTF8.GetBytes(normalized)));
    }

    public static string BlobId(ReadOnlySpan<byte> blobIdKey, string plaintextSha256Hex)
    {
        var normalized = plaintextSha256Hex.ToLowerInvariant();
        ValidateLowerHex(normalized, 64, nameof(plaintextSha256Hex));
        return Convert.ToHexStringLower(HMACSHA256.HashData(blobIdKey, Encoding.UTF8.GetBytes($"blob-id:{normalized}")));
    }

    public static byte[] DeterministicChunkNonce(
        ReadOnlySpan<byte> encKey, string blobIdHex, string spaceId, long keyEpoch, int chunkIndex, int chunkCount)
    {
        if (encKey.Length != 32) throw new ArgumentException("enc_key must be 32 bytes", nameof(encKey));
        var normalizedBlob = blobIdHex.ToLowerInvariant();
        ValidateLowerHex(normalizedBlob, 64, nameof(blobIdHex));
        if (chunkIndex < 0 || chunkCount < 1 || chunkIndex >= chunkCount)
            throw new ArgumentOutOfRangeException(nameof(chunkIndex));
        var salt = Convert.FromHexString(normalizedBlob);
        var info = Encoding.UTF8.GetBytes(
            $"purepaste/blob-chunk-nonce/v3:{NormalizeUuid(spaceId)}:{keyEpoch.ToString(CultureInfo.InvariantCulture)}:{normalizedBlob}:{chunkIndex.ToString(CultureInfo.InvariantCulture)}:{chunkCount.ToString(CultureInfo.InvariantCulture)}");
        return HKDF.DeriveKey(HashAlgorithmName.SHA256, encKey.ToArray(), 12, salt, info);
    }

    public static byte[] ItemSnapshotAadBytes(
        string spaceId, long keyEpoch, string itemKey, string entityKind, bool isDeleted, bool isProtected, byte flags)
    {
        if (string.IsNullOrWhiteSpace(itemKey) || FromBase64Url(itemKey).Length != 32)
            throw new ArgumentException("invalid item_key", nameof(itemKey));
        return Aad(
            "purepaste-item-aad-v3", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), keyEpoch,
            itemKey, entityKind, isDeleted ? 1 : 0, isProtected ? 1 : 0, EnvelopeVersion, flags);
    }

    public static byte[] BlobAadBytes(string spaceId, long keyEpoch, string blobId, int chunkIndex, int chunkCount, byte flags)
    {
        var normalizedBlob = blobId.ToLowerInvariant();
        ValidateLowerHex(normalizedBlob, 64, nameof(blobId));
        if (chunkIndex < 0 || chunkCount < 1 || chunkIndex >= chunkCount) throw new ArgumentOutOfRangeException(nameof(chunkIndex));
        return Aad("purepaste-blob-aad-v3", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), keyEpoch, normalizedBlob, chunkIndex, chunkCount, EnvelopeVersion, flags);
    }

    public static byte[] KeyRotateAadBytes(string spaceId, long fromEpoch, long toEpoch, string rotationId, string senderDeviceId, string createdAt, byte flags = 0) => Aad(
        "purepaste-key-rotate-aad-v3", ProtocolVersion, CryptoProfile, NormalizeUuid(spaceId), fromEpoch, toEpoch,
        NormalizeUuid(rotationId), NormalizeUuid(senderDeviceId), Rfc3339Milliseconds.Require(createdAt), EnvelopeVersion, flags);

    public static byte[] PairBootstrapAadBytes(string requestId, string transcriptHashHex)
    {
        ValidateLowerHex(transcriptHashHex, 64, nameof(transcriptHashHex));
        return Encoding.UTF8.GetBytes($"pair:3:{NormalizeUuid(requestId)}:{transcriptHashHex}:bootstrap");
    }

    public static byte[] SealEnvelope(ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> encKey, ReadOnlySpan<byte> aad, byte flags = 0) =>
        SealEnvelope(plaintext, encKey, aad, flags, RandomNumberGenerator.GetBytes(12));

    public static byte[] SealEnvelope(ReadOnlySpan<byte> plaintext, ReadOnlySpan<byte> encKey, ReadOnlySpan<byte> aad, byte flags, ReadOnlySpan<byte> nonce)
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

    public static (byte[] Plaintext, byte Flags) OpenEnvelope(
        ReadOnlySpan<byte> envelope, ReadOnlySpan<byte> encKey, Func<byte, byte[]> aadBuilder, int maxPlaintextBytes = MaxSnapshotPlaintextBytes)
    {
        if (encKey.Length != 32) throw new CryptographicException("invalid key length");
        if (envelope.Length < 30 || envelope[0] != EnvelopeVersion) throw new CryptographicException("invalid envelope");
        var flags = envelope[1];
        if ((flags & ~KnownFlags) != 0) throw new CryptographicException("unknown envelope flags");
        var cipherLength = envelope.Length - 30;
        if (cipherLength > maxPlaintextBytes + 64) throw new CryptographicException("encrypted payload too large");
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
        if (plaintext.Length < 1024 || multiFileZip || IsAlreadyCompressed(fileName)) return (plaintext.ToArray(), (byte)0);
        using var compressor = new Compressor(3);
        var compressed = compressor.Wrap(plaintext).ToArray();
        return compressed.Length < plaintext.Length ? (compressed, ZstdFlag) : (plaintext.ToArray(), (byte)0);
    }

    public static string LanHmacSignature(string method, string rawPathAndQuery, string timestamp, string deviceId, string spaceId, long keyEpoch, ReadOnlySpan<byte> lanAuthKey)
    {
        if (!long.TryParse(timestamp, NumberStyles.None, CultureInfo.InvariantCulture, out _) || timestamp.Length == 0 || (timestamp.Length > 1 && timestamp[0] == '0'))
            throw new FormatException("invalid timestamp");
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

    public static int CompareUnsignedUtf8(string left, string right)
    {
        var a = Encoding.UTF8.GetBytes(left);
        var b = Encoding.UTF8.GetBytes(right);
        return a.AsSpan().SequenceCompareTo(b.AsSpan());
    }

    public static string Sha256Hex(ReadOnlySpan<byte> bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));

    public static string Base64Url(ReadOnlySpan<byte> value) => Convert.ToBase64String(value).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[] FromBase64Url(string value)
    {
        var padded = value.Replace('-', '+').Replace('_', '/');
        padded += (padded.Length % 4) switch { 2 => "==", 3 => "=", 0 => "", _ => throw new FormatException("invalid base64url") };
        return Convert.FromBase64String(padded);
    }

    private static byte[] Aad(params object[] values) => Encoding.UTF8.GetBytes(string.Join('\n', values.Select(static value => value switch
    {
        byte b => b.ToString(CultureInfo.InvariantCulture),
        int i => i.ToString(CultureInfo.InvariantCulture),
        long l => l.ToString(CultureInfo.InvariantCulture),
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

    public static string NormalizeUuid(string value) =>
        Guid.TryParseExact(value, "D", out var guid) ? guid.ToString("D") : throw new FormatException("invalid UUID");

    private static void ValidateLowerHex(string value, int length, string param)
    {
        if (value.Length != length || value.Any(c => !(c is >= '0' and <= '9' or >= 'a' and <= 'f')))
            throw new ArgumentException("invalid lower hex", param);
    }

    private static bool TryDecodeHex(string value, out byte[] bytes)
    {
        try { bytes = Convert.FromHexString(value); return value == value.ToLowerInvariant(); }
        catch { bytes = []; return false; }
    }

    private sealed class UnsignedUtf8Comparer : IComparer<string>
    {
        public static readonly UnsignedUtf8Comparer Instance = new();
        public int Compare(string? x, string? y) => CompareUnsignedUtf8(x ?? string.Empty, y ?? string.Empty);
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
