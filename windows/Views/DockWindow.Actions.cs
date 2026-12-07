using System.Diagnostics;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Color = System.Windows.Media.Color;
using ContextMenu = System.Windows.Controls.ContextMenu;
using PurePaste.Platform;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public partial class DockWindow
{
    private async Task ExecuteActionAsync(string action, ClipboardCardModel? model = null)
    {
        model ??= Selected;
        if (model is null) return;
        var detail = await _uiStore.GetDetailAsync(model.Id);
        if (detail is null) return;

        switch (action)
        {
            case "复制":
            case "复制纯文本":
                if (await EnsureLocalOrPromptDownloadAsync(model, detail)) break;
                await WriteClipboardAsync(detail, action == "复制纯文本" || _settings.CopyPlain, false);
                await _mutations.RecordReuseAsync(detail.Id, _settings.UpdateOnReuse);
                PlayCopySound();
                if (_settings.CopyThenHideWindow) HideDock();
                else ScheduleReload();
                break;

            case "粘贴":
                if (await EnsureLocalOrPromptDownloadAsync(model, detail)) break;
                await PasteAsync(detail, _settings.PastePlain, detail.Kind == "files" && _settings.PasteFilesAsPath);
                break;

            case "纯文本粘贴":
                if (await EnsureLocalOrPromptDownloadAsync(model, detail)) break;
                await PasteAsync(detail, true, false);
                break;

            case "粘贴路径":
                if (await EnsureLocalOrPromptDownloadAsync(model, detail)) break;
                await PasteAsync(detail, true, true);
                break;

            case "打开链接":
                OpenContent(detail, false);
                break;

            case "发邮件":
                OpenContent(detail, true);
                break;

            case "资源管理器":
                RevealContent(detail);
                break;

            case "备注":
                await EditNoteAsync(model, detail);
                break;

            case "收藏":
                if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_favorite"] = !model.Row.IsFavorite }))
                    await ReloadAsync();
                break;

            case "置顶":
                if (await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["is_pinned"] = !model.Row.IsPinned }))
                    await ReloadAsync();
                break;

            case "删除":
                await DeleteAsync(model);
                break;
        }
    }

    private async Task WriteClipboardAsync(ClipboardDetailRow detail, bool plain, bool paths)
    {
        if (detail.Kind == "text")
        {
            if (!plain && detail.RichContent is not null && detail.SubKind is "html" or "rtf")
                await _capture.WriteRichTextAsync(detail.Content, detail.RichContent, detail.SubKind, default, detail.IsSensitive);
            else
                await _capture.WriteTextAsync(detail.Content, detail.Id, default, detail.IsSensitive);
            return;
        }

        if (detail.Kind == "files")
        {
            var files = JsonSerializer.Deserialize<string[]>(detail.Content) ?? [];
            if (paths) await _capture.WriteTextAsync(string.Join(Environment.NewLine, files), detail.Id, default, detail.IsSensitive);
            else await _capture.WriteFilesAsync(files);
            return;
        }

        var imagePath = ResolveDataPath(detail.Content);
        if (!File.Exists(imagePath)) throw new FileNotFoundException("图片尚未下载。", imagePath);
        using var stream = File.OpenRead(imagePath);
        var image = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        image.Freeze();
        await _capture.WriteImageAsync(image, default, detail.IsSensitive);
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
            var answer = MessageBox.Show(
                this,
                "目标窗口正在以管理员权限运行。Windows 会阻止当前权限的 PurePaste 向其发送粘贴按键。是否以管理员权限重启 PurePaste？",
                "需要权限交接", MessageBoxButton.YesNo, MessageBoxImage.Information);
            if (answer == MessageBoxResult.Yes && UacHandoffService.RestartElevated())
                AppHost.ExitApplication();
            return;
        }

        await WriteClipboardAsync(detail, plain, paths);
        await _mutations.RecordReuseAsync(detail.Id, _settings.UpdateOnReuse);
        UninstallOutsideClickHook();
        Hide();
        CloseHoverPreview();
        EndEditing(false);

        if (!await RestoreForegroundAsync(_returnForeground))
        {
            Show();
            InstallOutsideClickHook();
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
        if (note is not null
            && await _mutations.UpdateMetadataAsync(
                model.Id,
                new Dictionary<string, object?> { ["note"] = string.IsNullOrWhiteSpace(note) ? null : note.Trim() }))
        {
            await ReloadAsync();
        }
    }

    private async Task DeleteAsync(ClipboardCardModel model)
    {
        if ((model.Row.IsFavorite && !_settings.DeleteFavoriteItems)
            || (model.Row.IsPinned && !_settings.DeletePinnedItems))
        {
            MessageBox.Show(this, "当前删除保护策略不允许删除该条目。", "删除保护", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        if ((_settings.ConfirmDelete || model.Row.IsFavorite || model.Row.IsPinned)
            && MessageBox.Show(this, "确定删除此条剪贴板记录吗？", "确认删除", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes)
        {
            return;
        }
        if (await _mutations.DeleteAsync(
            model.Id, _settings.DeleteFavoriteItems, _settings.DeleteFavoriteItemsOnlyInFavoriteGroup, _scope == "收藏"))
        {
            await ReloadAsync();
        }
    }

    private static void OpenContent(ClipboardDetailRow detail, bool email)
    {
        var target = detail.Content.Trim();
        if (email)
        {
            if (!target.StartsWith("mailto:", StringComparison.OrdinalIgnoreCase)) target = "mailto:" + target;
        }
        else
        {
            if (target.StartsWith("www.", StringComparison.OrdinalIgnoreCase)) target = "https://" + target;
            if (!Uri.TryCreate(target, UriKind.Absolute, out _)) return;
        }
        Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
    }

    private void RevealContent(ClipboardDetailRow detail)
    {
        var path = detail.Kind == "files"
            ? JsonSerializer.Deserialize<string[]>(detail.Content)?.FirstOrDefault()
            : detail.Kind == "image"
                ? ResolveDataPath(detail.Content)
                : detail.SubKind == "path"
                    ? detail.Content.Trim()
                    : null;
        if (path is null || (!File.Exists(path) && !Directory.Exists(path))) return;
        Process.Start(new ProcessStartInfo("explorer.exe", File.Exists(path) ? $"/select,\"{path}\"" : $"\"{path}\"")
        {
            UseShellExecute = true
        });
    }

    private string ResolveDataPath(string relative) => AppHost.ResolveDataPath(relative);

    private void ShowHoverPreview(ClipboardCardModel model)
    {
        CloseHoverPreview();
        _ = Dispatcher.InvokeAsync(async () =>
        {
            var detail = await _uiStore.GetDetailAsync(model.Id);
            if (detail is null || _hoverCard != model || !IsVisible) return;
            _hoverPreviewWindow = ManagementWindows.CreateNonModalPreview(AppHost, detail, this);
            _hoverPreviewWindow.Show();
        });
    }

    private void CloseHoverPreview()
    {
        _hoverTimer?.Stop();
        if (_hoverPreviewWindow is not null)
        {
            try { _hoverPreviewWindow.Close(); } catch { }
            _hoverPreviewWindow = null;
        }
    }

    private void SearchToggle_Click(object sender, RoutedEventArgs e)
    {
        if (SearchCapsule.Visibility == Visibility.Visible) ClearSearch_Click(sender, e);
        else OpenSearchAndFocus();
    }

    private void ClearSearch_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SearchCapsule.Visibility = Visibility.Collapsed;
        EndEditing(false);
    }

    private void FilterMenu_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        menu.Items.Add(new MenuItem { Header = "排序方式", IsEnabled = false });
        foreach (var sortOption in new[] { "最近使用", "创建时间", "使用次数" })
        {
            var item = new MenuItem { Header = sortOption, IsCheckable = true, IsChecked = _sort == sortOption };
            item.Click += async (_, _) => { _sort = sortOption; await ReloadAsync(); };
            menu.Items.Add(item);
        }

        menu.Items.Add(new Separator());
        menu.Items.Add(new MenuItem { Header = "按来源应用筛选", IsEnabled = false });
        var allSrc = new MenuItem { Header = "全部来源", IsCheckable = true, IsChecked = _sourceAppId is null };
        allSrc.Click += async (_, _) => { _sourceAppId = null; await ReloadAsync(); };
        menu.Items.Add(allSrc);

        foreach (var src in _sources.Take(15))
        {
            var capturedId = src.Id;
            var item = new MenuItem
            {
                Header = $"{src.Name} ({src.ItemCount})",
                IsCheckable = true,
                IsChecked = _sourceAppId == capturedId
            };
            item.Click += async (_, _) => { _sourceAppId = capturedId; await ReloadAsync(); };
            menu.Items.Add(item);
        }

        menu.PlacementTarget = FilterMenuBtn;
        menu.Placement = PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    private void MoreMenu_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        if (AppHost.AvailableUpdate is { } upd)
        {
            var updateItem = new MenuItem
            {
                Header = AppHost.IsUpdateReady ? $"重启更新到 v{upd.VersionText}" : $"发现新版本 v{upd.VersionText}…"
            };
            updateItem.Click += async (_, _) =>
            {
                if (AppHost.IsUpdateReady) await AppHost.InstallAvailableUpdateAsync();
                else AppHost.ShowSettings(5);
            };
            menu.Items.Add(updateItem);
            menu.Items.Add(new Separator());
        }
        AddMenuItem(menu, "设置 (Ctrl+,)", () => AppHost.ShowSettings());
        AddMenuItem(menu, "快捷键一览 (Ctrl+K)", () => ManagementWindows.ShowShortcutHelp(this));
        AddMenuItem(menu, "管理分组 (Ctrl+N)", () => AppHost.ShowGroupManager());
        menu.Items.Add(new Separator());
        AddMenuItem(menu, "立即重连同步", () => AppHost.ForceReconnect());

        menu.PlacementTarget = MoreMenuBtn;
        menu.Placement = PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    private static void AddMenuItem(ContextMenu menu, string header, Action onClick)
    {
        var item = new MenuItem { Header = header };
        item.Click += (_, _) => onClick();
        menu.Items.Add(item);
    }

    private void CardList_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        var scroller = FindDescendant<ScrollViewer>(CardList);
        if (scroller is null) return;
        scroller.ScrollToHorizontalOffset(scroller.HorizontalOffset - e.Delta * 0.85);
        e.Handled = true;
    }

    private void SearchBox_PreviewMouseDown(object sender, MouseButtonEventArgs e) => BeginEditing(SearchBox);
    private void SearchBox_GotKeyboardFocus(object sender, KeyboardFocusChangedEventArgs e) => BeginEditing(SearchBox);
    private async void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        _imeCompositionText = string.Empty;
        await ReloadAsync(refreshFilters: false);
    }

    private void SearchBox_PreviewTextInputUpdate(object sender, TextCompositionEventArgs e)
    {
        var comp = !string.IsNullOrEmpty(e.TextComposition.CompositionText) ? e.TextComposition.CompositionText : e.Text;
        if (string.Equals(_imeCompositionText, comp, StringComparison.Ordinal)) return;
        _imeCompositionText = comp ?? string.Empty;
        ScheduleReload(refreshFilters: false);
    }

    private void SearchBox_PreviewTextInputCommit(object sender, TextCompositionEventArgs e)
    {
        if (string.IsNullOrEmpty(_imeCompositionText)) return;
        _imeCompositionText = string.Empty;
        ScheduleReload(refreshFilters: false);
    }

    private string EffectiveSearchText()
    {
        var committed = SearchBox.Text ?? string.Empty;
        if (string.IsNullOrEmpty(_imeCompositionText)) return committed;
        // 中文输入法组合态（未上屏拼音）期间实时拼接组合串参与检索，不回写 SearchBox.Text 以免打断选词。
        var comp = _imeCompositionText.Replace("'", string.Empty);
        if (string.IsNullOrEmpty(comp)) return committed;
        var caret = Math.Clamp(SearchBox.CaretIndex, 0, committed.Length);
        return committed.Insert(caret, comp);
    }

    private async void ScopeButton_Click(object sender, RoutedEventArgs e)
    {
        _scope = Convert.ToString(((Button)sender).Tag) ?? "全部";
        _groupId = null;
        UpdateScopePills();
        await ReloadAsync();
    }

    private async void GroupButton_Click(object sender, RoutedEventArgs e)
    {
        _groupId = Convert.ToString(((Button)sender).Tag);
        UpdateScopePills();
        await ReloadAsync();
    }

    private void PinButton_Click(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        if (_isPinned) UninstallOutsideClickHook();
        else if (IsVisible) InstallOutsideClickHook();
        PinButton.Background = _isPinned ? UiHelpers.FrozenBrush(Color.FromArgb(0x30, 0x00, 0x7A, 0xFF)) : Brushes.Transparent;
        PinButton.ToolTip = _isPinned ? "取消窗口置顶（Ctrl+P）" : "窗口置顶（Ctrl+P）";
    }

    private void TransfersButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowTransferCenter();
    private void LanStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowLanStatus();
    private void CloudStatusButton_Click(object sender, RoutedEventArgs e) => AppHost.ShowCloudStatus();
    private void ManageGroups_Click(object sender, RoutedEventArgs e) => AppHost.ShowGroupManager();

    private async void ContextAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem { Tag: string action, DataContext: ClipboardCardModel model })
            await ExecuteActionAsync(action, model);
    }

    private async void CardAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: string action } button) return;
        var card = FindAncestor<Border>(button)?.DataContext as ClipboardCardModel;
        await ExecuteActionAsync(action, card);
    }

    private async void LanStatusBadge_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is Button { DataContext: ClipboardCardModel model })
            await HandleSyncBadgeActionAsync(model, "lan", model.LanStatus.Action);
    }

    private async void HubStatusBadge_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is Button { DataContext: ClipboardCardModel model })
            await HandleSyncBadgeActionAsync(model, "hub", model.HubStatus.Action);
    }

    /// <summary>远端文件尚未落地或外置文件被删除时，拉起统一超阈值保存/下载入口（返回 true 表示已拦截处理）。</summary>
    private async Task<bool> EnsureLocalOrPromptDownloadAsync(ClipboardCardModel model, ClipboardDetailRow detail)
    {
        if (detail.RemoteFileState is "available" or "failed")
        {
            await TriggerRemoteDownloadWithPromptAsync(model);
            return true;
        }
        if (detail.Kind == "files" && model.Row.LocalState == "external")
        {
            var paths = JsonSerializer.Deserialize<string[]>(detail.Content) ?? [];
            if (paths.Length > 0 && paths.All(p => !File.Exists(p) && !Directory.Exists(p)))
            {
                await AppHost.MarkExternalFileMissingAsync(model.Row.SyncKey);
                await ReloadAsync();
                await TriggerRemoteDownloadWithPromptAsync(model);
                return true;
            }
        }
        return false;
    }

    private async Task TriggerRemoteDownloadWithPromptAsync(ClipboardCardModel model)
    {
        UninstallOutsideClickHook();
        try
        {
            var started = await AppHost.RequestRemoteFileWithPromptAsync(
                this, model.Row.SyncKey, model.Row.Kind, model.Row.SizeBytes, model.Row.Summary);
            if (started) await ReloadAsync();
        }
        finally
        {
            if (IsVisible) InstallOutsideClickHook();
        }
    }

    private async Task HandleSyncBadgeActionAsync(ClipboardCardModel model, string channel, CardSyncAction action)
    {
        if (action == CardSyncAction.None) return;
        try
        {
            if (action == CardSyncAction.Download)
                await TriggerRemoteDownloadWithPromptAsync(model);
            else
            {
                await AppHost.RequestManualSyncAsync(model.Row.SyncKey, channel);
                await ReloadAsync();
            }
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "同步操作失败", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private async void RemoteDownload_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        if (model.IsLiveDownloading) AppHost.ShowTransferCenter();
        else await TriggerRemoteDownloadWithPromptAsync(model);
    }

    private async void CancelTransfer_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        await AppHost.CancelTransferAsync(model.Row.SyncKey);
        await ReloadAsync();
    }

    private void Card_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        SelectById(model.Id);
        var trigger = (_settings.ClickAction.StartsWith("单击", StringComparison.Ordinal) && e.ClickCount == 1)
            || (_settings.ClickAction.StartsWith("双击", StringComparison.Ordinal) && e.ClickCount == 2);
        if (trigger)
            _ = ExecuteActionAsync(_settings.ClickAction.Contains("复制", StringComparison.Ordinal) ? "复制" : "粘贴", model);
    }

    private void Card_MouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Middle || sender is not Border { DataContext: ClipboardCardModel model }) return;
        var action = _settings.MiddleClickAction switch
        {
            "粘贴" => "粘贴",
            "纯文本粘贴" => "纯文本粘贴",
            "复制" => "复制",
            "纯文本复制" => "复制纯文本",
            _ => null
        };
        if (action is not null) _ = ExecuteActionAsync(action, model);
    }

    private void Card_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        model.SetHovered(true);
        _hoverCard = model;
        if (!_settings.HoverPreview) return;
        _hoverTimer?.Stop();
        _hoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(_settings.HoverPreviewDelayMs) };
        _hoverTimer.Tick += (_, _) =>
        {
            _hoverTimer?.Stop();
            if (_hoverCard == model && IsVisible) ShowHoverPreview(model);
        };
        _hoverTimer.Start();
    }

    private void Card_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: ClipboardCardModel model }) model.SetHovered(false);
        _hoverCard = null;
        CloseHoverPreview();
    }

    private void HeightThumb_DragDelta(object sender, DragDeltaEventArgs e)
    {
        var bottom = Top + Height;
        Height = Math.Clamp(Height - e.VerticalChange, MinHeight, MaxHeight);
        Top = bottom - Height;
    }

    private void HeightThumb_DragCompleted(object sender, DragCompletedEventArgs e) =>
        AppHost.SaveDockHeight(Height);

    private void Window_Deactivated(object sender, EventArgs e)
    {
        if (_isPinned) return;
        if (!OwnedWindows.Cast<Window>().Any(w => w.IsVisible && w != _hoverPreviewWindow))
            HideDock();
    }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        // Never hijack Chinese IME composition keys!
        if (e.Key is Key.ImeProcessed or Key.DeadCharProcessed) return;

        var inSearch = SearchBox.IsKeyboardFocusWithin;
        var control = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);

        if (e.Key == Key.Escape)
        {
            if (_hoverPreviewWindow is not null) CloseHoverPreview();
            else if (!string.IsNullOrEmpty(SearchBox.Text)) SearchBox.Clear();
            else HideDock();
            e.Handled = true;
            return;
        }

        if (control)
        {
            switch (e.Key)
            {
                case Key.F: OpenSearchAndFocus(); e.Handled = true; return;
                case Key.K: ManagementWindows.ShowShortcutHelp(this); e.Handled = true; return;
                case Key.P: PinButton_Click(PinButton, new RoutedEventArgs()); e.Handled = true; return;
                case Key.OemComma: AppHost.ShowSettings(); e.Handled = true; return;
                case Key.N: AppHost.ShowGroupManager(); e.Handled = true; return;
                case Key.Q:
                    _scope = _scope == "收藏" ? "全部" : "收藏";
                    _groupId = null;
                    UpdateScopePills();
                    await ReloadAsync();
                    e.Handled = true;
                    return;
            }
        }

        // While typing inside SearchBox, allow standard text editing keys (Space, Delete, Backspace, Left/Right, Ctrl+C/V/A/X).
        if (inSearch)
        {
            if (e.Key == Key.Enter)
            {
                await ExecuteActionAsync(control ? "纯文本粘贴" : "粘贴");
                e.Handled = true;
            }
            return;
        }

        if (control && e.Key is >= Key.D0 and <= Key.D9)
        {
            var index = e.Key == Key.D0 ? 9 : e.Key - Key.D1;
            if (index < _items.Count) await ExecuteActionAsync("粘贴", _items[index]);
            e.Handled = true;
            return;
        }

        var directAction = (control, e.Key) switch
        {
            (true, Key.O) => "打开链接",
            (true, Key.M) => "备注",
            (true, Key.D) => "收藏",
            (true, Key.T) => "置顶",
            (true, Key.Enter) => "纯文本粘贴",
            (true, Key.C) => "复制",
            (true, Key.Back) => "删除",
            (false, Key.Enter) => "粘贴",
            (false, Key.Delete) => "删除",
            _ => null
        };
        if (directAction is not null)
        {
            await ExecuteActionAsync(directAction);
            e.Handled = true;
            return;
        }

        if (e.Key == Key.Space && _settings.SpacePreview && Selected is { } selected)
        {
            await AppHost.ShowPreviewAsync(selected.Id, this);
            e.Handled = true;
        }
        else if (e.Key is Key.Left or Key.Right)
        {
            MoveSelection(e.Key == Key.Right ? 1 : -1);
            e.Handled = true;
        }
        else if (e.Key is Key.Up or Key.Down)
        {
            var index = Array.IndexOf(Scopes, _scope);
            _scope = Scopes[(index + (e.Key == Key.Down ? 1 : -1) + Scopes.Length) % Scopes.Length];
            _groupId = null;
            UpdateScopePills();
            await ReloadAsync();
            e.Handled = true;
        }
    }

    private void MoveSelection(int delta)
    {
        if (_items.Count == 0) return;
        var index = Selected is null ? 0 : _items.IndexOf(Selected);
        index = Math.Clamp(index + delta, 0, _items.Count - 1);
        SelectById(_items[index].Id);
        CardList.ScrollIntoView(_items[index]);
    }

    private static T? FindAncestor<T>(DependencyObject start) where T : DependencyObject
    {
        for (var current = start; current is not null; current = VisualTreeHelper.GetParent(current))
            if (current is T match) return match;
        return null;
    }

    private static T? FindDescendant<T>(DependencyObject start) where T : DependencyObject
    {
        var count = VisualTreeHelper.GetChildrenCount(start);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(start, i);
            if (child is T match) return match;
            var nested = FindDescendant<T>(child);
            if (nested is not null) return nested;
        }
        return null;
    }
}
