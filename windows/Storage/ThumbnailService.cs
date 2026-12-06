using System.Collections.Concurrent;
using System.Threading.Channels;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace PurePaste.Storage;

public sealed record ThumbnailWork(string SyncKey, string SourceRevision, string SourceFile);

public sealed class ThumbnailService : IAsyncDisposable
{
    private readonly PurePasteDatabase _database;
    private readonly DiskQuotaLeaseManager _quota;
    private readonly string _root;
    private readonly Action? _onThumbnailCommitted;
    private readonly Channel<ThumbnailWork> _queue = Channel.CreateBounded<ThumbnailWork>(
        new BoundedChannelOptions(128) { FullMode = BoundedChannelFullMode.DropOldest, SingleReader = false });
    private readonly ConcurrentDictionary<string, string> _latest = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Task[] _workers;

    public ThumbnailService(
        PurePasteDatabase database,
        string dataRoot,
        DiskQuotaLeaseManager quota,
        Action? onThumbnailCommitted = null)
    {
        _database = database;
        _quota = quota;
        _onThumbnailCommitted = onThumbnailCommitted;
        _root = Path.Combine(dataRoot, "thumbnails");
        Directory.CreateDirectory(_root);
        _workers = Enumerable.Range(0, 2).Select(_ => Task.Run(() => RunAsync(_shutdown.Token))).ToArray();
    }

    public bool Queue(ThumbnailWork work)
    {
        _latest[work.SyncKey] = work.SourceRevision;
        return _queue.Writer.TryWrite(work);
    }

    private async Task RunAsync(CancellationToken cancellationToken)
    {
        await foreach (var work in _queue.Reader.ReadAllAsync(cancellationToken))
        {
            DiskQuotaLease? lease = null;
            try
            {
                if (!_latest.TryGetValue(work.SyncKey, out var current)
                    || current != work.SourceRevision
                    || !File.Exists(work.SourceFile))
                {
                    continue;
                }

                var encoded = await Task.Run(() => Encode(work.SourceFile), cancellationToken);
                if (!_latest.TryGetValue(work.SyncKey, out current) || current != work.SourceRevision)
                    continue;

                var name = work.SyncKey + "-" + work.SourceRevision + encoded.Extension;
                var target = Path.Combine(_root, name);
                var temp = target + ".tmp";
                lease = await _quota.ReserveAsync("thumbnail", encoded.Bytes.LongLength, [target, temp], cancellationToken);
                await File.WriteAllBytesAsync(temp, encoded.Bytes, cancellationToken);
                File.Move(temp, target, true);

                var committed = await _database.CommitThumbnailAsync(
                    work.SyncKey,
                    work.SourceRevision,
                    Path.Combine("thumbnails", name),
                    encoded.OriginalWidth,
                    encoded.OriginalHeight,
                    cancellationToken);

                if (!committed)
                {
                    await _quota.RollbackAsync(lease, cancellationToken);
                    lease = null;
                    continue;
                }

                await _quota.ReleaseAsync(lease.Id, false, cancellationToken);
                lease = null;
                _onThumbnailCommitted?.Invoke();
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch
            {
                if (lease is not null)
                {
                    try { await _quota.RollbackAsync(lease, CancellationToken.None); }
                    catch { }
                }
            }
            finally
            {
                _latest.TryRemove(new KeyValuePair<string, string>(work.SyncKey, work.SourceRevision));
            }
        }
    }

    private static (byte[] Bytes, string Extension, int OriginalWidth, int OriginalHeight) Encode(string file)
    {
        using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read);
        var decoder = BitmapDecoder.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        BitmapSource source = decoder.Frames[0];
        source.Freeze();
        source = ApplyExifOrientation(source, decoder.Frames[0].Metadata as BitmapMetadata);
        var origWidth = source.PixelWidth;
        var origHeight = source.PixelHeight;

        var scale = Math.Min(1d, 480d / Math.Max(origWidth, origHeight));
        if (scale < 1d)
        {
            var scaled = new TransformedBitmap(source, new ScaleTransform(scale, scale));
            scaled.Freeze();
            source = scaled;
        }

        var hasTransparency = HasRealTransparency(source);
        BitmapEncoder encoder = hasTransparency
            ? new PngBitmapEncoder()
            : new JpegBitmapEncoder { QualityLevel = 85 };
        encoder.Frames.Add(BitmapFrame.Create(source));
        using var output = new MemoryStream();
        encoder.Save(output);
        return (output.ToArray(), hasTransparency ? ".png" : ".jpg", origWidth, origHeight);
    }

    private static bool HasRealTransparency(BitmapSource source)
    {
        var format = source.Format;
        if (format != PixelFormats.Bgra32 && format != PixelFormats.Pbgra32
            && format != PixelFormats.Rgba64 && format != PixelFormats.Prgba64)
        {
            return false;
        }

        var bgra = format == PixelFormats.Bgra32
            ? source
            : new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
        var stride = bgra.PixelWidth * 4;
        var pixels = new byte[stride * bgra.PixelHeight];
        bgra.CopyPixels(pixels, stride, 0);
        for (var i = 3; i < pixels.Length; i += 4)
        {
            if (pixels[i] < 255) return true;
        }
        return false;
    }

    private static BitmapSource ApplyExifOrientation(BitmapSource source, BitmapMetadata? metadata)
    {
        ushort orientation = 1;
        try
        {
            if (metadata?.GetQuery("/app1/ifd/{ushort=274}") is ushort value) orientation = value;
        }
        catch { }

        Transform? transform = orientation switch
        {
            2 => new ScaleTransform(-1, 1),
            3 => new RotateTransform(180),
            4 => new ScaleTransform(1, -1),
            5 => Combined(new ScaleTransform(-1, 1), new RotateTransform(90)),
            6 => new RotateTransform(90),
            7 => Combined(new ScaleTransform(-1, 1), new RotateTransform(270)),
            8 => new RotateTransform(270),
            _ => null
        };
        if (transform is null) return source;
        var result = new TransformedBitmap(source, transform);
        result.Freeze();
        return result;
    }

    private static Transform Combined(params Transform[] transforms)
    {
        var group = new TransformGroup();
        foreach (var transform in transforms) group.Children.Add(transform);
        return group;
    }

    public async ValueTask DisposeAsync()
    {
        _queue.Writer.TryComplete();
        _shutdown.Cancel();
        try { await Task.WhenAll(_workers); }
        catch (OperationCanceledException) { }
        _shutdown.Dispose();
    }
}
