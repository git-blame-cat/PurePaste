using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Windows.Foundation;
using Windows.Graphics.Effects;
using Windows.UI.Composition;
using Windows.UI.Composition.Desktop;
using WinRT;
using WpfColor = System.Windows.Media.Color;
using WpfColors = System.Windows.Media.Colors;
using WpfBrushes = System.Windows.Media.Brushes;
using UiColor = Windows.UI.Color;
using CompContainerVisual = Windows.UI.Composition.ContainerVisual;

namespace PurePaste.Platform;

/// <summary>
/// Win10 (19041+) 与 Win11 统一原生 GPU 毛玻璃圆角宿主：
/// - 底层伴生 HWND（WS_EX_NOREDIRECTIONBITMAP + 鼠标穿透）运行 Windows.UI.Composition：
///   HostBackdropBrush → D2D1GaussianBlur → 柔光 Tint + 矢量抗锯齿圆角裁剪 + 贴合圆角的 GPU DropShadow；
/// - 顶层 WPF 窗口保持 AllowsTransparency="False"，通过 DwmExtendFrameIntoClientArea(-1)
///   与 CompositionTarget.BackgroundColor=Transparent 实现全 GPU 硬件加速的逐像素透明合成；
/// - 若极端环境不支持 HostBackdropBrush，自动平滑降级到 ACCENT_ENABLE_BLURBEHIND 或同款抗锯齿纯色圆角玻璃。
/// </summary>
public sealed class CompositionGlassHost : IDisposable
{
    private const float DefaultBlurSigma = 22f;

    [ThreadStatic] private static IntPtr s_dispatcherQueueController;
    [ThreadStatic] private static Compositor? s_compositor;

    private readonly Window _ownerWindow;
    private readonly float _cornerRadiusDip;
    private readonly int _shadowInsetXDip;
    private readonly int _shadowInsetTopDip;
    private readonly int _shadowInsetBottomDip;
    private readonly bool _enableShadow;

    private HwndSource? _backdropSource;
    private IntPtr _ownerHwnd;
    private IntPtr _backdropHwnd;
    private DesktopWindowTarget? _target;
    private CompContainerVisual? _rootVisual;
    private CompContainerVisual? _glassContainer;
    private SpriteVisual? _blurVisual;
    private SpriteVisual? _tintVisual;
    private SpriteVisual? _shadowVisual;
    private CompositionRoundedRectangleGeometry? _clipGeometry;
    private CompositionRoundedRectangleGeometry? _maskGeometry;
    private CompositionVisualSurface? _maskSurface;
    private ShapeVisual? _maskShapeVisual;
    private DropShadow? _dropShadow;
    private CompositionBrush? _blurBrush;
    private CompositionColorBrush? _tintBrush;
    private bool _compositionReady;
    private bool _usingFallbackBlur;
    private bool _disposed;

    public bool IsGlassActive => _compositionReady || _usingFallbackBlur;

    public CompositionGlassHost(
        Window ownerWindow,
        double cornerRadius = 26,
        bool enableShadow = true,
        int shadowInsetX = 24,
        int shadowInsetTop = 18,
        int shadowInsetBottom = 24)
    {
        _ownerWindow = ownerWindow;
        _cornerRadiusDip = (float)Math.Max(0, cornerRadius);
        _enableShadow = enableShadow;
        _shadowInsetXDip = enableShadow ? shadowInsetX : 0;
        _shadowInsetTopDip = enableShadow ? shadowInsetTop : 0;
        _shadowInsetBottomDip = enableShadow ? shadowInsetBottom : 0;
    }

    public void Attach()
    {
        if (_disposed) return;
        _ownerHwnd = new WindowInteropHelper(_ownerWindow).Handle;
        if (_ownerHwnd == IntPtr.Zero) return;

        ConfigureOwnerTransparentSheet(_ownerHwnd);

        if (TryInitializeCompositionHost())
        {
            _compositionReady = true;
        }
        else
        {
            ApplyFallbackWin10Blur();
        }

        _ownerWindow.LocationChanged += OnOwnerGeometryChanged;
        _ownerWindow.SizeChanged += OnOwnerGeometryChanged;
        _ownerWindow.IsVisibleChanged += OnOwnerVisibilityChanged;
        _ownerWindow.Activated += OnOwnerActivated;
        _ownerWindow.Closed += OnOwnerClosed;

        HwndSource.FromHwnd(_ownerHwnd)?.AddHook(OwnerWndProc);

        RefreshTheme();
        SyncGeometryAndZOrder();
    }

    public void RefreshTheme()
    {
        if (_disposed) return;
        var dark = WindowMaterialService.IsDarkMode();
        var allowTransparency = WindowMaterialService.IsTransparencyAllowed();

        if (_ownerHwnd != IntPtr.Zero)
        {
            var darkVal = dark ? 1 : 0;
            _ = Win32Native.DwmSetWindowAttribute(_ownerHwnd, Win32Native.DWMWA_USE_IMMERSIVE_DARK_MODE, ref darkVal, sizeof(int));
        }

        if (_compositionReady && _tintVisual is not null && _blurVisual is not null)
        {
            var useBlur = allowTransparency && _blurBrush is not null;
            _blurVisual.IsVisible = useBlur;

            // 贴近 macOS Liquid Glass 的通透柔光：透明开启时低不透明度柔雾，关闭透明时高对比优雅实色层
            var tint = (dark, useBlur) switch
            {
                (false, true) => UiColor.FromArgb(0x8E, 0xF5, 0xF7, 0xFA),
                (true, true) => UiColor.FromArgb(0x96, 0x1D, 0x1E, 0x22),
                (false, false) => UiColor.FromArgb(0xF5, 0xEC, 0xEE, 0xF3),
                (true, false) => UiColor.FromArgb(0xF6, 0x1C, 0x1D, 0x21),
            };
            if (_tintBrush is not null) _tintBrush.Color = tint;

            if (_dropShadow is not null)
            {
                _dropShadow.Color = dark
                    ? UiColor.FromArgb(0x8A, 0x00, 0x00, 0x00)
                    : UiColor.FromArgb(0x42, 0x00, 0x00, 0x00);
            }
            return;
        }

        if (_usingFallbackBlur)
        {
            ApplyFallbackWin10Blur();
        }
    }

    public void SyncGeometryAndZOrder()
    {
        if (_disposed || _ownerHwnd == IntPtr.Zero || !_compositionReady || _backdropHwnd == IntPtr.Zero)
            return;

        if (!_ownerWindow.IsVisible)
        {
            Win32Native.SetWindowPos(
                _backdropHwnd, IntPtr.Zero, 0, 0, 0, 0,
                Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOZORDER
                | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_HIDEWINDOW);
            return;
        }

        if (!Win32Native.GetWindowRect(_ownerHwnd, out var ownerRect))
            return;

        var widthPx = Math.Max(1, ownerRect.Right - ownerRect.Left);
        var heightPx = Math.Max(1, ownerRect.Bottom - ownerRect.Top);
        var dpi = VisualTreeHelper.GetDpi(_ownerWindow);
        var scaleX = (float)(dpi.DpiScaleX > 0 ? dpi.DpiScaleX : 1.0);
        var scaleY = (float)(dpi.DpiScaleY > 0 ? dpi.DpiScaleY : 1.0);

        var insetX = (int)Math.Round(_shadowInsetXDip * scaleX);
        var insetTop = (int)Math.Round(_shadowInsetTopDip * scaleY);
        var insetBottom = (int)Math.Round(_shadowInsetBottomDip * scaleY);
        var radiusPx = _cornerRadiusDip * scaleX;

        var hostX = ownerRect.Left - insetX;
        var hostY = ownerRect.Top - insetTop;
        var hostW = widthPx + insetX * 2;
        var hostH = heightPx + insetTop + insetBottom;

        if (_rootVisual is not null && _glassContainer is not null && _blurVisual is not null && _tintVisual is not null)
        {
            var cardSize = new Vector2(widthPx, heightPx);
            var cardOffset = new Vector3(insetX, insetTop, 0);

            _rootVisual.Size = new Vector2(hostW, hostH);
            _glassContainer.Offset = cardOffset;
            _glassContainer.Size = cardSize;
            _blurVisual.Size = cardSize;
            _tintVisual.Size = cardSize;

            if (_clipGeometry is not null)
            {
                _clipGeometry.Size = cardSize;
                _clipGeometry.CornerRadius = new Vector2(radiusPx, radiusPx);
            }

            if (_shadowVisual is not null && _maskGeometry is not null && _maskSurface is not null && _maskShapeVisual is not null)
            {
                _shadowVisual.Offset = cardOffset;
                _shadowVisual.Size = cardSize;
                _maskShapeVisual.Size = cardSize;
                _maskGeometry.Size = cardSize;
                _maskGeometry.CornerRadius = new Vector2(radiusPx, radiusPx);
                _maskSurface.SourceSize = cardSize;
            }
        }

        // 将玻璃宿主精确锁在 WPF 内容窗口正下方（hWndInsertAfter = _ownerHwnd），永不抢焦点
        Win32Native.SetWindowPos(
            _backdropHwnd,
            _ownerHwnd,
            hostX,
            hostY,
            hostW,
            hostH,
            Win32Native.SWP_NOACTIVATE | Win32Native.SWP_SHOWWINDOW);
    }

    private void ConfigureOwnerTransparentSheet(IntPtr hwnd)
    {
        _ownerWindow.Background = WpfBrushes.Transparent;
        if (HwndSource.FromHwnd(hwnd)?.CompositionTarget is { } ct)
            ct.BackgroundColor = WpfColors.Transparent;

        // 关闭 DWM 非客户区默认绘制与阴影，防止出现直角细线或灰框
        var ncrp = Win32Native.DWMNCRP_DISABLED;
        _ = Win32Native.DwmSetWindowAttribute(hwnd, Win32Native.DWMWA_NCRENDERING_POLICY, ref ncrp, sizeof(int));

        var margins = new Win32Native.MARGINS { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        _ = Win32Native.DwmExtendFrameIntoClientArea(hwnd, ref margins);
    }

    private bool TryInitializeCompositionHost()
    {
        try
        {
            var compositor = EnsureCompositor();
            if (compositor is null) return false;

            var parameters = new HwndSourceParameters("PurePasteGlassBackdrop")
            {
                WindowStyle = Win32Native.WS_POPUP,
                ExtendedWindowStyle = Win32Native.WS_EX_NOREDIRECTIONBITMAP
                    | Win32Native.WS_EX_TOOLWINDOW
                    | Win32Native.WS_EX_NOACTIVATE
                    | Win32Native.WS_EX_TRANSPARENT
                    | Win32Native.WS_EX_TOPMOST,
                PositionX = 0,
                PositionY = 0,
                Width = 10,
                Height = 10,
                UsesPerPixelOpacity = false
            };

            _backdropSource = new HwndSource(parameters);
            _backdropHwnd = _backdropSource.Handle;
            if (_backdropHwnd == IntPtr.Zero) return false;

            _target = CreateDesktopWindowTarget(compositor, _backdropHwnd, isTopmost: false);
            if (_target is null) return false;

            _rootVisual = compositor.CreateContainerVisual();
            _target.Root = _rootVisual;

            if (_enableShadow)
            {
                _maskGeometry = compositor.CreateRoundedRectangleGeometry();
                var maskShape = compositor.CreateSpriteShape(_maskGeometry);
                maskShape.FillBrush = compositor.CreateColorBrush(UiColor.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));

                _maskShapeVisual = compositor.CreateShapeVisual();
                _maskShapeVisual.Shapes.Add(maskShape);

                _maskSurface = compositor.CreateVisualSurface();
                _maskSurface.SourceVisual = _maskShapeVisual;
                var maskBrush = compositor.CreateSurfaceBrush(_maskSurface);

                _dropShadow = compositor.CreateDropShadow();
                _dropShadow.BlurRadius = 26f;
                _dropShadow.Offset = new Vector3(0, 6f, 0);
                _dropShadow.Mask = maskBrush;

                _shadowVisual = compositor.CreateSpriteVisual();
                _shadowVisual.Shadow = _dropShadow;
                _rootVisual.Children.InsertAtBottom(_shadowVisual);
            }

            _clipGeometry = compositor.CreateRoundedRectangleGeometry();
            var clip = compositor.CreateGeometricClip(_clipGeometry);

            _glassContainer = compositor.CreateContainerVisual();
            _glassContainer.Clip = clip;

            _blurBrush = TryCreateBlurredHostBackdropBrush(compositor);
            _blurVisual = compositor.CreateSpriteVisual();
            if (_blurBrush is not null)
                _blurVisual.Brush = _blurBrush;

            _tintBrush = compositor.CreateColorBrush(UiColor.FromArgb(0x90, 0xF5, 0xF7, 0xFA));
            _tintVisual = compositor.CreateSpriteVisual();
            _tintVisual.Brush = _tintBrush;

            _glassContainer.Children.InsertAtBottom(_blurVisual);
            _glassContainer.Children.InsertAtTop(_tintVisual);
            _rootVisual.Children.InsertAtTop(_glassContainer);

            return true;
        }
        catch
        {
            CleanupCompositionResources();
            return false;
        }
    }

    private void ApplyFallbackWin10Blur()
    {
        if (_ownerHwnd == IntPtr.Zero) return;
        _usingFallbackBlur = true;

        var accent = new Win32Native.ACCENT_POLICY
        {
            AccentState = WindowMaterialService.IsTransparencyAllowed()
                ? Win32Native.ACCENT_ENABLE_BLURBEHIND
                : Win32Native.ACCENT_DISABLED,
            AccentFlags = 0,
            GradientColor = 0,
            AnimationId = 0
        };
        var size = Marshal.SizeOf<Win32Native.ACCENT_POLICY>();
        var ptr = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(accent, ptr, false);
            var data = new Win32Native.WINDOWCOMPOSITIONATTRIBDATA
            {
                Attribute = Win32Native.WCA_ACCENT_POLICY,
                Data = ptr,
                SizeOfData = size
            };
            _ = Win32Native.SetWindowCompositionAttribute(_ownerHwnd, ref data);
        }
        finally
        {
            Marshal.FreeHGlobal(ptr);
        }
    }

    private IntPtr OwnerWndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg is Win32Native.WM_WINDOWPOSCHANGED or Win32Native.WM_DPICHANGED)
            SyncGeometryAndZOrder();
        return IntPtr.Zero;
    }

    private void OnOwnerGeometryChanged(object? sender, EventArgs e) => SyncGeometryAndZOrder();
    private void OnOwnerVisibilityChanged(object sender, DependencyPropertyChangedEventArgs e) => SyncGeometryAndZOrder();
    private void OnOwnerActivated(object? sender, EventArgs e) => SyncGeometryAndZOrder();
    private void OnOwnerClosed(object? sender, EventArgs e) => Dispose();

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        _ownerWindow.LocationChanged -= OnOwnerGeometryChanged;
        _ownerWindow.SizeChanged -= OnOwnerGeometryChanged;
        _ownerWindow.IsVisibleChanged -= OnOwnerVisibilityChanged;
        _ownerWindow.Activated -= OnOwnerActivated;
        _ownerWindow.Closed -= OnOwnerClosed;

        if (_ownerHwnd != IntPtr.Zero)
            HwndSource.FromHwnd(_ownerHwnd)?.RemoveHook(OwnerWndProc);

        CleanupCompositionResources();
    }

    private void CleanupCompositionResources()
    {
        try { _target?.Dispose(); } catch { }
        try { _rootVisual?.Dispose(); } catch { }
        try { _glassContainer?.Dispose(); } catch { }
        try { _blurVisual?.Dispose(); } catch { }
        try { _tintVisual?.Dispose(); } catch { }
        try { _shadowVisual?.Dispose(); } catch { }
        try { _clipGeometry?.Dispose(); } catch { }
        try { _maskGeometry?.Dispose(); } catch { }
        try { _maskSurface?.Dispose(); } catch { }
        try { _maskShapeVisual?.Dispose(); } catch { }
        try { _dropShadow?.Dispose(); } catch { }
        try { _blurBrush?.Dispose(); } catch { }
        try { _tintBrush?.Dispose(); } catch { }
        try { _backdropSource?.Dispose(); } catch { }

        _target = null;
        _rootVisual = null;
        _glassContainer = null;
        _blurVisual = null;
        _tintVisual = null;
        _shadowVisual = null;
        _clipGeometry = null;
        _maskGeometry = null;
        _maskSurface = null;
        _maskShapeVisual = null;
        _dropShadow = null;
        _blurBrush = null;
        _tintBrush = null;
        _backdropSource = null;
        _backdropHwnd = IntPtr.Zero;
        _compositionReady = false;
    }

    private static Compositor? EnsureCompositor()
    {
        if (s_compositor is not null) return s_compositor;

        if (s_dispatcherQueueController == IntPtr.Zero)
        {
            var options = new DispatcherQueueOptions
            {
                dwSize = Marshal.SizeOf<DispatcherQueueOptions>(),
                threadType = 2, // DQTYPE_THREAD_CURRENT
                apartmentType = 0 // DQTAT_COM_NONE
            };
            var hr = CreateDispatcherQueueController(options, out var controller);
            if (hr != 0 && controller == IntPtr.Zero)
            {
                // 若当前线程已存在 DispatcherQueue 则直接继续创建 Compositor
            }
            else
            {
                s_dispatcherQueueController = controller;
            }
        }

        s_compositor = new Compositor();
        return s_compositor;
    }

    private static unsafe DesktopWindowTarget? CreateDesktopWindowTarget(Compositor compositor, IntPtr hwnd, bool isTopmost)
    {
        var interopGuid = new Guid("29E691FA-4567-4DCA-B319-D0F207EB6807");
        var unk = MarshalInspectable<Compositor>.FromManaged(compositor);
        if (unk == IntPtr.Zero) return null;
        try
        {
            var hr = Marshal.QueryInterface(unk, in interopGuid, out var interopPtr);
            if (hr != 0 || interopPtr == IntPtr.Zero) return null;
            try
            {
                var vtable = *(IntPtr**)interopPtr;
                var createFn = (delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int, IntPtr*, int>)vtable[3];
                IntPtr targetPtr = IntPtr.Zero;
                hr = createFn(interopPtr, hwnd, isTopmost ? 1 : 0, &targetPtr);
                if (hr != 0 || targetPtr == IntPtr.Zero) return null;
                try
                {
                    return MarshalInspectable<DesktopWindowTarget>.FromAbi(targetPtr);
                }
                finally
                {
                    Marshal.Release(targetPtr);
                }
            }
            finally
            {
                Marshal.Release(interopPtr);
            }
        }
        finally
        {
            Marshal.Release(unk);
        }
    }

    private static CompositionBrush? TryCreateBlurredHostBackdropBrush(Compositor compositor)
    {
        try
        {
            var backdrop = compositor.CreateHostBackdropBrush();
            var effect = new ManagedGaussianBlurEffect(DefaultBlurSigma, new CompositionEffectSourceParameter("backdrop"));
            var abiPtr = GaussianBlurComWrappers.Instance.GetOrCreateComInterfaceForObject(effect, CreateComInterfaceFlags.None);
            try
            {
                var graphicsEffect = MarshalInterface<IGraphicsEffect>.FromAbi(abiPtr);
                using var factory = compositor.CreateEffectFactory(graphicsEffect);
                var brush = factory.CreateBrush();
                brush.SetSourceParameter("backdrop", backdrop);
                return brush;
            }
            finally
            {
                Marshal.Release(abiPtr);
            }
        }
        catch
        {
            return null;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DispatcherQueueOptions
    {
        public int dwSize;
        public int threadType;
        public int apartmentType;
    }

    [DllImport("CoreMessaging.dll")]
    private static extern int CreateDispatcherQueueController(
        DispatcherQueueOptions options,
        out IntPtr dispatcherQueueController);

    /// <summary>纯原生 D2D1GaussianBlur 效果描述（零 Win2D NuGet 依赖）。</summary>
    private sealed class ManagedGaussianBlurEffect(float blurSigma, IGraphicsEffectSource source)
    {
        public string Name { get; set; } = "PurePasteBlur";
        public float BlurSigma { get; } = blurSigma;
        public IGraphicsEffectSource Source { get; } = source;
    }

    /// <summary>
    /// 通过 .NET 10 ComWrappers 暴露 IGraphicsEffect + IGraphicsEffectSource + IGraphicsEffectD2D1Interop，
    /// 让 Windows.UI.Composition 直接调用系统内置 d2d1.dll 的 CLSID_D2D1GaussianBlur。
    /// </summary>
    private sealed unsafe class GaussianBlurComWrappers : ComWrappers
    {
        public static readonly GaussianBlurComWrappers Instance = new();

        private static readonly Guid IidIInspectable = new("AF86E2E0-B12D-4C6A-9C5A-D7AA65101E90");
        private static readonly Guid IidIGraphicsEffect = new("CB51C0CF-8EA6-46C4-BE05-72A1C4326A52");
        private static readonly Guid IidIGraphicsEffectSource = new("2D8F9DDC-4339-4EB9-9216-F9DEB75658A2");
        private static readonly Guid IidIGraphicsEffectD2D1Interop = new("2FC57384-A068-44D7-A331-30982FCF7177");
        private static readonly Guid ClsidD2D1GaussianBlur = new("1FEB6D69-2FE6-4AC9-8C58-1D7F93E7A6A5");

        private static readonly IntPtr s_effectVtable;
        private static readonly IntPtr s_interopVtable;
        private static readonly ComInterfaceEntry* s_entries;

        static GaussianBlurComWrappers()
        {
            GetIUnknownImpl(out var qi, out var addRef, out var release);

            var effectSlots = (IntPtr*)RuntimeHelpers.AllocateTypeAssociatedMemory(typeof(GaussianBlurComWrappers), sizeof(IntPtr) * 8);
            effectSlots[0] = qi;
            effectSlots[1] = addRef;
            effectSlots[2] = release;
            effectSlots[3] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, uint*, Guid**, int>)&GetIids;
            effectSlots[4] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, IntPtr*, int>)&GetRuntimeClassName;
            effectSlots[5] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, int*, int>)&GetTrustLevel;
            effectSlots[6] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, IntPtr*, int>)&GetName;
            effectSlots[7] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, IntPtr, int>)&PutName;
            s_effectVtable = (IntPtr)effectSlots;

            var interopSlots = (IntPtr*)RuntimeHelpers.AllocateTypeAssociatedMemory(typeof(GaussianBlurComWrappers), sizeof(IntPtr) * 9);
            interopSlots[0] = qi;
            interopSlots[1] = addRef;
            interopSlots[2] = release;
            interopSlots[3] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, Guid*, int>)&GetEffectId;
            interopSlots[4] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, char*, uint*, int*, int>)&GetNamedPropertyMapping;
            interopSlots[5] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, uint*, int>)&GetPropertyCount;
            interopSlots[6] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr*, int>)&GetProperty;
            interopSlots[7] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr*, int>)&GetSource;
            interopSlots[8] = (IntPtr)(delegate* unmanaged[Stdcall]<IntPtr, uint*, int>)&GetSourceCount;
            s_interopVtable = (IntPtr)interopSlots;

            s_entries = (ComInterfaceEntry*)RuntimeHelpers.AllocateTypeAssociatedMemory(typeof(GaussianBlurComWrappers), sizeof(ComInterfaceEntry) * 4);
            s_entries[0] = new ComInterfaceEntry { IID = IidIGraphicsEffect, Vtable = s_effectVtable };
            s_entries[1] = new ComInterfaceEntry { IID = IidIGraphicsEffectSource, Vtable = s_effectVtable };
            s_entries[2] = new ComInterfaceEntry { IID = IidIInspectable, Vtable = s_effectVtable };
            s_entries[3] = new ComInterfaceEntry { IID = IidIGraphicsEffectD2D1Interop, Vtable = s_interopVtable };
        }

        protected override ComInterfaceEntry* ComputeVtables(object obj, CreateComInterfaceFlags flags, out int count)
        {
            count = 4;
            return s_entries;
        }

        protected override object? CreateObject(IntPtr externalComObject, CreateObjectFlags flags) => null;
        protected override void ReleaseObjects(System.Collections.IEnumerable objects) { }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetIids(IntPtr thisPtr, uint* iidCount, Guid** iids)
        {
            *iidCount = 0;
            *iids = null;
            return 0;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetRuntimeClassName(IntPtr thisPtr, IntPtr* className)
        {
            *className = IntPtr.Zero;
            return 0;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetTrustLevel(IntPtr thisPtr, int* trustLevel)
        {
            *trustLevel = 0; // BaseTrust
            return 0;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetName(IntPtr thisPtr, IntPtr* name)
        {
            try
            {
                var effect = ComInterfaceDispatch.GetInstance<ManagedGaussianBlurEffect>((ComInterfaceDispatch*)thisPtr);
                *name = MarshalString.FromManaged(effect.Name);
                return 0;
            }
            catch (Exception ex) { return ex.HResult; }
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int PutName(IntPtr thisPtr, IntPtr name)
        {
            try
            {
                var effect = ComInterfaceDispatch.GetInstance<ManagedGaussianBlurEffect>((ComInterfaceDispatch*)thisPtr);
                effect.Name = MarshalString.FromAbi(name);
                return 0;
            }
            catch (Exception ex) { return ex.HResult; }
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetEffectId(IntPtr thisPtr, Guid* id)
        {
            *id = ClsidD2D1GaussianBlur;
            return 0;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetNamedPropertyMapping(IntPtr thisPtr, char* name, uint* index, int* mapping)
        {
            var propName = Marshal.PtrToStringUni((IntPtr)name);
            if (string.Equals(propName, "BlurAmount", StringComparison.Ordinal))
            {
                *index = 0;
                *mapping = 1; // GRAPHICS_EFFECT_PROPERTY_MAPPING_DIRECT
                return 0;
            }
            return unchecked((int)0x80070057); // E_INVALIDARG
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetPropertyCount(IntPtr thisPtr, uint* count)
        {
            *count = 3;
            return 0;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetProperty(IntPtr thisPtr, uint index, IntPtr* value)
        {
            try
            {
                var effect = ComInterfaceDispatch.GetInstance<ManagedGaussianBlurEffect>((ComInterfaceDispatch*)thisPtr);
                object prop = index switch
                {
                    0 => PropertyValue.CreateSingle(effect.BlurSigma), // D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION
                    1 => PropertyValue.CreateUInt32(1u),               // D2D1_GAUSSIANBLUR_PROP_OPTIMIZATION = BALANCED
                    2 => PropertyValue.CreateUInt32(1u),               // D2D1_GAUSSIANBLUR_PROP_BORDER_MODE = HARD
                    _ => throw new ArgumentOutOfRangeException(nameof(index))
                };
                *value = MarshalInspectable<object>.FromManaged(prop);
                return 0;
            }
            catch (Exception ex)
            {
                *value = IntPtr.Zero;
                return ex.HResult;
            }
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetSource(IntPtr thisPtr, uint index, IntPtr* source)
        {
            try
            {
                if (index != 0)
                {
                    *source = IntPtr.Zero;
                    return unchecked((int)0x80070057);
                }
                var effect = ComInterfaceDispatch.GetInstance<ManagedGaussianBlurEffect>((ComInterfaceDispatch*)thisPtr);
                *source = MarshalInterface<IGraphicsEffectSource>.FromManaged(effect.Source);
                return 0;
            }
            catch (Exception ex)
            {
                *source = IntPtr.Zero;
                return ex.HResult;
            }
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
        private static int GetSourceCount(IntPtr thisPtr, uint* count)
        {
            *count = 1;
            return 0;
        }
    }
}
