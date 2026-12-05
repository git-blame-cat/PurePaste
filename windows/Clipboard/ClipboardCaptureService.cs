using System.Security.Cryptography;
using System.Runtime.InteropServices;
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

public sealed class ClipboardCaptureService : IAsyncDisposable
{
    public const string OriginFormat = "PurePasteOrigin";
    private readonly string _deviceId;
    private readonly string _deviceName;
    private readonly string _contentRoot;
    private readonly ClipboardLoopGuard _guard;
    private readonly Func<ClipboardItemDraft, Task> _onCapture;
    private readonly Thread _thread;
    private readonly ManualResetEventSlim _dispatcherReady = new();
    private Dispatcher? _dispatcher;
    private volatile ClipboardPolicy _policy;
    private int _disposed;

    public ClipboardCaptureService(string deviceId, string deviceName, string dataRoot, ClipboardPolicy policy, ClipboardLoopGuard guard, Func<ClipboardItemDraft, Task> onCapture)
    {
        _deviceId = deviceId; _deviceName = deviceName; _policy = policy; _guard = guard; _onCapture = onCapture;
        _contentRoot = Path.Combine(dataRoot, "content"); Directory.CreateDirectory(_contentRoot);
        _thread = new Thread(Run) { IsBackground = true, Name = "PurePaste Clipboard STA" };
        _thread.SetApartmentState(ApartmentState.STA); _thread.Start(); _dispatcherReady.Wait();
    }

    public void UpdatePolicy(ClipboardPolicy value) => _policy = value;

    // WndProc 仅调用本方法：捕获序号与前台进程后立刻返回，不打开剪贴板。
    public void NotifyClipboardChanged(uint sequence)
    {
        if (Volatile.Read(ref _disposed) != 0 || _guard.IsOwnSequence(sequence)) return;
        var source = Win32Native.TryGetForegroundProcessPath();
        _ = InvokeOnStaAsync(async () =>
        {
            try { await CaptureWithRetryAsync(sequence, source); }
            catch { /* 单次采集失败不影响后续消息。 */ }
        });
    }

    public Task WriteTextAsync(string text, string attributionId, CancellationToken cancellationToken = default)
    {
        return WriteDataAsync(() =>
        {
            var data = new DataObject(); data.SetText(text); data.SetData(OriginFormat, _guard.NewMarker());
            System.Windows.Clipboard.SetDataObject(data, true);
            _guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(), text, null);
        }, cancellationToken);
    }

    public Task WriteImageAsync(BitmapSource image,CancellationToken cancellationToken=default)=>WriteDataAsync(()=>{var data=new DataObject();data.SetImage(image);data.SetData(OriginFormat,_guard.NewMarker());System.Windows.Clipboard.SetDataObject(data,true);_guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(),null,image);},cancellationToken);
    public Task WriteFilesAsync(string[] files,CancellationToken cancellationToken=default)=>WriteDataAsync(()=>{var data=new DataObject();data.SetData(DataFormats.FileDrop,files);data.SetData(OriginFormat,_guard.NewMarker());System.Windows.Clipboard.SetDataObject(data,true);_guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(),null,null);},cancellationToken);
    public Task WriteRichTextAsync(string plainText,string richContent,string subKind,CancellationToken cancellationToken=default)=>WriteDataAsync(()=>{var data=new DataObject();data.SetText(plainText);data.SetData(subKind=="html"?DataFormats.Html:DataFormats.Rtf,richContent);data.SetData(OriginFormat,_guard.NewMarker());System.Windows.Clipboard.SetDataObject(data,true);_guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(),plainText,null);},cancellationToken);
    private Task WriteDataAsync(Action write, CancellationToken cancellationToken) => InvokeOnStaAsync(async () =>
    {
        var delays = new[] { 0, 15, 35, 75 };
        for (var attempt = 0; attempt < delays.Length; attempt++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (delays[attempt] > 0) await Task.Delay(delays[attempt], cancellationToken);
            try { write(); return; }
            catch (COMException) when (attempt + 1 < delays.Length) { }
            catch (ExternalException) when (attempt + 1 < delays.Length) { }
            catch { _guard.RollbackWrite(); throw; }
        }
    });

    public void RegisterInboundCandidate(string? text, BitmapSource? image) => _guard.RegisterAttributed(text, image);

    private void Run()
    {
        _dispatcher = Dispatcher.CurrentDispatcher;
        _dispatcherReady.Set();
        Dispatcher.Run();
    }

    private Task InvokeOnStaAsync(Func<Task> operation)
    {
        if (Volatile.Read(ref _disposed) != 0) return Task.FromException(new ObjectDisposedException(nameof(ClipboardCaptureService)));
        var dispatcher = _dispatcher ?? throw new InvalidOperationException("clipboard_dispatcher_unavailable");
        return dispatcher.InvokeAsync(operation, DispatcherPriority.Normal).Task.Unwrap();
    }

    private async Task CaptureWithRetryAsync(uint sequence, string? sourcePath)
    {
        if (_guard.IsOwnSequence(sequence)) return;
        var delays = new[] { 0, 15, 35, 75 };
        for (var attempt = 0; attempt < delays.Length; attempt++)
        {
            if (Volatile.Read(ref _disposed) != 0) return;
            if (delays[attempt] > 0) await Task.Delay(delays[attempt]);
            try
            {
                var data = System.Windows.Clipboard.GetDataObject();
                if (data is null) return;
                if (data.GetDataPresent(OriginFormat, false) && ClipboardLoopGuard.IsValidMarker(data.GetData(OriginFormat, false))) return;
                await CaptureData(data, sourcePath); return;
            }
            catch (System.Runtime.InteropServices.COMException) when (attempt + 1 < delays.Length) { }
            catch (ExternalException) when (attempt + 1 < delays.Length) { }
        }
    }

    private async Task CaptureData(IDataObject data, string? sourcePath)
    {
        var policy = _policy;
        var systemSensitive = HasSensitiveMarker(data);
        if ((policy.IgnorePasswordManagers && SensitiveContentClassifier.IsPasswordManager(sourcePath)) ||
            (policy.IgnoredApplications?.Any(value => string.Equals(value, sourcePath, StringComparison.OrdinalIgnoreCase) || string.Equals(value, Path.GetFileName(sourcePath), StringComparison.OrdinalIgnoreCase)) == true) ||
            (policy.IgnoreSystemSensitiveMarkers && systemSensitive)) return;

        string? kind = null; string? subKind = null; string? content = null; string? rich = null; string? summary = null; string? search = null;
        string? fileTypes = null; long? size = null; int? width = null; int? height = null; string? perceptual = null; string? gray = null;
        BitmapSource? capturedImage = null;
        var id = Uuid7.NewString(); var revision = Uuid7.NewString(); var now = Rfc3339Milliseconds.Now();

        foreach (var format in policy.CaptureOrder ?? ["文件", "图片", "HTML", "RTF", "纯文本"])
        {
            if (format == "文件" && policy.CaptureFiles && data.GetDataPresent(DataFormats.FileDrop, true) && data.GetData(DataFormats.FileDrop, true) is string[] paths && paths.Length > 0)
            {
                kind = "files"; content = JsonSerializer.Serialize(paths); search = string.Join('\n', paths); summary = paths.Length == 1 ? Path.GetFileName(paths[0]) : $"{paths.Length} 个项目";
                fileTypes = JsonSerializer.Serialize(paths.Select(Path.GetExtension).Where(x => !string.IsNullOrEmpty(x)).Distinct(StringComparer.OrdinalIgnoreCase));
                size = paths.Where(File.Exists).Sum(path => { try { return new FileInfo(path).Length; } catch { return 0; } }); break;
            }
            if (format == "图片" && policy.CaptureImage && data.GetDataPresent(DataFormats.Bitmap, true) && data.GetData(DataFormats.Bitmap, true) is BitmapSource image)
            {
                image.Freeze(); capturedImage = image; width = image.PixelWidth; height = image.PixelHeight;
                var png = EncodePng(image); if (policy.ImageLimitMb > 0 && png.LongLength > policy.ImageLimitMb * 1024L * 1024L) return;
                kind = "image"; var name = id + ".png"; var target = Path.Combine(_contentRoot, name); await File.WriteAllBytesAsync(target, png);
                content = Path.Combine("content", name); size = png.LongLength; summary = $"图片 {width}×{height}";
                var fingerprint = ClipboardLoopGuard.Fingerprint(image); perceptual = fingerprint.HashHex; gray = Convert.ToBase64String(fingerprint.GraySamples); break;
            }
            if (format == "HTML" && policy.CaptureHtml && data.GetDataPresent(DataFormats.Html, true))
            {
                rich = Convert.ToString(data.GetData(DataFormats.Html, true)) ?? string.Empty; content = PlainText(data, StripMarkup(rich));
                if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; subKind = "html"; search = content; summary = Summarize(content); break;
            }
            if (format == "RTF" && policy.CaptureRtf && data.GetDataPresent(DataFormats.Rtf, true))
            {
                rich = Convert.ToString(data.GetData(DataFormats.Rtf, true)) ?? string.Empty; content = PlainText(data, StripRtf(rich));
                if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; subKind = "rtf"; search = content; summary = Summarize(content); break;
            }
            if (format == "纯文本" && policy.CaptureText && (data.GetDataPresent(DataFormats.UnicodeText, true) || data.GetDataPresent(DataFormats.Text, true)))
            {
                content = Convert.ToString(data.GetData(DataFormats.UnicodeText, true) ?? data.GetData(DataFormats.Text, true)) ?? string.Empty;
                if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; search = content; summary = Summarize(content); break;
            }
        }
        if (kind is null || content is null || summary is null) return;
        if (kind == "text" && policy.TextLimitMb > 0 && Encoding.UTF8.GetByteCount(content) > policy.TextLimitMb * 1024L * 1024L) return;
        if (kind == "text") size = Encoding.UTF8.GetByteCount(content);

        if (_guard.IsAttributedDuplicate(kind == "text" ? content : null, capturedImage)) return;
        var hashBytes = kind == "image" ? File.ReadAllBytes(Path.Combine(Path.GetDirectoryName(_contentRoot)!, content)) : Encoding.UTF8.GetBytes(content);
        var sensitive = systemSensitive || (kind == "text" && SensitiveContentClassifier.IsSensitiveText(content));
        if(sensitive&&policy.IgnoreSystemSensitiveMarkers)return;
        var draft = new ClipboardItemDraft(kind, subKind, content, rich, Convert.ToHexStringLower(SHA256.HashData(hashBytes)), perceptual, gray,
            summary, search, fileTypes, size, width, height, sourcePath, _deviceId, _deviceName, sensitive, revision, id, now);
        await _onCapture(draft);
    }

    private static bool HasSensitiveMarker(IDataObject data)
    {
        if (data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing", false)) return true;
        if (!data.GetDataPresent("CanIncludeInClipboardHistory", false)) return false;
        var value = data.GetData("CanIncludeInClipboardHistory", false);
        return value is false || string.Equals(Convert.ToString(value), "false", StringComparison.OrdinalIgnoreCase) || string.Equals(Convert.ToString(value), "0", StringComparison.Ordinal);
    }

    private static string PlainText(IDataObject data, string fallback) => Convert.ToString(data.GetData(DataFormats.UnicodeText, true)) ?? fallback;
    private static string Summarize(string value) => new(value.Trim().EnumerateRunes().Take(256).SelectMany(r => r.ToString()).ToArray());
    private static string StripMarkup(string html) => System.Net.WebUtility.HtmlDecode(Regex.Replace(html, "<[^>]+>", " ")).Trim();
    private static string StripRtf(string rtf) => Regex.Replace(Regex.Replace(rtf, @"\\'[0-9a-fA-F]{2}|\\[a-zA-Z]+-?\\d* ?", " "), "[{}]", "").Trim();
    private static byte[] EncodePng(BitmapSource image) { var encoder = new PngBitmapEncoder(); encoder.Frames.Add(BitmapFrame.Create(image)); using var stream = new MemoryStream(); encoder.Save(stream); return stream.ToArray(); }

    public ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return ValueTask.CompletedTask;
        _dispatcher?.BeginInvokeShutdown(DispatcherPriority.Send);
        _thread.Join(TimeSpan.FromSeconds(2)); _dispatcherReady.Dispose(); return ValueTask.CompletedTask;
    }
}
