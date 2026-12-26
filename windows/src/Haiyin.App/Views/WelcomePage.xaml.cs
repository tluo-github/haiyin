using Haiyin.Core.Setup;
using Haiyin.Core.Storage;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class WelcomePage : Page
{
    private static bool _autoShownThisRun;
    private readonly WallpaperLayer _wallpaper;

    public WelcomePage()
    {
        InitializeComponent();
        _wallpaper = new WallpaperLayer(RootGrid, welcome: true);
        var ui = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        void OnEnvironmentChanged(object? s, EventArgs e) => ui.TryEnqueue(UpdateSetupBanner);
        void OnWallpaperChanged(object? s, EventArgs e) => ApplyWallpaper();
        Loaded += (_, _) =>
        {
            App.Services.EnvironmentChanged += OnEnvironmentChanged;
            App.Services.WallpaperChanged += OnWallpaperChanged;
            UpdateSetupBanner();
            ApplyWallpaper();
        };
        Unloaded += (_, _) =>
        {
            App.Services.EnvironmentChanged -= OnEnvironmentChanged;
            App.Services.WallpaperChanged -= OnWallpaperChanged;
        };
    }

    /// <summary>有背景图时干净地展示原图：只留底部的操作按钮（和环境引导），不堆提示文字。</summary>
    private void ApplyWallpaper()
    {
        var on = _wallpaper.Apply();
        var text = on ? Visibility.Collapsed : Visibility.Visible;
        LogoImage.Visibility = BrandText.Visibility = TaglineText.Visibility = FooterText.Visibility = text;
        ContentPanel.VerticalAlignment = on ? VerticalAlignment.Bottom : VerticalAlignment.Center;
        ContentPanel.Margin = on ? new Thickness(0, 0, 0, 28) : new Thickness(0);
    }

    private void OnNewChatClick(object sender, RoutedEventArgs e) => App.MainWindow?.OpenNewChat();

    private async void OnOnboardingClick(object sender, RoutedEventArgs e) => await ShowOnboardingAsync();

    /// <summary>首次启动引导：Claude Code 和 agy 都还不能用时提示，且本次未点过「稍后再说」时自动弹出一次向导。</summary>
    private void UpdateSetupBanner()
    {
        var r = App.Services.LastEnvironment;
        SetupBar.IsOpen = r is not null && !OnboardingProgress.IsReady(r);
        var dismissed = App.Services.Settings?.GetBool(SettingKeys.OnboardingDismissed, fallback: false) ?? false;
        if (!_autoShownThisRun && XamlRoot is not null && OnboardingProgress.ShouldShowOnLaunch(r, dismissed))
        {
            _autoShownThisRun = true;
            _ = ShowOnboardingAsync();
        }
    }

    private async Task ShowOnboardingAsync()
    {
        if (XamlRoot is null)
        {
            return;
        }
        var outcome = await OnboardingDialog.ShowAsync(XamlRoot, ActualTheme);
        switch (outcome)
        {
            case OnboardingDialog.Outcome.OpenTools:
                Frame.Navigate(typeof(ToolsPage));
                break;
            case OnboardingDialog.Outcome.StartChat:
                App.MainWindow?.OpenNewChat();
                break;
            default:
                App.Services.Settings?.SetBool(SettingKeys.OnboardingDismissed, true);
                break;
        }
    }

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Frame.Navigate(typeof(SkillsPage));
}
