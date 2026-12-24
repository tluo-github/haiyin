using System.Diagnostics;
using Haiyin.Core.Storage;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class SettingsPage : Page
{
    private bool _loading = true;

    public SettingsPage()
    {
        InitializeComponent();
        AppearanceButtons.SelectedIndex = App.Services.Appearance switch
        {
            AppAppearance.Light => 1,
            AppAppearance.Dark => 2,
            _ => 0,
        };
        DataDirText.Text = App.Services.Paths.Root;
        VersionText.Text = AboutView.VersionText;
        _loading = false;
    }

    private void OnAppearanceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_loading)
        {
            return;
        }
        var appearance = AppearanceButtons.SelectedIndex switch
        {
            1 => AppAppearance.Light,
            2 => AppAppearance.Dark,
            _ => AppAppearance.System,
        };
        App.Services.Appearance = appearance;
        App.MainWindow?.ApplyAppearance(appearance);
    }

    private void OnOpenDataDirClick(object sender, RoutedEventArgs e)
    {
        var dir = App.Services.Paths.Root;
        Directory.CreateDirectory(dir);
        using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { dir }, UseShellExecute = false });
    }

    private async void OnAboutClick(object sender, RoutedEventArgs e)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Content = new AboutView(),
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        await dialog.ShowAsync();
    }
}
