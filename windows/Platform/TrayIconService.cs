using System.Drawing;
using System.Reflection;
using Forms = System.Windows.Forms;

namespace PurePaste.Platform;

public sealed class TrayIconService : IDisposable
{
    private readonly Forms.NotifyIcon _icon;
    private readonly Icon? _ownedIcon;
    private readonly Forms.ToolStripMenuItem _updateItem;
    private Action? _onUpdateClick;

    public TrayIconService(Action showDock, Action openSettings, Action showTransfers, Action exit)
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("打开剪贴板", null, (_, _) => showDock());
        menu.Items.Add("传输中心", null, (_, _) => showTransfers());
        menu.Items.Add("设置", null, (_, _) => openSettings());
        _updateItem = new Forms.ToolStripMenuItem { Visible = false };
        _updateItem.Click += (_, _) => _onUpdateClick?.Invoke();
        menu.Items.Add(_updateItem);
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("退出 PurePaste", null, (_, _) => exit());
        _ownedIcon = LoadTrayIcon();
        _icon = new Forms.NotifyIcon
        {
            Text = "PurePaste",
            Icon = _ownedIcon ?? SystemIcons.Application,
            ContextMenuStrip = menu,
            Visible = true
        };
        _icon.DoubleClick += (_, _) => showDock();
    }

    public bool Visible { get => _icon.Visible; set => _icon.Visible = value; }

    public void SetUpdateState(string? version, bool ready, Action? onClick)
    {
        _onUpdateClick = onClick;
        if (string.IsNullOrWhiteSpace(version))
        {
            _updateItem.Visible = false;
            return;
        }
        _updateItem.Text = ready ? $"重启更新到 v{version}" : $"发现新版本 v{version}…";
        _updateItem.Visible = true;
    }

    public void Dispose()
    {
        _icon.Visible = false;
        _icon.Dispose();
        _ownedIcon?.Dispose();
    }

    private static Icon? LoadTrayIcon()
    {
        try
        {
            using var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("PurePaste.Resources.Tray.ico");
            return stream is not null ? new Icon(stream) : null;
        }
        catch
        {
            return null;
        }
    }
}
