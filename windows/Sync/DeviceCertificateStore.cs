using System.Net.Http;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using PurePaste.Crypto;

namespace PurePaste.Sync;

public sealed class DeviceCertificateStore
{
    private readonly DpapiSecretVault _vault;
    private readonly string _deviceId;

    public DeviceCertificateStore(DpapiSecretVault vault, string deviceId)
    {
        _vault = vault;
        _deviceId = deviceId;
    }

    public X509Certificate2 LoadOrCreate()
    {
        // Windows Schannel 不支持对 EphemeralKeySet 私钥执行 mTLS（客户端与服务端均会报 SEC_E_NO_CREDENTIALS / platform does not support ephemeral keys），
        // 必须使用 UserKeySet（非 PersistKeySet，随证书 Dispose 自动清理 CNG 临时容器）。
        var existing = _vault.TryGetDeviceSecret(_deviceId, "tls_pfx");
        if (existing is not null)
        {
            try
            {
                return X509CertificateLoader.LoadPkcs12(existing, string.Empty, X509KeyStorageFlags.UserKeySet);
            }
            catch (CryptographicException)
            {
                _vault.DeleteDeviceSecret(_deviceId, "tls_pfx");
            }
        }

        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest($"CN=PurePaste-{_deviceId}", key, HashAlgorithmName.SHA256);
        request.CertificateExtensions.Add(new X509BasicConstraintsExtension(false, false, 0, true));
        request.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature | X509KeyUsageFlags.KeyEncipherment, true));
        request.CertificateExtensions.Add(new X509SubjectKeyIdentifierExtension(request.PublicKey, false));
        using var certificate = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddYears(10));
        var pfx = certificate.Export(X509ContentType.Pkcs12, string.Empty);
        _vault.PutDeviceSecret(_deviceId, "tls_pfx", pfx);
        return X509CertificateLoader.LoadPkcs12(pfx, string.Empty, X509KeyStorageFlags.UserKeySet);
    }

    public static string SpkiPin(X509Certificate2 certificate)
    {
        using var key = RequireP256(certificate);
        return SyncCrypto.Base64Url(SHA256.HashData(key.ExportSubjectPublicKeyInfo()));
    }

    public static bool IsCanonicalPin(string value, out byte[] digest)
    {
        digest = [];
        if (string.IsNullOrEmpty(value) || value.Contains('=') || value.Any(c => !(char.IsAsciiLetterOrDigit(c) || c is '-' or '_')))
            return false;
        try
        {
            digest = SyncCrypto.FromBase64Url(value);
            return digest.Length == 32 && SyncCrypto.Base64Url(digest) == value;
        }
        catch { return false; }
    }

    public static bool FixedPin(X509Certificate certificate, string expectedPin)
    {
        if (!IsCanonicalPin(expectedPin, out var expected)) return false;
        byte[] actual;
        try
        {
            if (certificate is X509Certificate2 certificate2)
            {
                actual = SyncCrypto.FromBase64Url(SpkiPin(certificate2));
            }
            else
            {
                using var copy = new X509Certificate2(certificate);
                actual = SyncCrypto.FromBase64Url(SpkiPin(copy));
            }
        }
        catch { return false; }
        return CryptographicOperations.FixedTimeEquals(actual, expected);
    }

    public static bool FixedPinText(string left, string right) =>
        IsCanonicalPin(left, out var leftBytes)
        && IsCanonicalPin(right, out var rightBytes)
        && CryptographicOperations.FixedTimeEquals(leftBytes, rightBytes);

    public static void RequirePin(string value, string parameterName)
    {
        if (!IsCanonicalPin(value, out _))
            throw new ArgumentException("invalid_spki_pin", parameterName);
    }

    public static void RequireP256Certificate(X509Certificate2 certificate)
    {
        using var _ = RequireP256(certificate);
    }

    /// <summary>统一构造 LAN 出站 mTLS 客户端参数，所有正式连接与附近设备探测必须复用同一客户端证书选择逻辑。</summary>
    public static SslClientAuthenticationOptions CreateLanClientSslOptions(
        X509Certificate2 localCertificate,
        RemoteCertificateValidationCallback remoteValidation,
        string? targetHost = null)
    {
        return new SslClientAuthenticationOptions
        {
            TargetHost = targetHost,
            ClientCertificates = new X509CertificateCollection { localCertificate },
            // 显式返回本机自签 P-256 证书，确保对端（Android/macOS）发送空 CA 列表时仍稳定提交客户端证书
            LocalCertificateSelectionCallback = (_, _, _, _, _) => localCertificate,
            RemoteCertificateValidationCallback = remoteValidation,
            EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
            CertificateRevocationCheckMode = X509RevocationMode.NoCheck
        };
    }

    /// <summary>附近设备首次探测对端 SPKI：携带本机客户端证书完成 mTLS 握手（后续配对再固定该指纹并核对 SAS）。</summary>
    public static async Task<string> ProbeRemoteSpkiAsync(
        X509Certificate2 localCertificate, string host, int port, CancellationToken ct = default)
    {
        using var tcp = new TcpClient();
        await tcp.ConnectAsync(host, port, ct);
        X509Certificate2? remote = null;
        using var tls = new SslStream(tcp.GetStream(), false);
        await tls.AuthenticateAsClientAsync(
            CreateLanClientSslOptions(localCertificate, (_, certificate, _, _) =>
            {
                if (certificate is not null) remote = new X509Certificate2(certificate);
                return true;
            }, targetHost: host),
            ct);

        using (remote)
        {
            if (remote is null) throw new AuthenticationException("目标设备未提供证书。");
            return SpkiPin(remote);
        }
    }

    public static SocketsHttpHandler CreatePinnedHandler(X509Certificate2 localCertificate, string expectedPin)
    {
        return new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            // LAN 自签叶证书按配对时固定的 SPKI 建立信任；主机名/公共 CA 链不参与该专用信任模型
            SslOptions = CreateLanClientSslOptions(localCertificate, (_, cert, _, _) => cert is not null && FixedPin(cert, expectedPin))
        };
    }

    private static ECDsa RequireP256(X509Certificate2 certificate)
    {
        var key = certificate.GetECDsaPublicKey() ?? throw new CryptographicException("device_certificate_not_p256");
        try
        {
            var parameters = key.ExportParameters(false);
            if (key.KeySize != 256 || parameters.Curve.Oid.Value != "1.2.840.10045.3.1.7")
                throw new CryptographicException("device_certificate_not_p256");
            return key;
        }
        catch
        {
            key.Dispose();
            throw;
        }
    }
}
