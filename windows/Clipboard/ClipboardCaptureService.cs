using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Media.Imaging;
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
    private readonly BlockingCollection<Action> _work = new(new ConcurrentQueue<Action>());
    private readonly Thread _thread;
    private volatile ClipboardPolicy _policy;
    private int _disposed;

    public ClipboardCaptureService(string deviceId, string deviceName, string dataRoot, ClipboardPolicy policy, ClipboardLoopGuard guard, Func<ClipboardItemDraft, Task> onCapture)
    {
        _deviceId = deviceId; _deviceName = deviceName; _policy = policy; _guard = guard; _onCapture = onCapture;
        _contentRoot = Path.Combine(dataRoot, "content"); Directory.CreateDirectory(_contentRoot);
        _thread = new Thread(Run) { IsBackground = true, Name = "PurePaste Clipboard STA" };
        _thread.SetApartmentState(ApartmentState.STA); _thread.Start();
    }

    public void UpdatePolicy(ClipboardPolicy value) => _policy = value;

    // WndProc 仅调用本方法：捕获序号与前台进程后立刻返回，不打开剪贴板。
    public void NotifyClipboardChanged(uint sequence)
    {
        if (Volatile.Read(ref _disposed) != 0 || _guard.IsOwnSequence(sequence)) return;
        var source = Win32Native.TryGetForegroundProcessPath();
        _work.Add(() => CaptureWithRetry(sequence, source));
    }

    public Task WriteTextAsync(string text, string attributionId, CancellationToken cancellationToken = default)
    {
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        cancellationToken.Register(() => completion.TrySetCanceled(cancellationToken));
        _work.Add(() =>
        {
            try
            {
                var data = new DataObject(); data.SetText(text); data.SetData(OriginFormat, _guard.NewMarker());
                System.Windows.Clipboard.SetDataObject(data, true);
                _guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(), text, null); completion.TrySetResult();
            }
            catch (Exception ex) { _guard.RollbackWrite(); completion.TrySetException(ex); }
        });
        return completion.Task;
    }

    public Task WriteImageAsync(BitmapSource image,CancellationToken cancellationToken=default)=>WriteDataAsync(()=>{var data=new DataObject();data.SetImage(image);data.SetData(OriginFormat,_guard.NewMarker());System.Windows.Clipboard.SetDataObject(data,true);_guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(),null,image);},cancellationToken);
    public Task WriteFilesAsync(string[] files,CancellationToken cancellationToken=default)=>WriteDataAsync(()=>{var data=new DataObject();data.SetData(DataFormats.FileDrop,files);data.SetData(OriginFormat,_guard.NewMarker());System.Windows.Clipboard.SetDataObject(data,true);_guard.CommitWrite(Win32Native.GetClipboardSequenceNumber(),null,null);},cancellationToken);
    private Task WriteDataAsync(Action write,CancellationToken cancellationToken){var completion=new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);cancellationToken.Register(()=>completion.TrySetCanceled(cancellationToken));_work.Add(()=>{try{write();completion.TrySetResult();}catch(Exception ex){_guard.RollbackWrite();completion.TrySetException(ex);}});return completion.Task;}

    public void RegisterInboundCandidate(string? text, BitmapSource? image) => _guard.RegisterAttributed(text, image);

    private void Run()
    {
        foreach (var action in _work.GetConsumingEnumerable())
        {
            try { action(); } catch { /* 捕获失败只影响当前变更。 */ }
        }
    }

    private void CaptureWithRetry(uint sequence, string? sourcePath)
    {
        if (_guard.IsOwnSequence(sequence)) return;
        var delays = new[] { 0, 15, 35, 75 };
        for (var attempt = 0; attempt < delays.Length; attempt++)
        {
            if (delays[attempt] > 0 && _work.IsAddingCompleted) return;
            if (delays[attempt] > 0) Thread.Sleep(delays[attempt]); // 仅阻塞专用 STA，不阻塞 WndProc/UI。
            try
            {
                var data = System.Windows.Clipboard.GetDataObject();
                if (data is null) return;
                if (data.GetDataPresent(OriginFormat, false) && ClipboardLoopGuard.IsValidMarker(data.GetData(OriginFormat, false))) return;
                CaptureData(data, sourcePath).GetAwaiter().GetResult(); return;
            }
            catch (System.Runtime.InteropServices.COMException) when (attempt + 1 < delays.Length) { }
            catch (ExternalException) when (attempt + 1 < delays.Length) { }
        }
    }

    private async Task CaptureData(IDataObject data, string? sourcePath)
    {
        var policy = _policy;
        var systemSensitive = HasSensitiveMarker(data);
        if ((policy.IgnorePasswordManagers && SensitiveContentClassifier.IsPasswordManager(sourcePath)) || (policy.IgnoreSystemSensitiveMarkers && systemSensitive)) return;

        string kind; string? subKind = null; string content; string? rich = null; string summary; string? search = null;
        string? fileTypes = null; long? size = null; int? width = null; int? height = null; string? perceptual = null; string? gray = null;
        BitmapSource? capturedImage = null;
        var id = Uuid7.NewString(); var revision = Uuid7.NewString(); var now = Rfc3339Milliseconds.Now();

        if (data.GetDataPresent(DataFormats.FileDrop, true) && data.GetData(DataFormats.FileDrop, true) is string[] paths && paths.Length > 0)
        {
            kind = "files"; content = JsonSerializer.Serialize(paths); search = string.Join('\n', paths); summary = paths.Length == 1 ? Path.GetFileName(paths[0]) : $"{paths.Length} 个项目";
            fileTypes = JsonSerializer.Serialize(paths.Select(Path.GetExtension).Where(x => !string.IsNullOrEmpty(x)).Distinct(StringComparer.OrdinalIgnoreCase));
            size = paths.Where(File.Exists).Sum(path => { try { return new FileInfo(path).Length; } catch { return 0; } });
        }
        else if (data.GetDataPresent(DataFormats.Bitmap, true) && data.GetData(DataFormats.Bitmap, true) is BitmapSource image)
        {
            image.Freeze(); capturedImage = image; kind = "image"; width = image.PixelWidth; height = image.PixelHeight;
            var png = EncodePng(image); var name = id + ".png"; var target = Path.Combine(_contentRoot, name); File.WriteAllBytes(target, png);
            content = Path.Combine("content", name); size = png.LongLength; summary = $"图片 {width}×{height}";
            var fingerprint = ClipboardLoopGuard.Fingerprint(image); perceptual = fingerprint.HashHex; gray = Convert.ToBase64String(fingerprint.GraySamples);
        }
        else if (data.GetDataPresent(DataFormats.Html, true))
        {
            rich = Convert.ToString(data.GetData(DataFormats.Html, true)) ?? string.Empty; content = PlainText(data, StripMarkup(rich));
            if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; subKind = "html"; search = content; summary = Summarize(content);
        }
        else if (data.GetDataPresent(DataFormats.Rtf, true))
        {
            rich = Convert.ToString(data.GetData(DataFormats.Rtf, true)) ?? string.Empty; content = PlainText(data, StripRtf(rich));
            if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; subKind = "rtf"; search = content; summary = Summarize(content);
        }
        else if (data.GetDataPresent(DataFormats.UnicodeText, true) || data.GetDataPresent(DataFormats.Text, true))
        {
            content = Convert.ToString(data.GetData(DataFormats.UnicodeText, true) ?? data.GetData(DataFormats.Text, true)) ?? string.Empty;
            if (string.IsNullOrWhiteSpace(content)) return; kind = "text"; search = content; summary = Summarize(content);
        }
        else return;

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
        _work.CompleteAdding(); _thread.Join(TimeSpan.FromSeconds(2)); _work.Dispose(); return ValueTask.CompletedTask;
    }
}
