using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Brush = System.Windows.Media.Brush;
using Color = System.Windows.Media.Color;
using PurePaste.Views;

namespace PurePaste.Platform;

/// <summary>
/// Win10 / Win11 统一 macOS Liquid Glass 质感参数与桌面背景采样器：
/// - 供 Dock 主底栏（22px 矢量大圆角）与气泡浮窗（18px 大圆角 + 一体化 45° 箭头）共享同一套玻璃参数；
/// - 采样后按 1x DIP 尺寸降采样喂给 52px GPU 高斯模糊，视觉与原分辨率完全一致但内存开销降低 75%+。
/// </summary>
public static class LiquidGlassBackdrop
{
    public const double BlurRadius = 52.0;

    public static Brush TintBrush(bool dark, bool allowGlass) => UiHelpers.FrozenBrush((dark, allowGlass) switch
    {
        (false, true) => Color.FromArgb(0x28, 0xFA, 0xFC, 0xFF),
        (true, true) => Color.FromArgb(0x62, 0x1E, 0x1F, 0x24),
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

    /// <summary>在窗口弹出前捕获目标屏幕区域，并按需降采样至约 1x DIP 分辨率供 GPU 高斯模糊消费。</summary>
    public static BitmapSource? CaptureScreenRegion(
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

            using var raw = new Bitmap(pw, ph, System.Drawing.Imaging.PixelFormat.Format32bppPArgb);
            using (var g = Graphics.FromImage(raw))
            {
                g.CopyFromScreen(px, py, 0, 0, new System.Drawing.Size(pw, ph), CopyPixelOperation.SourceCopy);
            }

            // 高分屏下降采样到 0.5x（约 1x DIP）喂给 52px 高斯模糊：零肉眼差异，内存直降 75%
            Bitmap target = raw;
            Bitmap? scaled = null;
            if (sx > 1.15 || sy > 1.15)
            {
                var sw = Math.Max(4, (int)Math.Round(dipWidth));
                var sh = Math.Max(4, (int)Math.Round(dipHeight));
                scaled = new Bitmap(sw, sh, System.Drawing.Imaging.PixelFormat.Format32bppPArgb);
                using var sg = Graphics.FromImage(scaled);
                sg.InterpolationMode = InterpolationMode.Bilinear;
                sg.DrawImage(raw, 0, 0, sw, sh);
                target = scaled;
            }

            try
            {
                var hBitmap = target.GetHbitmap();
                try
                {
                    var src = Imaging.CreateBitmapSourceFromHBitmap(
                        hBitmap,
                        IntPtr.Zero,
                        Int32Rect.Empty,
                        BitmapSizeOptions.FromEmptyOptions());
                    src.Freeze();
                    return src;
                }
                finally
                {
                    Win32Native.DeleteObject(hBitmap);
                }
            }
            finally
            {
                scaled?.Dispose();
            }
        }
        catch
        {
            return null;
        }
    }
}
