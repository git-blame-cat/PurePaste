using System.Buffers.Binary;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Clipboard;

public sealed partial class ClipboardCaptureService : IAsyncDisposable
{
    public const string OriginFormat = "PurePasteOrigin";

    private sealed record ExtractedClipboard(
        string Kind,
        string? SubKind,
        string? TextContent,
        string? RichContent,
        string[]? FilePaths,
        BitmapSource? Image,
        bool SystemSensitive,
        string? SourcePath,
        ClipboardPolicy Policy);

    private readonly string _deviceId;
    private volatile string _deviceName;
    private readonly string _dataRoot;
    private readonly string _contentRoot;
    private readonly string _iconRoot;
    private readonly ClipboardLoopGuard _guard;
    private readonly Func<ClipboardItemDraft, Task> _onCapture;
    private readonly Func<string, ClipboardItemDraft, Task>? _onUpgradeDraft;
    private readonly Func<string, string, Task>? _onDraftFailed;
    private readonly DiskQuotaLeaseManager? _quota;
    private readonly Thread _thread;
    private readonly ManualResetEventSlim _dispatcherReady = new();
    private Dispatcher? _dispatcher;
    private volatile ClipboardPolicy _policy;
    private int _disposed;

    public ClipboardCaptureService(
        string deviceId,
        string deviceName,
        string dataRoot,
        ClipboardPolicy policy,
        ClipboardLoopGuard guard,
        Func<ClipboardItemDraft, Task> onCapture,
        Func<string, ClipboardItemDraft, Task>? onUpgradeDraft = null,
        DiskQuotaLeaseManager? quota = null,
        Func<string, string, Task>? onDraftFailed = null)
    {
        _deviceId = deviceId;
        _deviceName = deviceName;
        _dataRoot = dataRoot;
        _policy = policy;
        _guard = guard;
        _onCapture = onCapture;
        _onUpgradeDraft = onUpgradeDraft;
        _onDraftFailed = onDraftFailed;
        _quota = quota;
        _contentRoot = Path.Combine(dataRoot, "content");
        _iconRoot = Path.Combine(dataRoot, "app-icons");
        Directory.CreateDirectory(_contentRoot);
        Directory.CreateDirectory(_iconRoot);

        _thread = new Thread(Run) { IsBackground = true, Name = "PurePaste Clipboard STA" };
        _thread.SetApartmentState(ApartmentState.STA);
        _thread.Start();
        _dispatcherReady.Wait();
    }

    public void UpdatePolicy(ClipboardPolicy value) => _policy = value;

    public void UpdateDeviceName(string deviceName)
    {
        if (!string.IsNullOrWhiteSpace(deviceName)) _deviceName = deviceName.Trim();
    }

    public void NotifyClipboardChanged(uint sequence)
    {
        if (Volatile.Read(ref _disposed) != 0 || _guard.IsOwnSequence(sequence)) return;
        var source = Win32Native.TryGetForegroundProcessPath();
        _ = InvokeOnStaAsync(async () =>
        {
            try
            {
                var extracted = await ExtractWithRetryAsync(sequence, source);
                if (extracted is not null)
                    _ = Task.Run(() => ProcessExtractedAsync(extracted));
            }
            catch { }
        });
    }

    public Task WriteTextAsync(string text, string attributionId, CancellationToken cancellationToken = default, bool isSensitive = false) =>
        WriteDataObjectAsync(data => { data.SetText(text); return (text, null, null, null); }, isSensitive, cancellationToken);

    public Task WriteImageAsync(
        byte[] rawBytes,
        CancellationToken cancellationToken = default,
        bool isSensitive = false,
        bool registerInbound = false) =>
        WriteDataObjectAsync(data =>
        {
            using var ms = new MemoryStream(rawBytes, writable: false);
            var decoded = BitmapFrame.Create(ms, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
            // 在剪贴板 STA 线程内直接完成解码并脱离原解码器转为纯像素 Bgr32，彻底避免跨线程访问 JpegBitmapDecoder 崩溃
            var opaque = FlattenToOpaqueBgr32(decoded);
            if (registerInbound) _guard.RegisterAttributed(null, opaque);
            var encodedPng = IsPngHeader(rawBytes) ? rawBytes : EncodePng(opaque);
            // 1. 写入标准无损 PNG 流（Antigravity / Electron / Chromium / Office / 微信优先直读，彻底解决 Invalid Media）
            data.SetData("PNG", new MemoryStream(encodedPng, writable: false), autoConvert: false);
            // 2. 同时写入白底合成的规范 Bgr32 位图/DIB，兼容画图等传统 Win32 软件并消除 32bpp Alpha 异常
            data.SetImage(opaque);
            return (null, opaque, null, null);
        }, isSensitive, cancellationToken);

    public Task WriteFilesAsync(string[] files, CancellationToken cancellationToken = default, string? contentHash = null) =>
        WriteDataObjectAsync(data =>
        {
            data.SetData(DataFormats.FileDrop, files);
            // 显式附带 Preferred DropEffect = DROPEFFECT_COPY (1)，兼容严格校验拖放效果的 Electron / 办公软件
            data.SetData("Preferred DropEffect", new MemoryStream([1, 0, 0, 0], writable: false), autoConvert: false);
            return (null, null, contentHash, BuildFilesSignature(files));
        }, false, cancellationToken);

    public Task WriteRichTextAsync(
        string plainText, string richContent, string subKind, CancellationToken cancellationToken = default, bool isSensitive = false) =>
        WriteDataObjectAsync(data =>
        {
            data.SetText(plainText);
            if (subKind == "html")
            {
                var cfHtmlBytes = Encoding.UTF8.GetBytes(WrapCfHtml(richContent));
                data.SetData(DataFormats.Html, new MemoryStream(cfHtmlBytes, writable: false), autoConvert: false);
            }
            else
            {
                data.SetData(DataFormats.Rtf, richContent);
            }
            return (plainText, null, null, null);
        }, isSensitive, cancellationToken);

    private Task WriteDataObjectAsync(
        Func<DataObject, (string? Text, BitmapSource? Image, string? FilesHash, string? FilesSignature)> populate,
        bool isSensitive,
        CancellationToken cancellationToken) =>
        WriteDataAsync(() =>
        {
            var data = new DataObject();
            var result = populate(data);
            data.SetData(OriginFormat, _guard.NewMarker());
            if (isSensitive) AttachSensitiveMarkers(data);
            System.Windows.Clipboard.SetDataObject(data, true);
            return result;
        }, cancellationToken);

    private static void AttachSensitiveMarkers(DataObject data)
    {
        data.SetData("ExcludeClipboardContentFromMonitorProcessing", new MemoryStream([1, 0, 0, 0]));
        data.SetData("CanIncludeInClipboardHistory", new MemoryStream([0, 0, 0, 0]));
    }

    private static string BuildFilesSignature(IEnumerable<string> paths) =>
        string.Join("\n", paths.Select(p => Path.GetFullPath(p)).OrderBy(p => p, StringComparer.OrdinalIgnoreCase));

    private Task WriteDataAsync(Func<(string? Text, BitmapSource? Image, string? FilesHash, string? FilesSignature)> write, CancellationToken cancellationToken) => InvokeOnStaAsync(async () =>
    {
        var delays = new[] { 0, 15, 35, 75 };
        for (var attempt = 0; attempt < delays.Length; attempt++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (delays[attempt] > 0) await Task.Delay(delays[attempt], cancellationToken);
            var token = _guard.BeginWrite(Win32Native.GetClipboardSequenceNumber());
            try
            {
                var (text, image, filesHash, filesSignature) = write();
                _guard.CommitWrite(token, Win32Native.GetClipboardSequenceNumber(), text, image, filesHash, filesSignature);
                return;
            }
            catch (COMException) when (attempt + 1 < delays.Length) { _guard.RollbackWrite(token); }
            catch (ExternalException) when (attempt + 1 < delays.Length) { _guard.RollbackWrite(token); }
            catch { _guard.RollbackWrite(token); throw; }
        }
    });

    public void RegisterInboundCandidate(string? text, BitmapSource? image) =>
        _guard.RegisterAttributed(text, image);

    private void Run()
    {
        _dispatcher = Dispatcher.CurrentDispatcher;
        _dispatcherReady.Set();
        Dispatcher.Run();
    }

    private Task InvokeOnStaAsync(Func<Task> operation)
    {
        if (Volatile.Read(ref _disposed) != 0)
            return Task.FromException(new ObjectDisposedException(nameof(ClipboardCaptureService)));
        var dispatcher = _dispatcher ?? throw new InvalidOperationException("clipboard_dispatcher_unavailable");
        return dispatcher.InvokeAsync(operation, DispatcherPriority.Normal).Task.Unwrap();
    }

    private async Task<ExtractedClipboard?> ExtractWithRetryAsync(uint sequence, string? sourcePath)
    {
        if (_guard.IsOwnSequence(sequence)) return null;
        var delays = new[] { 0, 15, 35, 75 };
        for (var attempt = 0; attempt < delays.Length; attempt++)
        {
            if (Volatile.Read(ref _disposed) != 0) return null;
            if (delays[attempt] > 0) await Task.Delay(delays[attempt]);
            try
            {
                var data = System.Windows.Clipboard.GetDataObject();
                if (data is null) return null;
                if (data.GetDataPresent(OriginFormat, false)
                    && ClipboardLoopGuard.IsValidMarker(data.GetData(OriginFormat, false)))
                    return null;
                return ExtractOnSta(data, sourcePath);
            }
            catch (COMException) when (attempt + 1 < delays.Length) { }
            catch (ExternalException) when (attempt + 1 < delays.Length) { }
        }
        return null;
    }

    private ExtractedClipboard? ExtractOnSta(IDataObject data, string? sourcePath)
    {
        var policy = _policy;
        var systemSensitive = HasSensitiveMarker(data);
        if ((policy.IgnorePasswordManagers && SensitiveContentClassifier.IsPasswordManager(sourcePath))
            || (policy.IgnoredApplications?.Any(value =>
                string.Equals(value, sourcePath, StringComparison.OrdinalIgnoreCase)
                || string.Equals(value, Path.GetFileName(sourcePath), StringComparison.OrdinalIgnoreCase)) == true)
            || (policy.IgnoreSystemSensitiveMarkers && systemSensitive))
            return null;

        foreach (var format in policy.CaptureOrder ?? ["文件", "图片", "HTML", "RTF", "纯文本"])
        {
            if (format == "文件" && policy.CaptureFiles
                && data.GetDataPresent(DataFormats.FileDrop, true)
                && data.GetData(DataFormats.FileDrop, true) is string[] paths && paths.Length > 0)
                return new ExtractedClipboard("files", null, null, null, paths, null, systemSensitive, sourcePath, policy);

            if (format == "图片" && policy.CaptureImage)
            {
                var image = TryExtractImageFromDataObject(data);
                if (image is not null)
                {
                    if (image.CanFreeze && !image.IsFrozen) image.Freeze();
                    return new ExtractedClipboard("image", null, null, null, null, image, systemSensitive, sourcePath, policy);
                }
            }

            if (format == "HTML" && policy.CaptureHtml && data.GetDataPresent(DataFormats.Html, true))
            {
                var rawHtml = ReadCfHtmlString(data);
                var rich = UnwrapCfHtml(rawHtml);
                var plain = PlainText(data, StripMarkup(rich));
                if (string.IsNullOrWhiteSpace(plain)) continue;
                return new ExtractedClipboard("text", "html", plain, rich, null, null, systemSensitive, sourcePath, policy);
            }

            if (format == "RTF" && policy.CaptureRtf && data.GetDataPresent(DataFormats.Rtf, true))
            {
                var rich = Convert.ToString(data.GetData(DataFormats.Rtf, true)) ?? string.Empty;
                var plain = PlainText(data, StripRtf(rich));
                if (string.IsNullOrWhiteSpace(plain)) continue;
                return new ExtractedClipboard("text", "rtf", plain, rich, null, null, systemSensitive, sourcePath, policy);
            }

            if (format == "纯文本" && policy.CaptureText
                && (data.GetDataPresent(DataFormats.UnicodeText, true) || data.GetDataPresent(DataFormats.Text, true)))
            {
                var text = Convert.ToString(data.GetData(DataFormats.UnicodeText, true) ?? data.GetData(DataFormats.Text, true)) ?? string.Empty;
                if (string.IsNullOrWhiteSpace(text)) return null;
                var subKind = SensitiveContentClassifier.ClassifyTextSubKind(text);
                return new ExtractedClipboard("text", subKind, text, null, null, null, systemSensitive, sourcePath, policy);
            }
        }
        return null;
    }

    private async Task ProcessExtractedAsync(ExtractedClipboard item)
    {
        try
        {
            if (Volatile.Read(ref _disposed) != 0) return;

            var capturedAt = DateTimeOffset.UtcNow;
            var policy = item.Policy;
            var id = Uuid7.NewString();
            var revision = Uuid7.NewString();
            var now = Rfc3339Milliseconds.Now();
            var sourceAppId = NormalizeWindowsSourceAppId(item.SourcePath);
            var sourceAppName = string.IsNullOrWhiteSpace(item.SourcePath) ? null : Path.GetFileNameWithoutExtension(item.SourcePath);
            var (iconPath, iconHash, accentStart, accentEnd) = AppIconAccentExtractor.ExtractIconAndAccent(item.SourcePath, _iconRoot);

            if (item.Kind == "text")
            {
                var content = item.TextContent!;
                var utf8 = Encoding.UTF8.GetBytes(content);
                if (policy.TextLimitMb > 0 && utf8.LongLength > policy.TextLimitMb * 1024L * 1024L) return;
                if (_guard.IsAttributedDuplicate(content, null, capturedAt)) return;

                var sensitive = item.SystemSensitive || SensitiveContentClassifier.IsSensitiveText(content);
                if (sensitive && policy.IgnoreSystemSensitiveMarkers) return;

                var contentHash = SyncCrypto.TextContentHash(content);
                var syncKey = SyncCrypto.SyncKeyV5("text", contentHash);
                var draft = new ClipboardItemDraft(
                    "text", item.SubKind, content, item.RichContent, contentHash,
                    null, null, Summarize(content), content, null, utf8.LongLength, null, null,
                    sourceAppId, sourceAppName, iconPath, iconHash, null, false,
                    _deviceId, _deviceName, sensitive, revision, id, syncKey, now,
                    SourceAccentStart: accentStart, SourceAccentEnd: accentEnd);
                await _onCapture(draft);
                return;
            }

            if (item.Kind == "image")
            {
                var image = item.Image!;
                if (_guard.IsAttributedDuplicate(null, image, capturedAt)) return;

                var png = EncodePng(image);
                if (policy.ImageLimitMb > 0 && png.LongLength > policy.ImageLimitMb * 1024L * 1024L) return;

                var contentHash = SyncCrypto.Sha256Hex(png);
                var syncKey = SyncCrypto.SyncKeyV5("image", contentHash);
                var name = syncKey + ".png";
                var target = Path.Combine(_contentRoot, name);
                DiskQuotaLease? lease = null;
                try
                {
                    if (!File.Exists(target))
                    {
                        var tmp = target + "." + Guid.NewGuid().ToString("N") + ".tmp";
                        if (_quota is not null)
                            lease = await _quota.ReserveAsync("capture_image", png.LongLength, [target, tmp], CancellationToken.None);
                        await File.WriteAllBytesAsync(tmp, png);
                        File.Move(tmp, target, true);
                    }

                    var content = Path.Combine("content", name);
                    var width = image.PixelWidth;
                    var height = image.PixelHeight;
                    var fingerprint = ClipboardLoopGuard.Fingerprint(image);

                    var draft = new ClipboardItemDraft(
                        "image", null, content, null, contentHash,
                        fingerprint.HashHex, Convert.ToBase64String(fingerprint.GraySamples),
                        $"图片 {width}×{height}", null, null, png.LongLength, width, height,
                        sourceAppId, sourceAppName, iconPath, iconHash, target, false,
                        _deviceId, _deviceName, item.SystemSensitive, revision, id, syncKey, now,
                        SourceAccentStart: accentStart, SourceAccentEnd: accentEnd);
                    await _onCapture(draft);
                    if (lease is not null && _quota is not null)
                    {
                        await _quota.ReleaseAsync(lease.Id, false, CancellationToken.None);
                        lease = null;
                    }
                }
                catch
                {
                    if (lease is not null && _quota is not null)
                    {
                        try { await _quota.RollbackAsync(lease, CancellationToken.None); } catch { }
                    }
                    throw;
                }
                return;
            }

            if (item.Kind == "files")
            {
                var paths = item.FilePaths!.Where(p => File.Exists(p) || Directory.Exists(p)).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
                if (paths.Length == 0) return;
                // 第 2 层文件防回环前置路径签名校验（RDP/RustDesk 剥离 Marker 后立即拦截，避免闪现草稿卡）
                var filesSig = BuildFilesSignature(paths);
                if (_guard.IsAttributedFilesDuplicate(null, filesSig, capturedAt)) return;
                var content = JsonSerializer.Serialize(paths);
                var search = string.Join('\n', paths);
                var summary = paths.Length == 1 ? Path.GetFileName(paths[0]) : $"{paths.Length} 个项目";
                var fileTypes = JsonSerializer.Serialize(
                    paths.Select(Path.GetExtension).Where(x => !string.IsNullOrEmpty(x)).Distinct(StringComparer.OrdinalIgnoreCase));

                var singleFile = paths.Length == 1 && File.Exists(paths[0]);
                var quickSize = singleFile ? new FileInfo(paths[0]).Length : 0L;
                var usePendingDraft = _onUpgradeDraft is not null && (!singleFile || quickSize >= 4L * 1024 * 1024);
                string? draftSyncKey = null;

                if (usePendingDraft)
                {
                    // 大文件/多文件/目录先秒出本地草稿卡片（pending_content），后台流式算完哈希后再单事务原子升级为 UUIDv5
                    draftSyncKey = Uuid7.NewString();
                    var pendingHash = SyncCrypto.Sha256Hex(Encoding.UTF8.GetBytes("pending:" + draftSyncKey));
                    var pendingDraft = new ClipboardItemDraft(
                        "files", null, content, null, pendingHash,
                        null, null, summary, search, fileTypes, quickSize, null, null,
                        sourceAppId, sourceAppName, iconPath, iconHash, null, !singleFile,
                        _deviceId, _deviceName, item.SystemSensitive, revision, id, draftSyncKey, now,
                        IsPendingContent: true, SourceAccentStart: accentStart, SourceAccentEnd: accentEnd);
                    await _onCapture(pendingDraft);
                }

                string contentHash;
                long size;
                string? localBlobPath;
                bool isZip;
                DiskQuotaLease? zipLease = null;

                try
                {
                    if (singleFile)
                    {
                        var fi = new FileInfo(paths[0]);
                        size = fi.Length;
                        contentHash = await HashFileAsync(paths[0]);
                        localBlobPath = paths[0];
                        isZip = false;
                    }
                    else
                    {
                        var entries = new List<FilesTreeManifestEntry>();
                        size = 0;
                        foreach (var p in paths)
                        {
                            if (File.Exists(p))
                            {
                                var fi = new FileInfo(p);
                                size += fi.Length;
                                entries.Add(new FilesTreeManifestEntry(Path.GetFileName(p), false, fi.Length, await HashFileAsync(p)));
                            }
                            else if (Directory.Exists(p))
                            {
                                var rootName = Path.GetFileName(p.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                                entries.Add(new FilesTreeManifestEntry(rootName, true, 0, null));
                                foreach (var dir in Directory.EnumerateDirectories(p, "*", SearchOption.AllDirectories))
                                {
                                    var rel = rootName + "/" + Path.GetRelativePath(p, dir).Replace('\\', '/');
                                    entries.Add(new FilesTreeManifestEntry(rel, true, 0, null));
                                }
                                foreach (var file in Directory.EnumerateFiles(p, "*", SearchOption.AllDirectories))
                                {
                                    var fi = new FileInfo(file);
                                    size += fi.Length;
                                    var rel = rootName + "/" + Path.GetRelativePath(p, file).Replace('\\', '/');
                                    entries.Add(new FilesTreeManifestEntry(rel, false, fi.Length, await HashFileAsync(file)));
                                }
                            }
                        }
                        contentHash = SyncCrypto.FilesTreeContentHash(entries);
                        var syncKeyTmp = SyncCrypto.SyncKeyV5("files", contentHash);
                        var zipPath = Path.Combine(_contentRoot, $"{syncKeyTmp}.zip");
                        if (!File.Exists(zipPath))
                        {
                            var tmp = zipPath + ".tmp";
                            if (_quota is not null)
                                zipLease = await _quota.ReserveAsync("capture_zip", size + 65536, [zipPath, tmp], CancellationToken.None);
                            CreateArchive(paths, zipPath);
                        }
                        localBlobPath = zipPath;
                        isZip = true;
                    }

                    var syncKey = SyncCrypto.SyncKeyV5("files", contentHash);
                    var draft = new ClipboardItemDraft(
                        "files", null, content, null, contentHash,
                        null, null, summary, search, fileTypes, size, null, null,
                        sourceAppId, sourceAppName, iconPath, iconHash, localBlobPath, isZip,
                        _deviceId, _deviceName, item.SystemSensitive, revision, id, syncKey, now,
                        SourceAccentStart: accentStart, SourceAccentEnd: accentEnd);
                    if (draftSyncKey is not null && _onUpgradeDraft is not null)
                        await _onUpgradeDraft(draftSyncKey, draft);
                    else
                        await _onCapture(draft);

                    if (zipLease is not null && _quota is not null)
                    {
                        await _quota.ReleaseAsync(zipLease.Id, false, CancellationToken.None);
                        zipLease = null;
                    }
                }
                catch (Exception ex)
                {
                    if (zipLease is not null && _quota is not null)
                    {
                        try { await _quota.RollbackAsync(zipLease, CancellationToken.None); } catch { }
                    }
                    if (draftSyncKey is not null && _onDraftFailed is not null)
                    {
                        try { await _onDraftFailed(draftSyncKey, ex.Message); } catch { }
                    }
                    throw;
                }
            }
        }
        catch { }
    }

    private static async Task<string> HashFileAsync(string path)
    {
        await using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan);
        return Convert.ToHexStringLower(await SHA256.HashDataAsync(fs));
    }

    private static void CreateArchive(string[] paths, string zipPath)
    {
        var tmp = zipPath + ".tmp";
        if (File.Exists(tmp)) File.Delete(tmp);
        // 显式指定 UTF-8 编码写入 GPBF bit 11，确保中文字段在 macOS/Android/Windows 间无乱码互通
        using (var fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
        using (var archive = new ZipArchive(fs, ZipArchiveMode.Create, leaveOpen: false, entryNameEncoding: Encoding.UTF8))
        {
            foreach (var p in paths)
            {
                if (File.Exists(p))
                {
                    archive.CreateEntryFromFile(p, Path.GetFileName(p), CompressionLevel.Fastest);
                }
                else if (Directory.Exists(p))
                {
                    var rootName = Path.GetFileName(p.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
                    archive.CreateEntry(rootName + "/");
                    foreach (var dir in Directory.EnumerateDirectories(p, "*", SearchOption.AllDirectories))
                    {
                        var relDir = rootName + "/" + Path.GetRelativePath(p, dir).Replace('\\', '/') + "/";
                        archive.CreateEntry(relDir);
                    }
                    foreach (var file in Directory.EnumerateFiles(p, "*", SearchOption.AllDirectories))
                    {
                        var rel = rootName + "/" + Path.GetRelativePath(p, file).Replace('\\', '/');
                        archive.CreateEntryFromFile(file, rel, CompressionLevel.Fastest);
                    }
                }
            }
        }
        File.Move(tmp, zipPath, true);
    }

    private static bool HasSensitiveMarker(IDataObject data)
    {
        if (data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing", false))
            return true;
        return IsClipboardDwordZero(data, "CanIncludeInClipboardHistory")
            || IsClipboardDwordZero(data, "CanUploadToCloudClipboard");
    }

    private static bool IsClipboardDwordZero(IDataObject data, string format)
    {
        if (!data.GetDataPresent(format, false)) return false;
        var value = data.GetData(format, false);
        if (value is MemoryStream ms)
        {
            var bytes = ms.ToArray();
            if (bytes.Length >= 4) return BinaryPrimitives.ReadUInt32LittleEndian(bytes) == 0;
            if (bytes.Length > 0) return bytes[0] == 0;
        }
        if (value is byte[] raw)
        {
            if (raw.Length >= 4) return BinaryPrimitives.ReadUInt32LittleEndian(raw) == 0;
            if (raw.Length > 0) return raw[0] == 0;
        }
        return value is false || value is 0 || value is 0u
            || string.Equals(Convert.ToString(value), "false", StringComparison.OrdinalIgnoreCase)
            || string.Equals(Convert.ToString(value), "0", StringComparison.Ordinal);
    }

    internal static string? NormalizeWindowsSourceAppId(string? sourcePath)
    {
        if (string.IsNullOrWhiteSpace(sourcePath)) return null;
        var trimmed = sourcePath.Trim();
        if (trimmed.StartsWith("win:", StringComparison.OrdinalIgnoreCase))
            return trimmed.ToLowerInvariant();
        var exe = Path.GetFileName(trimmed);
        return string.IsNullOrWhiteSpace(exe) ? null : "win:" + exe.ToLowerInvariant();
    }

    /// <summary>剥离 Windows CF_HTML 头部协议（Version:0.9 / StartHTML / StartFragment），只保留跨端通用的标准 HTML 片段。</summary>
    internal static string UnwrapCfHtml(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return string.Empty;
        if (!raw.StartsWith("Version:", StringComparison.OrdinalIgnoreCase)) return raw;

        var bytes = Encoding.UTF8.GetBytes(raw);
        if (TryReadCfHtmlOffset(raw, "StartFragment:", out var startFrag)
            && TryReadCfHtmlOffset(raw, "EndFragment:", out var endFrag)
            && startFrag >= 0 && endFrag > startFrag && endFrag <= bytes.Length)
        {
            return Encoding.UTF8.GetString(bytes, startFrag, endFrag - startFrag);
        }
        if (TryReadCfHtmlOffset(raw, "StartHTML:", out var startHtml)
            && TryReadCfHtmlOffset(raw, "EndHTML:", out var endHtml)
            && startHtml >= 0 && endHtml > startHtml && endHtml <= bytes.Length)
        {
            return Encoding.UTF8.GetString(bytes, startHtml, endHtml - startHtml);
        }
        var tagIdx = raw.IndexOf('<');
        return tagIdx >= 0 ? raw[tagIdx..] : raw;
    }

    /// <summary>按 UTF-8 字节偏移封装标准 Windows CF_HTML，确保 Word/浏览器等原生程序正确识别跨端富文本。</summary>
    internal static string WrapCfHtml(string html)
    {
        if (html.StartsWith("Version:", StringComparison.OrdinalIgnoreCase)
            && html.Contains("StartHTML:", StringComparison.OrdinalIgnoreCase))
            return html;

        const string headerTemplate =
            "Version:0.9\r\n" +
            "StartHTML:{0:D10}\r\n" +
            "EndHTML:{1:D10}\r\n" +
            "StartFragment:{2:D10}\r\n" +
            "EndFragment:{3:D10}\r\n";
        const string prefix = "<html><body><!--StartFragment-->";
        const string suffix = "<!--EndFragment--></body></html>";

        var headerByteLen = Encoding.UTF8.GetByteCount(string.Format(headerTemplate, 0, 0, 0, 0));
        var prefixByteLen = Encoding.UTF8.GetByteCount(prefix);
        var htmlByteLen = Encoding.UTF8.GetByteCount(html);
        var suffixByteLen = Encoding.UTF8.GetByteCount(suffix);

        var startHtml = headerByteLen;
        var startFragment = startHtml + prefixByteLen;
        var endFragment = startFragment + htmlByteLen;
        var endHtml = endFragment + suffixByteLen;
        var header = string.Format(headerTemplate, startHtml, endHtml, startFragment, endFragment);
        return header + prefix + html + suffix;
    }

    private static bool TryReadCfHtmlOffset(string raw, string key, out int value)
    {
        value = -1;
        var idx = raw.IndexOf(key, StringComparison.OrdinalIgnoreCase);
        if (idx < 0) return false;
        idx += key.Length;
        var end = raw.IndexOfAny(['\r', '\n'], idx);
        var slice = (end < 0 ? raw[idx..] : raw[idx..end]).Trim();
        return int.TryParse(slice, out value);
    }

    private static string PlainText(IDataObject data, string fallback) =>
        Convert.ToString(data.GetData(DataFormats.UnicodeText, true)) ?? fallback;

    private static string Summarize(string value) =>
        new(value.Trim().EnumerateRunes().Take(256).SelectMany(r => r.ToString()).ToArray());

    private static string StripMarkup(string html) =>
        System.Net.WebUtility.HtmlDecode(HtmlTagRegex().Replace(html, " ")).Trim();

    private static string StripRtf(string rtf) =>
        RtfBraceRegex().Replace(RtfControlRegex().Replace(rtf, " "), "").Trim();

    private static BitmapSource? TryExtractImageFromDataObject(IDataObject data)
    {
        // 优先读取原生 PNG 流以无损保留透明通道，再回退到标准 Bitmap
        if (data.GetDataPresent("PNG", false))
        {
            try
            {
                var raw = data.GetData("PNG", false);
                byte[]? bytes = raw switch
                {
                    MemoryStream ms => ms.ToArray(),
                    byte[] arr => arr,
                    Stream s => ReadAllStreamBytes(s),
                    _ => null
                };
                if (bytes is { Length: > 8 })
                {
                    using var ms = new MemoryStream(bytes, writable: false);
                    var frame = BitmapFrame.Create(ms, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
                    if (frame.CanFreeze && !frame.IsFrozen) frame.Freeze();
                    return frame;
                }
            }
            catch { }
        }

        if (data.GetDataPresent(DataFormats.Bitmap, true)
            && data.GetData(DataFormats.Bitmap, true) is BitmapSource bmp)
        {
            return bmp;
        }
        return null;
    }

    private static byte[] ReadAllStreamBytes(Stream s)
    {
        if (s.CanSeek) s.Position = 0;
        using var copy = new MemoryStream();
        s.CopyTo(copy);
        return copy.ToArray();
    }

    private static string ReadCfHtmlString(IDataObject data)
    {
        try
        {
            var raw = data.GetData(DataFormats.Html, false) ?? data.GetData(DataFormats.Html, true);
            return raw switch
            {
                MemoryStream ms => Encoding.UTF8.GetString(ms.ToArray()),
                byte[] bytes => Encoding.UTF8.GetString(bytes),
                string s => s,
                _ => Convert.ToString(raw) ?? string.Empty
            };
        }
        catch
        {
            return Convert.ToString(data.GetData(DataFormats.Html, true)) ?? string.Empty;
        }
    }

    private static bool IsPngHeader(byte[] bytes) =>
        bytes.Length >= 8
        && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47
        && bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A;

    /// <summary>将任意解码图像在白底合成为独立无解码器引用的标准 Bgr32，避免跨线程访问解码器或 32bpp Alpha 异常。</summary>
    private static BitmapSource FlattenToOpaqueBgr32(BitmapSource source)
    {
        var w = source.PixelWidth;
        var h = source.PixelHeight;
        if (w <= 0 || h <= 0) return source;
        if (source is not BitmapFrame && source.Format == System.Windows.Media.PixelFormats.Bgr32)
            return source;

        var bgra = source.Format == System.Windows.Media.PixelFormats.Bgra32
            ? source
            : new FormatConvertedBitmap(source, System.Windows.Media.PixelFormats.Bgra32, null, 0);
        var stride = w * 4;
        var pixels = new byte[stride * h];
        bgra.CopyPixels(pixels, stride, 0);
        for (var i = 0; i < pixels.Length; i += 4)
        {
            var a = pixels[i + 3];
            if (a == 255) continue;
            if (a == 0)
            {
                pixels[i] = 255;
                pixels[i + 1] = 255;
                pixels[i + 2] = 255;
                pixels[i + 3] = 255;
            }
            else
            {
                var inv = 255 - a;
                pixels[i] = (byte)((pixels[i] * a + 255 * inv + 127) / 255);
                pixels[i + 1] = (byte)((pixels[i + 1] * a + 255 * inv + 127) / 255);
                pixels[i + 2] = (byte)((pixels[i + 2] * a + 255 * inv + 127) / 255);
                pixels[i + 3] = 255;
            }
        }
        var opaque = BitmapSource.Create(w, h, source.DpiX > 0 ? source.DpiX : 96, source.DpiY > 0 ? source.DpiY : 96,
            System.Windows.Media.PixelFormats.Bgr32, null, pixels, stride);
        opaque.Freeze();
        return opaque;
    }

    private static byte[] EncodePng(BitmapSource image)
    {
        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(image));
        using var stream = new MemoryStream();
        encoder.Save(stream);
        return stream.ToArray();
    }

    [GeneratedRegex("<[^>]+>", RegexOptions.CultureInvariant)]
    private static partial Regex HtmlTagRegex();

    [GeneratedRegex(@"\\'[0-9a-fA-F]{2}|\\[a-zA-Z]+-?\d* ?", RegexOptions.CultureInvariant)]
    private static partial Regex RtfControlRegex();

    [GeneratedRegex("[{}]", RegexOptions.CultureInvariant)]
    private static partial Regex RtfBraceRegex();

    public ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return ValueTask.CompletedTask;
        _dispatcher?.BeginInvokeShutdown(DispatcherPriority.Background);
        _dispatcherReady.Dispose();
        return ValueTask.CompletedTask;
    }
}
