using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Interop;
using PurePaste.Platform;

namespace PurePaste.Views;

public sealed record ClipboardCardModel(string Id, string TypeLabel, string Subtitle, string Summary, string FooterLeft, string FullContent);

public partial class DockWindow : Window
{
    private readonly ObservableCollection<ClipboardCardModel> _items = new();
    private IntPtr _previousForegroundHwnd = IntPtr.Zero;
    private uint _originFormatId;
    private uint _lastWrittenSeq;
    private bool _isPinned;

    public DockWindow()
    {
        InitializeComponent();
        CardList.ItemsSource = _items;
        SourceInitialized += OnSourceInitialized;
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        // 默认 WS_EX_NOACTIVATE 不抢原应用焦点
        var exStyle = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE);
        Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, exStyle | Win32Native.WS_EX_NOACTIVATE | Win32Native.WS_EX_TOOLWINDOW);

        _originFormatId = Win32Native.RegisterClipboardFormat("PurePasteOrigin");
        Win32Native.AddClipboardFormatListener(hwnd);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);

        var area = SystemParameters.WorkArea;
        Width = Math.Min(area.Width - 32, 1260);
        Left = area.Left + (area.Width - Width) / 2;
        Top = area.Bottom - Height - 14;
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Win32Native.WM_CLIPBOARDUPDATE)
        {
            HandleClipboardUpdate();
        }
        return IntPtr.Zero;
    }

    private void HandleClipboardUpdate()
    {
        var seq = Win32Native.GetClipboardSequenceNumber();
        if (seq == _lastWrittenSeq) return; // 第 1 层防回环：序列号匹配 0ms 拦截

        for (var attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                if (Clipboard.ContainsData("PurePasteOrigin")) return; // 第 1 层防回环：私有格式 Marker
                if (Clipboard.ContainsText())
                {
                    var text = Clipboard.GetText();
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        _items.Insert(0, new ClipboardCardModel(
                            Guid.NewGuid().ToString(),
                            "文本",
                            $"{DateTime.Now:HH:mm} · {Environment.MachineName}",
                            text.Length > 256 ? text[..256] : text,
                            $"{text.Length} 字符",
                            text
                        ));
                    }
                }
                break;
            }
            catch
            {
                Thread.Sleep(40); // Windows 截图工具锁剪贴板短重试
            }
        }
    }

    private void SearchBox_GotFocus(object sender, RoutedEventArgs e)
    {
        // 搜索态记录原前景窗口并临时激活以完整支持中文 IME 输入法
        var fg = Win32Native.GetForegroundWindow();
        var selfHwnd = new WindowInteropHelper(this).Handle;
        if (fg != IntPtr.Zero && fg != selfHwnd) _previousForegroundHwnd = fg;
    }

    private void SearchBox_TextChanged(object sender, System.Windows.Controls.TextChangedEventArgs e) { }
    private void FilterAll_Click(object sender, RoutedEventArgs e) { }
    private void FilterText_Click(object sender, RoutedEventArgs e) { }
    private void FilterImage_Click(object sender, RoutedEventArgs e) { }
    private void FilterFiles_Click(object sender, RoutedEventArgs e) { }
    private void FilterFavorite_Click(object sender, RoutedEventArgs e) { }
    private void PinButton_Click(object sender, RoutedEventArgs e) => _isPinned = !_isPinned;
    private void SettingsButton_Click(object sender, RoutedEventArgs e) => MessageBox.Show("PurePaste 设置页（.NET 10 LTS WPF）", "PurePaste");
    private void MenuPaste_Click(object sender, RoutedEventArgs e) { if (_previousForegroundHwnd != IntPtr.Zero) Win32Native.SetForegroundWindow(_previousForegroundHwnd); }
    private void MenuPastePlain_Click(object sender, RoutedEventArgs e) { }
    private void MenuCopy_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: ClipboardCardModel m })
        {
            var data = new DataObject();
            data.SetText(m.FullContent);
            data.SetData("PurePasteOrigin", m.Id);
            Clipboard.SetDataObject(data, true);
            _lastWrittenSeq = Win32Native.GetClipboardSequenceNumber();
        }
    }
    private void MenuFavorite_Click(object sender, RoutedEventArgs e) { }
    private void MenuPin_Click(object sender, RoutedEventArgs e) { }
    private void MenuDelete_Click(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: ClipboardCardModel m }) _items.Remove(m);
    }
}
