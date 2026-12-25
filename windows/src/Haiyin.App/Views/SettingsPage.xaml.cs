using System.Diagnostics;
using Haiyin.App.Services;
using Haiyin.Core.Auth;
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
        BaseUrlBox.Text = Account.BaseUrl == ZongchiEndpoint.DefaultBaseUrl ? "" : Account.BaseUrl;
        _loading = false;

        Loaded += (_, _) =>
        {
            Account.Changed += OnAccountChanged;
            RefreshAccount();
        };
        Unloaded += (_, _) => Account.Changed -= OnAccountChanged;
    }

    private static AccountService Account => App.Services.Account;

    private void OnAccountChanged(object? sender, EventArgs e) => RefreshAccount();

    private void RefreshAccount()
    {
        var account = Account;
        var signedIn = account.IsSignedIn;
        SignedOutPanel.Visibility = !signedIn && !account.IsLoggingIn ? Visibility.Visible : Visibility.Collapsed;
        LoggingInPanel.Visibility = account.IsLoggingIn ? Visibility.Visible : Visibility.Collapsed;
        SignedInPanel.Visibility = signedIn ? Visibility.Visible : Visibility.Collapsed;

        if (account.Credential is { } credential)
        {
            AccountNameText.Text = credential.DisplayName;
            AccountPicture.DisplayName = credential.DisplayName;
            AccountEmailText.Text = credential.Email ?? "";
            DeviceNameText.Text = account.DeviceName;
            ServerText.Text = credential.BaseUrl;
            LastSyncText.Text = account.LastSyncText;
        }
        SyncButton.IsEnabled = !account.IsSyncing;
        SyncProgress.IsActive = account.IsSyncing;

        var message = account.StatusMessage;
        AccountStatusText.Text = message ?? "";
        AccountErrorText.Text = message ?? "";
        AccountStatusText.Visibility = message is not null && !account.StatusIsError ? Visibility.Visible : Visibility.Collapsed;
        AccountErrorText.Visibility = message is not null && account.StatusIsError ? Visibility.Visible : Visibility.Collapsed;

        BaseUrlBox.IsEnabled = !signedIn && !account.IsLoggingIn;
        SaveBaseUrlButton.IsEnabled = BaseUrlBox.IsEnabled;
        BaseUrlHint.Text = signedIn
            ? "已登录时不能修改服务地址，请先退出登录。"
            : "默认连接总持线上服务。只在本机联调时改成 http://127.0.0.1:端口；留空恢复默认。";
    }

    private void OnOpenToolsClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsPage));

    private async void OnLoginClick(object sender, RoutedEventArgs e) => await Account.LoginAsync();

    private void OnCancelLoginClick(object sender, RoutedEventArgs e) => Account.CancelLogin();

    private async void OnLogoutClick(object sender, RoutedEventArgs e) => await Account.LogoutAsync();

    private async void OnSyncClick(object sender, RoutedEventArgs e) => await Account.SyncNowAsync();

    private void OnSaveBaseUrlClick(object sender, RoutedEventArgs e)
    {
        var ok = Account.TrySetBaseUrl(BaseUrlBox.Text, out var error);
        BaseUrlError.Text = error ?? "";
        BaseUrlError.Visibility = ok ? Visibility.Collapsed : Visibility.Visible;
        if (ok)
        {
            BaseUrlBox.Text = Account.BaseUrl == ZongchiEndpoint.DefaultBaseUrl ? "" : Account.BaseUrl;
        }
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
        await Ui.ShowDialogAsync(dialog);
    }
}
