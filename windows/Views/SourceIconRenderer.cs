using System.Windows.Media;
using System.Windows.Media.Imaging;
using PurePaste.Storage;

namespace PurePaste.Views;

internal static class SourceIconRenderer
{
    // 旧图标保留原分辨率，避免先放大再缩小。
    internal static void ConfigureDecode(BitmapImage image, Stream stream)
    {
        const int limit = SourceIconFiles.MaxPixels;
        var frame = BitmapFrame.Create(stream, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
        int w = frame.PixelWidth, h = frame.PixelHeight;
        if (w >= h && w > limit) image.DecodePixelWidth = limit;
        else if (h > limit) image.DecodePixelHeight = limit;
        stream.Position = 0;
    }

    // 主体占长边的 13/16。只调整显示画布，保留周围的柔和投影。
    internal static BitmapSource Fit(BitmapSource source)
    {
        int w = source.PixelWidth, h = source.PixelHeight;
        if (w > SourceIconFiles.MaxPixels || h > SourceIconFiles.MaxPixels) return source;
        var bgra = new FormatConvertedBitmap(source, PixelFormats.Pbgra32, null, 0);
        var pixels = new byte[w * h * 4];
        bgra.CopyPixels(pixels, w * 4, 0);
        int left = w, top = h, right = 0, bottom = 0;
        for (var y = 0; y < h; y++)
        for (var x = 0; x < w; x++)
        {
            if (pixels[(y * w + x) * 4 + 3] < 128) continue;
            left = Math.Min(left, x);
            top = Math.Min(top, y);
            right = Math.Max(right, x + 1);
            bottom = Math.Max(bottom, y + 1);
        }
        var edge = Math.Max(right - left, bottom - top);
        if (edge <= 0) return source;
        var side = (edge * 16 + 6) / 13;
        int dx = (side - left - right) / 2, dy = (side - top - bottom) / 2;
        if (side == w && side == h && dx == 0 && dy == 0) return source;

        var canvas = new byte[side * side * 4];
        var startX = Math.Max(0, -dx);
        var bytes = (Math.Min(w, side - dx) - startX) * 4;
        for (var y = Math.Max(0, -dy); y < Math.Min(h, side - dy); y++)
            Buffer.BlockCopy(pixels, (y * w + startX) * 4, canvas, ((y + dy) * side + startX + dx) * 4, bytes);
        var result = BitmapSource.Create(side, side, 96, 96, PixelFormats.Pbgra32, null, canvas, side * 4);
        result.Freeze();
        return result;
    }
}
