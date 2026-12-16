using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace PurePaste.Views;

/// <summary>按整个卡片的实际尺寸内裁，避免顶栏和内容区各自取整，也不移动卡片内容。</summary>
public sealed class CardClipGrid : Grid
{
    public static readonly DependencyProperty InsetProperty = DependencyProperty.Register(
        nameof(Inset), typeof(double), typeof(CardClipGrid),
        new PropertyMetadata(0d, (sender, _) => ((CardClipGrid)sender).UpdateClip()));

    public double Inset
    {
        get => (double)GetValue(InsetProperty);
        set => SetValue(InsetProperty, value);
    }

    protected override void OnRenderSizeChanged(SizeChangedInfo sizeInfo)
    {
        base.OnRenderSizeChanged(sizeInfo);
        UpdateClip();
    }

    protected override void OnDpiChanged(DpiScale oldDpi, DpiScale newDpi)
    {
        base.OnDpiChanged(oldDpi, newDpi);
        UpdateClip();
    }

    private void UpdateClip()
    {
        var scale = VisualTreeHelper.GetDpi(this).DpiScaleX;
        var inset = Math.Round(Inset * scale, MidpointRounding.AwayFromZero) / scale;
        Clip = UiHelpers.ContinuousRect(RenderSize, DockCardAppearance.CornerRadius - inset, inset);
    }
}
