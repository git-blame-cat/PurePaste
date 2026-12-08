using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Microsoft.Win32;
using ContextMenu = System.Windows.Controls.ContextMenu;
using SaveFileDialog = Microsoft.Win32.SaveFileDialog;
using PurePaste.Crypto;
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
                ShowCopiedFeedback(model.Id);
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

            case "另存图片":
                SaveImageToDisk(detail);
                break;

            case "预览":
                await OpenInteractivePreviewAsync(model);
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

    private void SaveImageToDisk(ClipboardDetailRow detail)
    {
        if (detail.Kind != "image") return;
        var src = ResolveDataPath(detail.Content);
        if (!File.Exists(src))
        {
            MessageBox.Show(this, "图片尚未下载到本地。", "无法另存图片", MessageBoxButton.OK, MessageBoxImage.Information);
            return;
        }
        var ext = Path.GetExtension(src);
        if (string.IsNullOrEmpty(ext)) ext = ".png";
        var dialog = new SaveFileDialog
        {
            FileName = $"PurePaste_{DateTime.Now:yyyyMMdd_HHmmss}{ext}",
            DefaultExt = ext,
            Filter = "图片文件|*.png;*.jpg;*.jpeg;*.webp;*.bmp|所有文件|*.*"
        };
        if (dialog.ShowDialog(this) == true)
            File.Copy(src, dialog.FileName, overwrite: true);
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
            if (paths)
            {
                await _capture.WriteTextAsync(string.Join(Environment.NewLine, files), detail.Id, default, detail.IsSensitive);
            }
            else
            {
                var existing = files.Where(p => File.Exists(p) || Directory.Exists(p)).ToArray();
                if (existing.Length == 0)
                    throw new FileNotFoundException("所选本地文件已移动或删除，无法写入剪贴板。");
                await _capture.WriteFilesAsync(existing);
            }
            return;
        }

        var imagePath = ResolveDataPath(detail.Content);
        if (!File.Exists(imagePath)) throw new FileNotFoundException("图片尚未下载。", imagePath);
        var rawBytes = await File.ReadAllBytesAsync(imagePath);
        using var stream = new MemoryStream(rawBytes, writable: false);
        var image = BitmapFrame.Create(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        image.Freeze();
        await _capture.WriteImageAsync(image, default, detail.IsSensitive, rawBytes);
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
        CloseActivePopover();
        CloseHoverPreview();
        Hide();
        EndEditing(false);

        if (!await RestoreForegroundAsync(_returnForeground))
        {
            CaptureDockBackdrop();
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
        var needConfirm = (model.Row.IsFavorite && _settings.DeleteFavoriteConfirm)
            || (model.Row.IsPinned && _settings.DeletePinnedConfirm)
            || (!model.Row.IsFavorite && !model.Row.IsPinned && _settings.ConfirmDelete);
        if (needConfirm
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

    private void ShowHoverPreview(ClipboardCardModel model, FrameworkElement anchor)
    {
        if (_previewWindow is { IsVisible: true, IsInteractive: true }) return;
        CloseHoverPreview();
        _ = Dispatcher.InvokeAsync(async () =>
        {
            var detail = await _uiStore.GetDetailAsync(model.Id);
            if (detail is null || _hoverCard != model || !IsVisible || _activePopover is not null) return;
            if (_previewWindow is { IsVisible: true, IsInteractive: true }) return;
            var preview = new DockPreviewWindow(AppHost, this, model.Row, detail, d => WriteClipboardAsync(d, false, false), nonActivating: true);
            _previewWindow = preview;
            preview.Closed += (_, _) =>
            {
                if (ReferenceEquals(_previewWindow, preview)) _previewWindow = null;
            };
            preview.PositionAboveCard(anchor, GetTargetMonitorBounds(), gap: 10);
            preview.Show();
        });
    }

    internal async Task OpenInteractivePreviewAsync(ClipboardCardModel model)
    {
        // 对齐 macOS：同一张卡再次按 Space 切换关闭预览
        if (_previewWindow is { IsVisible: true, IsInteractive: true } existing
            && string.Equals(existing.CurrentItemId, model.Id, StringComparison.Ordinal))
        {
            CloseHoverPreview();
            return;
        }

        var detail = await _uiStore.GetDetailAsync(model.Id);
        if (detail is null || !IsVisible) return;

        CloseActivePopover();
        var anchor = FindCardAnchorElement(model);
        if (_previewWindow is { IsVisible: true, IsInteractive: true } active)
        {
            active.UpdateDetail(model.Row, detail, anchor, GetTargetMonitorBounds());
            return;
        }

        CloseHoverPreview();
        var preview = new DockPreviewWindow(AppHost, this, model.Row, detail, d => WriteClipboardAsync(d, false, false), nonActivating: false);
        _previewWindow = preview;
        preview.Closed += (_, _) =>
        {
            if (ReferenceEquals(_previewWindow, preview))
            {
                _previewWindow = null;
                SyncDockKeyboardMode();
            }
        };
        preview.PositionAboveCard(anchor, GetTargetMonitorBounds(), gap: 10);
        preview.Show();
        SyncDockKeyboardMode();
    }

    internal void StepPreviewSelection(int delta)
    {
        MoveSelection(delta);
        if (_previewWindow is not { IsVisible: true, IsInteractive: true } || Selected is not { } selected) return;
        _ = Dispatcher.InvokeAsync(async () =>
        {
            var detail = await _uiStore.GetDetailAsync(selected.Id);
            if (detail is null || _previewWindow is not { IsVisible: true, IsInteractive: true }) return;
            _previewWindow.UpdateDetail(selected.Row, detail, FindCardAnchorElement(selected), GetTargetMonitorBounds());
        });
    }

    private FrameworkElement? FindCardAnchorElement(ClipboardCardModel model)
    {
        if (CardList.ItemContainerGenerator.ContainerFromItem(model) is FrameworkElement container)
            return container;
        return null;
    }

    private void CloseHoverPreview()
    {
        _hoverTimer?.Stop();
        _hoverCloseTimer?.Stop();
        if (_previewWindow is not null)
        {
            try { _previewWindow.Close(); } catch { }
            _previewWindow = null;
            SyncDockKeyboardMode();
        }
    }

    private void ScheduleCloseNonInteractivePreview()
    {
        if (_previewWindow is not { IsVisible: true, IsInteractive: false }) return;
        _hoverCloseTimer?.Stop();
        _hoverCloseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(90) };
        _hoverCloseTimer.Tick += (_, _) =>
        {
            _hoverCloseTimer?.Stop();
            if (_previewWindow is not { IsVisible: true, IsInteractive: false }) return;
            if (Win32Native.GetCursorPos(out var pt) && _previewWindow.ContainsScreenPoint(pt.X, pt.Y))
                return;
            CloseHoverPreview();
        };
        _hoverCloseTimer.Start();
    }

    private void ToggleAnchoredPopover(string key, FrameworkElement anchor, Func<DockGlassPopupWindow> factory)
    {
        if (_activePopover is { IsVisible: true } && _activePopoverKey == key)
        {
            CloseActivePopover();
            return;
        }
        CloseActivePopover();
        CloseHoverPreview();
        var popup = factory();
        _activePopover = popup;
        _activePopoverKey = key;
        popup.Closed += (_, _) =>
        {
            if (ReferenceEquals(_activePopover, popup))
            {
                _activePopover = null;
                _activePopoverKey = null;
                SyncDockKeyboardMode();
            }
        };
        popup.PositionAboveAnchor(anchor, GetTargetMonitorBounds(), gap: 2);
        popup.Show();
        SyncDockKeyboardMode();
    }

    private void ShowCenteredShortcutPopover()
    {
        if (_activePopover is { IsVisible: true } && _activePopoverKey == "shortcuts")
        {
            CloseActivePopover();
            return;
        }
        CloseActivePopover();
        CloseHoverPreview();
        var popup = DockPopovers.CreateShortcutPopover(this);
        _activePopover = popup;
        _activePopoverKey = "shortcuts";
        popup.Closed += (_, _) =>
        {
            if (ReferenceEquals(_activePopover, popup))
            {
                _activePopover = null;
                _activePopoverKey = null;
                SyncDockKeyboardMode();
            }
        };
        popup.PositionCenteredAboveDock(this, GetTargetMonitorBounds(), gap: 12);
        popup.Show();
        SyncDockKeyboardMode();
    }

    private void CloseActivePopover()
    {
        if (_activePopover is null) return;
        try
        {
            _activePopover.Hide();
            _activePopover.Close();
        }
        catch { }
        _activePopover = null;
        _activePopoverKey = null;
        SyncDockKeyboardMode();
    }

    private void SearchToggle_Click(object sender, RoutedEventArgs e)
    {
        if (_searchOpen) CloseSearch_Click(sender, e);
        else OpenSearchAndFocus();
    }

    private void ClearSearchText_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SearchBox.Focus();
    }

    private void CloseSearch_Click(object sender, RoutedEventArgs e)
    {
        SearchBox.Clear();
        SetSearchOpen(false);
        EndEditing(false);
    }

    private async void ClearActiveFilters_Click(object sender, RoutedEventArgs e)
    {
        if (_scope != "收藏") _scope = "全部";
        _sourceAppId = null;
        _sort = _settings.DefaultSort;
        UpdateScopePills();
        UpdateActiveFilterChip();
        await ReloadAsync(refreshFilters: false);
    }

    private void MoreMenu_Click(object sender, RoutedEventArgs e)
    {
        CloseActivePopover();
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

        // 按类型筛选子菜单（对齐 macOS DockView）
        var typeMenu = new MenuItem { Header = "按类型筛选" };
        foreach (var sc in Scopes)
        {
            var captured = sc;
            var mi = new MenuItem
            {
                Header = sc == "全部" ? "全部" : sc,
                IsCheckable = true,
                IsChecked = _groupId is null && _scope == captured
            };
            mi.Click += async (_, _) =>
            {
                _scope = captured;
                _groupId = null;
                UpdateScopePills();
                await ReloadAsync(refreshFilters: false);
            };
            typeMenu.Items.Add(mi);
        }
        menu.Items.Add(typeMenu);

        // 按来源应用筛选子菜单
        var sourceMenu = new MenuItem { Header = "按来源应用筛选" };
        var allSrc = new MenuItem { Header = "所有来源", IsCheckable = true, IsChecked = _sourceAppId is null };
        allSrc.Click += async (_, _) => { _sourceAppId = null; await ReloadAsync(refreshFilters: false); };
        sourceMenu.Items.Add(allSrc);
        if (_sources.Count > 0) sourceMenu.Items.Add(new Separator());
        foreach (var src in _sources.Take(20))
        {
            var capturedId = src.Id;
            var mi = new MenuItem
            {
                Header = $"{src.Name} ({src.ItemCount})",
                IsCheckable = true,
                IsChecked = _sourceAppId == capturedId
            };
            mi.Click += async (_, _) => { _sourceAppId = capturedId; await ReloadAsync(refreshFilters: false); };
            sourceMenu.Items.Add(mi);
        }
        menu.Items.Add(sourceMenu);

        // 排序方式子菜单
        var sortMenu = new MenuItem { Header = "排序方式" };
        foreach (var sortOption in new[] { "最近使用", "创建时间", "使用次数" })
        {
            var captured = sortOption;
            var mi = new MenuItem { Header = captured, IsCheckable = true, IsChecked = _sort == captured };
            mi.Click += async (_, _) => { _sort = captured; await ReloadAsync(refreshFilters: false); };
            sortMenu.Items.Add(mi);
        }
        menu.Items.Add(sortMenu);

        AddMenuItem(menu, "管理分组...", () => AppHost.ShowGroupManager());
        AddMenuItem(menu, "快捷键速查 (Ctrl+K)", ShowCenteredShortcutPopover);
        menu.Items.Add(new Separator());
        menu.Items.Add(new MenuItem { Header = $"当前共 {_items.Count} 条记录", IsEnabled = false });
        AddMenuItem(menu, "清空历史记录...", () => _ = ClearHistoryWithConfirmAsync());
        AddMenuItem(menu, "设置... (Ctrl+,)", () => AppHost.ShowSettings());
        AddMenuItem(menu, "退出 PurePaste", () => AppHost.ExitApplication());

        menu.PlacementTarget = MoreMenuBtn;
        menu.Placement = PlacementMode.Top;
        menu.IsOpen = true;
    }

    private async Task ClearHistoryWithConfirmAsync()
    {
        if (MessageBox.Show(
                this,
                "确定清空当前剪贴板历史记录吗？收藏与置顶保护策略将按设置生效。",
                "清空历史记录",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
        {
            return;
        }
        foreach (var item in _items.ToArray())
        {
            await _mutations.DeleteAsync(
                item.Id,
                _settings.DeleteFavoriteItems,
                _settings.DeleteFavoriteItemsOnlyInFavoriteGroup,
                _scope == "收藏");
        }
        await ReloadAsync();
    }

    private void ClearHistoryMenu_Click(object sender, RoutedEventArgs e) => _ = ClearHistoryWithConfirmAsync();
    private void ManageGroupsMenu_Click(object sender, RoutedEventArgs e) => AppHost.ShowGroupManager();

    private async void DeleteGroupMenu_Click(object sender, RoutedEventArgs e)
    {
        if (sender is not MenuItem { DataContext: GroupTabModel group }) return;
        if (MessageBox.Show(
                this,
                $"删除分组「{group.Name}」后，分组内记录会保留在剪贴板历史中。",
                "确认删除分组",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning) != MessageBoxResult.Yes)
        {
            return;
        }
        await _mutations.DeleteGroupAsync(group.Id);
        if (_groupId == group.Id) _groupId = null;
        await ReloadAsync();
    }

    private void CreateGroupPopover_Click(object sender, RoutedEventArgs e)
    {
        ToggleAnchoredPopover("create-group", CreateGroupBtn, () =>
            DockPopovers.CreateNewGroupPopover(
                this,
                async (name, colorHex) =>
                {
                    var now = Rfc3339Milliseconds.Now();
                    await _mutations.UpsertGroupAsync(new GroupUpsertInput(Uuid7.NewString(), name, colorHex, false, _groups.Count, now, now));
                    AppHost.SignalSync();
                    await ReloadAsync();
                },
                () => AppHost.ShowGroupManager()));
    }

    private void Card_ContextMenuOpening(object sender, ContextMenuEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model, ContextMenu: { } menu }) return;
        foreach (var item in menu.Items)
        {
            if (item is not MenuItem mi) continue;
            var tag = Convert.ToString(mi.Tag);
            switch (tag)
            {
                case "纯文本粘贴":
                case "复制纯文本":
                    mi.Visibility = model.Row.Kind == "text" ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "粘贴路径":
                    mi.Visibility = model.Row.Kind == "files" ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "另存图片":
                    mi.Visibility = model.Row.Kind == "image" ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "打开链接":
                    mi.Visibility = model.Row.SubKind == "url" ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "发邮件":
                    mi.Visibility = model.Row.SubKind == "email" ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "资源管理器":
                    mi.Visibility = model.Row.Kind == "files" || model.Row.SubKind == "path"
                        ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "收藏":
                    mi.Header = model.Row.IsFavorite ? "取消收藏 (Ctrl+D)" : "收藏 (Ctrl+D)";
                    break;
                case "置顶":
                    mi.Header = model.Row.IsPinned ? "取消置顶 (Ctrl+T)" : "置顶 (Ctrl+T)";
                    break;
                case "备注":
                    mi.Header = model.HasNote ? "编辑备注 (Ctrl+M)" : "添加备注 (Ctrl+M)";
                    break;
                case "删除":
                    var canDelete = (!model.Row.IsPinned || _settings.DeletePinnedItems)
                        && (!model.Row.IsFavorite
                            || (_settings.DeleteFavoriteItems
                                && (!_settings.DeleteFavoriteItemsOnlyInFavoriteGroup || _scope == "收藏")));
                    mi.Visibility = canDelete ? Visibility.Visible : Visibility.Collapsed;
                    break;
                case "__move_group__":
                    mi.Items.Clear();
                    var visibleGroups = _groups.Where(g => !g.IsHidden).ToArray();
                    mi.Visibility = visibleGroups.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
                    if (visibleGroups.Length > 0)
                    {
                        var removeFromGrp = new MenuItem
                        {
                            Header = "移出分组（仅保留在剪贴板）",
                            IsCheckable = true,
                            IsChecked = model.Row.GroupId is null
                        };
                        removeFromGrp.Click += async (_, _) =>
                        {
                            await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["group_id"] = null });
                            await ReloadAsync(refreshFilters: false);
                        };
                        mi.Items.Add(removeFromGrp);
                        mi.Items.Add(new Separator());
                        foreach (var grp in visibleGroups)
                        {
                            var capturedGrpId = grp.Id;
                            var grpItem = new MenuItem
                            {
                                Header = grp.Name,
                                IsCheckable = true,
                                IsChecked = model.Row.GroupId == capturedGrpId
                            };
                            grpItem.Click += async (_, _) =>
                            {
                                await _mutations.UpdateMetadataAsync(model.Id, new Dictionary<string, object?> { ["group_id"] = capturedGrpId });
                                await ReloadAsync(refreshFilters: false);
                            };
                            mi.Items.Add(grpItem);
                        }
                    }
                    break;
            }
        }
    }

    private static void AddMenuItem(ContextMenu menu, string header, Action onClick)
    {
        var item = new MenuItem { Header = header };
        item.Click += (_, _) => onClick();
        menu.Items.Add(item);
    }

    private void ScrollCardStripBy(double offsetDelta)
    {
        var scroller = FindDescendant<ScrollViewer>(CardList);
        if (scroller is null || scroller.ScrollableWidth <= 0) return;
        var next = Math.Clamp(scroller.HorizontalOffset + offsetDelta, 0, scroller.ScrollableWidth);
        scroller.ScrollToHorizontalOffset(next);
    }

    private void CardList_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        ScrollCardStripBy(-e.Delta * 0.9);
        e.Handled = true;
    }

    private void SearchBox_PreviewMouseDown(object sender, MouseButtonEventArgs e) => BeginEditing(SearchBox);
    private void SearchBox_GotKeyboardFocus(object sender, KeyboardFocusChangedEventArgs e) => BeginEditing(SearchBox);
    private async void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        _imeCompositionText = string.Empty;
        SearchClearTextBtn.Visibility = string.IsNullOrEmpty(SearchBox.Text) ? Visibility.Collapsed : Visibility.Visible;
        await ReloadAsync(refreshFilters: false);
    }

    private void SearchBox_PreviewTextInputUpdate(object sender, TextCompositionEventArgs e)
    {
        var comp = !string.IsNullOrEmpty(e.TextComposition.CompositionText) ? e.TextComposition.CompositionText : e.Text;
        if (string.Equals(_imeCompositionText, comp, StringComparison.Ordinal)) return;
        _imeCompositionText = comp ?? string.Empty;
        SearchClearTextBtn.Visibility = string.IsNullOrEmpty(EffectiveSearchText()) ? Visibility.Collapsed : Visibility.Visible;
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
        await ReloadAsync(refreshFilters: false);
    }

    private async void GroupButton_Click(object sender, RoutedEventArgs e)
    {
        _groupId = Convert.ToString(((Button)sender).Tag);
        UpdateScopePills();
        await ReloadAsync(refreshFilters: false);
    }

    private void PinButton_Click(object sender, RoutedEventArgs e)
    {
        _isPinned = !_isPinned;
        if (IsVisible) InstallOutsideClickHook();
        UpdatePinVisual();
    }

    internal void OpenTransfersPopover() =>
        ToggleAnchoredPopover("transfers", TransfersBtn, () => DockPopovers.CreateTransfersPopover(AppHost, this));

    private void TransfersButton_Click(object sender, RoutedEventArgs e) => OpenTransfersPopover();

    private void LanStatusButton_Click(object sender, RoutedEventArgs e) =>
        ToggleAnchoredPopover("lan", LanStatusBtn, () => DockPopovers.CreateLanPopover(AppHost, this));

    private void CloudStatusButton_Click(object sender, RoutedEventArgs e) =>
        ToggleAnchoredPopover("cloud", CloudStatusBtn, () => DockPopovers.CreateCloudPopover(AppHost, this));

    private async void ContextAction_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuItem { Tag: string action, DataContext: ClipboardCardModel model })
            await ExecuteActionAsync(action, model);
    }

    private async void CardAction_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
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
                await ReloadAsync(refreshFilters: false);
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
            if (started) await ReloadAsync(refreshFilters: false);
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
                await ReloadAsync(refreshFilters: false);
            }
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, ex.Message, "同步操作失败", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
    }

    private async void RemoteDownload_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        if (model.IsLiveDownloading)
            ToggleAnchoredPopover("transfers", TransfersBtn, () => DockPopovers.CreateTransfersPopover(AppHost, this));
        else
            await TriggerRemoteDownloadWithPromptAsync(model);
    }

    private async void CancelTransfer_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        if (sender is not Button { DataContext: ClipboardCardModel model }) return;
        await AppHost.CancelTransferAsync(model.Row.SyncKey);
        await ReloadAsync(refreshFilters: false);
    }

    private void Card_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (sender is not Border { DataContext: ClipboardCardModel model }) return;
        SelectById(model.Id);
        // 按住 Ctrl 点击 URL/Email 卡片直接外部打开，不触发粘贴/复制
        if ((_ctrlPressed || Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) && model.IsActionableLink)
        {
            e.Handled = true;
            _ = ExecuteActionAsync(model.Row.SubKind == "email" ? "发邮件" : "打开链接", model);
            return;
        }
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
        if (sender is not Border { DataContext: ClipboardCardModel model } border) return;
        model.SetHovered(true);
        _hoverCard = model;
        _hoverCardElement = border;
        if (!_settings.HoverPreview) return;
        _hoverTimer?.Stop();
        _hoverTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(_settings.HoverPreviewDelayMs) };
        _hoverTimer.Tick += (_, _) =>
        {
            _hoverTimer?.Stop();
            if (_hoverCard == model && _hoverCardElement is not null && IsVisible && _activePopover is null)
                ShowHoverPreview(model, _hoverCardElement);
        };
        _hoverTimer.Start();
    }

    private void Card_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is Border { DataContext: ClipboardCardModel model }) model.SetHovered(false);
        _hoverCard = null;
        _hoverCardElement = null;
        _hoverTimer?.Stop();
        ScheduleCloseNonInteractivePreview();
    }

    private void CardFooter_MouseEnter(object sender, MouseEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: ClipboardCardModel model })
            model.SetFooterHovered(true);
    }

    private void CardFooter_MouseLeave(object sender, MouseEventArgs e)
    {
        if (sender is FrameworkElement { DataContext: ClipboardCardModel model })
            model.SetFooterHovered(false);
    }

    private void HeightThumb_DragDelta(object sender, DragDeltaEventArgs e)
    {
        var bottom = Top + Height;
        Height = Math.Clamp(Height - e.VerticalChange, MinHeight, MaxHeight);
        Top = bottom - Height;
        UpdateBackdropOffsetForResize();
    }

    private void HeightThumb_DragCompleted(object sender, DragCompletedEventArgs e) =>
        AppHost.SaveDockHeight(Height - ShadowPadTop - ShadowPadBottom);

    private void Window_Deactivated(object sender, EventArgs e)
    {
        UpdateCtrlLinkState(false);
        if (_isPinned) return;
        if (_activePopover is { IsVisible: true }) return;
        if (_previewWindow is { IsVisible: true, IsInteractive: true }) return;
        if (!OwnedWindows.Cast<Window>().Any(w => w.IsVisible && w != _previewWindow && w != _activePopover))
            HideDock();
    }

    /// <summary>无焦点状态下由 GlobalShortcutService 单一 WH_KEYBOARD_LL 派发的导航键处理（与有焦点 Window_PreviewKeyDown 语义完全一致）。</summary>
    private async void HandleHookNavigationKey(uint vk, bool ctrl, bool shift)
    {
        if (!IsVisible) return;

        if (vk == Win32Native.VK_ESCAPE)
        {
            if (_activePopover is not null) CloseActivePopover();
            else if (_previewWindow is not null) CloseHoverPreview();
            else if (_searchOpen) CloseSearch_Click(this, new RoutedEventArgs());
            else HideDock();
            return;
        }

        if (ctrl)
        {
            switch (vk)
            {
                case 'F': OpenSearchAndFocus(); return;
                case 'K': ShowCenteredShortcutPopover(); return;
                case 'P': PinButton_Click(PinButton, new RoutedEventArgs()); return;
                case Win32Native.VK_OEM_COMMA: AppHost.ShowSettings(); return;
                case 'N': CreateGroupPopover_Click(CreateGroupBtn, new RoutedEventArgs()); return;
                case 'Q':
                    _scope = _scope == "收藏" ? "全部" : "收藏";
                    _groupId = null;
                    UpdateScopePills();
                    await ReloadAsync(refreshFilters: false, immediate: true);
                    return;
                case >= '0' and <= '9':
                    var idx = vk == '0' ? 9 : (int)(vk - '1');
                    if (idx < _items.Count) await ExecuteActionAsync("粘贴", _items[idx]);
                    return;
                case 'O': await ExecuteActionAsync("打开链接"); return;
                case 'M': await ExecuteActionAsync("备注"); return;
                case 'D': await ExecuteActionAsync("收藏"); return;
                case 'T': await ExecuteActionAsync("置顶"); return;
                case 'C': await ExecuteActionAsync("复制"); return;
                case Win32Native.VK_RETURN: await ExecuteActionAsync("纯文本粘贴"); return;
                case Win32Native.VK_BACK: await ExecuteActionAsync("删除"); return;
            }
            return;
        }

        switch (vk)
        {
            case Win32Native.VK_RETURN:
                await ExecuteActionAsync("粘贴");
                return;
            case Win32Native.VK_DELETE:
                await ExecuteActionAsync("删除");
                return;
            case Win32Native.VK_SPACE:
                if (_settings.SpacePreview && Selected is { } selected)
                    await OpenInteractivePreviewAsync(selected);
                return;
            case Win32Native.VK_LEFT:
                StepPreviewSelection(-1);
                return;
            case Win32Native.VK_RIGHT:
                StepPreviewSelection(1);
                return;
            case Win32Native.VK_UP:
            case Win32Native.VK_DOWN:
                var index = Array.IndexOf(Scopes, _scope);
                _scope = Scopes[(index + (vk == Win32Native.VK_DOWN ? 1 : -1) + Scopes.Length) % Scopes.Length];
                _groupId = null;
                UpdateScopePills();
                await ReloadAsync(refreshFilters: false, immediate: true);
                return;
            case Win32Native.VK_TAB:
                var visibleGroups = _groups.Where(g => !g.IsHidden).ToArray();
                if (visibleGroups.Length == 0) return;
                if (_groupId is null)
                {
                    _groupId = shift ? visibleGroups[^1].Id : visibleGroups[0].Id;
                }
                else
                {
                    var gi = Array.FindIndex(visibleGroups, g => g.Id == _groupId);
                    var next = gi + (shift ? -1 : 1);
                    _groupId = next < 0 || next >= visibleGroups.Length ? null : visibleGroups[next].Id;
                }
                UpdateScopePills();
                await ReloadAsync(refreshFilters: false, immediate: true);
                return;
        }
    }

    private void Window_PreviewKeyUp(object sender, KeyEventArgs e)
    {
        UpdateCtrlLinkState(Keyboard.Modifiers.HasFlag(ModifierKeys.Control));
    }

    private void Window_PreviewTextInput(object sender, TextCompositionEventArgs e)
    {
        // 非搜索态直接输入可打印文字时自动展开搜索框并切入 IME（对齐 macOS 直通搜索体验）
        if (_searchOpen || SearchBox.IsKeyboardFocusWithin || _activePopover is not null) return;
        if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) || Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) return;
        if (string.IsNullOrEmpty(e.Text) || e.Text.All(ch => char.IsControl(ch) || char.IsWhiteSpace(ch))) return;
        OpenSearchAndFocus(e.Text);
        e.Handled = true;
    }

    private async void Window_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        UpdateCtrlLinkState(Keyboard.Modifiers.HasFlag(ModifierKeys.Control));
        if (e.Key is Key.ImeProcessed or Key.DeadCharProcessed) return;

        var inSearch = SearchBox.IsKeyboardFocusWithin;
        var control = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);

        if (e.Key == Key.Escape)
        {
            if (_activePopover is not null) CloseActivePopover();
            else if (_previewWindow is not null) CloseHoverPreview();
            else if (_searchOpen) CloseSearch_Click(sender, e);
            else HideDock();
            e.Handled = true;
            return;
        }

        if (control)
        {
            switch (e.Key)
            {
                case Key.F: OpenSearchAndFocus(); e.Handled = true; return;
                case Key.K: ShowCenteredShortcutPopover(); e.Handled = true; return;
                case Key.P: PinButton_Click(PinButton, new RoutedEventArgs()); e.Handled = true; return;
                case Key.OemComma: AppHost.ShowSettings(); e.Handled = true; return;
                case Key.N: CreateGroupPopover_Click(CreateGroupBtn, new RoutedEventArgs()); e.Handled = true; return;
                case Key.Q:
                    _scope = _scope == "收藏" ? "全部" : "收藏";
                    _groupId = null;
                    UpdateScopePills();
                    await ReloadAsync(refreshFilters: false);
                    e.Handled = true;
                    return;
            }
        }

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
            await OpenInteractivePreviewAsync(selected);
            e.Handled = true;
        }
        else if (e.Key is Key.Left or Key.Right)
        {
            StepPreviewSelection(e.Key == Key.Right ? 1 : -1);
            e.Handled = true;
        }
        else if (e.Key is Key.Up or Key.Down)
        {
            var index = Array.IndexOf(Scopes, _scope);
            _scope = Scopes[(index + (e.Key == Key.Down ? 1 : -1) + Scopes.Length) % Scopes.Length];
            _groupId = null;
            UpdateScopePills();
            await ReloadAsync(refreshFilters: false);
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
