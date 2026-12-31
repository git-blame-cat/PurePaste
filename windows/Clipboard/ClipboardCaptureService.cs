using System.Buffers.Binary;
using System.ComponentModel;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PurePaste.Crypto;
using PurePaste.Platform;
using PurePaste.Storage;

namespace PurePaste.Clipboard;

public sealed class ClipboardBusyException(string? blockingProcess)
    : InvalidOperationException(string.IsNullOrWhiteSpace(blockingProcess)
        ? "系统剪贴板正被其他程序占用，无法写入。"
        : $"系统剪贴板正被「{blockingProcess}」占用，无法写入。")
{
    public string? BlockingProcess { get; } = blockingProcess;
}

public sealed partial class ClipboardCaptureService : IAsyncDisposable
{
    public const string OriginFormat = "PurePasteOrigin";

    private readonly record struct ClipboardFormatBlob(uint Format, byte[] Data);

    private static readonly uint CfHtml = Win32Native.RegisterClipboardFormat("HTML Format");
    private static readonly uint CfRtf = Win32Native.RegisterClipboardFormat("Rich Text Format");
    private static readonly uint CfPng = Win32Native.RegisterClipboardFormat("PNG");
    private static readonly uint CfDropEffect = Win32Native.RegisterClipboardFormat("Preferred DropEffect");
    private static readonly uint CfOrigin = Win32Native.RegisterClipboardFormat(OriginFormat);
    private static readonly uint CfExcludeMonitor = Win32Native.RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing");
    private static readonly uint CfCanIncludeHistory = Win32Native.RegisterClipboardFormat("CanIncludeInClipboardHistory");
    private static readonly byte[] DwordOne = [1, 0, 0, 0];
    private static readonly byte[] DwordZero = [0, 0, 0, 0];
    private static readonly int[] OpenRetryDelaysMs = [0, 5, 10, 15, 25, 40, 60, 80, 100];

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
    private readonly Dispatcher _ownerDispatcher;
    private readonly HwndSource _writeOwnerWindow;
    private readonly SemaphoreSlim _writeGate = new(1, 1);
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

        // 写剪贴板走原生 Win32 单事务，在所属 UI 线程持有一个零可见开销的 HWND_MESSAGE 窗口作为剪贴板所有者，彻底脱离采集 STA 队列
        _ownerDispatcher = Application.Current?.Dispatcher ?? Dispatcher.CurrentDispatcher;
        _writeOwnerWindow = _ownerDispatcher.Invoke(() => new HwndSource(new HwndSourceParameters("PurePasteClipboardOwner")
        {
            ParentWindow = Win32Native.HWND_MESSAGE,
            WindowStyle = 0,
            Width = 0,
            Height = 0
        }));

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

    public Task WriteTextAsync(string text, string attributionId, CancellationToken cancellationToken = default, bool isSensitive = false)
    {
        var entries = new List<ClipboardFormatBlob>(4)
        {
            new(Win32Native.CF_UNICODETEXT, EncodeUtf16NullTerminated(text))
        };
        return WriteNativeAsync(entries, ClipboardLoopGuard.PrepareTextAttribution(text), isSensitive, cancellationToken);
    }

    public async Task WriteImageAsync(
        byte[] rawBytes,
        CancellationToken cancellationToken = default,
        bool isSensitive = false)
    {
        // 图片解码、白底合成、感知指纹与 PNG/CF_DIB 打包前置到线程池一次性完成，UI 线程与持剪贴板锁阶段零计算
        var (fingerprint, pngBytes, dibBytes) = await Task.Run(() => PrepareImageClipboardPayload(rawBytes), cancellationToken).ConfigureAwait(false);
        var entries = new List<ClipboardFormatBlob>(5)
        {
            // 1. 无损 PNG 流（Electron / Chromium / Antigravity / Office / 微信优先直读）
            new(CfPng, pngBytes),
            // 2. 白底合成规范底向上 32bpp CF_DIB（兼容画图等传统 Win32 软件，系统自动合成 CF_BITMAP/CF_DIBV5）
            new(Win32Native.CF_DIB, dibBytes)
        };
        await WriteNativeAsync(entries, ClipboardLoopGuard.PrepareImageAttribution(fingerprint), isSensitive, cancellationToken).ConfigureAwait(false);
    }

    public Task WriteFilesAsync(string[] files, CancellationToken cancellationToken = default, string? contentHash = null)
    {
        var entries = new List<ClipboardFormatBlob>(4)
        {
            new(Win32Native.CF_HDROP, EncodeFileDrop(files)),
            // 显式附带 Preferred DropEffect = DROPEFFECT_COPY (1)，兼容严格校验拖放效果的 Electron / 办公软件
            new(CfDropEffect, DwordOne)
        };
        return WriteNativeAsync(entries, ClipboardLoopGuard.PrepareFilesAttribution(contentHash, BuildFilesSignature(files)), false, cancellationToken);
    }

    public Task WriteRichTextAsync(
        string plainText, string richContent, string subKind, CancellationToken cancellationToken = default, bool isSensitive = false)
    {
        var entries = new List<ClipboardFormatBlob>(5)
        {
            new(Win32Native.CF_UNICODETEXT, EncodeUtf16NullTerminated(plainText))
        };
        if (subKind == "html")
            entries.Add(new(CfHtml, EncodeUtf8NullTerminated(WrapCfHtml(richContent))));
        else
            entries.Add(new(CfRtf, EncodeUtf8NullTerminated(richContent)));
        return WriteNativeAsync(entries, ClipboardLoopGuard.PrepareTextAttribution(plainText), isSensitive, cancellationToken);
    }

    private static string BuildFilesSignature(IEnumerable<string> paths) =>
        string.Join("\n", paths.Select(p => Path.GetFullPath(p)).OrderBy(p => p, StringComparer.OrdinalIgnoreCase));

    /// <summary>单事务原生 Win32 写剪贴板：一次 OpenClipboard 原子落盘所有格式，彻底消除 OLE Set+Flush 两阶段自撞锁。</summary>
    private async Task WriteNativeAsync(
        List<ClipboardFormatBlob> entries,
        PreparedAttribution attribution,
        bool isSensitive,
        CancellationToken cancellationToken)
    {
        if (Volatile.Read(ref _disposed) != 0)
            throw new ObjectDisposedException(nameof(ClipboardCaptureService));

        entries.Add(new(CfOrigin, Encoding.UTF8.GetBytes(_guard.NewMarker())));
        if (isSensitive)
        {
            entries.Add(new(CfExcludeMonitor, DwordOne));
            entries.Add(new(CfCanIncludeHistory, DwordZero));
        }

        await _writeGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            for (var attempt = 0; attempt < OpenRetryDelaysMs.Length; attempt++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (Volatile.Read(ref _disposed) != 0)
                    throw new ObjectDisposedException(nameof(ClipboardCaptureService));
                if (OpenRetryDelaysMs[attempt] > 0)
                    await Task.Delay(OpenRetryDelaysMs[attempt], cancellationToken).ConfigureAwait(false);

                var written = _ownerDispatcher.CheckAccess()
                    ? TryWriteClipboardOnOwnerThread(entries, attribution)
                    : await _ownerDispatcher.InvokeAsync(
                        () => TryWriteClipboardOnOwnerThread(entries, attribution),
                        DispatcherPriority.Send,
                        cancellationToken).Task.ConfigureAwait(false);
                if (written) return;
            }
            throw new ClipboardBusyException(Win32Native.TryGetOpenClipboardProcessName());
        }
        finally
        {
            _writeGate.Release();
        }
    }

    private bool TryWriteClipboardOnOwnerThread(IReadOnlyList<ClipboardFormatBlob> entries, PreparedAttribution attribution)
    {
        if (Volatile.Read(ref _disposed) != 0)
            throw new ObjectDisposedException(nameof(ClipboardCaptureService));

        var ownerHwnd = _writeOwnerWindow.Handle;
        if (!Win32Native.OpenClipboard(ownerHwnd))
            return false;

        // 仅在真正拿到系统剪贴板独占锁后登记写令牌，确保重试等待期间绝不误屏蔽其他应用的复制
        var token = _guard.BeginWrite(Win32Native.GetClipboardSequenceNumber());
        try
        {
            if (!Win32Native.EmptyClipboard())
                throw new Win32Exception(Marshal.GetLastWin32Error());

            foreach (var entry in entries)
                SetGlobalClipboardData(entry.Format, entry.Data);

            // 在 CloseClipboard 放锁广播 WM_CLIPBOARDUPDATE 前完成 O(1) 序号收窄与归因入队，消除跨进程序号污染与回环空窗
            _guard.CommitWrite(token, Win32Native.GetClipboardSequenceNumber(), attribution);
        }
        catch
        {
            _guard.RollbackWrite(token);
            throw;
        }
        finally
        {
            Win32Native.CloseClipboard();
        }
        return true;
    }

    private static void SetGlobalClipboardData(uint format, byte[] data)
    {
        var size = (nuint)Math.Max(1, data.Length);
        var hGlobal = Win32Native.GlobalAlloc(Win32Native.GMEM_MOVEABLE, size);
        if (hGlobal == IntPtr.Zero)
            throw new Win32Exception(Marshal.GetLastWin32Error());

        var ptr = Win32Native.GlobalLock(hGlobal);
        if (ptr == IntPtr.Zero)
        {
            var err = Marshal.GetLastWin32Error();
            Win32Native.GlobalFree(hGlobal);
            throw new Win32Exception(err);
        }
        try
        {
            if (data.Length > 0) Marshal.Copy(data, 0, ptr, data.Length);
            else Marshal.WriteByte(ptr, 0);
        }
        finally
        {
            Win32Native.GlobalUnlock(hGlobal);
        }

        // SetClipboardData 成功后句柄所有权移交系统，仅失败时自行释放
        if (Win32Native.SetClipboardData(format, hGlobal) == IntPtr.Zero)
        {
            var err = Marshal.GetLastWin32Error();
            Win32Native.GlobalFree(hGlobal);
            throw new Win32Exception(err);
        }
    }

    private static byte[] EncodeUtf16NullTerminated(string text)
    {
        var byteCount = Encoding.Unicode.GetByteCount(text);
        var bytes = new byte[byteCount + 2];
        Encoding.Unicode.GetBytes(text, 0, text.Length, bytes, 0);
        return bytes;
    }

    private static byte[] EncodeUtf8NullTerminated(string text)
    {
        var byteCount = Encoding.UTF8.GetByteCount(text);
        var bytes = new byte[byteCount + 1];
        Encoding.UTF8.GetBytes(text, 0, text.Length, bytes, 0);
        return bytes;
    }

    private static byte[] EncodeFileDrop(string[] files)
    {
        // DROPFILES(20 字节, fWide=1) + 各路径以 UTF-16 '\0' 分隔 + 末尾双 '\0'
        const int headerSize = 20;
        var payloadBytes = 2;
        foreach (var path in files)
            payloadBytes += Encoding.Unicode.GetByteCount(path) + 2;

        var buffer = new byte[headerSize + payloadBytes];
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(0, 4), headerSize);
        BinaryPrimitives.WriteInt32LittleEndian(buffer.AsSpan(16, 4), 1); // fWide = TRUE
        var offset = headerSize;
        foreach (var path in files)
        {
            offset += Encoding.Unicode.GetBytes(path, 0, path.Length, buffer, offset);
            offset += 2; // 路径终止符 '\0'
        }
        return buffer;
    }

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

    /// <summary>在后台解码图像并一次性构建感知指纹、无损 PNG 流及底向上 32bpp CF_DIB 缓冲，避免额外整图位图拷贝。</summary>
    private static (ImageFingerprint Fingerprint, byte[] PngBytes, byte[] DibBytes) PrepareImageClipboardPayload(byte[] rawBytes)
    {
        using var ms = new MemoryStream(rawBytes, writable: false);
        var source = BitmapFrame.Create(ms, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        var w = source.PixelWidth;
        var h = source.PixelHeight;
        if (w <= 0 || h <= 0)
            throw new InvalidDataException("无效图片尺寸。");

        BitmapSource bgra = source.Format == System.Windows.Media.PixelFormats.Bgra32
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

        var dpiX = source.DpiX > 0 ? source.DpiX : 96;
        var dpiY = source.DpiY > 0 ? source.DpiY : 96;
        var fingerprint = ClipboardLoopGuard.FingerprintFromBgra32(pixels, w, h);

        byte[] pngBytes;
        if (IsPngHeader(rawBytes))
        {
            pngBytes = rawBytes;
        }
        else
        {
            var opaque = BitmapSource.Create(w, h, dpiX, dpiY, System.Windows.Media.PixelFormats.Bgr32, null, pixels, stride);
            opaque.Freeze();
            pngBytes = EncodePng(opaque);
        }
        var dibBytes = BuildBottomUpDib32(pixels, w, h, dpiX, dpiY);
        return (fingerprint, pngBytes, dibBytes);
    }

    private static byte[] BuildBottomUpDib32(byte[] topDownBgr32, int width, int height, double dpiX, double dpiY)
    {
        const int headerSize = 40;
        var stride = width * 4;
        var imageSize = stride * height;
        var dib = new byte[headerSize + imageSize];
        var header = dib.AsSpan(0, headerSize);
        BinaryPrimitives.WriteInt32LittleEndian(header[0..4], headerSize);
        BinaryPrimitives.WriteInt32LittleEndian(header[4..8], width);
        BinaryPrimitives.WriteInt32LittleEndian(header[8..12], height); // 正高度表示底向上行序，兼容画图等传统 Win32 软件
        BinaryPrimitives.WriteUInt16LittleEndian(header[12..14], 1);
        BinaryPrimitives.WriteUInt16LittleEndian(header[14..16], 32);
        BinaryPrimitives.WriteUInt32LittleEndian(header[16..20], 0); // BI_RGB
        BinaryPrimitives.WriteUInt32LittleEndian(header[20..24], checked((uint)imageSize));
        BinaryPrimitives.WriteInt32LittleEndian(header[24..28], (int)Math.Round(dpiX * 39.37007874));
        BinaryPrimitives.WriteInt32LittleEndian(header[28..32], (int)Math.Round(dpiY * 39.37007874));

        for (var y = 0; y < height; y++)
            Buffer.BlockCopy(topDownBgr32, (height - 1 - y) * stride, dib, headerSize + y * stride, stride);
        return dib;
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
        try
        {
            if (!_ownerDispatcher.HasShutdownStarted)
                _ownerDispatcher.BeginInvoke(() => _writeOwnerWindow.Dispose(), DispatcherPriority.Background);
        }
        catch { }
        _dispatcher?.BeginInvokeShutdown(DispatcherPriority.Background);
        _dispatcherReady.Dispose();
        return ValueTask.CompletedTask;
    }
}
