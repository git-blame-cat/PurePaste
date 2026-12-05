using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Interop;
using PurePaste.Clipboard;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public sealed record ClipboardCardModel(string Id,string TypeLabel,string Subtitle,string Summary,string FooterLeft,bool IsSensitive);

public partial class DockWindow : Window
{
    private readonly ObservableCollection<ClipboardCardModel> _items=[];private readonly PurePasteDatabase _database;private readonly ClipboardCaptureService _capture;private readonly ClipboardPolicy _policy;private readonly LocalMutationService _mutations;private IntPtr _previousForegroundHwnd=IntPtr.Zero;private bool _isPinned;
    public DockWindow(PurePasteDatabase database,ClipboardCaptureService capture,ClipboardPolicy policy,LocalMutationService mutations)
    {_database=database;_capture=capture;_policy=policy;_mutations=mutations;InitializeComponent();CardList.ItemsSource=_items;SourceInitialized+=OnSourceInitialized;Closed+=OnClosed;Loaded+=async(_,_)=>await ReloadAsync();}

    private void OnSourceInitialized(object? sender,EventArgs e)
    {
        var hwnd=new WindowInteropHelper(this).Handle;var style=Win32Native.GetWindowLong(hwnd,Win32Native.GWL_EXSTYLE);Win32Native.SetWindowLong(hwnd,Win32Native.GWL_EXSTYLE,style|Win32Native.WS_EX_NOACTIVATE|Win32Native.WS_EX_TOOLWINDOW);
        if(Environment.OSVersion.Version.Build>=22621){var backdrop=2;Win32Native.DwmSetWindowAttribute(hwnd,Win32Native.DWMWA_SYSTEMBACKDROP_TYPE,ref backdrop,sizeof(int));}
        Win32Native.RegisterClipboardFormat(ClipboardCaptureService.OriginFormat);Win32Native.AddClipboardFormatListener(hwnd);HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
        var area=SystemParameters.WorkArea;Width=Math.Min(area.Width-32,1260);Left=area.Left+(area.Width-Width)/2;Top=area.Bottom-Height-14;
    }
    private void OnClosed(object? sender,EventArgs e){var hwnd=new WindowInteropHelper(this).Handle;if(hwnd!=IntPtr.Zero)Win32Native.RemoveClipboardFormatListener(hwnd);}
    private IntPtr WndProc(IntPtr hwnd,int msg,IntPtr wParam,IntPtr lParam,ref bool handled){if(msg==Win32Native.WM_CLIPBOARDUPDATE)_capture.NotifyClipboardChanged(Win32Native.GetClipboardSequenceNumber());return IntPtr.Zero;}

    public async Task ReloadAsync(string? query=null)
    {
        var rows=await _database.QueryListAsync(query);await Dispatcher.InvokeAsync(()=>{_items.Clear();foreach(var item in rows){var summary=item.IsSensitive&&_policy.MaskSensitiveItems?"••••••":item.Summary;_items.Add(new ClipboardCardModel(item.Id,item.Kind switch{"text"=>"文本","image"=>"图片",_=>"文件"},$"{item.UpdatedAt} · {item.ContentDeviceName}",summary,item.SizeBytes is null?"":FormatSize(item.SizeBytes.Value),item.IsSensitive));}});
    }
    private static string FormatSize(long bytes)=>bytes<1024?$"{bytes} B":bytes<1024*1024?$"{bytes/1024d:F1} KiB":$"{bytes/1024d/1024d:F1} MiB";
    private void SearchBox_GotFocus(object sender,RoutedEventArgs e){var foreground=Win32Native.GetForegroundWindow();var self=new WindowInteropHelper(this).Handle;if(foreground!=IntPtr.Zero&&foreground!=self)_previousForegroundHwnd=foreground;}
    private async void SearchBox_TextChanged(object sender,System.Windows.Controls.TextChangedEventArgs e)=>await ReloadAsync(SearchBox.Text);
    private void FilterAll_Click(object sender,RoutedEventArgs e){_ = ReloadAsync(SearchBox.Text);}private void FilterText_Click(object sender,RoutedEventArgs e){}private void FilterImage_Click(object sender,RoutedEventArgs e){}private void FilterFiles_Click(object sender,RoutedEventArgs e){}private void FilterFavorite_Click(object sender,RoutedEventArgs e){}
    private void PinButton_Click(object sender,RoutedEventArgs e)=>_isPinned=!_isPinned;
    private void SettingsButton_Click(object sender,RoutedEventArgs e)=>MessageBox.Show("PurePaste 设置页将在 Windows 4B 完成。","PurePaste");
    private void MenuPaste_Click(object sender,RoutedEventArgs e){if(_previousForegroundHwnd!=IntPtr.Zero)Win32Native.SetForegroundWindow(_previousForegroundHwnd);}private void MenuPastePlain_Click(object sender,RoutedEventArgs e){}
    private async void MenuCopy_Click(object sender,RoutedEventArgs e){if(sender is FrameworkElement{DataContext:ClipboardCardModel model}){var content=await _database.GetContentAsync(model.Id);if(content is not null&&content.Value.Kind=="text")await _capture.WriteTextAsync(content.Value.Content,model.Id);}}
    private void MenuFavorite_Click(object sender,RoutedEventArgs e){}private void MenuPin_Click(object sender,RoutedEventArgs e){}
    private async void MenuDelete_Click(object sender,RoutedEventArgs e){if(sender is FrameworkElement{DataContext:ClipboardCardModel model}&&await _mutations.DeleteAsync(model.Id,_policy.DeleteFavoriteItems,_policy.DeleteFavoriteItemsOnlyInFavoriteGroup,false))await ReloadAsync(SearchBox.Text);}
}
