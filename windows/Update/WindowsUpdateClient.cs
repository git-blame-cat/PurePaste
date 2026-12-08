using System.Buffers.Binary;
using System.Diagnostics;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace PurePaste.Update;

public enum WindowsUpdatePackageKind { Auto, SelfContained, Installer }

public sealed record WindowsUpdateInfo(
    Version Version,
    string VersionText,
    Uri DownloadUri,
    string Sha256,
    string Notes,
    bool Prerelease,
    WindowsUpdatePackageKind PackageKind);

public sealed record UpdateDownloadProgress(long ReceivedBytes, long? TotalBytes)
{
    public double? Percent => TotalBytes > 0 ? ReceivedBytes * 100d / TotalBytes.Value : null;
}

/// <summary>Windows v3 updater. Installers are handed to the shell; single-file app payloads use an external replacement handoff.</summary>
public sealed class WindowsUpdateClient
{
    private static readonly byte[] DotNetBundleMarker =
    [
        0x8b, 0x12, 0x02, 0xb9, 0x6a, 0x61, 0x20, 0x38,
        0x72, 0x7b, 0x93, 0x02, 0x14, 0xd7, 0xa0, 0x32,
        0x13, 0xf5, 0xb9, 0xe6, 0xef, 0xae, 0x33, 0x18,
        0xee, 0x3b, 0x2d, 0xce, 0x24, 0xb3, 0x6a, 0xae
    ];

    private readonly HttpClient _client = new(new HttpClientHandler { AllowAutoRedirect = true, MaxAutomaticRedirections = 5 }) { Timeout = TimeSpan.FromMinutes(30) };
    private readonly string _downloadDirectory;

    public WindowsUpdateClient(string dataRoot)
    {
        _downloadDirectory = Path.Combine(dataRoot, "updates");
        Directory.CreateDirectory(_downloadDirectory);
    }

    /// <summary>识别当前运行的是安装器全局部署版（存在 .installed 标记）还是便携独立单文件版。</summary>
    public static bool IsInstalledDeployment()
    {
        var exe = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(exe)) return false;
        var dir = Path.GetDirectoryName(exe);
        return !string.IsNullOrWhiteSpace(dir) && File.Exists(Path.Combine(dir, ".installed"));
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
        if (!root.TryGetProperty("protocol_version", out var protocol) || protocol.GetInt32() != 3) throw new InvalidDataException("更新清单协议版本不是 v3。");
        var entry = root.TryGetProperty("windows", out var windows) ? windows : root;
        var versionText = RequiredText(entry, "version").Trim().TrimStart('v', 'V');
        var prerelease = entry.TryGetProperty("prerelease", out var prereleaseValue) && prereleaseValue.ValueKind == JsonValueKind.True;
        var candidate = ParsedVersion.Parse(versionText, prerelease);
        if (candidate.IsPrerelease && !includePrerelease) return null;
        if (candidate.CompareTo(CurrentVersion()) <= 0) return null;

        // 按当前部署形态（安装版 / 便携单文件版）从 variants 自动分流匹配更新资产
        var assetEntry = entry;
        if (entry.TryGetProperty("variants", out var variants) && variants.ValueKind == JsonValueKind.Object)
        {
            var variantKey = IsInstalledDeployment() ? "installer" : "portable";
            if (variants.TryGetProperty(variantKey, out var selected) && selected.ValueKind == JsonValueKind.Object)
                assetEntry = selected;
        }

        var url = assetEntry.TryGetProperty("download_url", out var download) ? download.GetString() : assetEntry.TryGetProperty("url", out var alias) ? alias.GetString() : null;
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps || !uri.AbsolutePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("Windows 更新下载地址无效。");
        var hash = RequiredText(assetEntry, "sha256").ToLowerInvariant();
        if (hash.Length != 64 || hash.Any(character => !Uri.IsHexDigit(character))) throw new InvalidDataException("更新 SHA-256 无效。");
        var notes = entry.TryGetProperty("notes_zh_cn", out var notesValue) ? notesValue.GetString() : entry.TryGetProperty("notes", out var fallback) ? fallback.GetString() : string.Empty;
        var packageKind = ParsePackageKind(assetEntry);
        return new WindowsUpdateInfo(candidate.Version, versionText, uri, hash, notes ?? string.Empty, candidate.IsPrerelease, packageKind);
    }

    private string CacheFileName(WindowsUpdateInfo update)
    {
        var suffix = update.PackageKind == WindowsUpdatePackageKind.Installer ? "setup" : "portable";
        return $"PurePaste-{Sanitize(update.VersionText)}-{suffix}.exe";
    }

    public string? TryGetVerifiedCachedPackage(WindowsUpdateInfo update)
    {
        var target = Path.Combine(_downloadDirectory, CacheFileName(update));
        if (!File.Exists(target)) return null;
        try
        {
            using var stream = new FileStream(target, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024, FileOptions.SequentialScan);
            var actual = SHA256.HashData(stream);
            if (CryptographicOperations.FixedTimeEquals(actual, Convert.FromHexString(update.Sha256)))
                return target;
        }
        catch { }
        try { File.Delete(target); } catch { }
        return null;
    }

    public void CleanupOldPackages(string? keepVersion)
    {
        var keepPrefix = string.IsNullOrWhiteSpace(keepVersion) ? null : $"PurePaste-{Sanitize(keepVersion)}";
        try
        {
            foreach (var file in Directory.EnumerateFiles(_downloadDirectory, "PurePaste-*.exe"))
            {
                if (keepPrefix is not null && Path.GetFileName(file).StartsWith(keepPrefix, StringComparison.OrdinalIgnoreCase))
                    continue;
                try { File.Delete(file); } catch { }
            }
        }
        catch { }
    }

    public async Task<string> DownloadAsync(WindowsUpdateInfo update, IProgress<UpdateDownloadProgress>? progress = null, CancellationToken ct = default)
    {
        if (TryGetVerifiedCachedPackage(update) is { } cached)
            return cached;
        var target = Path.Combine(_downloadDirectory, CacheFileName(update));
        var temporary = target + ".download";
        try
        {
            using (var response = await _client.GetAsync(update.DownloadUri, HttpCompletionOption.ResponseHeadersRead, ct))
            {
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
                var actual = hash.GetHashAndReset();
                if (!CryptographicOperations.FixedTimeEquals(actual, Convert.FromHexString(update.Sha256))) throw new InvalidDataException("更新文件 SHA-256 校验失败。");
            }

            File.Move(temporary, target, true);
            CleanupOldPackages(update.VersionText);
            return target;
        }
        catch
        {
            try { if (File.Exists(temporary)) File.Delete(temporary); } catch { }
            throw;
        }
    }

    /// <returns>自包含主程序已启动替换交接、调用方应有序退出时返回 true；安装器已打开时返回 false。</returns>
    public bool Launch(WindowsUpdateInfo update, string executablePath)
    {
        if (!File.Exists(executablePath) || !executablePath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new FileNotFoundException("更新程序不存在。", executablePath);
        var kind = update.PackageKind == WindowsUpdatePackageKind.Auto
            ? IsDotNetSingleFileBundle(executablePath) ? WindowsUpdatePackageKind.SelfContained : WindowsUpdatePackageKind.Installer
            : update.PackageKind;
        if (kind == WindowsUpdatePackageKind.Installer)
        {
            Process.Start(new ProcessStartInfo(executablePath)
            {
                Arguments = "/SILENT /CLOSEAPPLICATIONS",
                UseShellExecute = true
            });
            return true;
        }

        StartReplacementHandoff(executablePath);
        return true;
    }

    private void StartReplacementHandoff(string packagePath)
    {
        var currentPath = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(currentPath) || !currentPath.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("当前可执行文件路径不可用于更新交接。");
        currentPath = Path.GetFullPath(currentPath);
        packagePath = Path.GetFullPath(packagePath);
        if (string.Equals(currentPath, packagePath, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("更新包不能覆盖正在运行的下载文件。");

        var handoffPath = Path.Combine(_downloadDirectory, $"handoff-{Guid.NewGuid():N}.ps1");
        var backupPath = currentPath + ".previous";
        var logPath = Path.Combine(_downloadDirectory, "handoff-error.log");
        File.WriteAllText(handoffPath, ReplacementScript, new UTF8Encoding(false));

        string[] args =
        [
            "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", handoffPath,
            Environment.ProcessId.ToString(), currentPath, packagePath, backupPath, logPath
        ];

        var needsElevation = !CanWriteBeside(currentPath);
        ProcessStartInfo start;
        if (needsElevation)
        {
            // .NET 禁止 UseShellExecute=true 与 ArgumentList 混用，提权场景必须使用转义后的 Arguments 字符串
            start = new ProcessStartInfo("powershell.exe")
            {
                UseShellExecute = true,
                Verb = "runas",
                WindowStyle = ProcessWindowStyle.Hidden,
                Arguments = string.Join(' ', args.Select(QuoteWin32Arg))
            };
        }
        else
        {
            start = new ProcessStartInfo("powershell.exe")
            {
                UseShellExecute = false,
                CreateNoWindow = true
            };
            foreach (var arg in args) start.ArgumentList.Add(arg);
        }
        _ = Process.Start(start) ?? throw new InvalidOperationException("无法启动更新替换交接进程。");
    }

    private static string QuoteWin32Arg(string arg)
    {
        if (arg.Length > 0 && !arg.Any(c => char.IsWhiteSpace(c) || c == '"')) return arg;
        var sb = new StringBuilder(arg.Length + 4);
        sb.Append('"');
        var backslashes = 0;
        foreach (var ch in arg)
        {
            if (ch == '\\')
            {
                backslashes++;
            }
            else if (ch == '"')
            {
                sb.Append('\\', backslashes * 2 + 1).Append('"');
                backslashes = 0;
            }
            else
            {
                if (backslashes > 0) { sb.Append('\\', backslashes); backslashes = 0; }
                sb.Append(ch);
            }
        }
        if (backslashes > 0) sb.Append('\\', backslashes * 2);
        sb.Append('"');
        return sb.ToString();
    }

    private static bool CanWriteBeside(string currentPath)
    {
        var directory = Path.GetDirectoryName(currentPath) ?? throw new InvalidOperationException("当前可执行文件目录无效。");
        var probe = Path.Combine(directory, $".purepaste-update-{Guid.NewGuid():N}.tmp");
        try { using (File.Create(probe, 1, FileOptions.DeleteOnClose)) { } return true; }
        catch (UnauthorizedAccessException) { return false; }
        catch (IOException) { return false; }
    }

    private static bool IsDotNetSingleFileBundle(string path)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024, FileOptions.SequentialScan);
        var buffer = new byte[128 * 1024 + DotNetBundleMarker.Length - 1];
        var carry = 0;
        long consumed = 0;
        while (true)
        {
            var read = stream.Read(buffer, carry, buffer.Length - carry);
            if (read == 0) return false;
            var available = carry + read;
            var markerIndex = buffer.AsSpan(0, available).IndexOf(DotNetBundleMarker);
            if (markerIndex >= 0)
            {
                var markerOffset = consumed - carry + markerIndex;
                if (markerOffset < sizeof(long)) return false;
                stream.Position = markerOffset - sizeof(long);
                Span<byte> offsetBytes = stackalloc byte[sizeof(long)];
                stream.ReadExactly(offsetBytes);
                var bundleHeaderOffset = BinaryPrimitives.ReadInt64LittleEndian(offsetBytes);
                return bundleHeaderOffset > 0 && bundleHeaderOffset < stream.Length;
            }
            consumed += read;
            carry = Math.Min(DotNetBundleMarker.Length - 1, available);
            buffer.AsSpan(available - carry, carry).CopyTo(buffer);
        }
    }

    private static ParsedVersion CurrentVersion()
    {
        var assembly = Assembly.GetEntryAssembly();
        var informational = assembly?.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        if (!string.IsNullOrWhiteSpace(informational))
        {
            try { return ParsedVersion.Parse(informational, false); }
            catch (InvalidDataException) { }
        }
        return ParsedVersion.FromVersion(assembly?.GetName().Version ?? new Version(0, 0));
    }

    private static WindowsUpdatePackageKind ParsePackageKind(JsonElement entry)
    {
        var value = entry.TryGetProperty("package_type", out var package) && package.ValueKind == JsonValueKind.String ? package.GetString() : null;
        return value?.ToLowerInvariant() switch
        {
            null or "" or "auto" => WindowsUpdatePackageKind.Auto,
            "self_contained" or "self-contained" or "single_file" or "single-file" => WindowsUpdatePackageKind.SelfContained,
            "installer" => WindowsUpdatePackageKind.Installer,
            _ => throw new InvalidDataException("Windows 更新 package_type 无效。")
        };
    }

    private static string RequiredText(JsonElement value, string name) => value.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(property.GetString()) ? property.GetString()! : throw new InvalidDataException($"更新清单缺少 {name}。");
    private static void RequireHttpsResponse(HttpResponseMessage response) { if (response.RequestMessage?.RequestUri?.Scheme != Uri.UriSchemeHttps) throw new InvalidDataException("更新请求发生了非 HTTPS 重定向。"); }
    private static string Sanitize(string value) => string.Concat(value.Select(character => Path.GetInvalidFileNameChars().Contains(character) ? '_' : character));

    private readonly record struct ParsedVersion(int Major, int Minor, int Build, int Revision, string? PreRelease) : IComparable<ParsedVersion>
    {
        public Version Version => new(Major, Minor, Build, Revision);
        public bool IsPrerelease => PreRelease is not null;

        public static ParsedVersion Parse(string value, bool prereleaseHint)
        {
            var withoutMetadata = value.Trim().TrimStart('v', 'V').Split('+', 2)[0];
            var parts = withoutMetadata.Split('-', 2);
            var core = parts[0].Split('.');
            if (core.Length is < 2 or > 4 || core.Any(part => !int.TryParse(part, out var number) || number < 0)) throw new InvalidDataException("更新版本号无效。");
            var numbers = core.Select(int.Parse).Concat(Enumerable.Repeat(0, 4)).Take(4).ToArray();
            var prerelease = parts.Length == 2 ? parts[1] : prereleaseHint ? "0" : null;
            if (prerelease is { Length: 0 } || prerelease?.Any(character => !(char.IsAsciiLetterOrDigit(character) || character is '.' or '-')) == true) throw new InvalidDataException("更新预发布版本号无效。");
            return new ParsedVersion(numbers[0], numbers[1], numbers[2], numbers[3], prerelease);
        }

        public static ParsedVersion FromVersion(Version value) => new(value.Major, value.Minor, Math.Max(0, value.Build), Math.Max(0, value.Revision), null);

        public int CompareTo(ParsedVersion other)
        {
            var core = Version.CompareTo(other.Version);
            if (core != 0) return core;
            if (PreRelease is null) return other.PreRelease is null ? 0 : 1;
            if (other.PreRelease is null) return -1;
            var left = PreRelease.Split('.');
            var right = other.PreRelease.Split('.');
            for (var index = 0; index < Math.Max(left.Length, right.Length); index++)
            {
                if (index == left.Length) return -1;
                if (index == right.Length) return 1;
                var leftNumber = int.TryParse(left[index], out var leftValue);
                var rightNumber = int.TryParse(right[index], out var rightValue);
                var compared = leftNumber && rightNumber ? leftValue.CompareTo(rightValue)
                    : leftNumber ? -1
                    : rightNumber ? 1
                    : string.CompareOrdinal(left[index], right[index]);
                if (compared != 0) return compared;
            }
            return 0;
        }
    }

    private const string ReplacementScript = """
param(
    [int]$CurrentProcessId,
    [string]$CurrentPath,
    [string]$PackagePath,
    [string]$BackupPath,
    [string]$LogPath
)
$ErrorActionPreference = 'Stop'
$stagedPath = "$CurrentPath.update-new"
$replacementCompleted = $false
try {
    Wait-Process -Id $CurrentProcessId -ErrorAction SilentlyContinue
    Copy-Item -LiteralPath $PackagePath -Destination $stagedPath -Force
    if (Test-Path -LiteralPath $BackupPath) { Remove-Item -LiteralPath $BackupPath -Force }
    if (Test-Path -LiteralPath $CurrentPath) {
        try {
            [System.IO.File]::Replace($stagedPath, $CurrentPath, $BackupPath, $true)
        } catch {
            Copy-Item -LiteralPath $CurrentPath -Destination $BackupPath -Force
            Remove-Item -LiteralPath $CurrentPath -Force
            [System.IO.File]::Move($stagedPath, $CurrentPath)
        }
    } else {
        [System.IO.File]::Move($stagedPath, $CurrentPath)
    }
    $replacementCompleted = $true
    Start-Process -FilePath $CurrentPath
    Remove-Item -LiteralPath $PackagePath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
} catch {
    Remove-Item -LiteralPath $stagedPath -Force -ErrorAction SilentlyContinue
    if ($replacementCompleted -and (Test-Path -LiteralPath $BackupPath)) {
        Copy-Item -LiteralPath $BackupPath -Destination $CurrentPath -Force
    } elseif (-not (Test-Path -LiteralPath $CurrentPath) -and (Test-Path -LiteralPath $BackupPath)) {
        Copy-Item -LiteralPath $BackupPath -Destination $CurrentPath -Force
    }
    Add-Content -LiteralPath $LogPath -Value "$(Get-Date -Format o) $($_.Exception.Message)"
    if (Test-Path -LiteralPath $CurrentPath) { Start-Process -FilePath $CurrentPath }
    exit 1
}
""";
}
