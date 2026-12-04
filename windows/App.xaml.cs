using System.Windows;
using PurePaste.Views;

namespace PurePaste;

public partial class App : Application
{
    private DockWindow? _dockWindow;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        _dockWindow = new DockWindow();
        _dockWindow.Show();
    }
}
