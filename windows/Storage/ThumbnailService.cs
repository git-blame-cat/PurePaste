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
    private readonly Channel<ThumbnailWork> _queue = Channel.CreateBounded<ThumbnailWork>(new BoundedChannelOptions(128) { FullMode = BoundedChannelFullMode.DropOldest, SingleReader = false });
    private readonly ConcurrentDictionary<string, string> _latest = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Task[] _workers;

    public ThumbnailService(PurePasteDatabase database, string dataRoot, DiskQuotaLeaseManager quota)
    {
        _database = database; _quota = quota; _root = Path.Combine(dataRoot, "thumbnails"); Directory.CreateDirectory(_root);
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
                if (!_latest.TryGetValue(work.SyncKey, out var current) || current != work.SourceRevision || !File.Exists(work.SourceFile)) continue;
                var encoded = await Task.Run(() => Encode(work.SourceFile), cancellationToken);
                if (!_latest.TryGetValue(work.SyncKey, out current) || current != work.SourceRevision) continue;
                var name = work.SyncKey + "-" + work.SourceRevision + encoded.Extension;
                var target = Path.Combine(_root, name); var temp = target + ".tmp";
                lease = await _quota.ReserveAsync("thumbnail", encoded.Bytes.LongLength, [target, temp], cancellationToken);
                await File.WriteAllBytesAsync(temp, encoded.Bytes, cancellationToken); File.Move(temp, target, true);
                if (!await _database.CommitThumbnailAsync(work.SyncKey, work.SourceRevision, Path.Combine("thumbnails", name), encoded.Width, encoded.Height, cancellationToken))
                {
                    await _quota.RollbackAsync(lease, cancellationToken); lease = null;
                    continue;
                }
                await _quota.ReleaseAsync(lease.Id, false, cancellationToken); lease = null;
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { break; }
            catch
            {
                if (lease is not null) try { await _quota.RollbackAsync(lease, CancellationToken.None); } catch { }
                /* 单个损坏图片不得阻塞后台队列。 */
            }
        }
    }

    private static (byte[] Bytes, string Extension, int Width, int Height) Encode(string file)
    {
        using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read);
        var decoder = BitmapDecoder.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        BitmapSource source = decoder.Frames[0]; source.Freeze();
        source = ApplyExifOrientation(source, decoder.Frames[0].Metadata as BitmapMetadata);
        var scale = Math.Min(1d, 480d / Math.Max(source.PixelWidth, source.PixelHeight));
        if (scale < 1)
        {
            var scaled = new TransformedBitmap(source, new ScaleTransform(scale, scale)); scaled.Freeze(); source = scaled;
        }
        var hasAlpha = source.Format == PixelFormats.Bgra32 || source.Format == PixelFormats.Pbgra32 || source.Format == PixelFormats.Rgba64 || source.Format == PixelFormats.Prgba64;
        BitmapEncoder encoder = hasAlpha ? new PngBitmapEncoder() : new JpegBitmapEncoder { QualityLevel = 85 };
        encoder.Frames.Add(BitmapFrame.Create(source)); using var output = new MemoryStream(); encoder.Save(output);
        return (output.ToArray(), hasAlpha ? ".png" : ".jpg", source.PixelWidth, source.PixelHeight);
    }

    private static BitmapSource ApplyExifOrientation(BitmapSource source, BitmapMetadata? metadata)
    {
        ushort orientation = 1;
        try { if (metadata?.GetQuery("/app1/ifd/{ushort=274}") is ushort value) orientation = value; } catch { }
        Transform? transform = orientation switch
        {
            2 => new ScaleTransform(-1, 1), 3 => new RotateTransform(180), 4 => new ScaleTransform(1, -1),
            5 => Combined(new ScaleTransform(-1, 1), new RotateTransform(90)), 6 => new RotateTransform(90),
            7 => Combined(new ScaleTransform(-1, 1), new RotateTransform(270)), 8 => new RotateTransform(270), _ => null
        };
        if (transform is null) return source;
        var result = new TransformedBitmap(source, transform); result.Freeze(); return result;
    }

    private static Transform Combined(params Transform[] transforms) { var group = new TransformGroup(); foreach (var transform in transforms) group.Children.Add(transform); return group; }

    public async ValueTask DisposeAsync()
    {
        _queue.Writer.TryComplete(); _shutdown.Cancel();
        try { await Task.WhenAll(_workers); } catch (OperationCanceledException) { }
        _shutdown.Dispose();
    }
}
