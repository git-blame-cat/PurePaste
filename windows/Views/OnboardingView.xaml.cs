using System.Windows;
using System.Windows.Controls;
using PurePaste.Storage;

namespace PurePaste.Views;

public partial class OnboardingView : UserControl
{
    public event EventHandler<RuntimeSettings>? Completed;
    private readonly RuntimeSettings _current;

    public OnboardingView(RuntimeSettings current)
    {
        _current = current;
        InitializeComponent();
        StartWithWindows.IsChecked = current.RunAtStartup;
        ShowTray.IsChecked = current.ShowTrayIcon;
        EnableLan.IsChecked = current.LanEnabled;
        TakeOverWinV.IsChecked = current.TakeOverWinV;
        IgnorePasswords.IsChecked = current.IgnorePasswordManagers;
        RedactSecrets.IsChecked = current.RedactSecrets;
        SyncSecrets.IsChecked = current.SyncSensitive;
        Steps.SelectionChanged += (_, _) => UpdateButtons();
        UpdateButtons();
    }

    private void Back_Click(object sender, RoutedEventArgs e)
    {
        if (Steps.SelectedIndex > 0) Steps.SelectedIndex--;
        UpdateButtons();
    }

    private void Next_Click(object sender, RoutedEventArgs e)
    {
        if (Steps.SelectedIndex + 1 < Steps.Items.Count) Steps.SelectedIndex++;
        UpdateButtons();
    }

    private void Finish_Click(object sender, RoutedEventArgs e) => Completed?.Invoke(this, _current with
    {
        OnboardingCompleted = true,
        RunAtStartup = StartWithWindows.IsChecked == true,
        ShowTrayIcon = ShowTray.IsChecked == true,
        LanEnabled = EnableLan.IsChecked == true,
        TakeOverWinV = TakeOverWinV.IsChecked == true,
        IgnorePasswordManagers = IgnorePasswords.IsChecked == true,
        RedactSecrets = RedactSecrets.IsChecked == true,
        SyncSensitive = SyncSecrets.IsChecked == true
    });

    private void UpdateButtons()
    {
        BackButton.IsEnabled = Steps.SelectedIndex > 0;
        var last = Steps.SelectedIndex == Steps.Items.Count - 1;
        NextButton.Visibility = last ? Visibility.Collapsed : Visibility.Visible;
        FinishButton.Visibility = last ? Visibility.Visible : Visibility.Collapsed;
    }
}
