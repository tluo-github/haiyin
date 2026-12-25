using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class WelcomePage : Page
{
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

    private void OnSetupClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsPage));

    /// <summary>首次启动引导：Claude Code 和 agy 都还不能用时提示去「权限与工具」。</summary>
    private void UpdateSetupBanner()
    {
        var r = App.Services.LastEnvironment;
        SetupBar.IsOpen = r is not null && !r.ClaudeReady && !r.AgyReady;
    }

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Frame.Navigate(typeof(SkillsPage));
}
