using System.Buffers;
using System.Drawing;
using System.Drawing.Imaging;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PixelFormat = System.Drawing.Imaging.PixelFormat;
using PurePaste.Storage;
using PurePaste.Views;

namespace PurePaste.Platform;

/// <summary>半分辨率的背景采样。Dock 和预览各自保留原始采样，调整柔焦时无需重新截屏。</summary>
public sealed record CapturedBackdropBuffer(byte[] HalfResBgr32, int Width, int Height, double DpiScaleX);

public static class LiquidGlassBackdrop
{
    // 定点数饱和度系数，358 / 256 ≈ 1.4。
    private const int SaturationScale = 358;

    public static Brush TintBrush(bool dark, bool allowGlass, bool isPopover = false, int tintOpacityPercent = RuntimeSettings.DefaultDockTintOpacity)
    {
        if (!allowGlass)
        {
            return UiHelpers.FrozenBrush(dark
                ? Color.FromArgb(0xF6, 0x1F, 0x20, 0x24)
                : Color.FromArgb(0xF6, 0xF5, 0xF7, 0xFA));
        }
        if (isPopover)
        {
            return UiHelpers.FrozenBrush(dark
                ? Color.FromArgb(0xA6, 0x1C, 0x1D, 0x22)
                : Color.FromArgb(0x8C, 0xFA, 0xFC, 0xFF));
        }
        var alpha = (byte)Math.Round(Math.Clamp(tintOpacityPercent, 0, 90) * 255.0 / 100.0);
        return UiHelpers.FrozenBrush(dark
            ? Color.FromArgb(alpha, 0x1E, 0x1F, 0x24)
            : Color.FromArgb(alpha, 0xFA, 0xFC, 0xFF));
    }

    public static Brush InnerHighlightBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x28, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x96, 0xFF, 0xFF, 0xFF));

    public static Brush OuterRimBrush(bool dark) => UiHelpers.FrozenBrush(dark
        ? Color.FromArgb(0x38, 0xFF, 0xFF, 0xFF)
        : Color.FromArgb(0x1C, 0x00, 0x00, 0x00));

    public static double ShadowOpacity(bool dark) => dark ? 0.48 : 0.16;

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

    /// <summary>在窗口显示前采集屏幕区域，生成可重复柔焦的半分辨率底图。</summary>
    public static unsafe CapturedBackdropBuffer? CaptureRawHalfRes(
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

            // 2×2 均值降采样，按亮度分量调整饱和度。
            var bw = Math.Max(2, pw / 2);
            var bh = Math.Max(2, ph / 2);
            var raw = new byte[bw * bh * 4];
            var rect = new Rectangle(0, 0, pw, ph);
            var bmpData = bmp.LockBits(rect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                var srcBase = (byte*)bmpData.Scan0;
                var srcStride = bmpData.Stride;
                fixed (byte* dstBase = raw)
                {
                    for (var y = 0; y < bh; y++)
                    {
                        var yBase = y * 2;
                        var r0 = srcBase + Math.Min(yBase, ph - 1) * srcStride;
                        var r1 = srcBase + Math.Min(yBase + 1, ph - 1) * srcStride;
                        var dstRow = dstBase + y * bw * 4;
                        for (var x = 0; x < bw; x++)
                        {
                            var xBase = x * 2;
                            var x0 = Math.Min(xBase, pw - 1) * 4;
                            var x1 = Math.Min(xBase + 1, pw - 1) * 4;
                            var d = x * 4;
                            var b = (r0[x0] + r0[x1] + r1[x0] + r1[x1] + 2) >> 2;
                            var g = (r0[x0 + 1] + r0[x1 + 1] + r1[x0 + 1] + r1[x1 + 1] + 2) >> 2;
                            var r = (r0[x0 + 2] + r0[x1 + 2] + r1[x0 + 2] + r1[x1 + 2] + 2) >> 2;
                            var luma = (r * 54 + g * 183 + b * 19) >> 8;
                            dstRow[d] = (byte)Math.Clamp(luma + (((b - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 1] = (byte)Math.Clamp(luma + (((g - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 2] = (byte)Math.Clamp(luma + (((r - luma) * SaturationScale) >> 8), 0, 255);
                            dstRow[d + 3] = 0xFF;
                        }
                    }
                }
            }
            finally
            {
                bmp.UnlockBits(bmpData);
            }

            return new CapturedBackdropBuffer(raw, bw, bh, sx);
        }
        catch
        {
            return null;
        }
    }

    /// <summary>基于已捕获的半分辨率底图按指定柔焦半径（0~40）执行 3 遍高斯等效盒式模糊并输出冻结位图。</summary>
    public static unsafe BitmapSource? RenderBlurred(CapturedBackdropBuffer raw, int blurRadius)
    {
        try
        {
            var bw = raw.Width;
            var bh = raw.Height;
            var byteLen = bw * bh * 4;
            var clampedBlur = Math.Clamp(blurRadius, 0, 40);
            if (clampedBlur <= 0)
            {
                var sharp = BitmapSource.Create(bw, bh, 96.0, 96.0, PixelFormats.Bgr32, null, raw.HalfResBgr32, bw * 4);
                sharp.Freeze();
                return sharp;
            }

            var bufA = ArrayPool<byte>.Shared.Rent(byteLen);
            var bufB = ArrayPool<byte>.Shared.Rent(byteLen);
            try
            {
                Buffer.BlockCopy(raw.HalfResBgr32, 0, bufA, 0, byteLen);
                var maxR = Math.Max(1, Math.Min(28, Math.Min(bw, bh) - 1));
                var r = Math.Clamp((int)Math.Round(clampedBlur * 0.45 * raw.DpiScaleX), 1, maxR);
                fixed (byte* pA = bufA)
                fixed (byte* pB = bufB)
                {
                    for (var pass = 0; pass < 3; pass++)
                    {
                        BoxBlurHorizontal(pA, pB, bw, bh, r);
                        BoxBlurVertical(pB, pA, bw, bh, r);
                    }
                }

                var result = BitmapSource.Create(bw, bh, 96.0, 96.0, PixelFormats.Bgr32, null, bufA, bw * 4);
                result.Freeze();
                return result;
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(bufA);
                ArrayPool<byte>.Shared.Return(bufB);
            }
        }
        catch
        {
            return null;
        }
    }

    /// <summary>供无需实时调节的弹窗一次完成采样和柔焦。</summary>
    public static BitmapSource? CaptureScreenRegion(
        double dipLeft,
        double dipTop,
        double dipWidth,
        double dipHeight,
        double dpiScaleX,
        double dpiScaleY,
        int blurRadius = RuntimeSettings.DefaultDockBlurRadius)
    {
        var raw = CaptureRawHalfRes(dipLeft, dipTop, dipWidth, dipHeight, dpiScaleX, dpiScaleY);
        return raw is null ? null : RenderBlurred(raw, blurRadius);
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
