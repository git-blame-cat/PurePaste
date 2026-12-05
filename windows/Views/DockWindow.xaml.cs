using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using PurePaste.Clipboard;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public sealed record CardActionModel(string Name, string ShortLabel);
public sealed record GroupTabModel(string Id, string DisplayName);

public sealed class ClipboardCardModel : INotifyPropertyChanged
{
    private bool _isSelected;
    private bool _isHovered;
    public ClipboardCardRow Row { get; }
    public string Id => Row.Id;
    public string TypeLabel => Row.SubKind switch { "html" => "富文本 · HTML", "rtf" => "富文本 · RTF", "url" => "链接", "email" => "邮箱", "color" => "颜色", "path" => "路径", _ => Row.Kind switch { "text" => "文本", "image" => "图片", _ => "文件" } };
    public string Subtitle { get; }
    public string DisplaySummary { get; }
    public string NoteText => string.IsNullOrWhiteSpace(Row.Note) ? string.Empty : "备注 · " + Row.Note;
    public string FooterLeft { get; }
    public string AccentStart => Row.AccentStart ?? "#2563EB";
    public string AccentEnd => Row.AccentEnd ?? "#7C3AED";
    public string SourceInitial => string.IsNullOrWhiteSpace(Row.SourceAppName) ? "?" : Row.SourceAppName[..1].ToUpper(CultureInfo.CurrentCulture);
    public string? ThumbnailPath { get; }
    public string SearchQuery { get; }
    public string SyncStatus => $"{(Row.LanDelivered ? "LAN✓" : "LAN·")}　{(Row.HubAcknowledged ? "云✓" : "云·")}{(Row.IsTransferring ? "　↕" : string.Empty)}{(Row.LastError is null ? string.Empty : "　!")}";
    public string RemoteActionText => Row.RemoteFileState switch { "downloading" => "正在下载（点击查看/取消）", "failed" => "下载失败，点击重试", _ => "远端文件，点击下载" };
    public Visibility RemoteActionVisibility => Row.RemoteFileState is null ? Visibility.Collapsed : Visibility.Visible;
    public IReadOnlyList<CardActionModel> Actions { get; }
    public Visibility ActionsVisibility => _isHovered || AlwaysShowActions ? Visibility.Visible : Visibility.Hidden;
    public bool AlwaysShowActions { get; }
    public bool IsSelected { get => _isSelected; set { if (_isSelected == value) return; _isSelected = value; Changed(); } }

    public ClipboardCardModel(ClipboardCardRow row, RuntimeSettings settings, string dataRoot, string searchQuery)
    {
        Row = row;
        SearchQuery = searchQuery;
        DisplaySummary = row.IsSensitive && settings.RedactSecrets ? "••••••　敏感内容已脱敏" : row.Summary;
        Subtitle = $"{FriendlyTime(row.UpdatedAt)} · {row.ContentDeviceName} · {row.SourceAppName}";
        FooterLeft = row.Kind == "text" ? $"使用 {row.UseCount} 次" : row.Width is not null ? $"{row.Width}×{row.Height} · {FormatSize(row.SizeBytes ?? 0)}" : FormatSize(row.SizeBytes ?? 0);
        if (!string.IsNullOrWhiteSpace(row.ThumbnailFile))
        {
            var full = Path.GetFullPath(Path.Combine(dataRoot, row.ThumbnailFile));
            if (full.StartsWith(Path.GetFullPath(dataRoot) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase) && File.Exists(full)) ThumbnailPath = full;
        }
        AlwaysShowActions = settings.AlwaysShowCardActions;
        Actions = settings.CardActions.Take(12).Select(name => new CardActionModel(name, ShortAction(name))).ToArray();
    }

    public void SetHovered(bool value) { if (_isHovered == value) return; _isHovered = value; Changed(nameof(ActionsVisibility)); }
    public event PropertyChangedEventHandler? PropertyChanged;
    private void Changed([CallerMemberName] string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    private static string ShortAction(string value) => value switch { "复制" => "复", "粘贴" => "贴", "纯文本粘贴" => "纯贴", "粘贴路径" => "路径", "复制纯文本" => "纯复", "打开链接" => "开", "发邮件" => "邮", "资源管理器" => "夹", "备注" => "注", "收藏" => "藏", "置顶" => "顶", "删除" => "删", _ => value[..Math.Min(2, value.Length)] };
    private static string FriendlyTime(string value) => DateTimeOffset.TryParse(value, out var time) ? time.ToLocalTime().ToString(time.LocalDateTime.Date == DateTime.Today ? "今日 HH:mm" : time.Year == DateTime.Today.Year ? "MM-dd HH:mm" : "yyyy-MM-dd HH:mm") : value;
    private static string FormatSize(long bytes) => bytes < 1024 ? $"{bytes} B" : bytes < 1024 * 1024 ? $"{bytes / 1024d:F1} KiB" : $"{bytes / 1024d / 1024d:F1} MiB";
}

public partial class DockWindow : Window
{
    private static readonly string[] Scopes = ["全部", "文本", "图片", "文件", "收藏"];
    private readonly ObservableCollection<ClipboardCardModel> _items = [];
    private readonly WindowsUiStore _uiStore;
    private readonly ClipboardCaptureService _capture;
    private readonly LocalMutationService _mutations;
    private readonly string _dataRoot;
    private RuntimeSettings _settings;
    private CancellationTokenSource? _reloadCancellation;
    private DispatcherTimer? _hoverTimer;
    private ClipboardCardModel? _hoverCard;
    private IntPtr _returnForeground;
    private string _scope = "全部";
    private string? _groupId;
    private bool _isPinned;
    private bool _editing;
    private bool _materialEnabled;
    private GlobalShortcutService? _shortcuts;

    public DockWindow(WindowsUiStore uiStore, ClipboardCaptureService capture, LocalMutationService mutations, RuntimeSettings settings, string dataRoot)
    {
        _uiStore = uiStore; _capture = capture; _mutations = mutations; _settings = settings; _dataRoot = dataRoot;
        InitializeComponent();
        CardList.ItemsSource = _items;
        Height = Math.Clamp(settings.DockHeight, MinHeight, MaxHeight);
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SelectSort(settings.DefaultSort);
        SourceInitialized += OnSourceInitialized;
        Closed += OnClosed;
        Loaded += async (_, _) => { await ReloadFiltersAsync(); await ReloadAsync(); };
    }

    private App AppHost => (App)Application.Current;
    public void ApplySettings(RuntimeSettings settings)
    {
        _settings = settings;
        ShowInTaskbar = settings.ShowTaskbarIcon;
        SelectSort(settings.DefaultSort);
        _shortcuts?.Configure(settings);
        _ = ReloadAsync();
    }

    public void ToggleVisibility()
    {
        if (IsVisible) { HideDock(); return; }
        CaptureReturnForeground();
        PositionWindow();
        Show();
        if (_settings.FocusSearchOnOpen) BeginEditing(SearchBox);
    }

    public void ShowDock()
    {
        if (!IsVisible) { CaptureReturnForeground(); PositionWindow(); Show(); }
        _ = ReloadAsync();
    }

    public async Task ReloadAsync()
    {
        _reloadCancellation?.Cancel();
        _reloadCancellation?.Dispose();
        _reloadCancellation = new CancellationTokenSource();
        var cancellation = _reloadCancellation.Token;
        try
        {
            await Task.Delay(80, cancellation);
            var source = SourceFilter.SelectedValue as string;
            if (string.IsNullOrEmpty(source)) source = null;
            var sort = (SortSelector.SelectedItem as ComboBoxItem)?.Content?.ToString() ?? _settings.DefaultSort;
            var rows = await _uiStore.QueryCardsAsync(new UiQuery(SearchBox.Text, _scope, source, _groupId, sort), cancellation);
            var selectedId = Selected?.Id;
            _items.Clear();
            foreach (var row in rows) _items.Add(new ClipboardCardModel(row, _settings, _dataRoot, SearchBox.Text));
            SelectById(selectedId ?? _items.FirstOrDefault()?.Id);
            ResultCount.Text = $"{_items.Count} 条结果";
            FilterHint.Text = _groupId is null ? _scope : "分组筛选";
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
    }

    private async Task ReloadFiltersAsync()
    {
        var selectedSource = SourceFilter.SelectedValue as string;
        var sources = await _uiStore.GetSourceApplicationsAsync();
        SourceFilter.ItemsSource = new[] { new SourceApplicationRow(string.Empty, "全部来源", 0) }.Concat(sources).ToArray();
        SourceFilter.SelectedValue = selectedSource ?? string.Empty;
        var groups = await _uiStore.GetGroupsAsync();
        GroupTabs.ItemsSource = groups.Where(group => !group.IsHidden).Select(group => new GroupTabModel(group.Id, $"{group.Icon} {group.Name}")).ToArray();
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var hwnd = new WindowInteropHelper(this).Handle;
        SetNoActivate(hwnd, true);
        _materialEnabled = WindowMaterialService.Apply(hwnd);
        ApplyMaterialBackground();
        Win32Native.RegisterClipboardFormat(ClipboardCaptureService.OriginFormat);
        Win32Native.AddClipboardFormatListener(hwnd);
        HwndSource.FromHwnd(hwnd)?.AddHook(WndProc);
        _shortcuts = new GlobalShortcutService(this, ToggleVisibility, AppHost.ShowSettings);
        _shortcuts.Configure(_settings);
        PositionWindow();
    }

    private void OnClosed(object? sender, EventArgs e)
    {
        _shortcuts?.Dispose();
        var hwnd = new WindowInteropHelper(this).Handle;
        if (hwnd != IntPtr.Zero) Win32Native.RemoveClipboardFormatListener(hwnd);
        _reloadCancellation?.Cancel(); _reloadCancellation?.Dispose();
    }

    private IntPtr WndProc(IntPtr hwnd, int message, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (message == Win32Native.WM_CLIPBOARDUPDATE) _capture.NotifyClipboardChanged(Win32Native.GetClipboardSequenceNumber());
        if (message is Win32Native.WM_SYSKEYDOWN or Win32Native.WM_SYSKEYUP) handled = true;
        return IntPtr.Zero;
    }

    private void PositionWindow()
    {
        var area = SystemParameters.WorkArea;
        Width = Math.Min(area.Width - 32, 1260);
        if (_settings.WindowPosition == "屏幕居中") { Left = area.Left + (area.Width - Width) / 2; Top = area.Top + (area.Height - Height) / 2; }
        else if (_settings.WindowPosition != "记住上次位置") { Left = area.Left + (area.Width - Width) / 2; Top = area.Bottom - Height - 14; }
    }

    private void CaptureReturnForeground()
    {
        var self = new WindowInteropHelper(this).Handle;
        var foreground = Win32Native.GetForegroundWindow();
        _returnForeground = foreground != IntPtr.Zero && foreground != self ? foreground : IntPtr.Zero;
    }

    private void ApplyMaterialBackground()
    {
        if (_materialEnabled)
        {
            Background = Brushes.Transparent;
            RootSurface.Background = Brushes.Transparent;
            return;
        }
        SetResourceReference(BackgroundProperty, "ApplicationPageBackgroundThemeBrush");
        RootSurface.SetResourceReference(Border.BackgroundProperty, "ApplicationPageBackgroundThemeBrush");
    }

    private void BeginEditing(Control target)
    {
        if (!_editing)
        {
            var self = new WindowInteropHelper(this).Handle;
            var foreground = Win32Native.GetForegroundWindow();
            if (foreground != IntPtr.Zero && foreground != self) _returnForeground = foreground;
            SetNoActivate(self, false);
            Win32Native.SetForegroundWindow(self);
            Activate();
            _editing = true;
        }
        Dispatcher.BeginInvoke(() => { target.Focus(); Keyboard.Focus(target); }, DispatcherPriority.Input);
    }

    private void EndEditing(bool restoreForeground)
    {
        if (!_editing) return;
        Keyboard.ClearFocus();
        SetNoActivate(new WindowInteropHelper(this).Handle, true);
        _editing = false;
        if (restoreForeground && _returnForeground != IntPtr.Zero) Win32Native.SetForegroundWindow(_returnForeground);
    }

    private static void SetNoActivate(IntPtr hwnd, bool enabled)
    {
        var style = Win32Native.GetWindowLong(hwnd, Win32Native.GWL_EXSTYLE) | Win32Native.WS_EX_TOOLWINDOW;
        style = enabled ? style | Win32Native.WS_EX_NOACTIVATE : style & ~Win32Native.WS_EX_NOACTIVATE;
        Win32Native.SetWindowLong(hwnd, Win32Native.GWL_EXSTYLE, style);
    }

    private void HideDock()
    {
        EndEditing(true);
        if (_settings.ClearSearchOnHide) SearchBox.Clear();
        Hide();
    }

    private ClipboardCardModel? Selected => _items.FirstOrDefault(item => item.IsSelected);
    private void SelectById(string? id) { foreach (var item in _items) item.IsSelected = item.Id == id; }

    private async Task ExecuteActionAsync(string action, ClipboardCardModel? model = null)
    {
        model ??= Selected;
        if (model is null) return;
        var detail = await _uiStore.GetDetailAsync(model.Id);
        if (detail is null) return;
        switch (action)
        {
            case "复制": await WriteClipboardAsync(detail, _settings.CopyPlain, false); PlayCopySound(); if (_settings.CopyThenHideWindow) HideDock(); break;
            case "复制纯文本": await WriteClipboardAsync(detail, true, false); PlayCopySound(); if (_settings.CopyThenHideWindow) HideDock(); break;
            case "粘贴": await PasteAsync(detail, _settings.PastePlain, detail.Kind == "files" && _settings.PasteFilesAsPath); break;
            case "纯文本粘贴": await PasteAsync(detail, true, false); break;
            case "粘贴路径": await PasteAsync(detail, true, true); break;
            case "打开链接": OpenContent(detail, false); break;
            case "发邮件": OpenContent(detail, true); break;
            case "资源管理器": RevealContent(detail); break;
            case "备注": await EditNoteAsync(model, detail); break;
            case "收藏": if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_favorite"] = !model.Row.IsFavorite })) await ReloadAsync(); break;
            case "置顶": if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_pinned"] = !model.Row.IsPinned })) await ReloadAsync(); break;
            case "删除": await DeleteAsync(model); break;
        }
    }

    private async Task WriteClipboardAsync(ClipboardDetailRow detail, bool plain, bool paths)
    {
        if (detail.Kind == "text")
        {
            if (!plain && detail.RichContent is not null && detail.SubKind is "html" or "rtf") await _capture.WriteRichTextAsync(detail.Content, detail.RichContent, detail.SubKind);
            else await _capture.WriteTextAsync(detail.Content, detail.Id);
            return;
        }
        if (detail.Kind == "files")
        {
            var files = JsonSerializer.Deserialize<string[]>(detail.Content) ?? [];
            if (paths) await _capture.WriteTextAsync(string.Join(Environment.NewLine, files), detail.Id); else await _capture.WriteFilesAsync(files);
            return;
        }
        var imagePath = ResolveDataPath(detail.Content);
        if (!File.Exists(imagePath)) throw new FileNotFoundException("图片尚未下载。", imagePath);
        using var stream = File.OpenRead(imagePath);
        var image = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad); image.Freeze();
        await _capture.WriteImageAsync(image);
    }

    private async Task PasteAsync(ClipboardDetailRow detail, bool plain, bool paths)
    {
        if (_returnForeground == IntPtr.Zero)
        {
            MessageBox.Show(this, "未找到可恢复的目标窗口，请重新唤出 PurePaste 后再粘贴。", "无法粘贴", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        if (UacHandoffService.TargetNeedsElevation(_returnForeground))
        {
            var answer = MessageBox.Show(this, "目标窗口正在以管理员权限运行。Windows 会阻止当前权限的 PurePaste 向其发送粘贴按键。是否以管理员权限重启 PurePaste？", "需要权限交接", MessageBoxButton.YesNo, MessageBoxImage.Information);
            if (answer == MessageBoxResult.Yes && UacHandoffService.RestartElevated()) AppHost.ExitApplication();
            return;
        }
        await WriteClipboardAsync(detail, plain, paths);
        EndEditing(false);
        Hide();
        if (!await RestoreForegroundAsync(_returnForeground))
        {
            Show();
            MessageBox.Show(this, "Windows 未能在限定时间内恢复目标窗口焦点，已取消按键注入。", "无法粘贴", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        Win32Native.SendPasteShortcut();
    }

    private static async Task<bool> RestoreForegroundAsync(IntPtr target)
    {
        for (var attempt = 0; attempt < 6; attempt++)
        {
            Win32Native.SetForegroundWindow(target);
            await Task.Delay(20);
            if (Win32Native.GetForegroundWindow() == target) return true;
        }
        return false;
    }

    private void PlayCopySound()
    {
        if (_settings.CopySound) System.Media.SystemSounds.Asterisk.Play();
    }

    private async Task EditNoteAsync(ClipboardCardModel model, ClipboardDetailRow detail)
    {
        BeginEditing(SearchBox);
        var note = DialogSupport.Prompt(this, "备注", "为此条目添加备注：", detail.Note, true);
        if (note is not null && await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["note"] = string.IsNullOrWhiteSpace(note) ? null : note.Trim() })) await ReloadAsync();
    }

    private async Task DeleteAsync(ClipboardCardModel model)
    {
        if ((model.Row.IsFavorite && !_settings.DeleteFavoriteItems) || (model.Row.IsPinned && !_settings.DeletePinnedItems)) { MessageBox.Show(this, "当前删除保护策略不允许删除该条目。", "删除保护", MessageBoxButton.OK, MessageBoxImage.Information); return; }
        if ((_settings.ConfirmDelete || model.Row.IsFavorite || model.Row.IsPinned) && MessageBox.Show(this, "确定删除此条剪贴板记录吗？", "确认删除", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
        if (await _mutations.DeleteAsync(model.Id, _settings.DeleteFavoriteItems, _settings.DeleteFavoriteItemsOnlyInFavoriteGroup, _scope == "收藏")) await ReloadAsync();
    }

    private void OpenContent(ClipboardDetailRow detail, bool email)
    {
        var target = detail.Content.Trim();
        if (email && !target.StartsWith("mailto:", StringComparison.OrdinalIgnoreCase)) target = "mailto:" + target;
        if (!email && !Uri.TryCreate(target, UriKind.Absolute, out _)) return;
        Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
    }

    private void RevealContent(ClipboardDetailRow detail)
    {
        var path = detail.Kind == "files" ? JsonSerializer.Deserialize<string[]>(detail.Content)?.FirstOrDefault() : detail.Kind == "image" ? ResolveDataPath(detail.Content) : null;
        if (path is null || (!File.Exists(path) && !Directory.Exists(path))) return;
        Process.Start(new ProcessStartInfo("explorer.exe", File.Exists(path) ? $"/select,\"{path}\"" : $"\"{path}\"") { UseShellExecute = true });
    }

    private string ResolveDataPath(string relative)
    {
        var full = Path.GetFullPath(Path.Combine(_dataRoot, relative));
        if (!full.StartsWith(Path.GetFullPath(_dataRoot) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new InvalidDataException("path_escape");
        return full;
    }

    private void SearchBox_PreviewMouseDown(object sender, MouseButtonEventArgs e) => BeginEditing(SearchBox);
    private void SearchBox_GotKeyboardFocus(object sender, KeyboardFocusChangedEventArgs e) => BeginEditing(SearchBox);
    private async void SearchBox_TextChanged(object sender, TextChangedEventArgs e) => await ReloadAsync();
    private async void ScopeButton_Click(object sender, RoutedEventArgs e) { _scope = Convert.ToString(((Button)sender).Tag) ?? "全部"; _groupId = null; await ReloadAsync(); }
    private async void GroupButton_Click(object sender, RoutedEventArgs e) { _groupId = Convert.ToString(((Button)sender).Tag); await ReloadAsync(); }
    private async void SourceFilter_SelectionChanged(object sender, SelectionChangedEventArgs e) { if (IsLoaded) await ReloadAsync(); }
    private async void SortSelector_SelectionChanged(object sender, SelectionChangedEventArgs e) { if (IsLoaded) await ReloadAsync(); }
    private void PinButton_Click(object sender, RoutedEventArgs e) { _isPinned = !_isPinned; PinButton.Content = _isPinned ? "已置顶" : "置顶"; }
    private void SettingsButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowSettings();
    private void TransfersButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowTransferCenter();
    private void LanStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowLanStatus();
    private void CloudStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowCloudStatus();
    private void ShortcutHelp_Click(object sender, RoutedEventArgs e) => ManagementWindows.ShowShortcutHelp(this);
    private void ManageGroups_Click(object sender, RoutedEventArgs e) => AppHost.ShowGroupManager();
    private async void ContextAction_Click(object sender, RoutedEventArgs e) { if (sender is MenuItem { Tag: string action, DataContext: ClipboardCardModel model }) await ExecuteActionAsync(action, model); }
    private async void CardAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string action } button) return;
        var card = FindAncestor<Border>(button)?.DataContext as ClipboardCardModel;
        await ExecuteActionAsync(action, card);
    }
    private async void RemoteDownload_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        if (model.Row.RemoteFileState == "downloading") AppHost.ShowTransferCenter();
        else { await _uiStore.RequestItemDownloadAsync(model.Id); AppHost.SignalSync(); await ReloadAsync(); }
    }
    private void Card_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        SelectById(model.Id);
        var trigger = (_settings.ClickAction.StartsWith("单击", StringComparison.Ordinal) && e.ClickCount == 1) || (_settings.ClickAction.StartsWith("双击", StringComparison.Ordinal) && e.ClickCount == 2);
        if (trigger) _ = ExecuteActionAsync(_settings.ClickAction.Contains("复制", StringComparison.Ordinal) ? "复制" : "粘贴", model);
    }
    private void Card_MouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Middle || sender is not Border { DataContext: ClipboardCardModel model }) return;
        var action = _settings.MiddleClickAction switch { "粘贴" => "粘贴", "纯文本粘贴" => "纯文本粘贴", "复制" => "复制", "纯文本复制" => "复制纯文本", _ => null };
        if (action is not null) _ = ExecuteActionAsync(action, model);
    }
    private void Card_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        model.SetHovered(true); _hoverCard = model;
        if (!_settings.HoverPreview) return;
        _hoverTimer?.Stop(); _hoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(_settings.HoverPreviewDelayMs) };
        _hoverTimer.Tick += async (_, _) => { _hoverTimer?.Stop(); if (_hoverCard == model && IsVisible) await AppHost.ShowPreviewAsync(model.Id, this); };
        _hoverTimer.Start();
    }
    private void Card_MouseLeave(object sender, MouseEventArgs e) { if (sender is Border { DataContext: ClipboardCardModel model }) model.SetHovered(false); _hoverCard = null; _hoverTimer?.Stop(); }
    private void HeightThumb_DragDelta(object sender, System.Windows.Controls.Primitives.DragDeltaEventArgs e) { var bottom = Top + Height; Height = Math.Clamp(Height - e.VerticalChange, MinHeight, MaxHeight); Top = bottom - Height; }
    private void HeightThumb_DragCompleted(object sender, System.Windows.Controls.Primitives.DragCompletedEventArgs e) => AppHost.SaveDockHeight(Height);
    private void Window_Deactivated(object sender, EventArgs e) { if (!_isPinned && !_editing && !OwnedWindows.Cast<Window>().Any(window => window.IsVisible)) HideDock(); }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        var control = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);
        if (control && e.Key == Key.F) { BeginEditing(SearchBox); e.Handled = true; return; }
        if (control && e.Key == Key.K) { ManagementWindows.ShowShortcutHelp(this); e.Handled = true; return; }
        if (control && e.Key == Key.O) { await ExecuteActionAsync("打开链接"); e.Handled = true; return; }
        if (control && e.Key == Key.M) { await ExecuteActionAsync("备注"); e.Handled = true; return; }
        if (control && e.Key == Key.D) { await ExecuteActionAsync("收藏"); e.Handled = true; return; }
        if (control && e.Key == Key.T) { await ExecuteActionAsync("置顶"); e.Handled = true; return; }
        if (control && e.Key == Key.Enter) { await ExecuteActionAsync("纯文本粘贴"); e.Handled = true; return; }
        if (control && e.Key == Key.C) { await ExecuteActionAsync("复制"); e.Handled = true; return; }
        if (control && e.Key == Key.Q) { _scope = _scope == "收藏" ? "全部" : "收藏"; await ReloadAsync(); e.Handled = true; return; }
        if (control && e.Key == Key.N) { AppHost.ShowGroupManager(); e.Handled = true; return; }
        if (control && e.Key == Key.P) { PinButton_Click(PinButton, new RoutedEventArgs()); e.Handled = true; return; }
        if (control && e.Key == Key.OemComma) { AppHost.ShowSettings(); e.Handled = true; return; }
        if (control && (e.Key is >= Key.D0 and <= Key.D9)) { var index = e.Key == Key.D0 ? 9 : e.Key - Key.D1; if (index < _items.Count) await ExecuteActionAsync("粘贴", _items[index]); e.Handled = true; return; }
        if (e.Key == Key.Enter) { await ExecuteActionAsync("粘贴"); e.Handled = true; return; }
        if (e.Key == Key.Delete || (control && e.Key == Key.Back)) { await ExecuteActionAsync("删除"); e.Handled = true; return; }
        if (e.Key == Key.Space && _settings.SpacePreview && Selected is { } selected) { await AppHost.ShowPreviewAsync(selected.Id, this); e.Handled = true; return; }
        if (e.Key is Key.Up or Key.Down) { MoveSelection(e.Key == Key.Down ? 1 : -1); e.Handled = true; return; }
        if (e.Key is Key.Left or Key.Right) { var index = Array.IndexOf(Scopes, _scope); index = (index + (e.Key == Key.Right ? 1 : -1) + Scopes.Length) % Scopes.Length; _scope = Scopes[index]; _groupId = null; await ReloadAsync(); e.Handled = true; return; }
        if (e.Key == Key.Escape) { if (!string.IsNullOrEmpty(SearchBox.Text)) SearchBox.Clear(); else HideDock(); e.Handled = true; }
    }

    private void MoveSelection(int delta)
    {
        if (_items.Count == 0) return;
        var index = Selected is null ? 0 : _items.IndexOf(Selected);
        index = Math.Clamp(index + delta, 0, _items.Count - 1);
        SelectById(_items[index].Id);
        if (CardList.ItemContainerGenerator.ContainerFromIndex(index) is FrameworkElement element) element.BringIntoView();
    }

    private void SelectSort(string value)
    {
        foreach (var item in SortSelector.Items.OfType<ComboBoxItem>()) if (string.Equals(item.Content?.ToString(), value, StringComparison.Ordinal)) { SortSelector.SelectedItem = item; return; }
    }

    private static T? FindAncestor<T>(DependencyObject start) where T : DependencyObject
    {
        for (var current = start; current is not null; current = System.Windows.Media.VisualTreeHelper.GetParent(current)) if (current is T match) return match;
        return null;
    }
}
