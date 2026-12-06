using System.Drawing;
using System.Reflection;
using Forms = System.Windows.Forms;

namespace PurePaste.Platform;

public sealed class TrayIconService : IDisposable
{
    private readonly Forms.NotifyIcon _icon;
    private readonly Icon? _ownedIcon;

    public TrayIconService(Action showDock, Action openSettings, Action showTransfers, Action exit)
    {
        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("打开剪贴板", null, (_, _) => showDock());
        menu.Items.Add("传输中心", null, (_, _) => showTransfers());
        menu.Items.Add("设置", null, (_, _) => openSettings());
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
