using System.Windows;
using System.Windows.Controls;

namespace PurePaste.Views;

public static class DialogSupport
{
    public static string? Prompt(Window owner, string title, string message, string? initial = null, bool multiline = false)
    {
        var input = new TextBox { Text = initial ?? string.Empty, Margin = new Thickness(0, 10, 0, 14), MinWidth = 360, AcceptsReturn = multiline, TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap, MinHeight = multiline ? 110 : 30, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var accepted = false;
        var window = new Window { Owner = owner, Title = title, SizeToContent = SizeToContent.WidthAndHeight, WindowStartupLocation = WindowStartupLocation.CenterOwner, ResizeMode = ResizeMode.NoResize, ShowInTaskbar = false, Content = new StackPanel { Margin = new Thickness(20) } };
        var panel = (StackPanel)window.Content;
        panel.Children.Add(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 430 });
        panel.Children.Add(input);
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
        var cancel = new Button { Content = "取消", MinWidth = 78, Margin = new Thickness(0, 0, 8, 0), IsCancel = true };
        var okay = new Button { Content = "确定", MinWidth = 78, IsDefault = true };
        okay.Click += (_, _) => { accepted = true; window.Close(); };
        buttons.Children.Add(cancel); buttons.Children.Add(okay); panel.Children.Add(buttons);
        window.Loaded += (_, _) => { input.Focus(); input.SelectAll(); };
        window.ShowDialog();
        return accepted ? input.Text : null;
    }
}
