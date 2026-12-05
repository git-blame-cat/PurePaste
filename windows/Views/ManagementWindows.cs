using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using PurePaste.Crypto;
using PurePaste.Storage;
using PurePaste.Sync;

namespace PurePaste.Views;

public static class ManagementWindows
{
    public static void ShowShortcutHelp(Window owner) => MessageBox.Show(owner,
        "Ctrl+F 搜索　Ctrl+K 快捷键\nCtrl+1…0 粘贴前十项　Enter 粘贴　Ctrl+Enter 纯文本粘贴\nCtrl+C 复制　Ctrl+O 打开链接　Ctrl+M 备注\nCtrl+D 收藏　Ctrl+T 置顶　Delete 删除\nCtrl+Q 收藏范围　Ctrl+N 分组　Ctrl+P 窗口置顶　Ctrl+, 设置\n方向键切换卡片/分类　Space 预览　Esc 退出",
        "PurePaste 快捷键", MessageBoxButton.OK, MessageBoxImage.Information);

    public static async void ShowTransferCenter(App app, Window? owner)
    {
        var window = ListWindow(owner, "传输中心", 900, 520);
        var root = (DockPanel)window.Content;
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12) };
        var refresh = new Button { Content = "刷新" };
        var retry = new Button { Content = "重试选中项", Margin = new Thickness(8, 0, 0, 0) };
        var pause = new Button { Content = "暂停选中项", Margin = new Thickness(8, 0, 0, 0) };
        actions.Children.Add(refresh); actions.Children.Add(retry); actions.Children.Add(pause); DockPanel.SetDock(actions, Dock.Top); root.Children.Add(actions);
        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) }; root.Children.Add(list);
        async Task Load() => list.ItemsSource = (await app.UiStore.GetTransfersAsync()).Select(row => new TransferDisplay(row)).ToArray();
        refresh.Click += async (_, _) => await Load();
        retry.Click += async (_, _) => { if (list.SelectedItem is TransferDisplay item) { await app.UiStore.SetTransferStateAsync(item.Row.TransferId, "pending"); app.SignalSync(); await Load(); } };
        pause.Click += async (_, _) => { if (list.SelectedItem is TransferDisplay item) { await app.UiStore.SetTransferStateAsync(item.Row.TransferId, "paused"); await Load(); } };
        await Load(); window.Show();
    }

    public static async void ShowLanStatus(App app, Window? owner)
    {
        var window = ListWindow(owner, "局域网与已配对设备", 860, 500);
        var root = (DockPanel)window.Content;
        var header = new TextBlock { Margin = new Thickness(12), Text = "已配对设备固定校验 P-256 证书 SPKI；移除后必须重新完成 SAS 配对。", TextWrapping = TextWrapping.Wrap };
        DockPanel.SetDock(header, Dock.Top); root.Children.Add(header);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12, 0, 12, 10) };
        var refresh = new Button { Content = "刷新" }; var reconnect = new Button { Content = "立即重连", Margin = new Thickness(8, 0, 0, 0) }; var remove = new Button { Content = "移除选中设备", Margin = new Thickness(8, 0, 0, 0) };
        buttons.Children.Add(refresh); buttons.Children.Add(reconnect); buttons.Children.Add(remove); DockPanel.SetDock(buttons, Dock.Top); root.Children.Add(buttons);
        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) }; root.Children.Add(list);
        async Task Load() => list.ItemsSource = (await app.UiStore.GetPeersAsync()).Select(row => new PeerDisplay(row)).ToArray();
        refresh.Click += async (_, _) => await Load(); reconnect.Click += (_, _) => { app.ForceReconnect(); header.Text = "已触发重新发现与连接。"; };
        remove.Click += async (_, _) => { if (list.SelectedItem is not PeerDisplay item) return; if (MessageBox.Show(window, $"确定移除“{item.Row.DeviceName}”吗？", "移除设备", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return; await app.UiStore.RevokePeerAsync(item.Row.DeviceId); app.ForceReconnect(); await Load(); };
        await Load(); window.Show();
    }

    public static async void ShowCloudStatus(App app, Window? owner)
    {
        var window = ListWindow(owner, "Hub 设备与云端记录", 920, 620);
        var root = (DockPanel)window.Content;
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12) };
        var refresh = new Button { Content = "刷新" }; var register = new Button { Content = "登记本机", Margin = new Thickness(8, 0, 0, 0) }; var revoke = new Button { Content = "撤销设备 ID…", Margin = new Thickness(8, 0, 0, 0) }; var delete = new Button { Content = "删除事件序号…", Margin = new Thickness(8, 0, 0, 0) }; var clear = new Button { Content = "清空至序号…", Margin = new Thickness(8, 0, 0, 0) };
        foreach (var button in new[] { refresh, register, revoke, delete, clear }) buttons.Children.Add(button); DockPanel.SetDock(buttons, Dock.Top); root.Children.Add(buttons);
        var text = new TextBox { Margin = new Thickness(12, 0, 12, 12), IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.NoWrap, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, FontFamily = new System.Windows.Media.FontFamily("Consolas") }; root.Children.Add(text);
        async Task Load()
        {
            try { using var devices = await app.ListHubDevicesAsync(); using var records = await app.ListCloudRecordsAsync(); text.Text = "设备\r\n" + Pretty(devices.RootElement) + "\r\n\r\n云端记录\r\n" + Pretty(records.RootElement); }
            catch (Exception ex) { text.Text = "读取失败：" + ex.Message; }
        }
        refresh.Click += async (_, _) => await Load();
        register.Click += async (_, _) => { try { await app.RegisterHubDeviceAsync(typeof(App).Assembly.GetName().Version?.ToString() ?? "2.0.0"); await Load(); } catch (Exception ex) { Error(window, ex); } };
        revoke.Click += async (_, _) => { var id = DialogSupport.Prompt(window, "撤销 Hub 设备", "设备 ID："); if (string.IsNullOrWhiteSpace(id)) return; try { await app.RevokeHubDeviceAsync(id.Trim()); await Load(); } catch (Exception ex) { Error(window, ex); } };
        delete.Click += async (_, _) => { var raw = DialogSupport.Prompt(window, "删除云端记录", "事件序号："); if (!long.TryParse(raw, out var seq)) return; try { await app.DeleteCloudRecordAsync(seq); await Load(); } catch (Exception ex) { Error(window, ex); } };
        clear.Click += async (_, _) =>
        {
            var raw = DialogSupport.Prompt(window, "清空云端记录", "清空到事件序号（含）："); if (!long.TryParse(raw, out var seq)) return;
            var state = await app.GetSyncStateAsync(); if (MessageBox.Show(window, $"将清空空间 {state.SpaceName} 至序号 {seq}，并删除不再引用的 Blob。继续吗？", "确认清空", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return;
            try { using var _ = await app.ClearCloudRecordsAsync(seq, state.SpaceId, true); await Load(); } catch (Exception ex) { Error(window, ex); }
        };
        await Load(); window.Show();
    }

    public static async void ShowGroupManager(App app, Window? owner)
    {
        var window = ListWindow(owner, "分组管理", 620, 440);
        var root = (DockPanel)window.Content;
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(12) };
        var add = new Button { Content = "新建分组" }; var rename = new Button { Content = "重命名", Margin = new Thickness(8, 0, 0, 0) }; var hide = new Button { Content = "显示/隐藏", Margin = new Thickness(8, 0, 0, 0) }; var remove = new Button { Content = "删除", Margin = new Thickness(8, 0, 0, 0) };
        foreach (var button in new[] { add, rename, hide, remove }) buttons.Children.Add(button); DockPanel.SetDock(buttons, Dock.Top); root.Children.Add(buttons);
        var list = new ListView { Margin = new Thickness(12, 0, 12, 12) }; root.Children.Add(list);
        IReadOnlyList<ClipboardGroupRow> groups = [];
        async Task Load() { groups = await app.UiStore.GetGroupsAsync(); list.ItemsSource = groups.Select(row => new GroupDisplay(row)).ToArray(); }
        async Task Save(ClipboardGroupRow? current, string name, bool hidden)
        {
            var now = Rfc3339Milliseconds.Now(); var id = current?.Id ?? Uuid7.NewString();
            await app.Mutations.UpsertGroupAsync(new GroupPayload(id, name, current?.Icon ?? "📋", hidden, current?.SortOrder ?? groups.Count, current is null ? now : now, now, null)); app.SignalSync(); await Load();
        }
        add.Click += async (_, _) => { var name = DialogSupport.Prompt(window, "新建分组", "分组名称："); if (!string.IsNullOrWhiteSpace(name)) await Save(null, name.Trim(), false); };
        rename.Click += async (_, _) => { if (list.SelectedItem is not GroupDisplay item) return; var name = DialogSupport.Prompt(window, "重命名分组", "分组名称：", item.Row.Name); if (!string.IsNullOrWhiteSpace(name)) await Save(item.Row, name.Trim(), item.Row.IsHidden); };
        hide.Click += async (_, _) => { if (list.SelectedItem is GroupDisplay item) await Save(item.Row, item.Row.Name, !item.Row.IsHidden); };
        remove.Click += async (_, _) => { if (list.SelectedItem is not GroupDisplay item || MessageBox.Show(window, $"确定删除分组“{item.Row.Name}”吗？条目不会被删除。", "删除分组", MessageBoxButton.YesNo, MessageBoxImage.Warning) != MessageBoxResult.Yes) return; await app.Mutations.DeleteGroupAsync(item.Row.Id); await Load(); };
        await Load(); window.Show();
    }

    public static async Task ShowPreviewAsync(App app, string id, Window owner)
    {
        var detail = await app.UiStore.GetDetailAsync(id); if (detail is null) return;
        var window = new Window { Owner = owner, Title = "内容预览", Width = 760, Height = 560, MinWidth = 520, MinHeight = 360, WindowStartupLocation = WindowStartupLocation.CenterOwner, ShowInTaskbar = false };
        var root = new DockPanel(); window.Content = root;
        var toggle = new CheckBox { Content = "显示纯文本", Margin = new Thickness(14), IsChecked = app.CurrentSettings.ShowOriginalPreview }; DockPanel.SetDock(toggle, Dock.Top); root.Children.Add(toggle);
        var viewer = new RichTextBox { Margin = new Thickness(14, 0, 14, 14), IsReadOnly = true, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, BorderThickness = new Thickness(1) }; root.Children.Add(viewer);
        void Render()
        {
            viewer.Document.Blocks.Clear();
            if (detail.IsSensitive && app.CurrentSettings.RedactSecrets && toggle.IsChecked != true) { viewer.Document.Blocks.Add(new Paragraph(new Run("••••••\n敏感内容已脱敏；勾选“显示纯文本”可临时查看。"))); return; }
            if (detail.Kind == "text" && toggle.IsChecked != true && detail.RichContent is not null && detail.SubKind == "rtf")
            {
                try { using var stream = new MemoryStream(Encoding.UTF8.GetBytes(detail.RichContent)); new TextRange(viewer.Document.ContentStart, viewer.Document.ContentEnd).Load(stream, DataFormats.Rtf); return; } catch { }
            }
            if (detail.Kind == "text" && toggle.IsChecked != true && detail.RichContent is not null && detail.SubKind == "html") { viewer.Document = HtmlDocument(detail.RichContent); return; }
            var content = detail.Kind == "files" ? string.Join(Environment.NewLine, JsonSerializer.Deserialize<string[]>(detail.Content) ?? []) : detail.Content;
            viewer.Document.Blocks.Add(new Paragraph(new Run(content)));
        }
        toggle.Checked += (_, _) => Render(); toggle.Unchecked += (_, _) => Render(); Render(); window.ShowDialog();
    }

    private static FlowDocument HtmlDocument(string html)
    {
        var document = new FlowDocument(); var paragraph = new Paragraph(); document.Blocks.Add(paragraph);
        var bold = false; var italic = false; var underline = false;
        foreach (Match token in Regex.Matches(html, "<[^>]+>|[^<]+", RegexOptions.Singleline))
        {
            var value = token.Value;
            if (value.StartsWith('<'))
            {
                var tag = value.Trim('<', '>', ' ', '/').Split(' ', StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()?.ToLowerInvariant(); var closing = value.StartsWith("</", StringComparison.Ordinal);
                if (tag is "br" or "p" or "div" or "li") paragraph.Inlines.Add(new LineBreak());
                if (tag is "b" or "strong") bold = !closing; if (tag is "i" or "em") italic = !closing; if (tag == "u") underline = !closing; continue;
            }
            var run = new Run(System.Net.WebUtility.HtmlDecode(value)) { FontWeight = bold ? FontWeights.Bold : FontWeights.Normal, FontStyle = italic ? FontStyles.Italic : FontStyles.Normal, TextDecorations = underline ? TextDecorations.Underline : null }; paragraph.Inlines.Add(run);
        }
        return document;
    }

    private static Window ListWindow(Window? owner, string title, double width, double height) => new() { Owner = owner, Title = title, Width = width, Height = height, MinWidth = 520, MinHeight = 340, WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner, Content = new DockPanel() };
    private static string Pretty(JsonElement value) => JsonSerializer.Serialize(value, new JsonSerializerOptions { WriteIndented = true });
    private static void Error(Window owner, Exception ex) => MessageBox.Show(owner, ex.Message, "PurePaste", MessageBoxButton.OK, MessageBoxImage.Error);
    private sealed record TransferDisplay(TransferRow Row) { public override string ToString() => $"{Row.State,-10} {Row.Direction,-8} {Row.SourceKind,-8} {Row.PlaintextBytes / 1024d / 1024d:F1} MiB　{Row.VerifiedRanges}　{Row.LastError}"; }
    private sealed record PeerDisplay(PeerRow Row) { public override string ToString() => $"{Row.DeviceName}　{Row.Platform}　{Row.Host}:{Row.Port}　{Row.LastSeenAt}　{(Row.IsRevoked ? "已移除" : "已配对")}"; }
    private sealed record GroupDisplay(ClipboardGroupRow Row) { public override string ToString() => $"{Row.Icon}　{Row.Name}　{(Row.IsHidden ? "已隐藏" : "显示")}"; }
}
