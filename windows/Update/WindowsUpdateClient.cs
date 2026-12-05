using System.Diagnostics;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;

namespace PurePaste.Update;

public sealed record WindowsUpdateInfo(Version Version, string VersionText, Uri DownloadUri, string Sha256, string Notes, bool Prerelease);
public sealed record UpdateDownloadProgress(long ReceivedBytes, long? TotalBytes)
{
    public double? Percent => TotalBytes > 0 ? ReceivedBytes * 100d / TotalBytes.Value : null;
}

/// <summary>Independent v2 Windows single-file updater. Downloaded executables are opened by ShellExecute for user confirmation.</summary>
public sealed class WindowsUpdateClient
{
    private readonly HttpClient _client = new(new HttpClientHandler { AllowAutoRedirect = true, MaxAutomaticRedirections = 5 }) { Timeout = TimeSpan.FromMinutes(30) };
    private readonly string _downloadDirectory;

    public WindowsUpdateClient(string dataRoot)
    {
        _downloadDirectory = Path.Combine(dataRoot, "updates");
        Directory.CreateDirectory(_downloadDirectory);
    }

    public async Task<WindowsUpdateInfo?> CheckAsync(Uri manifestUri, bool includePrerelease, CancellationToken ct = default)
    {
        if (manifestUri.Scheme != Uri.UriSchemeHttps) throw new ArgumentException("更新清单必须使用 HTTPS。", nameof(manifestUri));
        using var response = await _client.GetAsync(manifestUri, HttpCompletionOption.ResponseHeadersRead, ct);
        RequireHttpsResponse(response);
        response.EnsureSuccessStatusCode();
        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        using var document = await JsonDocument.ParseAsync(stream, cancellationToken: ct);
        var root = document.RootElement;
        if (!root.TryGetProperty("protocol_version", out var protocol) || protocol.GetInt32() != 2) throw new InvalidDataException("更新清单协议版本不是 v2。");
        var entry = root.TryGetProperty("windows", out var windows) ? windows : root;
        var versionText = RequiredText(entry, "version").TrimStart('v', 'V');
        if (!Version.TryParse(versionText, out var version)) throw new InvalidDataException("更新版本号无效。");
        var prerelease = entry.TryGetProperty("prerelease", out var prereleaseValue) && prereleaseValue.GetBoolean();
        if (prerelease && !includePrerelease) return null;
        var current = Assembly.GetEntryAssembly()?.GetName().Version ?? new Version(0, 0);
        if (version <= current) return null;
        var url = entry.TryGetProperty("download_url", out var download) ? download.GetString() : entry.TryGetProperty("url", out var alias) ? alias.GetString() : null;
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps || !uri.AbsolutePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Windows 更新下载地址无效。");
        var hash = RequiredText(entry, "sha256").ToLowerInvariant();
        if (hash.Length != 64 || hash.Any(character => !Uri.IsHexDigit(character))) throw new InvalidDataException("更新 SHA-256 无效。");
        var notes = entry.TryGetProperty("notes_zh_cn", out var notesValue) ? notesValue.GetString() : entry.TryGetProperty("notes", out var fallback) ? fallback.GetString() : string.Empty;
        return new WindowsUpdateInfo(version, versionText, uri, hash, notes ?? string.Empty, prerelease);
    }

    public async Task<string> DownloadAsync(WindowsUpdateInfo update, IProgress<UpdateDownloadProgress>? progress = null, CancellationToken ct = default)
    {
        var target = Path.Combine(_downloadDirectory, $"PurePaste-{Sanitize(update.VersionText)}.exe");
        var temporary = target + ".download";
        try
        {
            using var response = await _client.GetAsync(update.DownloadUri, HttpCompletionOption.ResponseHeadersRead, ct);
            RequireHttpsResponse(response);
            response.EnsureSuccessStatusCode();
            await using var source = await response.Content.ReadAsStreamAsync(ct);
            await using var destination = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None, 128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var buffer = new byte[128 * 1024];
            long received = 0;
            while (true)
            {
                var count = await source.ReadAsync(buffer, ct);
                if (count == 0) break;
                await destination.WriteAsync(buffer.AsMemory(0, count), ct);
                hash.AppendData(buffer, 0, count);
                received += count;
                progress?.Report(new UpdateDownloadProgress(received, response.Content.Headers.ContentLength));
            }
            await destination.FlushAsync(ct);
            var actual = Convert.ToHexStringLower(hash.GetHashAndReset());
            if (!CryptographicOperations.FixedTimeEquals(Convert.FromHexString(actual), Convert.FromHexString(update.Sha256))) throw new InvalidDataException("更新文件 SHA-256 校验失败。");
            File.Move(temporary, target, true);
            return target;
        }
        catch
        {
            try { if (File.Exists(temporary)) File.Delete(temporary); } catch { }
            throw;
        }
    }

    public static void Launch(string executablePath)
    {
        if (!File.Exists(executablePath) || !executablePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new FileNotFoundException("更新程序不存在。", executablePath);
        Process.Start(new ProcessStartInfo(executablePath) { UseShellExecute = true });
    }

    private static string RequiredText(JsonElement value, string name) => value.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(property.GetString()) ? property.GetString()! : throw new InvalidDataException($"更新清单缺少 {name}。");
    private static void RequireHttpsResponse(HttpResponseMessage response) { if (response.RequestMessage?.RequestUri?.Scheme != Uri.UriSchemeHttps) throw new InvalidDataException("更新请求发生了非 HTTPS 重定向。"); }
    private static string Sanitize(string value) => string.Concat(value.Select(character => Path.GetInvalidFileNameChars().Contains(character) ? '_' : character));
}
