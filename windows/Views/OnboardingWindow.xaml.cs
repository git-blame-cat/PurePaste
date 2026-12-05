using System.Windows;
using PurePaste.Storage;

namespace PurePaste.Views;

public partial class OnboardingWindow : Window
{
    public RuntimeSettings? Result { get; private set; }

    public OnboardingWindow(RuntimeSettings current)
    {
        InitializeComponent();
        var view = new OnboardingView(current);
        view.Completed += (_, settings) => { Result = settings; DialogResult = true; };
        Content = view;
    }
}
