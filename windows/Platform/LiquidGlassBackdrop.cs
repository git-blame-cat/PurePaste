using System.Drawing;
using System.Drawing.Imaging;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PixelFormat = System.Drawing.Imaging.PixelFormat;
using PurePaste.Views;

namespace PurePaste.Platform;

/// <summary>
/// Win10 / Win11 统一 macOS Liquid Glass 质感参数与弹出前高速预模糊采样器：
/// - 供 Dock 主底栏（22px 矢量大圆角）与气泡浮窗（18px 大圆角 + 一体化 45° 箭头）共享同一套玻璃参数；
/// - Show() 前直接完成 1/2 降采样 + 3 遍滑动窗口盒式高斯模糊并输出冻结 BitmapSource（~2–4ms），
///   彻底消除实时 GPU BlurEffect/BitmapCache 的首帧色卡闪烁，并将显存占用降至 1/4。
/// </summary>
public static class LiquidGlassBackdrop
{
    public const double BlurRadius = 52.0;

    public static Brush TintBrush(bool dark, bool allowGlass) => UiHelpers.FrozenBrush((dark, allowGlass) switch
    {
        (false, true) => Color.FromArgb(0x2A, 0xFA, 0xFC, 0xFF),
        (true, true) => Color.FromArgb(0x64, 0x1E, 0x1F, 0x24),
        (false, false) => Color.FromArgb(0xF6, 0xF5, 0xF7, 0xFA),
        (true, false) => Color.FromArgb(0xF6, 0x1F, 0x20, 0x24),
    });

    public static Brush InnerHighlightBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x96, 0xFF, 0xFF, 0xFF));

    public static Brush OuterRimBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x28, 0x00, 0x00, 0x00));

    public static double ShadowOpacity(bool dark) => dark ? 0.50 : 0.20;

    /// <summary>
    /// 等待 WPF 合成器至少提交指定帧数（默认 2 帧）后再揭幕 DWMWA_CLOAK 窗口，
    /// 确保新采样的毛玻璃位图已通过 UpdateLayeredWindow 落到 DWM 表面，并附带安全超时兜底避免永不揭幕。
    /// </summary>
    public static Task WaitForRenderedFramesAsync(Dispatcher dispatcher, int frames = 2, int timeoutMs = 120)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var remaining = Math.Max(1, frames);
        DispatcherTimer? guard = null;
        EventHandler? onRendering = null;

        void Complete()
        {
            if (onRendering is not null)
            {
                CompositionTarget.Rendering -= onRendering;
                onRendering = null;
            }
            if (guard is not null)
            {
                guard.Stop();
                guard = null;
            }
            tcs.TrySetResult();
        }

        onRendering = (_, _) =>
        {
            if (--remaining <= 0) Complete();
        };
        guard = new DispatcherTimer(DispatcherPriority.Send, dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(timeoutMs)
        };
        guard.Tick += (_, _) => Complete();

        CompositionTarget.Rendering += onRendering;
        guard.Start();
        return tcs.Task;
    }

    /// <summary>在窗口弹出前捕获目标屏幕区域并同步完成 3 遍高斯等效预模糊，首帧零闪烁直接呈现最终毛玻璃。</summary>
    public static unsafe BitmapSource? CaptureScreenRegion(
        double dipLeft,
        double dipTop,
        double dipWidth,
        double dipHeight,
        double dpiScaleX,
        double dpiScaleY)
    {
        if (!WindowMaterialService.IsTransparencyAllowed()) return null;
        try
        {
            var sx = dpiScaleX > 0 ? dpiScaleX : 1.0;
            var sy = dpiScaleY > 0 ? dpiScaleY : 1.0;
            var px = (int)Math.Round(dipLeft * sx);
            var py = (int)Math.Round(dipTop * sy);
            var pw = Math.Max(4, (int)Math.Round(dipWidth * sx));
            var ph = Math.Max(4, (int)Math.Round(dipHeight * sy));

            using var bmp = new Bitmap(pw, ph, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(bmp))
            {
                g.CopyFromScreen(px, py, 0, 0, new System.Drawing.Size(pw, ph), CopyPixelOperation.SourceCopy);
            }

            // 1/2 降采样（2×2 均值滤波）后再执行 3 遍滑动窗口盒式模糊，画质等价 Radius=52 Quality 高斯模糊且仅需 ~2–4ms
            var bw = Math.Max(2, pw / 2);
            var bh = Math.Max(2, ph / 2);
            var bufA = new byte[bw * bh * 4];
            var bufB = new byte[bw * bh * 4];

            var rect = new Rectangle(0, 0, pw, ph);
            var bmpData = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                var srcBase = (byte*)bmpData.Scan0;
                var srcStride = bmpData.Stride;
                fixed (byte* dstBase = bufA)
                {
                    for (var y = 0; y < bh; y++)
                    {
                        var sy0 = Math.Min(y * 2, ph - 1);
                        var sy1 = Math.Min(sy0 + 1, ph - 1);
                        var row0 = srcBase + sy0 * srcStride;
                        var row1 = srcBase + sy1 * srcStride;
                        var dstRow = dstBase + y * bw * 4;
                        for (var x = 0; x < bw; x++)
                        {
                            var sx0 = Math.Min(x * 2, pw - 1) * 4;
                            var sx1 = Math.Min(x * 2 + 1, pw - 1) * 4;
                            var d = x * 4;
                            dstRow[d] = (byte)((row0[sx0] + row0[sx1] + row1[sx0] + row1[sx1] + 2) >> 2);
                            dstRow[d + 1] = (byte)((row0[sx0 + 1] + row0[sx1 + 1] + row1[sx0 + 1] + row1[sx1 + 1] + 2) >> 2);
                            dstRow[d + 2] = (byte)((row0[sx0 + 2] + row0[sx1 + 2] + row1[sx0 + 2] + row1[sx1 + 2] + 2) >> 2);
                            dstRow[d + 3] = 0xFF;
                        }
                    }
                }
            }
            finally
            {
                bmp.UnlockBits(bmpData);
            }

            // 3 遍盒式模糊标准差 σ ≈ r + 0.5；匹配 1/2 缩放下 ~17.3 DIP 的高斯模糊
            var r = Math.Clamp((int)Math.Round(9.5 * sx), 4, Math.Max(4, Math.Min(28, Math.Min(bw, bh) - 1)));
            fixed (byte* pA = bufA)
            fixed (byte* pB = bufB)
            {
                for (var pass = 0; pass < 3; pass++)
                {
                    BoxBlurHorizontal(pA, pB, bw, bh, r);
                    BoxBlurVertical(pB, pA, bw, bh, r);
                }
            }

            var result = BitmapSource.Create(
                bw, bh,
                96.0, 96.0,
                PixelFormats.Bgr32,
                null,
                bufA,
                bw * 4);
            result.Freeze();
            return result;
        }
        catch
        {
            return null;
        }
    }

    private static unsafe void BoxBlurHorizontal(byte* src, byte* dst, int w, int h, int radius)
    {
        var div = radius * 2 + 1;
        var wMinus1 = w - 1;
        for (var y = 0; y < h; y++)
        {
            var row = y * w * 4;
            int sumB = 0, sumG = 0, sumR = 0;

            var firstB = src[row];
            var firstG = src[row + 1];
            var firstR = src[row + 2];
            sumB = firstB * (radius + 1);
            sumG = firstG * (radius + 1);
            sumR = firstR * (radius + 1);

            for (var i = 1; i <= radius; i++)
            {
                var idx = row + Math.Min(i, wMinus1) * 4;
                sumB += src[idx];
                sumG += src[idx + 1];
                sumR += src[idx + 2];
            }

            for (var x = 0; x < w; x++)
            {
                var d = row + x * 4;
                dst[d] = (byte)(sumB / div);
                dst[d + 1] = (byte)(sumG / div);
                dst[d + 2] = (byte)(sumR / div);
                dst[d + 3] = 0xFF;

                var removeX = x - radius;
                var addX = x + radius + 1;
                var rIdx = row + (removeX < 0 ? 0 : removeX) * 4;
                var aIdx = row + (addX > wMinus1 ? wMinus1 : addX) * 4;
                sumB += src[aIdx] - src[rIdx];
                sumG += src[aIdx + 1] - src[rIdx + 1];
                sumR += src[aIdx + 2] - src[rIdx + 2];
            }
        }
    }

    private static unsafe void BoxBlurVertical(byte* src, byte* dst, int w, int h, int radius)
    {
        var div = radius * 2 + 1;
        var stride = w * 4;
        var hMinus1 = h - 1;
        for (var x = 0; x < w; x++)
        {
            var col = x * 4;
            int sumB = src[col] * (radius + 1);
            int sumG = src[col + 1] * (radius + 1);
            int sumR = src[col + 2] * (radius + 1);

            for (var i = 1; i <= radius; i++)
            {
                var idx = Math.Min(i, hMinus1) * stride + col;
                sumB += src[idx];
                sumG += src[idx + 1];
                sumR += src[idx + 2];
            }

            for (var y = 0; y < h; y++)
            {
                var d = y * stride + col;
                dst[d] = (byte)(sumB / div);
                dst[d + 1] = (byte)(sumG / div);
                dst[d + 2] = (byte)(sumR / div);
                dst[d + 3] = 0xFF;

                var removeY = y - radius;
                var addY = y + radius + 1;
                var rIdx = (removeY < 0 ? 0 : removeY) * stride + col;
                var aIdx = (addY > hMinus1 ? hMinus1 : addY) * stride + col;
                sumB += src[aIdx] - src[rIdx];
                sumG += src[aIdx + 1] - src[rIdx + 1];
                sumR += src[aIdx + 2] - src[rIdx + 2];
            }
        }
    }
}
